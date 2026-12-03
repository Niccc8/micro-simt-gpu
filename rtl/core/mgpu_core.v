`default_nettype none
// mgpu_core - v5 pipelined, multithreaded SIMT core with divergence, a memory system,
//              latency hiding and Zfinx single precision (docs/v4.md, docs/v5.md).
//
// Purpose:     Runs one block of up to NumWarps x NumLanes threads. The warps share a 7-stage
//              pipeline: S schedule, F fetch, D decode, R register read, X execute, M multiply,
//              W writeback. A warp has at most one instruction in the pipeline (D-10), so there
//              are no data or control hazards and no forwarding.
//              Loads, stores and fences go to the load-store unit (mgpu_lsu) at X, divides to
//              the lane dividers. v4: every instruction commits in W; a load or divide then
//              writes its register later, through the writeback buffer, in a free W slot. A
//              per-warp scoreboard replays an instruction that uses a register with a pending
//              result. `bar` stops a warp until all warps with live threads reach a barrier.
//              v5 (HasF): FP instructions as long instructions in the FPU (mgpu_fpu) or in the
//              divider slot (fdiv, fsqrt: mgpu_divsq); the simple ones in X (mgpu_fpsimple).
//              fflags and frm are per thread; a CSR instruction on them waits until the warp
//              has no FP instruction in flight.
// Ports:       start_i starts a block with bid_i. done_o or fault_o pulses when the block ends.
//              imem_*: fetch port, 1-cycle read latency.
//              mem_*: 16-byte line requests, valid/grant, then one rvalid per request, in
//              order (up to 4 requests in flight).
//              ev_*: one-cycle events for the performance counters.
// Latency:     Issue to writeback: 7 cycles. A warp can issue again on the cycle after its W.
//              Loads/stores: see mgpu_lsu. Divide: 34 cycles in the LLU.
//              Divergence (v2): each thread has its own PC and call depth. After each
//              commit, a min-key tree selects the warp's next issue PC and mask:
//              Reconv = 0: MinSP-PC, key {15 - depth, pc} over the live lanes (D-08).
//              Reconv = 1: IPDOM stack of {mask, reconvergence pc}; the lowest-pc lanes of
//              the top entry issue; a divergent instruction pushes {its lanes, ipdom(pc)}
//              from the reconvergence table that the host loads (D-22).
// Assumptions: NumWarps and NumLanes are powers of two, NumWarps >= 2.
//              IMEM holds 2^ImemAw words (11 = 8 KB on the board).
module mgpu_core #(
  parameter integer NumWarps   = 8,
  parameter integer NumLanes   = 8,
  parameter integer StackBytes = 256,
  parameter integer CoreId     = 0,
  parameter integer ImemAw     = 11,
  parameter integer Reconv     = 0,    // 0 MinSP-PC, 1 IPDOM stack
  parameter integer IpdomDepth = 8,    // IPDOM entries per warp, base entry included
  parameter integer L1Lines    = 512,  // L1 lines of 16 bytes (8 KB)
  parameter integer ShWords    = 512,  // words per shared-memory bank (8 banks: 16 KB)
  parameter integer LsuSlots   = 4,    // load instructions in flight in the LSU (v4)
  parameter integer Sched      = 0,    // 0 round-robin, 1 greedy-then-oldest (v4)
  parameter integer HasF       = 1,    // Zfinx FP32 (v5)
  parameter integer FpuDepth   = 64,   // FPU input queue entries (v5)
  parameter integer FpuOut     = 16    // FPU instructions past the input queue (v5)
) (
  input  wire                   clk_i,
  input  wire                   rst_ni,
  // Block control
  input  wire                   start_i,
  input  wire [ImemAw-1:0]      entry_i,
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
  output wire [ImemAw-1:0]      imem_addr_o,
  input  wire [31:0]            imem_rdata_i,
  // IPDOM reconvergence table (host writes; entry = {valid, rpc word index}). Unused when
  // Reconv = 0.
  /* verilator lint_off UNUSEDSIGNAL */
  input  wire                   tab_we_i,
  input  wire [ImemAw-1:0]      tab_waddr_i,
  input  wire [ImemAw:0]        tab_wdata_i,
  /* verilator lint_on UNUSEDSIGNAL */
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
  output wire                   ev_issue_o,     // a warp instruction retires
  output wire [3:0]             ev_lanes_o,     // its active lanes
  output wire                   ev_mem_o,       // LLU busy
  output wire                   ev_stall_mem_o, // no issue: a warp waits for the LLU
  output wire                   ev_stall_dep_o, // no issue: warps wait for their own instruction
  output wire                   ev_stall_wb_o,  // no issue: bubble for an LLU writeback
  output wire                   ev_idle_o,      // no issue: no live warp
  output wire                   ev_replay_o,    // an instruction was replayed (LLU busy)
  output wire                   ev_stall_bar_o, // no issue: warps wait at a barrier
  output wire                   ev_l1_hit_o,    // L1 load hit (one line group)
  output wire                   ev_l1_miss_o,   // L1 load miss (one line group)
  output wire                   ev_txn_o,       // SDRAM request accepted
  output wire                   ev_conf_o,      // shared-memory bank conflict (extra pass)
  output wire                   ev_fpu_o        // FPU busy (v5)
);
  `include "mgpu_defs.vh"

  localparam integer WarpW      = $clog2(NumWarps);
  localparam integer LaneW      = $clog2(NumLanes);
  localparam integer LocalBytes = NumWarps * NumLanes * StackBytes;
  localparam integer NL         = NumLanes;
  localparam integer ShBytes    = 8 * 4 * ShWords;
  localparam integer SW         = $clog2(StackBytes);           // stack offset bits
  localparam integer TW         = $clog2(NumWarps * NumLanes);  // thread slot bits
  // FP instructions of one warp in flight: input queue, units and output queue, writeback
  // buffer, divider slot.
  localparam integer FcW        = $clog2(FpuDepth + FpuOut + 3);

  // ---------------------------------------------------------------------------------------
  // Warp state
  // ---------------------------------------------------------------------------------------
  reg                         run_q;       // a block is running
  reg                         halt_q;      // a fault was seen: issue stops, then drain
  reg [NumWarps*NL-1:0]       live_q;
  // Per-warp rows whose width is not a power of two are arrays indexed by warp, so a read
  // is a plain mux (a flat vector indexed by warp * 88 made Quartus build a multiplier).
  reg [NL*ImemAw-1:0]         tpc_m [0:NumWarps-1];   // PC per thread
  reg [NumWarps*NL*4-1:0]     tdep_q;      // call depth per thread
  reg [ImemAw-1:0]            wpc_m [0:NumWarps-1];   // next issue PC per warp
  reg [NumWarps*NL-1:0]       wact_q;      // next issue mask per warp
  reg [NumWarps-1:0]          fix_q;       // IPDOM: the warp needs another pop
  reg [NumWarps-1:0]          sel_pend_q;  // the warp's next issue PC is being selected
  reg [NumWarps-1:0]          infl_q;      // warp has an instruction in the pipeline or LLU
  reg [NumWarps-1:0]          wait_q;      // warp was replayed: the skid buffer was full
  reg [NumWarps-1:0]          waitd_q;     // warp was replayed: the dividers were busy
  reg [NumWarps-1:0]          waitf_q;     // warp was replayed: the FPU queue was full
  reg [NumWarps*FcW-1:0]      fpc_q;       // FP instructions in flight per warp (v5)
  reg [NumWarps*NumLanes*5-1:0] ffl_q;     // fflags per thread
  reg [NumWarps*NumLanes*3-1:0] frm_q;     // frm per thread
  reg [NumWarps-1:0]          bar_q;       // warp waits at a barrier
  reg [NumWarps-1:0]          sbw_q;       // warp was replayed by the scoreboard
  reg [NumWarps*32-1:0]       hzm_q;       // the registers its replayed instruction needs
  reg [NumWarps*32-1:0]       sb_q;        // scoreboard: pending load or divide results
  reg [WarpW-1:0]             rr_q;
  reg [31:0]                  argp_q, bid_q, bdim_q, gdim_q;
  reg [4:0]                   f_cause_q;
  reg [31:0]                  f_pc_q;
  reg [7:0]                   f_slot_q;

  wire llu_need_slot;
  reg  llu_bub_sent_q;   // a bubble for the writeback buffer is on its way to W
  reg  wb_old_q;         // the writeback buffer did not commit in the previous cycle
  reg  ev_replay_q;      // a replay happened in the previous cycle (counter event)

  // ---------------------------------------------------------------------------------------
  // S: schedule. Round-robin over ready warps; the pick is registered (D-09).
  // ---------------------------------------------------------------------------------------
  wire [NumWarps-1:0] ready, sb_wait, fpc_nz;
  genvar gw;
  generate
  for (gw = 0; gw < NumWarps; gw = gw + 1) begin : g_warp
    assign ready[gw]     = (|wact_q[gw*NL +: NL]) && !infl_q[gw] && !wait_q[gw] && !waitd_q[gw] &&
                           !waitf_q[gw] && !fix_q[gw] &&
                           !sel_pend_q[gw] && !bar_q[gw] && !sb_wait[gw];
    // A scoreboard-replayed warp waits until the registers of its instruction are written.
    // Bit 0 (x0 is never pending) stands for "FP instructions in flight" (FP CSR access).
    assign fpc_nz[gw]    = fpc_q[gw*FcW +: FcW] != {FcW{1'b0}};
    assign sb_wait[gw]   = sbw_q[gw] &&
                           ((sb_q[gw*32 +: 32] | {31'd0, fpc_nz[gw]}) & hzm_q[gw*32 +: 32]) != 32'd0;
  end
  endgenerate

  // Sched = 0: round-robin after the last pick. Sched = 1: greedy-then-oldest: the last pick
  // while it is ready, else the ready warp with the lowest number.
  reg             pick_found;
  reg [WarpW-1:0] pick, cand;
  integer k;
  always @(*) begin
    pick_found = 1'b0;
    pick       = rr_q;
    if (Sched != 0) begin
      for (k = NumWarps - 1; k >= 0; k = k - 1)
        if (ready[k]) begin
          pick_found = 1'b1;
          pick       = k[WarpW-1:0];
        end
      if (ready[rr_q]) pick = rr_q;
    end else begin
      for (k = 1; k <= NumWarps; k = k + 1) begin
        cand = rr_q + k[WarpW-1:0];
        if (!pick_found && ready[cand]) begin
          pick_found = 1'b1;
          pick       = cand;
        end
      end
    end
  end

  wire bubble = run_q && llu_need_slot && wb_old_q && !llu_bub_sent_q;   // a W slot for the LLU
  wire issue  = run_q && !halt_q && !bubble && pick_found;

  // Stage registers. Each stage: valid (v), bubble marker (bub), warp (w), pc, active lanes.
  reg              s_v, f_v, r_v, x_v, m_v, w_v;
  reg              s_bub, f_bub, r_bub, x_bub, m_bub, w_bub;
  reg [WarpW-1:0]  s_w, f_w, r_w, x_w, m_w, w_w;
  reg [ImemAw-1:0] s_pc, f_pc, r_pc, x_pc, m_pc, w_pc;
  reg [NL-1:0]     s_act, f_act, r_act, x_act, m_act, w_act;
  reg [31:0]       r_instr, x_instr;

  assign imem_addr_o = s_pc;   // F: the fetch address comes from the S registers

  // ---------------------------------------------------------------------------------------
  // R: operand select from the register file.
  // ---------------------------------------------------------------------------------------
  wire [NL*32-1:0] rs1_data, rs2_data;
  wire [NL-1:0]    rf_we;
  wire [WarpW+4:0] rf_waddr;
  wire [NL*32-1:0] rf_wdata;

  wire        rd_b_imm;
  wire [1:0]  rd_a_sel;
  wire [31:0] rd_imm;
  /* verilator lint_off UNUSEDSIGNAL */   // R uses only the operand-select outputs
  wire        rd_illegal, rd_rd_we, rd_load, rd_store, rd_unsigned, rd_branch;
  wire        rd_jal, rd_jalr, rd_exit, rd_bar, rd_ecall, rd_ebreak, rd_mul, rd_div, rd_fence;
  /* verilator lint_on UNUSEDSIGNAL */
  wire        rd_use1, rd_use2, rd_use3, rd_csrfp;
  /* verilator lint_off UNUSEDSIGNAL */
  wire        rd_amo;
  wire [3:0]  rd_alu_op;
  wire [1:0]  rd_res_sel, rd_size;
  wire [11:0] rd_csr;
  wire        rd_fpl, rd_fpd, rd_fps, rd_fprm;
  wire [6:0]  rd_fpctrl;
  /* verilator lint_on UNUSEDSIGNAL */

  mgpu_decode #(.HasM(1), .HasBar(1), .HasF(HasF)) u_dec_r (
    .instr_i (r_instr), .illegal_o (rd_illegal), .alu_op_o (rd_alu_op), .a_sel_o (rd_a_sel),
    .b_imm_o (rd_b_imm), .imm_o (rd_imm), .res_sel_o (rd_res_sel), .rd_we_o (rd_rd_we),
    .is_load_o (rd_load), .is_store_o (rd_store), .mem_size_o (rd_size),
    .mem_unsigned_o (rd_unsigned), .is_branch_o (rd_branch), .is_jal_o (rd_jal),
    .is_jalr_o (rd_jalr), .is_exit_o (rd_exit), .is_bar_o (rd_bar), .is_ecall_o (rd_ecall),
    .is_ebreak_o (rd_ebreak), .is_mul_o (rd_mul), .is_div_o (rd_div),
    .is_fence_o (rd_fence), .uses_rs1_o (rd_use1), .uses_rs2_o (rd_use2),
    .uses_rs3_o (rd_use3), .is_fpl_o (rd_fpl), .is_fpd_o (rd_fpd), .is_fps_o (rd_fps),
    .fp_ctrl_o (rd_fpctrl), .fp_rm_o (rd_fprm), .csr_fp_o (rd_csrfp), .is_amo_o (rd_amo),
    .csr_o (rd_csr)
  );

  wire [NL*32-1:0] rs3_data;
  mgpu_regfile #(.NumWarps(NumWarps), .NumLanes(NL), .Ports(HasF != 0 ? 3 : 2)) u_regfile (
    .clk_i     (clk_i),
    .raddr_a_i ({f_w, imem_rdata_i[19:15]}),   // D: addresses from the fetched instruction
    .raddr_b_i ({f_w, imem_rdata_i[24:20]}),
    .raddr_c_i ({f_w, imem_rdata_i[31:27]}),   // rs3 (v5)
    .rdata_a_o (rs1_data),
    .rdata_b_o (rs2_data),
    .rdata_c_o (rs3_data),
    .we_i      (rf_we),
    .waddr_i   (rf_waddr),
    .wdata_i   (rf_wdata)
  );

  wire [31:0]      r_pc32 = {{(30-ImemAw){1'b0}}, r_pc, 2'b00};
  wire [NL*32-1:0] r_opa, r_opb;
  reg  [NL*32-1:0] x_opa, x_opb;   // rs1 and rs2 for loads, stores, jalr and RV32M
  reg  [NL*32-1:0] x_opc;          // rs3 (v5)
  genvar gr;
  generate
  for (gr = 0; gr < NL; gr = gr + 1) begin : g_opsel
    assign r_opa[gr*32 +: 32] = (rd_a_sel == 2'd1) ? r_pc32 : (rd_a_sel == 2'd2) ? 32'd0 :
                                rs1_data[gr*32 +: 32];
    assign r_opb[gr*32 +: 32] = rd_b_imm ? rd_imm : rs2_data[gr*32 +: 32];
  end
  endgenerate

  // ---------------------------------------------------------------------------------------
  // X: execute. Decode again from x_instr (cheaper than carrying every control bit).
  // ---------------------------------------------------------------------------------------
  wire        d_illegal, d_rd_we, d_load, d_store, d_unsigned, d_branch;
  wire        d_jal, d_jalr, d_exit, d_bar, d_ecall, d_ebreak, d_mul, d_div, d_fence;
  wire        d_use3, d_fpl, d_fpd, d_fps, d_fprm, d_csrfp, d_amo;
  wire [6:0]  d_fpctrl;
  wire [3:0]  d_alu_op;
  wire [1:0]  d_res_sel, d_size;
  wire [31:0] d_imm;
  wire [11:0] d_csr;
  /* verilator lint_off UNUSEDSIGNAL */   // X does not use the operand-select outputs
  wire        d_b_imm, d_use1, d_use2;
  wire [1:0]  d_a_sel;
  /* verilator lint_on UNUSEDSIGNAL */

  mgpu_decode #(.HasM(1), .HasBar(1), .HasF(HasF)) u_dec_x (
    .instr_i (x_instr), .illegal_o (d_illegal), .alu_op_o (d_alu_op), .a_sel_o (d_a_sel),
    .b_imm_o (d_b_imm), .imm_o (d_imm), .res_sel_o (d_res_sel), .rd_we_o (d_rd_we),
    .is_load_o (d_load), .is_store_o (d_store), .mem_size_o (d_size),
    .mem_unsigned_o (d_unsigned), .is_branch_o (d_branch), .is_jal_o (d_jal),
    .is_jalr_o (d_jalr), .is_exit_o (d_exit), .is_bar_o (d_bar), .is_ecall_o (d_ecall),
    .is_ebreak_o (d_ebreak), .is_mul_o (d_mul), .is_div_o (d_div),
    .is_fence_o (d_fence), .uses_rs1_o (d_use1), .uses_rs2_o (d_use2),
    .uses_rs3_o (d_use3), .is_fpl_o (d_fpl), .is_fpd_o (d_fpd), .is_fps_o (d_fps),
    .fp_ctrl_o (d_fpctrl), .fp_rm_o (d_fprm), .csr_fp_o (d_csrfp), .is_amo_o (d_amo),
    .csr_o (d_csr)
  );

  wire [31:0] x_pc32 = {{(30-ImemAw){1'b0}}, x_pc, 2'b00};
  wire [31:0] pc_imm = x_pc32 + d_imm;   // one branch/jal target adder for the warp

  reg [31:0] csr_uni;                    // uniform CSR values: one mux for the warp
  always @(*) begin
    case (d_csr)
      CSR_BID:  csr_uni = bid_q;
      CSR_BDIM: csr_uni = bdim_q;
      CSR_GDIM: csr_uni = gdim_q;
      CSR_ARGP: csr_uni = argp_q;
      CSR_WARP: csr_uni = {{(32-WarpW){1'b0}}, x_w};
      CSR_CORE: csr_uni = CoreId;
      default:  csr_uni = 32'd0;
    endcase
  end

  wire [NL*32-1:0] lane_res, mul_y;
  /* verilator lint_off UNUSEDSIGNAL */   // jalr ignores bit 0; the full address is for the trace
  wire [NL*32-1:0] lane_agen;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [NL*26-1:0] lane_phys;
  wire [NL-1:0]    lane_taken, lane_mis, lane_acc, lane_shm;
  // v5: per-lane FP state of the X warp, resolved rounding mode, FP CSR write value.
  reg  [NL*5-1:0]  x_ffl;
  reg  [NL*3-1:0]  x_frm;
  wire [NL*3-1:0]  lane_rm;
  wire [NL-1:0]    lane_badrm, lane_fpnv;
  wire [NL*8-1:0]  lane_csrw;
  integer xw;
  always @(*) begin
    x_ffl = {NL*5{1'b0}};
    x_frm = {NL*3{1'b0}};
    for (xw = 0; xw < NumWarps; xw = xw + 1)
      if (x_w == xw[WarpW-1:0]) begin
        x_ffl = ffl_q[xw*NL*5 +: NL*5];
        x_frm = frm_q[xw*NL*3 +: NL*3];
      end
  end

  genvar gl;
  generate
  for (gl = 0; gl < NL; gl = gl + 1) begin : g_lane
    wire [31:0] y;
    wire        taken;
    mgpu_alu u_alu (
      .op_i     (d_alu_op),
      .a_i      (x_opa[gl*32 +: 32]),
      .b_i      (x_opb[gl*32 +: 32]),
      .y_o      (y),
      .funct3_i (x_instr[14:12]),
      .taken_o  (taken)
    );

    // RV32M multiply: operands come from the X registers, the product is registered (M).
    mgpu_mul u_mul (
      .clk_i (clk_i),
      .a_i   (x_opa[gl*32 +: 32]),
      .b_i   (x_opb[gl*32 +: 32]),
      .op_i  (x_instr[13:12]),
      .y_o   (mul_y[gl*32 +: 32])
    );

    // Address adder for loads, stores and jalr (off the ALU result path).
    wire [31:0] agen = x_opa[gl*32 +: 32] + d_imm;

    wire [31:0] tid  = x_w * NL + gl;
    wire [31:0] slot = CoreId * NumWarps * NL + tid;
    // FP CSRs (v5): old value; new value of a csrrw/csrrs/csrrc (immediate forms: uimm).
    wire [4:0]  ffl   = x_ffl[gl*5 +: 5];
    wire [2:0]  frm   = x_frm[gl*3 +: 3];
    wire [31:0] fcsr_old = (d_csr == CSR_FFLAGS) ? {27'd0, ffl} :
                           (d_csr == CSR_FRM)    ? {29'd0, frm} : {24'd0, frm, ffl};
    wire [7:0]  fcsr_src = x_instr[14] ? {3'd0, x_instr[19:15]} : x_opa[gl*32 +: 8];
    wire [7:0]  fcsr_new = (x_instr[13:12] == 2'b01) ? fcsr_src :
                           (x_instr[13:12] == 2'b10) ? fcsr_old[7:0] | fcsr_src :
                                                       fcsr_old[7:0] & ~fcsr_src;
    assign lane_csrw[gl*8 +: 8] = (d_csr == CSR_FFLAGS) ? {frm, fcsr_new[4:0]} :
                                  (d_csr == CSR_FRM)    ? {fcsr_new[2:0], ffl} : fcsr_new[7:0];
    // Rounding mode: the instruction's, or frm (dynamic, funct3 = 7). frm 5-7 is illegal.
    wire        dyn  = x_instr[14:12] == 3'b111;
    assign lane_rm[gl*3 +: 3] = dyn ? frm : x_instr[14:12];
    assign lane_badrm[gl] = d_fprm && dyn && x_act[gl] && frm > 3'd4;

    wire [31:0] fps_y;
    wire        fps_nv;
    if (HasF != 0) begin : g_fps
      mgpu_fpsimple u_fps (
        .a_i  (x_opa[gl*32 +: 32]),
        .b_i  (x_opb[gl*32 +: 32]),
        .f5_i (x_instr[31:27]),
        .f3_i (x_instr[13:12]),
        .y_o  (fps_y),
        .nv_o (fps_nv)
      );
    end else begin : g_no_fps
      assign fps_y  = 32'd0;
      assign fps_nv = 1'b0;
    end
    assign lane_fpnv[gl] = fps_nv;

    wire [31:0] csr_val = d_csrfp             ? fcsr_old :
                          (d_csr == CSR_TID)  ? tid :
                          (d_csr == CSR_LANE) ? gl :
                          (d_csr == CSR_SP0)  ? LOCAL_BASE + (slot + 32'd1) * StackBytes :
                          csr_uni;

    assign lane_res[gl*32 +: 32]  = d_fps                   ? fps_y :
                                    (d_res_sel == RES_LINK) ? x_pc32 + 32'd4 :
                                    (d_res_sel == RES_CSR)  ? csr_val : y;
    assign lane_agen[gl*32 +: 32] = agen;
    assign lane_taken[gl]         = taken;

    // LOCAL_PHYS is aligned to 1 MB and LOCAL is at most 1 MB: the mapping is an OR.
    // Interleaved stacks (D-23): offset {slot, word, byte} becomes {word, slot, byte}, so the
    // same stack word of all threads is contiguous.
    wire in_global = (agen[31:26] == 6'b100000) && (agen[25:0] < LOCAL_PHYS);
    wire in_local  = (agen[31:28] == REGION_LOCAL) && ({4'd0, agen[27:0]} < LocalBytes);
    wire in_shared = (agen[31:28] == REGION_SHARED) && ({4'd0, agen[27:0]} < ShBytes);
    wire [19:0] lo = agen[19:0];
    wire [19:0] lmap = {lo[19:SW+TW], lo[SW-1:2], lo[SW+TW-1:SW], lo[1:0]};
    assign lane_phys[gl*26 +: 26] = in_local ? (LOCAL_PHYS | {6'd0, lmap}) : agen[25:0];
    assign lane_shm[gl] = in_shared;
    // An AMO is legal on shared memory only (D-15).
    assign lane_acc[gl] = d_amo ? !in_shared : !(in_global || in_local || in_shared);
    assign lane_mis[gl] = (d_size == 2'd1 && agen[0]) || (d_size == 2'd2 && agen[1:0] != 2'b00);
  end
  endgenerate

  reg [LaneW-1:0] first_act, first_mf, first_rm;
  reg             any_mf, any_badrm;
  integer j;
  always @(*) begin
    first_act = {LaneW{1'b0}};
    first_mf  = {LaneW{1'b0}};
    first_rm  = {LaneW{1'b0}};
    any_mf    = 1'b0;
    any_badrm = 1'b0;
    for (j = NL - 1; j >= 0; j = j - 1) begin
      if (x_act[j]) first_act = j[LaneW-1:0];
      if (lane_badrm[j]) begin
        first_rm  = j[LaneW-1:0];
        any_badrm = 1'b1;
      end
      if (x_act[j] && (lane_mis[j] || lane_acc[j])) begin
        first_mf = j[LaneW-1:0];
        any_mf   = 1'b1;
      end
    end
  end

  wire       is_mem   = d_load || d_store || d_amo;
  wire       d_ld     = d_load || d_amo;       // holds an LSU slot and writes rd later
  wire       mf_mis   = lane_mis[first_mf];
  wire [4:0] mf_cause = d_load ? (mf_mis ? CAUSE_LOAD_MISALIGNED : CAUSE_LOAD_ACCESS)
                               : (mf_mis ? CAUSE_STORE_MISALIGNED : CAUSE_STORE_ACCESS);

  // Next PC of each lane. Fetch faults are checked per lane; the lowest lane is reported.
  wire [NL*ImemAw-1:0] lane_npc;
  wire [NL-1:0]       lane_fmis, lane_facc;
  genvar gn;
  generate
  for (gn = 0; gn < NL; gn = gn + 1) begin : g_npc
    wire [31:0] t = d_jalr ? {lane_agen[gn*32 + 1 +: 31], 1'b0} :
                    (d_jal || (d_branch && lane_taken[gn])) ? pc_imm : x_pc32 + 32'd4;
    assign lane_npc[gn*ImemAw +: ImemAw] = t[ImemAw+1:2];
    assign lane_fmis[gn] = x_act[gn] && t[1:0] != 2'b00;
    assign lane_facc[gn] = x_act[gn] && t[31:ImemAw+2] != {(30-ImemAw){1'b0}};
  end
  endgenerate

  reg [LaneW-1:0] first_ff;
  reg             any_ff, dvg;
  integer m;
  always @(*) begin
    first_ff = {LaneW{1'b0}};
    any_ff   = 1'b0;
    dvg      = 1'b0;
    for (m = NL - 1; m >= 0; m = m - 1) begin
      if (lane_fmis[m] || lane_facc[m]) begin
        first_ff = m[LaneW-1:0];
        any_ff   = 1'b1;
      end
      if (x_act[m] && lane_npc[m*ImemAw +: ImemAw] != lane_npc[first_act*ImemAw +: ImemAw])
        dvg = 1'b1;     // the active lanes go to more than one PC
    end
  end

  // Call depth from the return-address-stack hints: x1 and x5 are link registers.
  wire       rd_link  = x_instr[11:7] == 5'd1 || x_instr[11:7] == 5'd5;
  wire       rs1_link = x_instr[19:15] == 5'd1 || x_instr[19:15] == 5'd5;
  wire [1:0] dd = d_jal  ? (rd_link ? 2'b01 : 2'b00) :
                  d_jalr ? ((rd_link && rs1_link) ? ((x_instr[11:7] == x_instr[19:15]) ? 2'b01 : 2'b00) :
                            rd_link ? 2'b01 : rs1_link ? 2'b11 : 2'b00) : 2'b00;

  reg       exe_fault;
  reg [4:0] exe_cause;
  always @(*) begin
    exe_fault = 1'b1;
    exe_cause = CAUSE_ILLEGAL;
    if (d_illegal || any_badrm)   exe_cause = CAUSE_ILLEGAL;
    else if (d_ecall)             exe_cause = CAUSE_ECALL;
    else if (d_ebreak)            exe_cause = CAUSE_BREAKPOINT;
    else if (is_mem && any_mf)    exe_cause = mf_cause;
    else if (!d_exit && any_ff)   exe_cause = lane_fmis[first_ff] ? CAUSE_FETCH_MISALIGNED
                                                                   : CAUSE_FETCH_ACCESS;
    else                          exe_fault = 1'b0;
  end
  wire [LaneW-1:0] fault_lane = (d_illegal || d_ecall || d_ebreak) ? first_act :
                                any_badrm ? first_rm :
                                (is_mem && any_mf) ? first_mf :
                                any_ff ? first_ff : first_act;

  // Scoreboard (v4): one pending bit per warp and register for a load or divide result. D
  // takes a copy of the warp's bits (in the cycle of the register read, so a write in that
  // cycle still counts as pending); R checks the registers that the instruction uses.
  // (sb_q is declared with the warp state.)
  reg  [31:0] r_sb;
  reg         r_fpb;    // the warp has FP instructions in flight (copied in D, as r_sb)
  reg         x_haz;
  wire        r_haz = (rd_use1 && r_sb[r_instr[19:15]]) || (rd_use2 && r_sb[r_instr[24:20]]) ||
                      (rd_use3 && r_sb[r_instr[31:27]]) || (rd_csrfp && r_fpb) ||
                      (rd_rd_we && r_sb[r_instr[11:7]]);

  wire x_ok      = x_v && !halt_q && !x_haz;       // the operands are current
  wire x_go      = x_ok && !exe_fault;             // the instruction proceeds
  wire x_mem     = is_mem || d_fence;              // it goes to the LSU
  // A memory instruction enters the LSU, or waits in the skid buffer while the LSU front end
  // is busy (D-37). A divide enters the dividers when they are free. Else it is replayed.
  reg  sk_v_q, sk_load_q;
  reg  div_busy_q;                                 // a divide runs or waits for writeback
  wire d_dv      = d_div || d_fpd;                 // divider slot: RV32M divide, fdiv, fsqrt
  wire fpu_rdy;
  wire lsu_rdy, lsu_rdy_ld;
  wire lsu_can   = d_ld ? lsu_rdy_ld : lsu_rdy;
  wire sk_go     = sk_v_q && (sk_load_q ? lsu_rdy_ld : lsu_rdy);
  /* verilator lint_off UNUSEDSIGNAL */   // the general form; formal compares the short ones
  wire mem_start = x_go && x_mem && !sk_v_q && lsu_can;
  /* verilator lint_on UNUSEDSIGNAL */
  wire x_park    = x_go && x_mem && !sk_v_q && !lsu_can;
  wire div_start = x_go && d_dv && !div_busy_q;
  wire x_replay  = (x_v && !halt_q && x_haz) || (x_go && x_mem && sk_v_q) ||
                   (x_go && d_dv && div_busy_q) || (x_go && d_fpl && !fpu_rdy);
  // For a load, store, fence, divide or FP long instruction the general fault check reduces
  // to: illegal (also an invalid dynamic rounding mode), a memory fault, or a next PC
  // (pc + 4) outside IMEM. This short form keeps the branch and jalr target logic off the
  // LSU start and scoreboard paths (v3, v4 critical paths). Formal checks that the uses
  // equal their general forms.
  wire x_mfault  = d_illegal || any_badrm || (is_mem && any_mf) || (x_pc == {ImemAw{1'b1}});
  wire x_lgo     = x_v && !halt_q && !x_haz && !x_mfault;   // a long instruction may start
  // A load, divide or FP long instruction that leaves X sets the pending bit of its rd.
  wire x_sb_set  = x_lgo && d_rd_we && x_instr[11:7] != 5'd0 &&
                   ((d_ld && !sk_v_q) || (d_dv && !div_busy_q) || (d_fpl && fpu_rdy));
  // FP instructions in flight per warp: FPU starts and fdiv/fsqrt starts (also with rd = x0).
  wire fpu_go    = x_lgo && d_fpl && fpu_rdy;
  wire fp_issue  = fpu_go || (x_lgo && d_fpd && !div_busy_q);

  // ---------------------------------------------------------------------------------------
  // M and W pipeline registers
  // ---------------------------------------------------------------------------------------
  reg [NL*32-1:0]     m_res, w_res;
  reg [NL*ImemAw-1:0] m_npcs, w_npcs;
  reg [1:0]           m_dd, w_dd;
  reg [4:0]           m_rd, w_rd;
  reg                 m_we, w_we, m_exit, w_exit, m_mul, m_long, w_long, m_rep, w_rep;
  reg                 m_bar, w_bar, m_haz, w_haz, m_dv, w_dv, m_fq, w_fq;
  reg                 m_fps, w_fps, m_csrw, w_csrw;   // v5: simple FP flags, FP CSR write
  reg [NL-1:0]        m_fpnv, w_fpnv;
  reg [NL*8-1:0]      m_csrv, w_csrv;
  reg [31:0]          m_hzm, w_hzm;   // registers the instruction uses (scoreboard wait)
  // Bit 0: an FP CSR access waits for the warp's FP instructions (see sb_wait).
  wire [31:0]         x_hzm = ((({31'd0, d_use1} << x_instr[19:15]) |
                                ({31'd0, d_use2} << x_instr[24:20]) |
                                ({31'd0, d_use3} << x_instr[31:27]) |
                                ({31'd0, d_rd_we} << x_instr[11:7])) & 32'hFFFF_FFFE) |
                              {31'd0, d_csrfp};
  reg                 m_dvg, w_dvg;
  reg [ImemAw:0]      w_tab;   // {valid, reconvergence pc} of the W instruction

  // ---------------------------------------------------------------------------------------
  // Writeback buffer: one finished load or divide result. It writes in the first W slot
  // that does not write the register file; S inserts a bubble only if it waits (D-39).
  // ---------------------------------------------------------------------------------------
  reg              wb_v_q;
  reg [WarpW-1:0]  wb_w_q;
  reg [NL-1:0]     wb_act_q;
  reg [4:0]        wb_rd_q;
  reg              wb_we_q;
  reg [NL*32-1:0]  wb_res_q;
  reg              wb_fp_q;     // an FP result: OR its flags, count it out of fpc_q (v5)
  reg [NL*5-1:0]   wb_fl_q;

  assign llu_need_slot = wb_v_q;
  wire w_retire   = w_v && !w_rep;                         // every instruction commits in W
  wire w_rf       = w_retire && w_we && w_rd != 5'd0 && !w_long;
  wire llu_commit = wb_v_q && !w_rf;

  // Skid buffer: the LSU operands of one parked memory instruction.
  reg [WarpW-1:0]  sk_w_q;
  reg [NL-1:0]     sk_act_q, sk_shm_q;
  reg [4:0]        sk_rd_q;
  reg              sk_we_q, sk_store_q, sk_uns_q, sk_amo_q;
  reg  [4:0]       sk_aop_q;
  reg [1:0]        sk_size_q;
  reg [NL*26-1:0]  sk_addr_q;
  reg [NL*32-1:0]  sk_sdata_q;
  // The operand registers load without the fault check (v1 timing path); only the starts
  // wait for it.
  wire             lsu_lat = x_v && x_mem && !sk_v_q && lsu_can;
  wire             sk_lat  = x_v && x_mem && !sk_v_q && !lsu_can;
  // LSU start from X, with the short fault check (x_mfault).
  wire             lsu_go_x = x_v && !halt_q && !x_haz && !x_mfault && x_mem && !sk_v_q &&
                              lsu_can;

  wire             lsu_idle, lsu_cv, lsu_cwe;
  wire [WarpW-1:0] lsu_cw;
  wire [4:0]       lsu_crd;
  wire [NL-1:0]    lsu_cact;
  wire [NL*32-1:0] lsu_cdata;
  wire             take_div, take_lsu, take_fpu;

  mgpu_lsu #(.NumLanes(NL), .WarpW(WarpW), .Slots(LsuSlots), .L1Lines(L1Lines),
             .ShWords(ShWords)) u_lsu (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .lat_i       (lsu_lat || sk_go),
    .go_i        (lsu_go_x || sk_go),
    .load_i      (sk_go ? sk_load_q  : d_ld),
    .store_i     (sk_go ? sk_store_q : d_store),
    .amo_i       (sk_go ? sk_amo_q   : d_amo),
    .aop_i       (sk_go ? sk_aop_q   : x_instr[31:27]),
    .size_i      (sk_go ? sk_size_q  : d_size),
    .uns_i       (sk_go ? sk_uns_q   : d_unsigned),
    .act_i       (sk_go ? sk_act_q   : x_act),
    .addr_i      (sk_go ? sk_addr_q  : lane_phys),
    .shm_i       (sk_go ? sk_shm_q   : lane_shm),
    .sdata_i     (sk_go ? sk_sdata_q : x_opb),
    .w_i         (sk_go ? sk_w_q     : x_w),
    .rd_i        (sk_go ? sk_rd_q    : x_instr[11:7]),
    .we_i        (sk_go ? sk_we_q    : d_rd_we),
    .inval_i     (start_i && !run_q),
    .rdy_o       (lsu_rdy),
    .rdy_ld_o    (lsu_rdy_ld),
    .idle_o      (lsu_idle),
    .cv_o        (lsu_cv),
    .cw_o        (lsu_cw),
    .crd_o       (lsu_crd),
    .cwe_o       (lsu_cwe),
    .cact_o      (lsu_cact),
    .cdata_o     (lsu_cdata),
    .cack_i      (take_lsu),
    .mem_req_o   (mem_req_o),
    .mem_we_o    (mem_we_o),
    .mem_line_o  (mem_line_o),
    .mem_wdata_o (mem_wdata_o),
    .mem_wmask_o (mem_wmask_o),
    .mem_gnt_i   (mem_gnt_i),
    .mem_rvalid_i (mem_rvalid_i),
    .mem_rdata_i (mem_rdata_i),
    .ev_hit_o    (ev_l1_hit_o),
    .ev_miss_o   (ev_l1_miss_o),
    .ev_txn_o    (ev_txn_o),
    .ev_conf_o   (ev_conf_o)
  );

  // Divider slot. Each lane has an integer divider (RV32M); the active lanes start together
  // and run for their own number of cycles. v5 (D-48): fdiv.s and fsqrt.s use one shared FP
  // divide unit: the lane dividers only hold the raw operands, and a sequencer runs the
  // active lanes one after another through the FP unit and writes each result back to its
  // lane divider. The slot is ready when no lane divider is busy and no FP lane is left.
  // The result holds until the next start, so it can wait for the writeback buffer.
  /* verilator lint_off UNUSEDSIGNAL */
  wire [NL-1:0]    div_done;
  wire [NL*5-1:0]  div_lfl;     // integer dividers: always 0
  /* verilator lint_on UNUSEDSIGNAL */
  wire [NL-1:0]    div_lbusy;
  wire [NL*32-1:0] div_y, dv_opa, dv_opb;
  reg              div_rdy_q;
  reg [WarpW-1:0]  dv_w_q;
  reg [NL-1:0]     dv_act_q;
  reg [4:0]        dv_rd_q;
  reg              dv_we_q, dv_fp_q;
  wire [1:0]       dv_mode = !d_fpd ? 2'd0 : (x_instr[31:27] == 5'b01011) ? 2'd2 : 2'd1;

  // FP sequencer state.
  reg  [NL-1:0]    fq_pend_q;   // lanes still to run through the FP unit
  reg              fq_run_q;    // the FP unit works on lane fq_lane_q
  reg  [LaneW-1:0] fq_lane_q;
  reg  [1:0]       fq_mode_q;
  reg  [NL*3-1:0]  fq_rm_q;
  reg  [NL*5-1:0]  fq_fl_q;     // flags of each lane
  wire [LaneW-1:0] fq_next  = lowest(fq_pend_q);
  wire             fq_start = !fq_run_q && fq_pend_q != {NL{1'b0}};
  wire             fq_done;
  wire [31:0]      fq_y;
  wire [4:0]       fq_fl;

  genvar gd;
  generate
  for (gd = 0; gd < NL; gd = gd + 1) begin : g_div
    mgpu_divsq #(.HasInt(1), .HasFp(0)) u_div (
      .clk_i   (clk_i),
      .rst_ni  (rst_ni),
      .start_i (x_v && !halt_q && !x_haz && d_dv && !div_busy_q && x_act[gd]),   // no fault check
      .a_i     (x_opa[gd*32 +: 32]),
      .b_i     (x_opb[gd*32 +: 32]),
      .op_i    (d_fpd ? 2'b01 : x_instr[13:12]),   // FP: hold the raw operands (unsigned code)
      .fp_i    (HasF != 0 ? dv_mode : 2'd0),
      .rm_i    (3'd0),
      .done_o  (div_done[gd]),
      .busy_o  (div_lbusy[gd]),
      .y_o     (div_y[gd*32 +: 32]),
      .fl_o    (div_lfl[gd*5 +: 5]),
      .wr_i    (fq_done && fq_lane_q == gd[LaneW-1:0]),
      .wdata_i (fq_y),
      .opa_o   (dv_opa[gd*32 +: 32]),
      .opb_o   (dv_opb[gd*32 +: 32])
    );
  end
  if (HasF != 0) begin : g_fdiv
    /* verilator lint_off UNUSEDSIGNAL */
    wire        f_busy;
    wire [31:0] f_opa, f_opb;
    /* verilator lint_on UNUSEDSIGNAL */
    mgpu_divsq #(.HasInt(0), .HasFp(1)) u_fdiv (
      .clk_i   (clk_i),
      .rst_ni  (rst_ni),
      .start_i (fq_start),
      .a_i     (dv_opa[fq_next*32 +: 32]),
      .b_i     (dv_opb[fq_next*32 +: 32]),
      .op_i    (2'd0),
      .fp_i    (fq_mode_q),
      .rm_i    (fq_rm_q[fq_next*3 +: 3]),
      .done_o  (fq_done),
      .busy_o  (f_busy),
      .y_o     (fq_y),
      .fl_o    (fq_fl),
      .wr_i    (1'b0),
      .wdata_i (32'd0),
      .opa_o   (f_opa),
      .opb_o   (f_opb)
    );
  end else begin : g_no_fdiv
    assign fq_done = 1'b0;
    assign fq_y    = 32'd0;
    assign fq_fl   = 5'd0;
  end
  endgenerate
  wire [NL*5-1:0]  div_fl = fq_fl_q;

  // FPU (v5).
  wire             fpu_idle, fpu_cv, fpu_cwe;
  wire [WarpW-1:0] fpu_cw;
  wire [4:0]       fpu_crd;
  wire [NL-1:0]    fpu_cact;
  wire [NL*32-1:0] fpu_cdata;
  wire [NL*5-1:0]  fpu_cfl;
  generate
  if (HasF != 0) begin : g_fpu
    mgpu_fpu #(.NumLanes(NL), .WarpW(WarpW), .Depth(FpuDepth), .OutDepth(FpuOut)) u_fpu (
      .clk_i   (clk_i),
      .rst_ni  (rst_ni),
      .go_i    (fpu_go),
      .ctrl_i  (d_fpctrl),
      .a_i     (x_opa),
      .b_i     (x_opb),
      .c_i     (x_opc),
      .rm_i    (lane_rm),
      .w_i     (x_w),
      .rd_i    (x_instr[11:7]),
      .we_i    (d_rd_we),
      .act_i   (x_act),
      .rdy_o   (fpu_rdy),
      .idle_o  (fpu_idle),
      .cv_o    (fpu_cv),
      .cw_o    (fpu_cw),
      .crd_o   (fpu_crd),
      .cwe_o   (fpu_cwe),
      .cact_o  (fpu_cact),
      .cdata_o (fpu_cdata),
      .cfl_o   (fpu_cfl),
      .cack_i  (take_fpu)
    );
  end else begin : g_no_fpu
    assign fpu_rdy = 1'b0; assign fpu_idle = 1'b1; assign fpu_cv = 1'b0; assign fpu_cwe = 1'b0;
    assign fpu_cw = {WarpW{1'b0}}; assign fpu_crd = 5'd0; assign fpu_cact = {NL{1'b0}};
    assign fpu_cdata = {NL*32{1'b0}}; assign fpu_cfl = {NL*5{1'b0}};
  end
  endgenerate

  // The writeback buffer takes a divider result first, then a completed LSU load, then an
  // FPU result.
  wire wb_free = !wb_v_q || llu_commit;
  assign take_div = wb_free && div_rdy_q;
  assign take_lsu = wb_free && !div_rdy_q && lsu_cv;
  assign take_fpu = wb_free && !div_rdy_q && !lsu_cv && fpu_cv;

  // ---------------------------------------------------------------------------------------
  // Register file write: the W stage, or the writeback buffer in a free slot.
  // ---------------------------------------------------------------------------------------
  assign rf_we    = w_rf ? w_act : (llu_commit && wb_we_q && wb_rd_q != 5'd0) ? wb_act_q
                                                                                : {NL{1'b0}};
  assign rf_waddr = llu_commit ? {wb_w_q, wb_rd_q} : {w_w, w_rd};
  assign rf_wdata = llu_commit ? wb_res_q : w_res;

  // ---------------------------------------------------------------------------------------
  // Commit: W retire, or (IPDOM) a fix-up pop in a free cycle. One warp per
  // cycle: update its lane PCs, depths and live bits, then select its next issue PC and mask.
  // ---------------------------------------------------------------------------------------
  localparam integer KeyW = 4 + ImemAw;
  localparam integer EntW = 1 + ImemAw + NL;          // IPDOM entry {rv, rpc, mask}
  localparam integer SpW  = $clog2(IpdomDepth);
  localparam integer StkN = IpdomDepth - 1;           // stored entries below the top

  reg             fix_found;
  reg [WarpW-1:0] fix_w;
  integer fwi;
  always @(*) begin
    fix_found = 1'b0;
    fix_w     = {WarpW{1'b0}};
    for (fwi = NumWarps - 1; fwi >= 0; fwi = fwi - 1)
      if (fix_q[fwi]) begin
        fix_found = 1'b1;
        fix_w     = fwi[WarpW-1:0];
      end
  end

  // Cycle 1, commit (W retire): write the lane PCs, depths and live bits.
  wire                 c_ret   = w_retire;
  wire                 c_valid = c_ret;
  wire [WarpW-1:0]     c_w     = w_w;
  wire [NL-1:0]        c_act   = w_act;
  wire [NL*ImemAw-1:0] c_npcs  = w_npcs;
  wire [1:0]           c_dd    = w_dd;
  wire                 c_exit  = w_exit;

  wire [NL*ImemAw-1:0] old_pc   = tpc_m[c_w];
  wire [NL*4-1:0]      old_dep  = tdep_q[c_w*NL*4 +: NL*4];
  wire [NL-1:0]        old_live = live_q[c_w*NL +: NL];
  reg  [NL*ImemAw-1:0] new_pc;
  reg  [NL*4-1:0]      new_dep;
  reg  [NL-1:0]        new_live;
  reg  [3:0]           dep;
  integer cl;
  always @(*) begin
    for (cl = 0; cl < NL; cl = cl + 1) begin
      new_pc[cl*ImemAw +: ImemAw] = c_act[cl] ? c_npcs[cl*ImemAw +: ImemAw]
                                              : old_pc[cl*ImemAw +: ImemAw];
      dep = old_dep[cl*4 +: 4];
      if (c_act[cl] && c_dd == 2'b01 && dep != 4'd15) dep = dep + 4'd1;
      if (c_act[cl] && c_dd == 2'b11 && dep != 4'd0)  dep = dep - 4'd1;
      new_dep[cl*4 +: 4] = dep;
      new_live[cl] = old_live[cl] && !(c_exit && c_act[cl]);
    end
  end

  // Cycle 2, select: from the registered lane state, update the IPDOM stack and choose the
  // warp's next issue PC and mask. The split keeps the min-key tree off the writeback path
  // (v2 critical path). A warp is not ready while its selection is pending (sel_pend_q).
  // With no new commit, an IPDOM warp that still needs a pop (fix_q) uses the slot.
  reg              sel_v_q, sel_dvg_q;
  reg [WarpW-1:0]  sel_w_q;
  reg [NL-1:0]     sel_act_q;
  reg [ImemAw:0]   sel_tab_q;
  reg [ImemAw-1:0] sel_pc_q;     // PC of the committed instruction (overflow fault report)
  wire             s_fix = (Reconv != 0) && !sel_v_q && fix_found;
  wire             s_on  = sel_v_q || s_fix;
  wire [WarpW-1:0] s_wp  = sel_v_q ? sel_w_q : fix_w;
  wire             s_dvg = sel_v_q && sel_dvg_q;

  wire [NL*ImemAw-1:0] cur_pc   = tpc_m[s_wp];
  wire [NL*4-1:0]      cur_dep  = tdep_q[s_wp*NL*4 +: NL*4];
  wire [NL-1:0]        cur_live = live_q[s_wp*NL +: NL];

  // IPDOM stack: top entry in registers; the rest in a per-warp shift register whose entry
  // 0 is the one below the top. A push shifts down, a pop shifts up: no address arithmetic.
  reg  [EntW-1:0]      tos_m [0:NumWarps-1];
  reg  [StkN*EntW-1:0] stk_m [0:NumWarps-1];
  reg  [SpW-1:0]       sp_m  [0:NumWarps-1];
  wire [EntW-1:0] tos   = tos_m[s_wp];
  wire [SpW-1:0]  sp    = sp_m[s_wp];
  wire [EntW-1:0] below = stk_m[s_wp][EntW-1:0];
  wire [EntW-1:0] new_ent = {sel_tab_q, sel_act_q};
  // Push when a divergent instruction has a reconvergence point other than the top's.
  wire push = (Reconv != 0) && s_dvg &&
              !(sel_tab_q[ImemAw] == tos[EntW-1] &&
                (!sel_tab_q[ImemAw] || sel_tab_q[ImemAw-1:0] == tos[NL +: ImemAw]));
  wire overflow = push && sp == StkN[SpW-1:0];
  wire [EntW-1:0] top    = push ? new_ent : tos;
  wire [EntW-1:0] nxt    = push ? tos : below;
  wire            nxt_ok = push || sp != {SpW{1'b0}};

  function [NL-1:0] eligible(input [EntW-1:0] e, input [NL*ImemAw-1:0] pcs,
                             input [NL-1:0] lv);
    integer q;
    begin
      for (q = 0; q < NL; q = q + 1)
        eligible[q] = lv[q] && e[q] && !(e[EntW-1] && pcs[q*ImemAw +: ImemAw] == e[NL +: ImemAw]);
    end
  endfunction

  wire [NL-1:0] elig_top = eligible(top, cur_pc, cur_live);
  wire [NL-1:0] elig_nxt = eligible(nxt, cur_pc, cur_live);
  wire          pop      = (Reconv != 0) && elig_top == {NL{1'b0}} && nxt_ok;
  wire [NL-1:0] elig     = (Reconv == 0) ? cur_live : pop ? elig_nxt : elig_top;

  reg [NL*KeyW-1:0] keys;
  integer kl;
  always @(*) begin
    for (kl = 0; kl < NL; kl = kl + 1)
      keys[kl*KeyW +: KeyW] = {(Reconv == 0) ? ~cur_dep[kl*4 +: 4] : 4'd0,
                               cur_pc[kl*ImemAw +: ImemAw]};
  end
  /* verilator lint_off UNUSEDSIGNAL */
  wire [KeyW-1:0] min_key;   // the depth bits only order the selection
  /* verilator lint_on UNUSEDSIGNAL */
  wire            any_elig;
  wire [NL-1:0]   issue_mask;
  mgpu_minkey #(.N(NL), .KeyW(KeyW)) u_minkey (
    .keys_i (keys),
    .elig_i (elig),
    .min_o  (min_key),
    .any_o  (any_elig),
    .mask_o (issue_mask)
  );
  // After one pop the top may still have no eligible lane: pop again in a later free slot.
  wire need_fix = (Reconv != 0) && !any_elig && cur_live != {NL{1'b0}};

  // IPDOM reconvergence table: read with the X-stage PC, the entry is ready in M.
  wire [ImemAw:0] tab_rdata;
  generate
  if (Reconv != 0) begin : g_tab
    ram_sdp #(.Width(ImemAw + 1), .Depth(1 << ImemAw)) u_tab (
      .clk_i   (clk_i),
      .we_i    (tab_we_i),
      .waddr_i (tab_waddr_i),
      .wdata_i (tab_wdata_i),
      .raddr_i (x_pc),
      .rdata_o (tab_rdata)
    );
  end else begin : g_no_tab
    assign tab_rdata = {(ImemAw+1){1'b0}};
  end
  endgenerate

  // ---------------------------------------------------------------------------------------
  // Sequential logic
  // ---------------------------------------------------------------------------------------
  // Barrier release: every warp with live threads waits at a barrier.
  reg [NumWarps-1:0] wlive;
  integer bw;
  always @(*)
    for (bw = 0; bw < NumWarps; bw = bw + 1) wlive[bw] = |live_q[bw*NL +: NL];
  wire bar_rel = (bar_q != {NumWarps{1'b0}}) && ((bar_q | ~wlive) == {NumWarps{1'b1}});

  wire pipe_empty = !(s_v || f_v || r_v || x_v || m_v || w_v ||
                      s_bub || f_bub || r_bub || x_bub || m_bub || w_bub);
  integer w, l;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      run_q <= 1'b0; halt_q <= 1'b0; done_o <= 1'b0; fault_o <= 1'b0;
      live_q <= {NumWarps*NL{1'b0}}; infl_q <= {NumWarps{1'b0}}; wait_q <= {NumWarps{1'b0}};
      waitd_q <= {NumWarps{1'b0}}; waitf_q <= {NumWarps{1'b0}}; fpc_q <= {NumWarps*FcW{1'b0}};
      llu_bub_sent_q <= 1'b0; wb_old_q <= 1'b0; ev_replay_q <= 1'b0; wb_v_q <= 1'b0;
      sk_v_q <= 1'b0; bar_q <= {NumWarps{1'b0}}; div_busy_q <= 1'b0; div_rdy_q <= 1'b0;
      sb_q <= {NumWarps*32{1'b0}}; sbw_q <= {NumWarps{1'b0}};
      fq_pend_q <= {NL{1'b0}}; fq_run_q <= 1'b0;
      x_haz <= 1'b0;
      s_v <= 1'b0; f_v <= 1'b0; r_v <= 1'b0; x_v <= 1'b0; m_v <= 1'b0; w_v <= 1'b0;
      s_bub <= 1'b0; f_bub <= 1'b0; r_bub <= 1'b0; x_bub <= 1'b0; m_bub <= 1'b0; w_bub <= 1'b0;
      rr_q <= {WarpW{1'b0}};
      sel_v_q <= 1'b0;
    end else begin
      done_o  <= 1'b0;
      fault_o <= 1'b0;

      // Block start and end. The block ends when no thread is live (or after a fault), the
      // pipeline is empty, and the LSU, skid buffer, dividers and writeback buffer are empty.
      if (start_i && !run_q) begin
        for (w = 0; w < NumWarps; w = w + 1) begin
          wpc_m[w] <= entry_i;
          for (l = 0; l < NL; l = l + 1) begin
            live_q[w*NL + l] <= (w * NL + l) < bdim_i;
            wact_q[w*NL + l] <= (w * NL + l) < bdim_i;
            tos_m[w][l] <= (w * NL + l) < bdim_i;   // base entry: all live lanes
            tpc_m[w][l*ImemAw +: ImemAw] <= entry_i;
            tdep_q[(w*NL + l)*4 +: 4] <= 4'd0;
          end
          tos_m[w][NL +: ImemAw + 1] <= {(ImemAw+1){1'b0}};   // no reconvergence pc
          sp_m[w] <= {SpW{1'b0}};
        end
        fix_q <= {NumWarps{1'b0}};
        bar_q <= {NumWarps{1'b0}};
        ffl_q <= {NumWarps*NL*5{1'b0}};
        frm_q <= {NumWarps*NL*3{1'b0}};
        sbw_q <= {NumWarps{1'b0}};
        sel_pend_q <= {NumWarps{1'b0}};
        rr_q   <= {WarpW{1'b1}};
        argp_q <= argp_i; bid_q <= bid_i; bdim_q <= bdim_i; gdim_q <= gdim_i;
        run_q  <= 1'b1;
        halt_q <= 1'b0;
      end else if (run_q && lsu_idle && fpu_idle && !sk_v_q && !div_busy_q && !wb_v_q && pipe_empty &&
                   !sel_v_q &&
                   (halt_q || live_q == {NumWarps*NL{1'b0}})) begin
        run_q  <= 1'b0;
        infl_q <= {NumWarps{1'b0}};
        if (halt_q) begin
          fault_o       <= 1'b1;
          fault_cause_o <= f_cause_q;
          fault_pc_o    <= f_pc_q;
          fault_slot_o  <= f_slot_q;
        end else begin
          done_o <= 1'b1;
        end
      end

      // S
      s_v   <= issue;
      s_bub <= bubble;
      if (bubble) llu_bub_sent_q <= 1'b1;
      if (issue) begin
        rr_q         <= pick;
        infl_q[pick] <= 1'b1;
        s_w          <= pick;
        s_pc         <= wpc_m[pick];
        s_act        <= wact_q[pick*NL +: NL];
      end
      // F
      f_v <= s_v; f_bub <= s_bub; f_w <= s_w; f_pc <= s_pc; f_act <= s_act;
      // D (the instruction arrives from IMEM)
      r_v <= f_v; r_bub <= f_bub; r_w <= f_w; r_pc <= f_pc; r_act <= f_act;
      r_instr <= imem_rdata_i;
      r_sb    <= sb_q[f_w*32 +: 32];
      r_fpb   <= fpc_nz[f_w];
      // R
      x_v <= r_v; x_bub <= r_bub; x_w <= r_w; x_pc <= r_pc; x_act <= r_act;
      x_instr <= r_instr;
      x_haz   <= r_v && r_haz;
      x_opa <= r_opa; x_opb <= r_opb; x_opc <= rs3_data;
      // X
      m_v <= x_go || x_replay; m_bub <= x_bub; m_w <= x_w; m_pc <= x_pc; m_act <= x_act;
      m_res <= lane_res; m_npcs <= lane_npc; m_dd <= dd; m_dvg <= dvg; m_rd <= x_instr[11:7];
      m_we <= d_rd_we; m_exit <= d_exit; m_mul <= d_mul; m_long <= d_ld || d_dv || d_fpl;
      m_rep <= x_replay; m_bar <= d_bar; m_haz <= x_haz; m_dv <= d_dv; m_hzm <= x_hzm;
      m_fq <= d_fpl; m_fps <= d_fps; m_fpnv <= lane_fpnv; m_csrw <= d_csrfp; m_csrv <= lane_csrw;
      if (x_ok && exe_fault) begin
        halt_q    <= 1'b1;
        f_cause_q <= exe_cause;
        f_pc_q    <= x_pc32;
        f_slot_q  <= {{(8-WarpW-LaneW){1'b0}}, x_w, fault_lane};
      end
      // M
      w_v <= m_v; w_bub <= m_bub; w_w <= m_w; w_pc <= m_pc; w_act <= m_act; w_npcs <= m_npcs;
      w_dd <= m_dd; w_dvg <= m_dvg; w_tab <= tab_rdata;
      w_rd <= m_rd; w_we <= m_we; w_exit <= m_exit; w_long <= m_long; w_rep <= m_rep;
      w_bar <= m_bar; w_haz <= m_haz; w_dv <= m_dv; w_hzm <= m_hzm;
      w_fq <= m_fq; w_fps <= m_fps; w_fpnv <= m_fpnv; w_csrw <= m_csrw; w_csrv <= m_csrv;
      w_res <= m_mul ? mul_y : m_res;
      // W
      if (w_v) infl_q[w_w] <= 1'b0;              // retire, or replay (the warp keeps its PC)
      if (w_bub) llu_bub_sent_q <= 1'b0;
      wb_old_q <= wb_v_q && !llu_commit;
      ev_replay_q <= x_replay;
      // Commit (cycle 1): lane state of the committing warp.
      sel_v_q <= c_valid;
      if (c_valid) begin
        tpc_m[c_w] <= new_pc;
        tdep_q[c_w*NL*4 +: NL*4]          <= new_dep;
        live_q[c_w*NL +: NL]              <= new_live;
        sel_pend_q[c_w] <= 1'b1;
        sel_w_q   <= c_w;
        sel_act_q <= c_act;
        sel_dvg_q <= c_ret && w_dvg;
        sel_tab_q <= w_tab;
        sel_pc_q  <= w_pc;
      end
      // Select (cycle 2): next issue PC and mask, IPDOM stack.
      if (s_on) begin
        wpc_m[s_wp] <= min_key[ImemAw-1:0];
        wact_q[s_wp*NL +: NL]        <= issue_mask;
        fix_q[s_wp]                  <= need_fix;
        if (sel_v_q) sel_pend_q[s_wp] <= 1'b0;
        if (Reconv != 0) begin
          // Push shifts the warp's stored entries up by one; pop shifts them down.
          if (push && !pop) begin
            stk_m[s_wp] <= {stk_m[s_wp][(StkN-1)*EntW-1:0], tos};
            sp_m[s_wp]  <= sp + {{(SpW-1){1'b0}}, 1'b1};
            tos_m[s_wp] <= new_ent;
          end else if (!push && pop) begin
            stk_m[s_wp] <= {{EntW{1'b0}}, stk_m[s_wp][StkN*EntW-1:EntW]};
            sp_m[s_wp]  <= sp - {{(SpW-1){1'b0}}, 1'b1};
            tos_m[s_wp] <= below;
          end
        end
        if (overflow && !pop && !halt_q) begin
          halt_q    <= 1'b1;
          f_cause_q <= CAUSE_STACK_OVERFLOW;
          f_pc_q    <= {{(30-ImemAw){1'b0}}, sel_pc_q, 2'b00};
          f_slot_q  <= {{(8-WarpW-LaneW){1'b0}}, s_wp, lowest(sel_act_q)};
        end
      end
      // A warp replayed for a busy LSU or divider waits until the skid buffer or the dividers
      // are free. A warp replayed by the scoreboard waits until the registers that its
      // instruction uses are written (sb_wait).
      if (!sk_v_q || lsu_go_x || sk_go) wait_q <= {NumWarps{1'b0}};   // about when the skid frees
      else if (w_v && w_rep && !w_haz && !w_dv && !w_fq) wait_q[w_w] <= 1'b1;
      if (!div_busy_q) waitd_q <= {NumWarps{1'b0}};
      else if (w_v && w_rep && !w_haz && w_dv) waitd_q[w_w] <= 1'b1;
      if (fpu_rdy) waitf_q <= {NumWarps{1'b0}};
      else if (w_v && w_rep && !w_haz && w_fq) waitf_q[w_w] <= 1'b1;
      if (issue) sbw_q[pick] <= 1'b0;
      if (w_v && w_rep && w_haz) begin
        sbw_q[w_w] <= 1'b1;
        hzm_q[w_w*32 +: 32] <= w_hzm;
      end

      // Scoreboard: set by a load or divide leaving X, cleared by its writeback.
      if (llu_commit && wb_we_q && wb_rd_q != 5'd0) sb_q[wb_w_q*32 + wb_rd_q] <= 1'b0;
      if (x_sb_set) sb_q[x_w*32 + x_instr[11:7]] <= 1'b1;

      // Barrier: a retired `bar` stops its warp. When every warp with live threads waits,
      // all warps continue. (A warp that waits cannot retire another `bar` in that cycle.)
      if (w_retire && w_bar) bar_q[w_w] <= 1'b1;
      if (bar_rel) bar_q <= {NumWarps{1'b0}};

      // Skid buffer: the registers load without the fault check; the valid bit waits for it.
      if (sk_lat) begin
        sk_w_q <= x_w; sk_act_q <= x_act; sk_rd_q <= x_instr[11:7]; sk_we_q <= d_rd_we;
        sk_load_q <= d_ld; sk_store_q <= d_store; sk_uns_q <= d_unsigned; sk_size_q <= d_size;
        sk_amo_q <= d_amo; sk_aop_q <= x_instr[31:27];
        sk_addr_q <= lane_phys; sk_shm_q <= lane_shm; sk_sdata_q <= x_opb;
      end
      if (x_park) sk_v_q <= 1'b1;
      else if (sk_go) sk_v_q <= 1'b0;

      // Dividers.
      if (div_start) begin
        div_busy_q <= 1'b1;
        dv_w_q <= x_w; dv_act_q <= x_act; dv_rd_q <= x_instr[11:7]; dv_we_q <= d_rd_we;
        dv_fp_q <= d_fpd;
      end
      // The lanes set busy_o in the cycle after the start, as div_busy_q is set.
      if (div_busy_q && !div_rdy_q && div_lbusy == {NL{1'b0}} && fq_pend_q == {NL{1'b0}} &&
          !fq_run_q) div_rdy_q <= 1'b1;
      // FP sequencer: one lane at a time through the shared FP divide unit.
      if (div_start) begin
        fq_pend_q <= d_fpd ? x_act : {NL{1'b0}};
        fq_mode_q <= dv_mode;
        fq_rm_q   <= lane_rm;
        fq_fl_q   <= {NL*5{1'b0}};
      end else if (fq_start) begin
        fq_pend_q[fq_next] <= 1'b0;
        fq_run_q  <= 1'b1;
        fq_lane_q <= fq_next;
      end
      if (fq_done) begin
        fq_run_q <= 1'b0;
        fq_fl_q[fq_lane_q*5 +: 5] <= fq_fl;
      end
      if (take_div) begin
        div_rdy_q  <= 1'b0;
        div_busy_q <= 1'b0;
      end

      // Writeback buffer.
      if (llu_commit) wb_v_q <= 1'b0;
      if (take_div) begin
        wb_v_q <= 1'b1; wb_w_q <= dv_w_q; wb_act_q <= dv_act_q; wb_rd_q <= dv_rd_q;
        wb_we_q <= dv_we_q; wb_res_q <= div_y; wb_fp_q <= dv_fp_q; wb_fl_q <= div_fl;
      end else if (take_lsu) begin
        wb_v_q <= 1'b1; wb_w_q <= lsu_cw; wb_act_q <= lsu_cact; wb_rd_q <= lsu_crd;
        wb_we_q <= lsu_cwe; wb_res_q <= lsu_cdata; wb_fp_q <= 1'b0;
      end else if (take_fpu) begin
        wb_v_q <= 1'b1; wb_w_q <= fpu_cw; wb_act_q <= fpu_cact; wb_rd_q <= fpu_crd;
        wb_we_q <= fpu_cwe; wb_res_q <= fpu_cdata; wb_fp_q <= 1'b1; wb_fl_q <= fpu_cfl;
      end

      // FP state (v5). fflags: OR of the flags of retired simple FP instructions (W) and of
      // FP results (writeback buffer); a CSR write in W replaces fflags and frm. fpc_q counts
      // the FP long instructions of each warp from X to the writeback buffer.
      for (w = 0; w < NumWarps; w = w + 1) begin
        fpc_q[w*FcW +: FcW] <= fpc_q[w*FcW +: FcW] +
                               {{(FcW-1){1'b0}}, fp_issue && x_w == w[WarpW-1:0]} -
                               {{(FcW-1){1'b0}}, llu_commit && wb_fp_q && wb_w_q == w[WarpW-1:0]};
        if (!(start_i && !run_q)) begin
          for (l = 0; l < NL; l = l + 1) begin
            if (w_retire && w_csrw && w_w == w[WarpW-1:0] && w_act[l]) begin
              frm_q[(w*NL + l)*3 +: 3] <= w_csrv[l*8 + 5 +: 3];
              ffl_q[(w*NL + l)*5 +: 5] <= w_csrv[l*8 +: 5];
            end else begin
              ffl_q[(w*NL + l)*5 +: 5] <= ffl_q[(w*NL + l)*5 +: 5] |
                {w_retire && w_fps && w_w == w[WarpW-1:0] && w_act[l] && w_fpnv[l], 4'd0} |
                ((llu_commit && wb_fp_q && wb_w_q == w[WarpW-1:0] && wb_act_q[l]) ?
                 wb_fl_q[l*5 +: 5] : 5'd0);
            end
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------------------
  // Counter events
  // ---------------------------------------------------------------------------------------
  function [LaneW-1:0] lowest(input [NL-1:0] v);
    integer i;
    begin
      lowest = {LaneW{1'b0}};
      for (i = NL - 1; i >= 0; i = i - 1) if (v[i]) lowest = i[LaneW-1:0];
    end
  endfunction

  function [3:0] popcount(input [NL-1:0] v);
    integer i;
    begin
      popcount = 4'd0;
      for (i = 0; i < NL; i = i + 1) popcount = popcount + {3'd0, v[i]};
    end
  endfunction

  // Stall causes in SPEC section 8 order: mem, dep, (wb = bubble), bar, idle.
  wire waits_llu = !lsu_idle || !fpu_idle || sk_v_q || div_busy_q || wb_v_q ||
                   ((wait_q | waitd_q | waitf_q | sb_wait) != {NumWarps{1'b0}});
  wire no_issue  = run_q && !issue && !bubble;
  wire no_dep    = no_issue && !waits_llu && (infl_q == {NumWarps{1'b0}});
  assign ev_issue_o     = w_retire;
  assign ev_lanes_o     = popcount(w_act);
  assign ev_mem_o       = !lsu_idle || sk_v_q || div_busy_q;
  assign ev_stall_wb_o  = bubble;
  assign ev_stall_mem_o = no_issue && waits_llu;
  assign ev_stall_dep_o = no_issue && !waits_llu && (infl_q != {NumWarps{1'b0}});
  assign ev_stall_bar_o = no_dep && (bar_q != {NumWarps{1'b0}});
  assign ev_idle_o      = no_dep && (bar_q == {NumWarps{1'b0}});
  assign ev_replay_o    = ev_replay_q;   // registered: X-stage logic stays off the counter path
  assign ev_fpu_o       = !fpu_idle;

`ifdef MGPU_PROBE
  // Simulation-only diagnostics (MGPU_PROBE=1 in the environment of coretest): replay causes
  // and skid-buffer, writeback and FPU waits, printed at each block end. Used to analyse
  // SGEMM in v5 (docs/v5.md section 10.2).
  integer pr_haz, pr_skid, pr_div, pr_fpu, pr_hazld, pr_hazfp, pr_skfe, pr_skslot, pr_wbv, pr_lcv;
  initial begin pr_haz = 0; pr_skid = 0; pr_div = 0; pr_fpu = 0; pr_hazld = 0; pr_hazfp = 0;
                pr_skfe = 0; pr_skslot = 0; pr_wbv = 0; pr_lcv = 0; end
  always @(posedge clk_i) begin
    if (sk_v_q && !lsu_rdy) pr_skfe = pr_skfe + 1;
    if (sk_v_q && lsu_rdy && !lsu_rdy_ld && sk_load_q) pr_skslot = pr_skslot + 1;
    if (wb_v_q && !llu_commit) pr_wbv = pr_wbv + 1;
    if (lsu_cv && !take_lsu) pr_lcv = pr_lcv + 1;
    if (x_v && !halt_q && x_haz) begin
      pr_haz = pr_haz + 1;
      if (d_fpl) pr_hazfp = pr_hazfp + 1;
      if (d_load || d_store) pr_hazld = pr_hazld + 1;
    end
    if (x_go && x_mem && sk_v_q) pr_skid = pr_skid + 1;
    if (x_go && d_dv && div_busy_q) pr_div = pr_div + 1;
    if (x_go && d_fpl && !fpu_rdy) pr_fpu = pr_fpu + 1;
    if (done_o && HasF != 0) $display("FPUPROBE starve=%0d back=%0d busy=%0d", g_fpu.u_fpu.pr_starve,
                                      g_fpu.u_fpu.pr_back, g_fpu.u_fpu.pr_busy);
    if (done_o) $display("PROBE haz=%0d (fp %0d, mem %0d) skid=%0d div=%0d fpu=%0d skfe=%0d skslot=%0d wbwait=%0d lsucv_wait=%0d",
                         pr_haz, pr_hazfp, pr_hazld, pr_skid, pr_div, pr_fpu, pr_skfe, pr_skslot, pr_wbv, pr_lcv);
  end
`endif

`ifdef FORMAL
  // Barrel rule (D-10): a warp is never issued while it has an instruction in flight.
  always @(*) if (rst_ni && issue) assert (!infl_q[pick]);
  // A bubble slot never holds an instruction.
  always @(*) if (rst_ni && w_bub) assert (!w_v);
  // Each warp has at most one instruction between S and W, and then it is marked in flight.
  integer fw, fcnt;
  always @(*) begin
    if (rst_ni) begin
      // v2: a warp issues only live threads (its issue mask can lag the live bits only while
      // its selection is pending, and then it is not ready); an IPDOM pop never underflows.
      for (fw = 0; fw < NumWarps; fw = fw + 1)
        if (!sel_pend_q[fw]) assert ((wact_q[fw*NL +: NL] & ~live_q[fw*NL +: NL]) == {NL{1'b0}});
      if (s_on && pop && !push) assert (sp != {SpW{1'b0}});
      for (fw = 0; fw < NumWarps; fw = fw + 1) begin
        fcnt = (s_v && s_w == fw) + (f_v && f_w == fw) + (r_v && r_w == fw) +
               (x_v && x_w == fw) + (m_v && m_w == fw) + (w_v && w_w == fw);
        assert (fcnt <= 1);
        if (fcnt != 0) assert (infl_q[fw]);
        // v3: a warp that waits at a barrier has no instruction in flight.
        if (bar_q[fw]) assert (!infl_q[fw]);
      end
      // The short LSU start equals the general one.
      assert (lsu_go_x == mem_start);
      assert (x_sb_set == ((mem_start || x_park || div_start || (x_go && d_fpl && fpu_rdy)) &&
                           (d_ld || d_dv || d_fpl) && d_rd_we && x_instr[11:7] != 5'd0));
      assert (fpu_go == (x_go && d_fpl && fpu_rdy));
      assert (fp_issue == (x_go && (d_fpl || d_fpd) && (d_fpl ? fpu_rdy : !div_busy_q)));
      // v4 scoreboard: an instruction never proceeds with a pending source or destination;
      // a writeback clears only a pending bit; x0 is never pending.
      if (x_go) begin
        if (d_use1) assert (!sb_q[x_w*32 + x_instr[19:15]]);
        if (d_use2) assert (!sb_q[x_w*32 + x_instr[24:20]]);
        if (d_use3) assert (!sb_q[x_w*32 + x_instr[31:27]]);
        if (d_csrfp) assert (!fpc_nz[x_w]);
        if (d_rd_we) assert (!sb_q[x_w*32 + x_instr[11:7]]);
      end
      if (llu_commit && wb_we_q && wb_rd_q != 5'd0) assert (sb_q[wb_w_q*32 + wb_rd_q]);
      for (fw = 0; fw < NumWarps; fw = fw + 1) assert (!sb_q[fw*32]);
    end
  end
`endif

  // ---------------------------------------------------------------------------------------
  // Retire trace (simulation only): one line per active lane per warp instruction.
  // Format: bid tid pc rd wdata saddr ssize sdata seq. seq counts the commits of the warp
  // (program order, over all launches); a load or divide that writes a register is written
  // at its writeback, which can come after later instructions, so tracecmp sorts by seq.
  // ---------------------------------------------------------------------------------------
`ifdef MGPU_TRACE
  integer trace_fd;
  reg [8*256-1:0] trace_name;
  initial begin
    trace_fd = 0;
    if ($value$plusargs("trace=%s", trace_name)) trace_fd = $fopen(trace_name, "w");
  end
  reg             m_tr_st, w_tr_st;
  reg [1:0]       m_tr_sz, w_tr_sz;
  reg [NL*32-1:0] m_tr_a, w_tr_a, m_tr_d, w_tr_d;
  reg [31:0]      seq_q   [0:NumWarps-1];
  reg [31:0]      tr_seq  [0:NumWarps*32-1];
  reg [31:0]      tr_pc   [0:NumWarps*32-1];
  integer t;
  reg [31:0] t_sdata;
  initial for (t = 0; t < NumWarps; t = t + 1) seq_q[t] = 32'd0;
  always @(posedge clk_i) begin
    m_tr_st <= d_store; m_tr_sz <= d_size; m_tr_a <= lane_agen; m_tr_d <= x_opb;
    w_tr_st <= m_tr_st; w_tr_sz <= m_tr_sz; w_tr_a <= m_tr_a; w_tr_d <= m_tr_d;
    if (w_retire) begin
      seq_q[w_w] <= seq_q[w_w] + 32'd1;
      if (w_long && w_we && w_rd != 5'd0) begin
        tr_seq[w_w*32 + w_rd] <= seq_q[w_w];
        tr_pc[w_w*32 + w_rd]  <= {{(30-ImemAw){1'b0}}, w_pc, 2'b00};
      end else if (trace_fd != 0) begin
        for (t = 0; t < NL; t = t + 1)
          if (w_act[t]) begin
            t_sdata = w_tr_d[t*32 +: 32] & ((w_tr_sz == 2'd0) ? 32'hFF :
                                            (w_tr_sz == 2'd1) ? 32'hFFFF : 32'hFFFF_FFFF);
            $fwrite(trace_fd, "%0d %0d %08x %0d %08x %08x %0d %08x %0d\n",
                    bid_q, w_w * NL + t, {{(30-ImemAw){1'b0}}, w_pc, 2'b00},
                    (w_we ? w_rd : 5'd0), w_rf ? w_res[t*32 +: 32] : 32'd0,
                    w_tr_st ? w_tr_a[t*32 +: 32] : 32'd0,
                    w_tr_st ? (32'd1 << w_tr_sz) : 32'd0,
                    w_tr_st ? t_sdata : 32'd0, seq_q[w_w]);
          end
      end
    end
    if (trace_fd != 0 && llu_commit && wb_we_q && wb_rd_q != 5'd0) begin
      for (t = 0; t < NL; t = t + 1)
        if (wb_act_q[t])
          $fwrite(trace_fd, "%0d %0d %08x %0d %08x %08x %0d %08x %0d\n",
                  bid_q, wb_w_q * NL + t, tr_pc[wb_w_q*32 + wb_rd_q], wb_rd_q,
                  wb_res_q[t*32 +: 32], 32'd0, 0, 32'd0, tr_seq[wb_w_q*32 + wb_rd_q]);
    end
  end
`endif
endmodule
`default_nettype wire
