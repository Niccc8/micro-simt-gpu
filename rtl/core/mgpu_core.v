`default_nettype none
// mgpu_core - v0 multi-cycle SIMT core.
//
// Purpose:     Runs one block of up to NumWarps x NumLanes threads. One warp instruction is in
//              progress at a time; all lanes of the warp execute it in parallel (docs/v0.md).
// Ports:       start_i starts a block with bid_i. done_o or fault_o pulses when the block ends.
//              imem_*: fetch port, 1-cycle read latency.
//              mem_*: line requests (16 bytes) with valid/grant handshake, then one rvalid
//              per request (also for writes). One request is outstanding at a time.
//              ev_*: one-cycle events for the performance counters.
// Latency:     ALU instruction: 4 cycles (PICK, DEC, EXE, WB). Loads and stores add the memory
//              time of each active lane.
// Assumptions: NumWarps and NumLanes are powers of two, NumWarps >= 2.
//              IMEM holds 2^ImemAw words (11 = 8 KB on the board; compliance builds use more).
//              v0 has no divergence: a branch that splits the active lanes is a fault.
module mgpu_core #(
  parameter integer NumWarps   = 8,
  parameter integer NumLanes   = 8,
  parameter integer StackBytes = 256,
  parameter integer CoreId     = 0,
  parameter integer ImemAw     = 11
) (
  input  wire                   clk_i,
  input  wire                   rst_ni,
  // Block control
  input  wire                   start_i,
  input  wire [ImemAw-1:0]     entry_i,   // IMEM word index
  input  wire [31:0]            argp_i,
  input  wire [31:0]            bid_i,
  input  wire [31:0]            bdim_i,
  input  wire [31:0]            gdim_i,
  output reg                    done_o,
  output reg                    fault_o,
  output reg  [4:0]             fault_cause_o,
  output reg  [31:0]            fault_pc_o,
  output reg  [7:0]             fault_slot_o,
  // Instruction memory
  output wire [ImemAw-1:0]     imem_addr_o,
  input  wire [31:0]            imem_rdata_i,
  // Memory (SDRAM lines)
  output wire                   mem_req_o,
  output wire                   mem_we_o,
  output wire [21:0]            mem_line_o,
  output wire [127:0]           mem_wdata_o,
  output wire [15:0]            mem_wmask_o,
  input  wire                   mem_gnt_i,
  input  wire                   mem_rvalid_i,
  input  wire [127:0]           mem_rdata_i,
  // Counter events
  output wire                   ev_issue_o,
  output wire [3:0]             ev_lanes_o,
  output wire                   ev_mem_o
);
  `include "mgpu_defs.vh"

  localparam integer WarpW      = $clog2(NumWarps);
  localparam integer LaneW      = $clog2(NumLanes);
  localparam integer LocalBytes = NumWarps * NumLanes * StackBytes;

  localparam [2:0] S_IDLE = 3'd0, S_PICK = 3'd1, S_DEC = 3'd2, S_EXE = 3'd3, S_MEM = 3'd4,
                   S_WB = 3'd5;

  // ---------------------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------------------
  reg [2:0]                   state_q;
  reg [NumWarps*NumLanes-1:0] live_q;      // thread has not run exit
  reg [NumWarps*ImemAw-1:0]   pc_q;        // PC word index per warp (v0: one PC per warp)
  reg [WarpW-1:0]             rr_q;        // last picked warp
  reg [WarpW-1:0]             cur_q;       // warp in progress
  reg [NumLanes-1:0]          act_q;       // active lanes of cur_q
  reg [31:0]                  instr_q;
  reg [ImemAw-1:0]            npc_q;
  reg [31:0]                  argp_q, bid_q, bdim_q, gdim_q;
  reg [NumLanes*32-1:0]       res_q;       // rd value; virtual address for stores (trace)
  reg [NumLanes*26-1:0]       maddr_q;     // SDRAM byte address per lane
  reg [NumLanes*32-1:0]       sdata_q;     // store data (rs2, unshifted)
  reg [NumLanes-1:0]          pend_q;      // lanes that still need their memory access
  reg                         mem_wait_q;

  // ---------------------------------------------------------------------------------------
  // Warp selection: rotate from the last pick (round-robin).
  // ---------------------------------------------------------------------------------------
  wire [NumWarps-1:0] warp_live;
  genvar gw;
  generate
  for (gw = 0; gw < NumWarps; gw = gw + 1) begin : g_warp_live
    assign warp_live[gw] = |live_q[gw*NumLanes +: NumLanes];
  end
  endgenerate

  reg             pick_found;
  reg [WarpW-1:0] pick;
  reg [WarpW-1:0] cand;
  integer k;
  always @(*) begin
    pick_found = 1'b0;
    pick       = rr_q;
    for (k = 1; k <= NumWarps; k = k + 1) begin
      cand = rr_q + k[WarpW-1:0];
      if (!pick_found && warp_live[cand]) begin
        pick_found = 1'b1;
        pick       = cand;
      end
    end
  end

  assign imem_addr_o = pc_q[pick*ImemAw +: ImemAw];

  // ---------------------------------------------------------------------------------------
  // Decode and register file
  // ---------------------------------------------------------------------------------------
  wire        d_illegal, d_b_imm, d_rd_we, d_load, d_store, d_unsigned;
  wire        d_branch, d_jal, d_jalr, d_exit, d_ecall, d_ebreak;
  /* verilator lint_off UNUSEDSIGNAL */
  wire        d_bar;   // used from v3 (barrier)
  /* verilator lint_on UNUSEDSIGNAL */
  wire [3:0]  d_alu_op;
  wire [1:0]  d_a_sel, d_res_sel, d_size;
  wire [31:0] d_imm;
  wire [11:0] d_csr;

  mgpu_decode #(.HasM(0), .HasBar(0)) u_decode (
    .instr_i        (instr_q),
    .illegal_o      (d_illegal),
    .alu_op_o       (d_alu_op),
    .a_sel_o        (d_a_sel),
    .b_imm_o        (d_b_imm),
    .imm_o          (d_imm),
    .res_sel_o      (d_res_sel),
    .rd_we_o        (d_rd_we),
    .is_load_o      (d_load),
    .is_store_o     (d_store),
    .mem_size_o     (d_size),
    .mem_unsigned_o (d_unsigned),
    .is_branch_o    (d_branch),
    .is_jal_o       (d_jal),
    .is_jalr_o      (d_jalr),
    .is_exit_o      (d_exit),
    .is_bar_o       (d_bar),
    .is_ecall_o     (d_ecall),
    .is_ebreak_o    (d_ebreak),
    .csr_o          (d_csr)
  );

  wire [4:0] rd = instr_q[11:7];
  wire [NumLanes*32-1:0] rs1_data, rs2_data;
  wire [NumLanes-1:0]    rf_we = (state_q == S_WB && d_rd_we && rd != 5'd0) ? act_q : {NumLanes{1'b0}};

  mgpu_regfile #(.NumWarps(NumWarps), .NumLanes(NumLanes)) u_regfile (
    .clk_i     (clk_i),
    .raddr_a_i ({cur_q, imem_rdata_i[19:15]}),
    .raddr_b_i ({cur_q, imem_rdata_i[24:20]}),
    .rdata_a_o (rs1_data),
    .rdata_b_o (rs2_data),
    .we_i      (rf_we),
    .waddr_i   ({cur_q, rd}),
    .wdata_i   (res_q)
  );

  // ---------------------------------------------------------------------------------------
  // Execute: per-lane datapath
  // ---------------------------------------------------------------------------------------
  wire [31:0] pc32   = {{(30-ImemAw){1'b0}}, pc_q[cur_q*ImemAw +: ImemAw], 2'b00};
  wire [31:0] pc_imm = pc32 + d_imm;   // shared branch/jal target adder

  wire [NumLanes*32-1:0] lane_res, lane_agen;
  wire [NumLanes*26-1:0] lane_phys;
  wire [NumLanes-1:0]    lane_taken, lane_mis, lane_acc;

  // CSR values that are the same in all lanes: one mux for the whole warp.
  reg [31:0] csr_uni;
  always @(*) begin
    case (d_csr)
      CSR_BID:  csr_uni = bid_q;
      CSR_BDIM: csr_uni = bdim_q;
      CSR_GDIM: csr_uni = gdim_q;
      CSR_ARGP: csr_uni = argp_q;
      CSR_WARP: csr_uni = {{(32-WarpW){1'b0}}, cur_q};
      CSR_CORE: csr_uni = CoreId;
      default:  csr_uni = 32'd0;
    endcase
  end

  genvar gl;
  generate
  for (gl = 0; gl < NumLanes; gl = gl + 1) begin : g_lane
    wire [31:0] rs1 = rs1_data[gl*32 +: 32];
    wire [31:0] rs2 = rs2_data[gl*32 +: 32];
    wire [31:0] a   = (d_a_sel == 2'd1) ? pc32 : (d_a_sel == 2'd2) ? 32'd0 : rs1;
    wire [31:0] b   = d_b_imm ? d_imm : rs2;
    wire [31:0] y;
    wire        taken;

    mgpu_alu u_alu (
      .op_i     (d_alu_op),
      .a_i      (a),
      .b_i      (b),
      .y_o      (y),
      .funct3_i (instr_q[14:12]),
      .taken_o  (taken)
    );

    // Address adder for loads, stores and jalr. It is separate from the ALU, so the fault
    // and divergence checks do not wait for the ALU result mux (v0 critical path).
    wire [31:0] agen = rs1 + d_imm;

    // Per-lane CSR values: tid, lane and sp0. slot numbers threads across cores.
    wire [31:0] tid  = cur_q * NumLanes + gl;
    wire [31:0] slot = CoreId * NumWarps * NumLanes + tid;
    wire [31:0] csr_val = (d_csr == CSR_TID)  ? tid :
                          (d_csr == CSR_LANE) ? gl :
                          (d_csr == CSR_SP0)  ? LOCAL_BASE + (slot + 32'd1) * StackBytes :
                          csr_uni;

    assign lane_res[gl*32 +: 32]  = (d_res_sel == RES_LINK) ? pc32 + 32'd4 :
                                    (d_res_sel == RES_CSR)  ? csr_val : y;
    assign lane_agen[gl*32 +: 32] = agen;
    assign lane_taken[gl]         = taken;

    // Address translation and faults. LOCAL_PHYS is aligned to 1 MB and LOCAL is at most
    // 1 MB, so the LOCAL mapping is an OR, not an adder.
    wire in_global = (agen[31:26] == 6'b100000) && (agen[25:0] < LOCAL_PHYS);
    wire in_local  = (agen[31:28] == REGION_LOCAL) && ({4'd0, agen[27:0]} < LocalBytes);
    assign lane_phys[gl*26 +: 26] = in_local ? (LOCAL_PHYS | {6'd0, agen[19:0]}) : agen[25:0];
    assign lane_acc[gl] = !(in_global || in_local);
    assign lane_mis[gl] = (d_size == 2'd1 && agen[0]) || (d_size == 2'd2 && agen[1:0] != 2'b00);
  end
  endgenerate

  // Lowest active lane, and lowest lane with a memory fault.
  reg [LaneW-1:0] first_act, first_mf;
  reg             any_mf;
  integer j;
  always @(*) begin
    first_act = {LaneW{1'b0}};
    first_mf  = {LaneW{1'b0}};
    any_mf    = 1'b0;
    for (j = NumLanes - 1; j >= 0; j = j - 1) begin
      if (act_q[j]) first_act = j[LaneW-1:0];
      if (act_q[j] && (lane_mis[j] || lane_acc[j])) begin
        first_mf = j[LaneW-1:0];
        any_mf   = 1'b1;
      end
    end
  end

  wire        is_mem   = d_load || d_store;
  wire        mf_mis   = lane_mis[first_mf];
  wire [4:0]  mf_cause = d_load ? (mf_mis ? CAUSE_LOAD_MISALIGNED : CAUSE_LOAD_ACCESS)
                                : (mf_mis ? CAUSE_STORE_MISALIGNED : CAUSE_STORE_ACCESS);

  // Next PC and divergence. All active lanes must agree (v0).
  wire [NumLanes-1:0] t_act    = lane_taken & act_q;
  wire                any_t    = |t_act;
  wire [31:0]         jalr_t0  = {lane_agen[first_act*32 + 1 +: 31], 1'b0};
  reg                 jalr_div;
  integer m;
  always @(*) begin
    jalr_div = 1'b0;
    for (m = 0; m < NumLanes; m = m + 1)
      if (act_q[m] && lane_agen[m*32 + 1 +: 31] != jalr_t0[31:1]) jalr_div = 1'b1;
  end
  wire        diverge = (d_branch && any_t && t_act != act_q) || (d_jalr && jalr_div);
  wire [31:0] npc     = d_jalr ? jalr_t0 : (d_jal || (d_branch && any_t)) ? pc_imm :
                        pc32 + 32'd4;
  wire        npc_mis = npc[1:0] != 2'b00;
  wire        npc_acc = npc[31:ImemAw+2] != {(30-ImemAw){1'b0}};

  reg       exe_fault;
  reg [4:0] exe_cause;
  always @(*) begin
    exe_fault = 1'b1;
    exe_cause = CAUSE_ILLEGAL;
    if (d_illegal)                exe_cause = CAUSE_ILLEGAL;
    else if (d_ecall)             exe_cause = CAUSE_ECALL;
    else if (d_ebreak)            exe_cause = CAUSE_BREAKPOINT;
    else if (is_mem && any_mf)    exe_cause = mf_cause;
    else if (diverge)             exe_cause = CAUSE_DIVERGENCE;
    else if (!d_exit && npc_mis)  exe_cause = CAUSE_FETCH_MISALIGNED;
    else if (!d_exit && npc_acc)  exe_cause = CAUSE_FETCH_ACCESS;
    else                          exe_fault = 1'b0;
  end
  wire [LaneW-1:0] fault_lane = (is_mem && any_mf && !d_illegal && !d_ecall && !d_ebreak)
                                ? first_mf : first_act;

  // ---------------------------------------------------------------------------------------
  // Memory: one lane at a time, lowest pending lane first.
  // ---------------------------------------------------------------------------------------
  reg [LaneW-1:0] sel;
  integer n;
  always @(*) begin
    sel = {LaneW{1'b0}};
    for (n = NumLanes - 1; n >= 0; n = n - 1)
      if (pend_q[n]) sel = n[LaneW-1:0];
  end

  wire [25:0]  sel_addr = maddr_q[sel*26 +: 26];
  wire [31:0]  sel_data = sdata_q[sel*32 +: 32] << {sel_addr[1:0], 3'b000};
  wire [15:0]  size_mask = (d_size == 2'd0) ? 16'h0001 : (d_size == 2'd1) ? 16'h0003 : 16'h000F;

  assign mem_req_o   = (state_q == S_MEM) && !mem_wait_q && (pend_q != {NumLanes{1'b0}});
  assign mem_we_o    = d_store;
  assign mem_line_o  = sel_addr[25:4];
  assign mem_wdata_o = {4{sel_data}};
  assign mem_wmask_o = size_mask << sel_addr[3:0];

  // Load data: pick the word, shift the byte/half down, then extend.
  wire [31:0] ld_word  = mem_rdata_i[sel_addr[3:2]*32 +: 32];
  wire [31:0] ld_shift = ld_word >> {sel_addr[1:0], 3'b000};
  wire [31:0] ld_val   = (d_size == 2'd0) ? {{24{!d_unsigned & ld_shift[7]}},  ld_shift[7:0]}  :
                         (d_size == 2'd1) ? {{16{!d_unsigned & ld_shift[15]}}, ld_shift[15:0]} :
                         ld_shift;

  // ---------------------------------------------------------------------------------------
  // Control
  // ---------------------------------------------------------------------------------------
  integer w, l;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q    <= S_IDLE;
      live_q     <= {NumWarps*NumLanes{1'b0}};
      rr_q       <= {WarpW{1'b0}};
      mem_wait_q <= 1'b0;
      done_o     <= 1'b0;
      fault_o    <= 1'b0;
    end else begin
      done_o  <= 1'b0;
      fault_o <= 1'b0;
      case (state_q)
        S_IDLE: begin
          if (start_i) begin
            for (w = 0; w < NumWarps; w = w + 1) begin
              pc_q[w*ImemAw +: ImemAw] <= entry_i;
              for (l = 0; l < NumLanes; l = l + 1)
                live_q[w*NumLanes + l] <= (w * NumLanes + l) < bdim_i;
            end
            rr_q    <= {WarpW{1'b1}};
            argp_q  <= argp_i;
            bid_q   <= bid_i;
            bdim_q  <= bdim_i;
            gdim_q  <= gdim_i;
            state_q <= S_PICK;
          end
        end
        S_PICK: begin
          if (pick_found) begin
            rr_q    <= pick;
            cur_q   <= pick;
            act_q   <= live_q[pick*NumLanes +: NumLanes];
            state_q <= S_DEC;
          end else begin
            done_o  <= 1'b1;
            state_q <= S_IDLE;
          end
        end
        S_DEC: begin
          instr_q <= imem_rdata_i;
          state_q <= S_EXE;
        end
        S_EXE: begin
          res_q   <= lane_res;
          maddr_q <= lane_phys;
          sdata_q <= rs2_data;
          npc_q   <= npc[ImemAw+1:2];
          if (d_store) res_q <= lane_agen;   // virtual address, for the trace
          if (exe_fault) begin
            fault_o       <= 1'b1;
            fault_cause_o <= exe_cause;
            fault_pc_o    <= pc32;
            fault_slot_o  <= {{(8-WarpW-LaneW){1'b0}}, cur_q, fault_lane};
            // live_q is not cleared here (critical path); the next start rewrites it.
            state_q       <= S_IDLE;
          end else if (is_mem) begin
            pend_q  <= act_q;
            state_q <= S_MEM;
          end else begin
            state_q <= S_WB;
          end
        end
        S_MEM: begin
          if (mem_req_o && mem_gnt_i) mem_wait_q <= 1'b1;
          if (mem_rvalid_i) begin
            mem_wait_q  <= 1'b0;
            pend_q[sel] <= 1'b0;
            if (d_load) res_q[sel*32 +: 32] <= ld_val;
          end
          if (pend_q == {NumLanes{1'b0}}) state_q <= S_WB;
        end
        S_WB: begin
          pc_q[cur_q*ImemAw +: ImemAw] <= npc_q;
          if (d_exit) live_q[cur_q*NumLanes +: NumLanes] <= live_q[cur_q*NumLanes +: NumLanes] & ~act_q;
          state_q <= S_PICK;
        end
        default: state_q <= S_IDLE;
      endcase
    end
  end

  // ---------------------------------------------------------------------------------------
  // Counter events
  // ---------------------------------------------------------------------------------------
  reg [3:0] act_cnt;
  integer c;
  always @(*) begin
    act_cnt = 4'd0;
    for (c = 0; c < NumLanes; c = c + 1) act_cnt = act_cnt + {3'd0, act_q[c]};
  end
  assign ev_issue_o = (state_q == S_WB);
  assign ev_lanes_o = act_cnt;
  assign ev_mem_o   = (state_q == S_MEM);

  // ---------------------------------------------------------------------------------------
  // Retire trace (simulation only): one line per active lane per warp instruction.
  // Format: bid tid pc rd wdata saddr ssize sdata (hex for 32-bit values).
  // ---------------------------------------------------------------------------------------
`ifdef MGPU_TRACE
  integer trace_fd;
  reg [8*256-1:0] trace_name;
  initial begin
    trace_fd = 0;
    if ($value$plusargs("trace=%s", trace_name)) trace_fd = $fopen(trace_name, "w");
  end
  integer t;
  reg [31:0] t_sdata;
  always @(posedge clk_i) begin
    if (trace_fd != 0 && state_q == S_WB) begin
      for (t = 0; t < NumLanes; t = t + 1) begin
        if (act_q[t]) begin
          t_sdata = sdata_q[t*32 +: 32] & ((d_size == 2'd0) ? 32'hFF :
                                           (d_size == 2'd1) ? 32'hFFFF : 32'hFFFF_FFFF);
          $fwrite(trace_fd, "%0d %0d %08x %0d %08x %08x %0d %08x\n",
                  bid_q, cur_q * NumLanes + t, pc32,
                  (d_rd_we ? rd : 5'd0), (d_rd_we && rd != 5'd0) ? res_q[t*32 +: 32] : 32'd0,
                  d_store ? res_q[t*32 +: 32] : 32'd0,
                  d_store ? (32'd1 << d_size) : 32'd0,
                  d_store ? t_sdata : 32'd0);
        end
      end
    end
  end
`endif
endmodule
`default_nettype wire
