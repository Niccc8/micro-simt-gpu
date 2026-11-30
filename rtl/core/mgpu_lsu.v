`default_nettype none
// mgpu_lsu - Load-store unit: coalescer, L1 data cache and banked shared memory (v3).
//
// Purpose:     Runs one warp load, store or fence at a time (docs/v3.md section 2).
//              Shared lanes go first: one pass per cycle over 8 banks; a load pass serves
//              every lane that reads the word of its bank's leader (broadcast).
//              SDRAM lanes go in groups: the lowest pending lane and all lanes in its 16-byte
//              line. A group takes two cycles: G0 reads the L1 RAMs, G1 compares the tag and
//              gives the data (hit), sends a read request (miss) or sends a merged write.
//              L1: direct-mapped, write-through, no-write-allocate, update on a write hit.
// Ports:       lat_i loads the operand registers. go_i starts the operation (lat_i is then
//              also high). done_o is high for one cycle when the operation ends; rdata_o then
//              holds the load data of every active lane (the data of the last pass or fill
//              comes through in that cycle), and stays until the next go_i.
//              inval_i clears L1 (kernel launch). drained_o: no SDRAM request in flight.
//              mem_*: 16-byte line requests, valid/grant; one mem_rvalid_i per request, in
//              order (reads with data, writes as an acknowledge).
//              ev_*: one-cycle counter events.
// Latency:     Shared access without conflicts: 2 cycles. L1 hit: 2 cycles per line.
//              Miss: 2 cycles plus the SDRAM latency; misses of one instruction overlap.
//              Store: ends when SDRAM accepts its last line (posted).
// Assumptions: go_i only when idle_o. Lane addresses are aligned to the access size (the core
//              checks this). Shared lanes use addr bits [13:0], SDRAM lanes bits [25:0].
//              The memory answers requests in order.
module mgpu_lsu #(
  parameter integer NumLanes = 8,
  parameter integer L1Lines  = 512,     // 16-byte lines (8 KB)
  parameter integer ShWords  = 512      // words per shared-memory bank (8 banks: 16 KB)
) (
  input  wire                   clk_i,
  input  wire                   rst_ni,
  input  wire                   lat_i,
  input  wire                   go_i,
  input  wire                   load_i,
  input  wire                   store_i,
  input  wire [1:0]             size_i,
  input  wire                   uns_i,
  input  wire [NumLanes-1:0]    act_i,
  input  wire [NumLanes*26-1:0] addr_i,
  input  wire [NumLanes-1:0]    shm_i,
  input  wire [NumLanes*32-1:0] sdata_i,
  input  wire                   inval_i,
  output wire                   idle_o,
  output wire                   done_o,
  output wire [NumLanes*32-1:0] rdata_o,
  output wire                   drained_o,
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
  localparam integer IdxW  = $clog2(L1Lines);
  localparam integer TagW  = 22 - IdxW;
  localparam integer ShAw  = $clog2(ShWords);
  localparam integer QD    = 4;                       // response queue depth

  localparam [1:0] S_IDLE = 2'd0, S_RUN = 2'd1, S_G1 = 2'd2, S_FENCE = 2'd3;
  reg [1:0] state_q;

  // Operand registers.
  reg [NL-1:0]    pend_q, shm_q;
  reg [NL*26-1:0] addr_q;
  reg [NL*32-1:0] sdata_q;
  reg [1:0]       size_q;
  reg             uns_q, load_q, store_q;

  // Per-lane fields.
  wire [NL*22-1:0] line;
  wire [NL*3-1:0]  bank;
  wire [NL*12-1:0] word;      // shared word address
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
    assign bank[gl*3 +: 3]    = a[4:2];
    assign word[gl*12 +: 12]  = a[13:2];
    assign bm[gl*4 +: 4]      = m;
    assign rep[gl*32 +: 32]   = (size_q == 2'd0) ? {4{d[7:0]}} :
                                (size_q == 2'd1) ? {2{d[15:0]}} : d;
    assign lmask[gl*16 +: 16] = {12'd0, m} << {a[3:2], 2'b00};
  end
  endgenerate

  // ---------------------------------------------------------------------------------------
  // Shared memory: one pass per cycle.
  // ---------------------------------------------------------------------------------------
  wire [NL-1:0] shp  = (state_q == S_RUN) ? (pend_q & shm_q) : {NL{1'b0}};
  wire          sh_fire = shp != {NL{1'b0}};

  // The leader of a bank is its lowest pending lane. A load lane is served if it reads its
  // leader's word (broadcast); a store lane only if it is the leader.
  reg [NL-1:0] served;
  reg [11:0]   lw;            // word of the lane's bank leader
  reg          lead;          // the lane is the leader of its bank
  integer i, j;
  always @(*) begin
    for (i = 0; i < NL; i = i + 1) begin
      lw   = word[i*12 +: 12];
      lead = 1'b1;
      for (j = i - 1; j >= 0; j = j - 1)
        if (shp[j] && bank[j*3 +: 3] == bank[i*3 +: 3]) begin
          lw   = word[j*12 +: 12];    // the last assignment is the lowest lane
          lead = 1'b0;
        end
      served[i] = shp[i] && (store_q ? lead : lw == word[i*12 +: 12]);
    end
  end

  reg [8*ShAw-1:0] b_addr;
  reg [8*4-1:0]    b_we;
  reg [8*32-1:0]   b_wdata;
  integer b, l;
  always @(*) begin
    b_addr  = {8*ShAw{1'b0}};
    b_we    = 32'd0;
    b_wdata = 256'd0;
    for (b = 0; b < 8; b = b + 1)
      for (l = 0; l < NL; l = l + 1)
        if (served[l] && bank[l*3 +: 3] == b[2:0]) begin
          b_addr[b*ShAw +: ShAw] = b_addr[b*ShAw +: ShAw] | word[l*12 + 3 +: ShAw];
          b_wdata[b*32 +: 32]    = b_wdata[b*32 +: 32] | rep[l*32 +: 32];
          if (store_q) b_we[b*4 +: 4] = b_we[b*4 +: 4] | bm[l*4 +: 4];
        end
  end

  wire [255:0] b_rdata;
  genvar gb, gk;
  generate
  for (gb = 0; gb < 8; gb = gb + 1) begin : g_bank
    for (gk = 0; gk < 4; gk = gk + 1) begin : g_byte
      ram_sdp #(.Width(8), .Depth(ShWords)) u_ram (
        .clk_i   (clk_i),
        .we_i    (sh_fire && b_we[gb*4 + gk]),
        .waddr_i (b_addr[gb*ShAw +: ShAw]),
        .wdata_i (b_wdata[gb*32 + gk*8 +: 8]),
        .raddr_i (b_addr[gb*ShAw +: ShAw]),
        .rdata_o (b_rdata[gb*32 + gk*8 +: 8])
      );
    end
  end
  endgenerate

  reg          shv_q, first_q;   // shv_q: load-pass data arrives this cycle
  reg [NL-1:0] shmask_q;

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

  wire g0 = (state_q == S_RUN) && !sh_fire && glp != {NL{1'b0}};

  reg  [NL-1:0]   grp_q;
  reg  [21:0]     gline_q;
  reg             vbit_q, col_q;
  reg  [L1Lines-1:0] valid_q;
  wire [IdxW-1:0] ridx = lline[IdxW-1:0];
  wire [TagW-1:0] tag_rd;
  wire [127:0]    l1_rd;

  // Response queue: {write, lanes, line} per request in flight, in request order.
  reg  [QD-1:0]    fq_we;
  reg  [NL-1:0]    fq_lanes [0:QD-1];
  reg  [21:0]      fq_line  [0:QD-1];
  reg  [1:0]       fq_wp, fq_rp;
  reg  [2:0]       fq_cnt;
  wire             fill = mem_rvalid_i && !fq_we[fq_rp];   // a read response
  wire [21:0]      fill_line = fq_line[fq_rp];

  // Request register.
  reg              req_v_q, req_we_q;
  reg  [21:0]      req_line_q;
  reg  [127:0]     req_wdata_q;
  reg  [15:0]      req_wmask_q;
  reg  [NL-1:0]    req_lanes_q;
  reg  [3:0]       rd_cnt_q;      // reads not yet answered (request register and queue)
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

  wire tag_hit  = vbit_q && tag_rd == gline_q[21:IdxW];
  wire in_g1    = (state_q == S_G1) && !col_q;
  wire g1_hit   = in_g1 && load_q && tag_hit && !fill;          // a fill has priority
  wire g1_miss  = in_g1 && load_q && !tag_hit && req_free;
  wire g1_st    = in_g1 && store_q && req_free;
  wire g1_done  = g1_hit || g1_miss || g1_st;
  wire st_upd   = g1_st && tag_hit;

  wire            l1_we    = fill || st_upd;
  wire [21:0]     l1_wline = fill ? fill_line : gline_q;
  wire [127:0]    l1_wdata = fill ? mem_rdata_i : merged;

  ram_sdp #(.Width(TagW), .Depth(L1Lines)) u_tag (
    .clk_i (clk_i), .we_i (l1_we), .waddr_i (l1_wline[IdxW-1:0]),
    .wdata_i (l1_wline[21:IdxW]), .raddr_i (ridx), .rdata_o (tag_rd)
  );
  ram_sdp #(.Width(128), .Depth(L1Lines)) u_data (
    .clk_i (clk_i), .we_i (l1_we), .waddr_i (l1_wline[IdxW-1:0]),
    .wdata_i (l1_wdata), .raddr_i (ridx), .rdata_o (l1_rd)
  );

  // ---------------------------------------------------------------------------------------
  // Load data to the lanes: one source per cycle.
  // ---------------------------------------------------------------------------------------
  wire [255:0]  dsrc  = shv_q ? b_rdata : fill ? {mem_rdata_i, mem_rdata_i} : {l1_rd, l1_rd};
  wire [NL-1:0] dmask = shv_q ? shmask_q : fill ? fq_lanes[fq_rp] : g1_hit ? grp_q : {NL{1'b0}};

  reg  [NL*32-1:0] dval, res_q;
  reg  [NL*32-1:0] rnext;     // res_q with this cycle's deliveries
  integer u;
  always @(*)
    for (u = 0; u < NL; u = u + 1)
      rnext[u*32 +: 32] = dmask[u] ? dval[u*32 +: 32] : res_q[u*32 +: 32];
  assign rdata_o = rnext;
  integer v;
  reg [31:0] dw, ds;
  always @(*) begin
    for (v = 0; v < NL; v = v + 1) begin
      dw = dsrc[addr_q[v*26 + 2 +: 3]*32 +: 32];
      ds = dw >> {addr_q[v*26 +: 2], 3'b000};
      dval[v*32 +: 32] = (size_q == 2'd0) ? {{24{!uns_q & ds[7]}},  ds[7:0]}  :
                         (size_q == 2'd1) ? {{16{!uns_q & ds[15]}}, ds[15:0]} : ds;
    end
  end

  // ---------------------------------------------------------------------------------------
  // Control
  // ---------------------------------------------------------------------------------------
  // The operation ends in the cycle of its last data: a shared pass, or the last fill.
  wire run_done   = (state_q == S_RUN) && pend_q == {NL{1'b0}} && !req_v_q &&
                    (rd_cnt_q == 4'd0 || (fill && rd_cnt_q == 4'd1));
  wire fence_done = (state_q == S_FENCE) && !req_v_q && fq_cnt == 3'd0;
  assign done_o    = run_done || fence_done;
  assign idle_o    = state_q == S_IDLE;
  assign drained_o = !req_v_q && fq_cnt == 3'd0;

  wire set_rd = g1_miss;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q  <= S_IDLE;
      pend_q   <= {NL{1'b0}};
      shv_q    <= 1'b0;
      req_v_q  <= 1'b0;
      rd_cnt_q <= 4'd0;
      fq_wp    <= 2'd0;
      fq_rp    <= 2'd0;
      fq_cnt   <= 3'd0;
      valid_q  <= {L1Lines{1'b0}};
    end else begin
      if (lat_i) begin
        addr_q <= addr_i; shm_q <= shm_i; sdata_q <= sdata_i;
        size_q <= size_i; uns_q <= uns_i; load_q <= load_i; store_q <= store_i;
      end
      if (done_o) state_q <= S_IDLE;   // go_i in the same cycle starts the next operation
      if (go_i) begin
        first_q <= 1'b1;
        state_q <= (load_i || store_i) ? S_RUN : S_FENCE;
      end

      // Shared pass.
      shv_q <= sh_fire && load_q;
      if (sh_fire) begin
        shmask_q <= served;
        first_q  <= 1'b0;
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
      pend_q <= (go_i ? ((load_i || store_i) ? act_i : {NL{1'b0}}) : pend_q) & ~(sh_fire ? served : {NL{1'b0}}) &
                ~(g1_done ? grp_q : {NL{1'b0}});

      // Request register and response queue.
      if (mem_req_o && mem_gnt_i) begin
        fq_we[fq_wp]    <= req_we_q;
        fq_lanes[fq_wp] <= req_lanes_q;
        fq_line[fq_wp]  <= req_line_q;
        fq_wp           <= fq_wp + 2'd1;
        req_v_q         <= 1'b0;
      end
      if (g1_miss || g1_st) begin
        req_v_q     <= 1'b1;
        req_we_q    <= store_q;
        req_line_q  <= gline_q;
        req_wdata_q <= mdata;
        req_wmask_q <= mmask;
        req_lanes_q <= grp_q;
      end
      if (mem_rvalid_i) fq_rp <= fq_rp + 2'd1;
      fq_cnt   <= fq_cnt + {2'd0, mem_req_o && mem_gnt_i} - {2'd0, mem_rvalid_i};
      rd_cnt_q <= rd_cnt_q + {3'd0, set_rd} - {3'd0, fill};

      // L1 valid bits.
      if (fill) valid_q[fill_line[IdxW-1:0]] <= 1'b1;
      if (inval_i || fence_done) valid_q <= {L1Lines{1'b0}};

      // Load data.
      res_q <= rnext;

    end
  end

  assign ev_hit_o  = g1_hit;
  assign ev_miss_o = g1_miss;
  assign ev_txn_o  = mem_req_o && mem_gnt_i;
  assign ev_conf_o = sh_fire && !first_q;

`ifdef FORMAL
  always @(*) begin
    if (rst_ni) begin
      assert (fq_cnt <= QD);
      assert (!(shv_q && fill));          // one data source per cycle
      assert (!(fill && st_upd));         // one L1 writer per cycle
      if (done_o) assert (pend_q == {NL{1'b0}});
      if (state_q == S_IDLE) assert (pend_q == {NL{1'b0}} && !shv_q);
      assert (rd_cnt_q <= {1'b0, fq_cnt} + {3'd0, req_v_q && !req_we_q});
    end
  end
`endif
endmodule
`default_nettype wire
