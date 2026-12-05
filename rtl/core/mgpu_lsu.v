`default_nettype none
// mgpu_lsu - Load-store unit: coalescer, L1 data cache and banked shared memory (v4, v5).
//
// Purpose:     The front end runs one warp load, store or fence at a time (docs/v3.md section
//              2): shared lanes first, one pass per cycle over 8 banks, data one cycle later
//              (a load pass serves every lane that reads its bank leader's word); then SDRAM
//              lanes in line groups (G0 reads the L1 RAMs, G1 compares the tag and gives the
//              data, sends a read or sends a merged write).
//              v4: a load holds a slot (docs/v4.md section 3). When the front end has sent all
//              groups of a load, it takes the next instruction while the slot waits for its
//              fills. A slot completes when all its reads are answered.
//              L1: direct-mapped, write-through, no-write-allocate, update on a write hit.
//              v5: Zaamo word AMOs on shared memory (amo_i, aop_i = funct5). An AMO holds a
//              slot like a load. A pass serves one lane per bank (the lowest pending lane, as
//              a store pass), so lanes with one address go in lane order. The pass reads the
//              words; the next cycle gives the old values to the lanes and writes the new ones
//              (2 cycles per pass).
// Ports:       lat_i loads the front-end operands; go_i starts the operation (lat_i is then
//              also high). rdy_o: the front end can take a store or fence now; rdy_ld_o: it can
//              take a load (a slot is also free). The core starts at most one operation per
//              cycle and only when the matching ready is high.
//              c*_o: a completed load (warp, rd, write flag, lanes, data), held until cack_i.
//              inval_i clears L1 (kernel launch). idle_o: no operation and no request left.
//              mem_*: 16-byte line requests, valid/grant; one mem_rvalid_i per request, in
//              order (reads with data, writes as an acknowledge).
//              ev_*: one-cycle counter events.
// Latency:     Shared access without conflicts: 2 cycles. L1 hit: 2 cycles per line.
//              Miss: 2 cycles plus the SDRAM latency. A store ends when its last line is in
//              the request register (posted).
// Assumptions: Lane addresses are aligned to the access size (the core checks this). Shared
//              lanes use addr bits [ShAw+4:0], SDRAM lanes bits [25:0]. The memory answers in
//              order, and two read responses never come in consecutive cycles (the SDRAM
//              sends one read burst per 8 cycles). One data extractor: a
//              fill that arrives with shared-pass data waits one cycle in a fill buffer; an L1
//              hit waits for a fill.
module mgpu_lsu #(
  parameter integer NumLanes = 8,
  parameter integer WarpW    = 3,
  parameter integer Slots    = 2,       // load instructions waiting for data at one time
  parameter integer L1Lines  = 512,     // 16-byte lines (8 KB)
  parameter integer ShWords  = 512      // words per shared-memory bank (8 banks: 32 ShWords bytes)
) (
  input  wire                   clk_i,
  input  wire                   rst_ni,
  input  wire                   lat_i,
  input  wire                   go_i,
  input  wire                   load_i,
  input  wire                   store_i,
  input  wire                   amo_i,        // v5: AMO (also load_i = 1)
  input  wire [4:0]             aop_i,        // v5: AMO funct5
  input  wire [1:0]             size_i,
  input  wire                   uns_i,
  input  wire [NumLanes-1:0]    act_i,
  input  wire [NumLanes*26-1:0] addr_i,
  input  wire [NumLanes-1:0]    shm_i,
  input  wire [NumLanes*32-1:0] sdata_i,
  input  wire [WarpW-1:0]       w_i,
  input  wire [4:0]             rd_i,
  input  wire                   we_i,
  input  wire                   inval_i,
  output wire                   rdy_o,
  output wire                   rdy_ld_o,
  output wire                   idle_o,
  output wire                   cv_o,
  output wire [WarpW-1:0]       cw_o,
  output wire [4:0]             crd_o,
  output wire                   cwe_o,
  output wire [NumLanes-1:0]    cact_o,
  output wire [NumLanes*32-1:0] cdata_o,
  input  wire                   cack_i,
  output wire                   mem_req_o,
  output wire                   mem_we_o,
  output wire [21:0]            mem_line_o,
  output wire [127:0]           mem_wdata_o,
  output wire [15:0]            mem_wmask_o,
  input  wire                   mem_gnt_i,
  input  wire                   mem_rvalid_i,
  input  wire [127:0]           mem_rdata_i,
  output wire                   ev_hit_o,
  output wire                   ev_miss_o,
  output wire                   ev_txn_o,
  output wire                   ev_conf_o
);
  localparam integer NL    = NumLanes;
  localparam integer NS    = Slots;
  localparam integer SlW   = (NS > 1) ? $clog2(NS) : 1;
  localparam integer IdxW  = $clog2(L1Lines);
  localparam integer TagW  = 22 - IdxW;
  localparam integer ShAw  = $clog2(ShWords);
  localparam integer WdW   = ShAw + 3;          // shared word address: {bank row, bank}
  localparam integer QD    = 4;                       // response queue depth

  localparam [1:0] S_IDLE = 2'd0, S_RUN = 2'd1, S_G1 = 2'd2, S_FENCE = 2'd3;
  reg [1:0] state_q;

  // Front-end operand registers.
  reg [NL-1:0]    pend_q, shm_q;
  reg [NL*26-1:0] addr_q;
  reg [NL*32-1:0] sdata_q;
  reg [1:0]       size_q;
  reg             load_q, store_q, amo_q;
  reg  [4:0]      aop_q;
  reg [SlW-1:0]   cur_q;          // slot of the front-end load

  // Slots. Flat vectors indexed by slot (no part-selects of array words).
  reg [NS-1:0]       s_busy, s_fd;        // busy; front end finished with it
  reg [NS*4-1:0]     s_rd;                // reads not yet answered
  reg [NS*NL*32-1:0] s_res;
  reg [NS*NL*5-1:0]  s_alo;               // lane address bits [4:0]
  reg [NS*2-1:0]     s_size;
  reg [NS-1:0]       s_uns, s_we;
  reg [NS*WarpW-1:0] s_w;
  reg [NS*5-1:0]     s_rdn;
  reg [NS*NL-1:0]    s_act;

  // Per-lane fields of the front-end instruction.
  wire [NL*22-1:0] line;
  wire [NL*WdW-1:0] word;     // shared word address
  wire [NL*4-1:0]  bm;        // byte mask inside the word
  wire [NL*32-1:0] rep;       // store data, repeated to every byte position
  wire [NL*16-1:0] lmask;     // byte mask inside the line
  genvar gl;
  generate
  for (gl = 0; gl < NL; gl = gl + 1) begin : g_lane
    wire [25:0] a = addr_q[gl*26 +: 26];
    wire [31:0] d = sdata_q[gl*32 +: 32];
    wire [3:0]  m = (size_q == 2'd0) ? (4'b0001 << a[1:0]) :
                    (size_q == 2'd1) ? (a[1] ? 4'b1100 : 4'b0011) : 4'b1111;
    assign line[gl*22 +: 22]  = a[25:4];
    assign word[gl*WdW +: WdW] = a[WdW+1:2];
    assign bm[gl*4 +: 4]      = m;
    assign rep[gl*32 +: 32]   = (size_q == 2'd0) ? {4{d[7:0]}} :
                                (size_q == 2'd1) ? {2{d[15:0]}} : d;
    assign lmask[gl*16 +: 16] = {12'd0, m} << {a[3:2], 2'b00};
  end
  endgenerate

  // Response queue: {write, no fill, slot, lanes, line} per request, in request order.
  reg  [QD-1:0]    fq_we, fq_nf, fq_v;
  reg  [SlW-1:0]   fq_slot  [0:QD-1];
  reg  [NL-1:0]    fq_lanes [0:QD-1];
  reg  [21:0]      fq_line  [0:QD-1];
  reg  [1:0]       fq_wp, fq_rp;
  reg  [2:0]       fq_cnt;
  // A read response arrives (fin_arr). It goes to its lanes at once, or one cycle later from
  // the fill buffer if shared-pass data uses the extractor in this cycle. fill: a delivery.
  wire             fin_arr   = mem_rvalid_i && !fq_we[fq_rp];
  reg              fb_v_q, fb_nf_q;
  reg              shv_q;           // shared load-pass data this cycle
  reg  [127:0]     fb_data_q;
  reg  [21:0]      fb_line_q;
  reg  [SlW-1:0]   fb_slot_q;
  reg  [NL-1:0]    fb_lanes_q;
  wire             fill       = fb_v_q || (fin_arr && !shv_q);
  wire [21:0]      fill_line  = fb_v_q ? fb_line_q  : fq_line[fq_rp];
  wire [SlW-1:0]   fill_slot  = fb_v_q ? fb_slot_q  : fq_slot[fq_rp];
  wire [NL-1:0]    fill_lanes = fb_v_q ? fb_lanes_q : fq_lanes[fq_rp];
  wire [127:0]     fill_data  = fb_v_q ? fb_data_q  : mem_rdata_i;
  wire             fill_nf    = fb_v_q ? fb_nf_q    : fq_nf[fq_rp];

  // ---------------------------------------------------------------------------------------
  // Shared memory: one pass per cycle; the data of a load pass comes in the next cycle. No
  // pass starts when a fill goes to the fill buffer, so the buffer has the extractor next.
  // ---------------------------------------------------------------------------------------
  reg          first_q;
  reg [NL-1:0] shmask_q;
  reg          amo_wb_q;      // AMO write-back cycle: no pass (a read would see old data)
  // The bank leaders come from the pending shared lanes (registers); the gate (a fill meets
  // pass data, an AMO write back) only enables the pass (v6 timing). Every use of served,
  // b_en and b_we is qualified by sh_fire.
  wire [NL-1:0] shp     = (state_q == S_RUN) ? (pend_q & shm_q) : {NL{1'b0}};
  wire          sh_gate = !(shv_q && fin_arr) && !amo_wb_q;
  wire          sh_fire = sh_gate && shp != {NL{1'b0}};

  // Lane pairs of the front-end instruction, registered at lat_i (v6 timing: a pass only
  // combines them with the pending lanes). [i*NL + j], j < i: lanes i and j use the same
  // bank, the same word. boh_q[l*8 + b]: lane l uses bank b.
  /* verilator lint_off UNUSEDSIGNAL */   // pairs with j >= i are not used
  reg [NL*NL-1:0] sbk_q, swd_q;
  /* verilator lint_on UNUSEDSIGNAL */
  reg [NL*8-1:0]  boh_q;
  integer pi, pj;
  always @(posedge clk_i)
    if (lat_i)
      for (pi = 0; pi < NL; pi = pi + 1) begin
        for (pj = 0; pj < NL; pj = pj + 1) begin
          sbk_q[pi*NL + pj] <= addr_i[pi*26 + 2 +: 3] == addr_i[pj*26 + 2 +: 3];
          swd_q[pi*NL + pj] <= addr_i[pi*26 + 2 +: WdW] == addr_i[pj*26 + 2 +: WdW];
        end
        for (pj = 0; pj < 8; pj = pj + 1) boh_q[pi*8 + pj] <= addr_i[pi*26 + 2 +: 3] == pj[2:0];
      end

  reg [NL-1:0] served;
  reg          lead;          // the lane is the leader of its bank
  reg          same;          // the lane reads its bank leader's word
  integer i, j;
  always @(*) begin
    for (i = 0; i < NL; i = i + 1) begin
      lead = 1'b1;
      same = 1'b1;
      for (j = i - 1; j >= 0; j = j - 1)
        if (shp[j] && sbk_q[i*NL + j]) begin   // the last assignment is the lowest lane
          lead = 1'b0;
          same = swd_q[i*NL + j];
        end
      served[i] = shp[i] && ((store_q || amo_q) ? lead : same);
    end
  end

  wire [255:0]     b_rdata;    // bank RAM read data (one cycle after the pass)
  reg [8*ShAw-1:0] b_addr;
  reg [8*4-1:0]    b_we;
  reg [8*32-1:0]   b_wdata;
  reg [7:0]        b_en;      // the bank serves a lane in this pass
  integer b, l;
  always @(*) begin
    b_addr  = {8*ShAw{1'b0}};
    b_we    = 32'd0;
    b_wdata = 256'd0;
    b_en    = 8'd0;
    for (b = 0; b < 8; b = b + 1)
      for (l = 0; l < NL; l = l + 1)
        if (served[l] && boh_q[l*8 + b]) begin
          b_addr[b*ShAw +: ShAw] = b_addr[b*ShAw +: ShAw] | word[l*WdW + 3 +: ShAw];
          b_wdata[b*32 +: 32]    = b_wdata[b*32 +: 32] | rep[l*32 +: 32];
          b_en[b]                = 1'b1;
          if (store_q) b_we[b*4 +: 4] = b_we[b*4 +: 4] | bm[l*4 +: 4];
        end
  end

  // AMO write back (v5): the pass registers the bank addresses, the lane operands and the
  // operation; the next cycle combines them with the read words.
  reg  [7:0]        amo_en_q;
  reg  [8*ShAw-1:0] amo_addr_q;
  reg  [8*32-1:0]   amo_src_q;
  reg  [4:0]        amo_op_q;
  reg  [8*32-1:0]   amo_new;
  reg  [31:0]       ao, as;
  reg  [32:0]       asum;     // add: old + src; min/max: old - src (sign- or zero-extended)
  reg               alt;      // old < src
  wire              a_add = amo_op_q == 5'b00000;
  wire              a_sgn = !amo_op_q[3];          // amomin/amomax (10000, 10100) are signed
  integer ab;
  always @(*) begin
    for (ab = 0; ab < 8; ab = ab + 1) begin
      ao = b_rdata[ab*32 +: 32];
      as = amo_src_q[ab*32 +: 32];
      // One adder per bank serves amoadd and the four compares.
      asum = a_add ? {1'b0, ao} + {1'b0, as}
                   : {a_sgn && ao[31], ao} - {a_sgn && as[31], as};
      alt  = asum[32];
      case (amo_op_q)
        5'b00001: amo_new[ab*32 +: 32] = as;                       // swap
        5'b00000: amo_new[ab*32 +: 32] = asum[31:0];               // add
        5'b00100: amo_new[ab*32 +: 32] = ao ^ as;                  // xor
        5'b01100: amo_new[ab*32 +: 32] = ao & as;                  // and
        5'b01000: amo_new[ab*32 +: 32] = ao | as;                  // or
        default:  amo_new[ab*32 +: 32] = (alt ^ amo_op_q[2]) ? ao : as;   // min(u), max(u)
      endcase
    end
  end

  genvar gb, gk;
  generate
  for (gb = 0; gb < 8; gb = gb + 1) begin : g_bank
    for (gk = 0; gk < 4; gk = gk + 1) begin : g_byte
      // The write port serves store passes and AMO write backs (never in the same cycle).
      ram_sdp #(.Width(8), .Depth(ShWords)) u_ram (
        .clk_i   (clk_i),
        .we_i    ((sh_fire && b_we[gb*4 + gk]) || (amo_wb_q && amo_en_q[gb])),
        .waddr_i (amo_wb_q ? amo_addr_q[gb*ShAw +: ShAw] : b_addr[gb*ShAw +: ShAw]),
        .wdata_i (amo_wb_q ? amo_new[gb*32 + gk*8 +: 8] : b_wdata[gb*32 + gk*8 +: 8]),
        .raddr_i (b_addr[gb*ShAw +: ShAw]),
        .rdata_o (b_rdata[gb*32 + gk*8 +: 8])
      );
    end
  end
  endgenerate
  wire sh_ok = shv_q;              // the pass data goes to the lanes now (never with a fill)

  // ---------------------------------------------------------------------------------------
  // Coalescer and L1.
  // ---------------------------------------------------------------------------------------
  wire [NL-1:0] glp = pend_q & ~shm_q;
  reg  [21:0]   lline;          // line of the lowest pending SDRAM lane (the leader)
  integer q;
  always @(*) begin
    lline = 22'd0;
    for (q = NL - 1; q >= 0; q = q - 1)
      if (glp[q]) lline = line[q*22 +: 22];
  end
  reg [NL-1:0] grp;
  integer g;
  always @(*)
    for (g = 0; g < NL; g = g + 1) grp[g] = glp[g] && line[g*22 +: 22] == lline;

  // G0 starts when no shared lane is pending and no shared data is due.
  wire g0 = (state_q == S_RUN) && !shv_q && (pend_q & shm_q) == {NL{1'b0}} &&
            glp != {NL{1'b0}};

  reg  [NL-1:0]   grp_q;
  reg  [21:0]     gline_q;
  reg             vbit_q, col_q;
  reg  [L1Lines-1:0] valid_q;
  wire [IdxW-1:0] ridx = lline[IdxW-1:0];
  wire [TagW-1:0] tag_rd;
  wire [127:0]    l1_rd;

  // Request register.
  reg              req_v_q, req_we_q, req_nf_q;
  reg  [21:0]      req_line_q;
  reg  [127:0]     req_wdata_q;
  reg  [15:0]      req_wmask_q;
  reg  [NL-1:0]    req_lanes_q;
  reg  [SlW-1:0]   req_slot_q;
  wire             req_free = !req_v_q || mem_gnt_i;

  assign mem_req_o   = req_v_q && fq_cnt != QD[2:0];
  assign mem_we_o    = req_we_q;
  assign mem_line_o  = req_line_q;
  assign mem_wdata_o = req_wdata_q;
  assign mem_wmask_o = req_wmask_q;

  // Store merge for the group in G1: each byte comes from the highest lane that writes it.
  reg [127:0] mdata;
  reg [15:0]  mmask;
  integer y, z;
  always @(*) begin
    mdata = 128'd0;
    mmask = 16'd0;
    for (z = 0; z < NL; z = z + 1)
      for (y = 0; y < 16; y = y + 1)
        if (grp_q[z] && lmask[z*16 + y]) begin
          mdata[y*8 +: 8] = rep[z*32 + (y % 4)*8 +: 8];
          mmask[y]        = 1'b1;
        end
  end
  reg [127:0] merged;   // L1 line after a write hit
  integer x;
  always @(*)
    for (x = 0; x < 16; x = x + 1)
      merged[x*8 +: 8] = mmask[x] ? mdata[x*8 +: 8] : l1_rd[x*8 +: 8];

  // G1 waits while a fill uses the data extractor and the L1 write port.
  wire tag_hit  = vbit_q && tag_rd == gline_q[21:IdxW];
  wire in_g1    = (state_q == S_G1) && !col_q && !fill;
  wire g1_hit   = in_g1 && load_q && tag_hit;
  wire g1_miss  = in_g1 && load_q && !tag_hit && req_free;
  wire g1_st    = in_g1 && store_q && req_free;
  wire g1_done  = g1_hit || g1_miss || g1_st;
  wire st_upd   = g1_st && tag_hit;

  wire            fill_l1  = fill && !fill_nf;
  wire            l1_we    = fill_l1 || st_upd;
  wire [21:0]     l1_wline = fill ? fill_line : gline_q;
  wire [127:0]    l1_wdata = fill ? fill_data : merged;

  ram_sdp #(.Width(TagW), .Depth(L1Lines)) u_tag (
    .clk_i (clk_i), .we_i (l1_we), .waddr_i (l1_wline[IdxW-1:0]),
    .wdata_i (l1_wline[21:IdxW]), .raddr_i (ridx), .rdata_o (tag_rd)
  );
  ram_sdp #(.Width(128), .Depth(L1Lines)) u_data (
    .clk_i (clk_i), .we_i (l1_we), .waddr_i (l1_wline[IdxW-1:0]),
    .wdata_i (l1_wdata), .raddr_i (ridx), .rdata_o (l1_rd)
  );

  // ---------------------------------------------------------------------------------------
  // Load data to a slot: one source per cycle (fill, else shared pass, else L1 hit).
  // ---------------------------------------------------------------------------------------
  wire [SlW-1:0] tslot = fill ? fill_slot : cur_q;
  wire [255:0]   dsrc  = fill ? {fill_data, fill_data} : sh_ok ? b_rdata : {l1_rd, l1_rd};
  wire [NL-1:0]  dmask = fill ? fill_lanes : sh_ok ? shmask_q : g1_hit ? grp_q : {NL{1'b0}};
  // Slot fields are read and written with constant indices in loops over the slots, so every
  // tool builds a small mux or decoder (a variable part-select made Yosys build shifters).
  reg  [NL*5-1:0] t_alo;
  reg  [1:0]      t_size;
  reg             t_uns;
  integer ts;
  always @(*) begin
    t_alo  = {NL*5{1'b0}};
    t_size = 2'd0;
    t_uns  = 1'b0;
    for (ts = 0; ts < NS; ts = ts + 1)
      if (tslot == ts[SlW-1:0]) begin
        t_alo  = s_alo[ts*NL*5 +: NL*5];
        t_size = s_size[ts*2 +: 2];
        t_uns  = s_uns[ts];
      end
  end

  reg  [NL*32-1:0] dval;
  reg  [31:0]      dw, ds;
  integer v;
  always @(*) begin
    for (v = 0; v < NL; v = v + 1) begin
      dw = dsrc[t_alo[v*5 + 2 +: 3]*32 +: 32];
      ds = dw >> {t_alo[v*5 +: 2], 3'b000};
      dval[v*32 +: 32] = (t_size == 2'd0) ? {{24{!t_uns & ds[7]}},  ds[7:0]}  :
                         (t_size == 2'd1) ? {{16{!t_uns & ds[15]}}, ds[15:0]} : ds;
    end
  end

  // ---------------------------------------------------------------------------------------
  // Slot completion: the lowest slot whose front end is finished and whose reads are all
  // answered. It stays until the core takes it (cack_i).
  // ---------------------------------------------------------------------------------------
  reg [NS-1:0] s_done;
  reg [SlW-1:0] cs, fs;     // completing slot; free slot for the next load
  reg          any_free;
  integer k;
  wire fin_run;
  always @(*) begin
    cs = {SlW{1'b0}};
    fs = {SlW{1'b0}};
    any_free = 1'b0;
    for (k = NS - 1; k >= 0; k = k - 1) begin
      // A slot completes in the cycle that the front end finishes with it (fin_run, registered
      // terms only) or later.
      s_done[k] = s_busy[k] && (s_fd[k] || (fin_run && load_q && cur_q == k[SlW-1:0])) &&
                  s_rd[k*4 +: 4] == 4'd0;
      if (s_done[k]) cs = k[SlW-1:0];
      if (!s_busy[k]) begin
        fs = k[SlW-1:0];
        any_free = 1'b1;
      end
    end
  end
  assign cv_o = s_done != {NS{1'b0}};
  reg [WarpW-1:0] cw_r;
  reg [4:0]       crd_r;
  reg             cwe_r;
  reg [NL-1:0]    cact_r;
  reg [NL*32-1:0] cdata_r;
  integer cx;
  always @(*) begin
    cw_r = {WarpW{1'b0}}; crd_r = 5'd0; cwe_r = 1'b0; cact_r = {NL{1'b0}};
    cdata_r = {NL*32{1'b0}};
    for (cx = 0; cx < NS; cx = cx + 1)
      if (cs == cx[SlW-1:0]) begin
        cw_r    = s_w[cx*WarpW +: WarpW];
        crd_r   = s_rdn[cx*5 +: 5];
        cwe_r   = s_we[cx];
        cact_r  = s_act[cx*NL +: NL];
        cdata_r = s_res[cx*NL*32 +: NL*32];
      end
  end
  assign cw_o    = cw_r;
  assign crd_o   = crd_r;
  assign cwe_o   = cwe_r;
  assign cact_o  = cact_r;
  assign cdata_o = cdata_r;

  // ---------------------------------------------------------------------------------------
  // Control
  // ---------------------------------------------------------------------------------------
  // fe_done: the front end has no lane left; it takes the next instruction now, also while
  // the last shared-pass data goes to the slot (v5: a shared load takes 2 front-end cycles,
  // not 3; the data cycle uses only slot fields and shmask_q). fin_run: also no pass data
  // pending, so the slot can complete in this cycle; else it completes in the next cycle
  // through s_fd, after its data is in s_res.
  wire fe_done   = (state_q == S_RUN) && pend_q == {NL{1'b0}};
  assign fin_run = fe_done && !shv_q;
  wire drained   = !req_v_q && fq_cnt == 3'd0;
  wire fin_fence = (state_q == S_FENCE) && drained;
  assign rdy_o    = state_q == S_IDLE || fe_done || fin_fence;   // registered terms only
  assign rdy_ld_o = rdy_o && any_free;
  assign idle_o   = state_q == S_IDLE && s_busy == {NS{1'b0}} && drained;

  wire set_rd = g1_miss;
  integer c, e;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q  <= S_IDLE;
      pend_q   <= {NL{1'b0}};
      shv_q    <= 1'b0;
      amo_wb_q <= 1'b0;
      fb_v_q   <= 1'b0;
      req_v_q  <= 1'b0;
      fq_wp    <= 2'd0;
      fq_rp    <= 2'd0;
      fq_cnt   <= 3'd0;
      fq_v     <= {QD{1'b0}};
      valid_q  <= {L1Lines{1'b0}};
      s_busy   <= {NS{1'b0}};
      s_fd     <= {NS{1'b0}};
      s_rd     <= {NS*4{1'b0}};
    end else begin
      if (lat_i) begin
        addr_q <= addr_i; shm_q <= shm_i; sdata_q <= sdata_i;
        size_q <= size_i; load_q <= load_i; store_q <= store_i; amo_q <= amo_i; aop_q <= aop_i;
      end
      if (fe_done || fin_fence) state_q <= S_IDLE;
      for (c = 0; c < NS; c = c + 1)
        if (fe_done && load_q && cur_q == c[SlW-1:0]) s_fd[c] <= 1'b1;
      if (go_i) begin
        first_q <= 1'b1;
        state_q <= (load_i || store_i) ? S_RUN : S_FENCE;
        if (load_i) cur_q <= fs;
      end
      for (c = 0; c < NS; c = c + 1) begin
        if (go_i && load_i && fs == c[SlW-1:0]) begin
          s_busy[c]              <= 1'b1;
          s_fd[c]                <= 1'b0;
          s_w[c*WarpW +: WarpW]  <= w_i;
          s_rdn[c*5 +: 5]        <= rd_i;
          s_we[c]                <= we_i;
          s_act[c*NL +: NL]      <= act_i;
          s_size[c*2 +: 2]       <= size_i;
          s_uns[c]               <= uns_i;
          for (e = 0; e < NL; e = e + 1) s_alo[c*NL*5 + e*5 +: 5] <= addr_i[e*26 +: 5];
        end
        if (cack_i && cv_o && cs == c[SlW-1:0]) s_busy[c] <= 1'b0;
      end

      // Shared pass. A read response that meets pass data waits in the fill buffer.
      shv_q <= sh_fire && load_q;
      amo_wb_q <= sh_fire && amo_q;
      if (sh_fire) begin
        shmask_q   <= served;
        first_q    <= 1'b0;
        amo_en_q   <= b_en;
        amo_addr_q <= b_addr;
        amo_src_q  <= b_wdata;
        amo_op_q   <= aop_q;
      end
      fb_v_q <= fin_arr && shv_q;
      if (fin_arr && shv_q) begin
        fb_data_q <= mem_rdata_i; fb_line_q <= fq_line[fq_rp]; fb_slot_q <= fq_slot[fq_rp];
        fb_lanes_q <= fq_lanes[fq_rp]; fb_nf_q <= fq_nf[fq_rp];
      end

      // Coalescer: G0, then G1.
      col_q <= l1_we && l1_wline[IdxW-1:0] == ridx;   // the RAM output of the next cycle is old
      if (g0) begin
        grp_q   <= grp;
        gline_q <= lline;
        vbit_q  <= valid_q[ridx];
        state_q <= S_G1;
      end
      if (state_q == S_G1 && (col_q || g1_done)) state_q <= S_RUN;   // col_q: read again
      pend_q <= (go_i ? ((load_i || store_i) ? act_i : {NL{1'b0}}) : pend_q) &
                ~(sh_fire ? served : {NL{1'b0}}) &
                ~(g1_done ? grp_q : {NL{1'b0}});

      // Request register and response queue. A store marks the reads of its line that are
      // still in flight "no fill": their data is older than the store.
      if (mem_req_o && mem_gnt_i) begin
        fq_we[fq_wp]    <= req_we_q;
        fq_nf[fq_wp]    <= req_nf_q || (g1_st && req_line_q == gline_q);
        fq_v[fq_wp]     <= 1'b1;
        fq_slot[fq_wp]  <= req_slot_q;
        fq_lanes[fq_wp] <= req_lanes_q;
        fq_line[fq_wp]  <= req_line_q;
        fq_wp           <= fq_wp + 2'd1;
        req_v_q         <= 1'b0;
      end else if (g1_st && req_line_q == gline_q) begin
        req_nf_q <= 1'b1;
      end
      if (g1_st)
        for (e = 0; e < QD; e = e + 1)
          if (fq_v[e] && !fq_we[e] && fq_line[e] == gline_q) fq_nf[e] <= 1'b1;
      if (g1_miss || g1_st) begin
        req_v_q     <= 1'b1;
        req_we_q    <= store_q;
        req_nf_q    <= 1'b0;
        req_line_q  <= gline_q;
        req_wdata_q <= mdata;
        req_wmask_q <= mmask;
        req_lanes_q <= grp_q;
        req_slot_q  <= cur_q;
      end
      if (mem_rvalid_i) begin
        fq_rp        <= fq_rp + 2'd1;
        fq_v[fq_rp]  <= 1'b0;
      end
      fq_cnt <= fq_cnt + {2'd0, mem_req_o && mem_gnt_i} - {2'd0, mem_rvalid_i};

      // Reads per slot.
      for (c = 0; c < NS; c = c + 1)
        s_rd[c*4 +: 4] <= s_rd[c*4 +: 4] + {3'd0, set_rd && cur_q == c[SlW-1:0]} -
                          {3'd0, fill && fill_slot == c[SlW-1:0]};

      // L1 valid bits.
      if (fill_l1) valid_q[fill_line[IdxW-1:0]] <= 1'b1;
      if (inval_i || fin_fence) valid_q <= {L1Lines{1'b0}};

      // Load data.
      for (c = 0; c < NS; c = c + 1)
        for (e = 0; e < NL; e = e + 1)
          if (tslot == c[SlW-1:0] && dmask[e]) s_res[c*NL*32 + e*32 +: 32] <= dval[e*32 +: 32];
    end
  end

  assign ev_hit_o  = g1_hit;
  assign ev_miss_o = g1_miss;
  assign ev_txn_o  = mem_req_o && mem_gnt_i;
  assign ev_conf_o = sh_fire && !first_q;

`ifdef FORMAL
  integer f;
  reg [5:0] rds, rdq;
  always @(*) begin
    if (rst_ni) begin
      assert (fq_cnt <= QD);
      assert (!(fill && st_upd));                     // one L1 writer per cycle
      assert (!(fill && sh_ok));                      // one data source per cycle
      assert (!(fb_v_q && fin_arr));                  // the fill buffer is free in time
      assert (!(amo_wb_q && sh_fire));                // v5: no pass in an AMO write back
      if (amo_wb_q) assert (shv_q);                   // the old words go to the lanes
      if (state_q == S_IDLE) assert (pend_q == {NL{1'b0}} && !shv_q);
      if (fill) assert (s_busy[fill_slot] && s_rd[fill_slot*4 +: 4] != 4'd0);
      if (state_q != S_IDLE && state_q != S_FENCE && load_q) assert (s_busy[cur_q] && !s_fd[cur_q]);
      // Read bookkeeping: the counts of all slots equal the reads in the request register
      // and the response queue.
      rds = 6'd0;
      rdq = {5'd0, req_v_q && !req_we_q} + {5'd0, fb_v_q};
      for (f = 0; f < NS; f = f + 1) rds = rds + {2'd0, s_rd[f*4 +: 4]};
      for (f = 0; f < QD; f = f + 1) rdq = rdq + {5'd0, fq_v[f] && !fq_we[f]};
      assert (rds == rdq);
      assert ({3'd0, fq_v[0]} + {3'd0, fq_v[1]} + {3'd0, fq_v[2]} + {3'd0, fq_v[3]} ==
              {1'b0, fq_cnt});
    end
  end
`endif
endmodule
`default_nettype wire
