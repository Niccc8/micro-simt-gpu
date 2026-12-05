`default_nettype none
// mgpu_core - Pipelined, multithreaded SIMT core with divergence, a memory system, latency
//              hiding, Zfinx single precision and two resident blocks (docs/v4.md - v6.md).
//
// Purpose:     Runs two blocks of up to NumWarps / 2 x NumLanes threads at once (v6, D-61):
//              block b in half b % 2 of the warps. The warps share a 7-stage pipeline:
//              S schedule, F fetch, D decode, R register read and decode, X execute,
//              M multiply and fault priority, W writeback. A warp has at most one instruction
//              in the pipeline (D-10), so there are no data or control hazards and no
//              forwarding. Loads, stores and fences go through the skid buffer to the
//              load-store unit (mgpu_lsu); divides to the divider slot (one unit, lane after
//              lane, D-55). Every instruction commits in W; a load or divide writes its
//              register later through the writeback buffer, in a free W slot. A per-warp
//              scoreboard replays an instruction that uses a register with a pending result.
//              `bar` stops a lane until all live lanes of its warp reach one (D-59), and the
//              warp until all warps of its half with live threads wait.
//              FP (HasF, v5): long FP instructions in the FPU (mgpu_fpu) or the divider slot;
//              the simple ones in X (mgpu_fpsimple). fflags and frm are per thread; a CSR
//              instruction on them waits until the warp has no FP instruction in flight.
// Ports:       start_i starts block bid_i in half bid_i[0] (the controller starts a block
//              only in a free half). done_o[h] pulses when the block of half h ends. A fault
//              halts its half; when no half runs without a fault and the core is empty,
//              fault_o pulses with the fault of the lower block number (fault_bid_o).
//              halt_o: a half faulted. idle_o: no block runs and the core is empty.
//              imem_*: fetch port, 1-cycle read latency.
//              mem_*: 16-byte line requests, valid/grant, then one rvalid per request, in
//              order (up to 4 requests in flight).
//              ev_*: one-cycle events for the performance counters.
// Latency:     Issue to writeback: 7 cycles; the warp's next issue PC is selected in the
//              2 cycles after W. Loads/stores: see mgpu_lsu. Divide: about 35 cycles per
//              active lane.
//              Divergence (v2): each thread has its own PC and call depth (block RAM, v6).
//              After each commit, a min-key tree selects the warp's next issue PC and mask:
//              MinSP-PC, key {15 - depth, pc} over the live lanes (D-08; IPDOM removed, D-54).
// Assumptions: NumWarps and NumLanes are powers of two, NumWarps >= 2.
//              IMEM holds 2^ImemAw words (11 = 8 KB on the board).
module mgpu_core #(
  parameter integer NumWarps   = 16,   // two halves of NumWarps / 2 warps (v6)
  parameter integer NumLanes   = 8,
  parameter integer StackBytes = 256,
  parameter integer CoreId     = 0,
  parameter integer ImemAw     = 11,
  parameter integer L1Lines    = 512,  // L1 lines of 16 bytes (8 KB)
  parameter integer ShWords    = 512,  // words per bank per block (8 banks: 16 KB per half)
  parameter integer LsuSlots   = 4,    // load instructions in flight in the LSU (v4)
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
  output reg  [1:0]             done_o,
  output reg                    fault_o,
  output reg  [31:0]            fault_bid_o,
  output wire                   idle_o,
  output wire                   halt_o,        // a half faulted: start no further block
  output reg  [4:0]             fault_cause_o,
  output reg  [31:0]            fault_pc_o,
  output reg  [7:0]             fault_slot_o,
  // Instruction memory
  output wire [ImemAw-1:0]      imem_addr_o,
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
  localparam integer HW         = NumWarps / 2;                 // warps per half (one block)
  // FP instructions of one warp in flight: input queue, units and output queue, writeback
  // buffer, divider slot.
  localparam integer FcW        = $clog2(FpuDepth + FpuOut + 3);

  // ---------------------------------------------------------------------------------------
  // Warp state
  // ---------------------------------------------------------------------------------------
  reg [1:0]                   run_q;       // half h runs a block (v6: two blocks)
  reg [1:0]                   halt_q;      // half h faulted: its issue stops (v6: per half)
  reg [NumWarps*NL-1:0]       live_q;
  // Per-warp rows whose width is not a power of two are arrays indexed by warp, so a read
  // is a plain mux (a flat vector indexed by warp * 88 made Quartus build a multiplier).
  // PC and call depth per thread: in block RAM (v6), see "Commit".
  reg [NumWarps-1:0]          fresh_q;     // the warp has not committed since its block start
  reg [ImemAw-1:0]            entry_q;     // entry of the running launch
  reg [ImemAw-1:0]            wpc_m [0:NumWarps-1];   // next issue PC per warp
  reg [NumWarps*NL-1:0]       wact_q;      // next issue mask per warp
  reg [NumWarps-1:0]          sel_pend_q;  // the warp's next issue PC is being selected
  reg [NumWarps-1:0]          infl_q;      // warp has an instruction in the pipeline or LLU
  reg [NumWarps-1:0]          wait_q;      // warp was replayed: the skid buffer was full
  reg [NumWarps-1:0]          waitd_q;     // warp was replayed: the divider slot was busy
  reg [NumWarps-1:0]          waitf_q;     // warp was replayed: the FPU queue was full
  reg [NumWarps*FcW-1:0]      fpc_q;       // FP instructions in flight per warp (v5)
  reg [NumWarps*NumLanes*5-1:0] ffl_q;     // fflags per thread
  reg [NumWarps*NumLanes*3-1:0] frm_q;     // frm per thread
  reg [NumWarps-1:0]          bar_q;       // warp waits at a barrier
  reg [NumWarps*NL-1:0]       park_q;      // lane executed `bar`, waits for its warp (D-59)
  reg [NumWarps-1:0]          sbw_q;       // warp was replayed by the scoreboard
  reg [NumWarps*32-1:0]       hzm_q;       // the registers its replayed instruction needs
  reg [NumWarps*32-1:0]       sb_q;        // scoreboard: pending load or divide results
  reg [WarpW-1:0]             rr_q;
  reg [31:0]                  argp_q, bdim_q, gdim_q;
  reg [31:0]                  bid_m [0:1]; // block number per half
  reg [4:0]                   f_cause_m [0:1];   // first fault of each half
  reg [31:0]                  f_pc_m    [0:1];
  reg [7:0]                   f_slot_m  [0:1];

  wire llu_need_slot;
  reg  llu_bub_sent_q;   // a bubble for the writeback buffer is on its way to W
  reg  wb_old_q;         // the writeback buffer did not commit in the previous cycle
  reg  ev_replay_q;      // a replay happened in the previous cycle (counter event)

  // ---------------------------------------------------------------------------------------
  // S: schedule. Round-robin over ready warps; the pick is registered (D-09). v6 timing: the
  // ready bits are registered too, and the warp picked in that cycle is removed from them.
  // Every other event that ends a warp's readiness (retire with a wait, barrier, selection,
  // fault) clears its in-flight bit in the same cycle, so a registered ready bit is never
  // wrongly set. The selection sets the bit of its warp directly (sel_ready), so the next
  // issue of a warp is not delayed; other events (barrier release, end of a wait) are seen
  // one cycle later.
  // ---------------------------------------------------------------------------------------
  wire [NumWarps-1:0] ready_c, sb_wait, sb_wait_nx, fpc_nz;
  reg  [NumWarps-1:0] ready;
  genvar gw;
  generate
  for (gw = 0; gw < NumWarps; gw = gw + 1) begin : g_warp
    // A scoreboard-replayed warp waits until the registers of its instruction are written.
    // Bit 0 (x0 is never pending) stands for "FP instructions in flight" (FP CSR access).
    assign fpc_nz[gw]    = fpc_q[gw*FcW +: FcW] != {FcW{1'b0}};
    assign sb_wait[gw]   = sbw_q[gw] && ((sb_q[gw*32 +: 32] | {31'd0, fpc_nz[gw]}) &
                                         hzm_q[gw*32 +: 32]) != 32'd0;
  end
  endgenerate

  // Round-robin after the last pick (D-45: greedy-then-oldest measured slower).
  reg             pick_found;
  reg [WarpW-1:0] pick, cand;
  integer k;
  always @(*) begin
    pick_found = 1'b0;
    pick       = rr_q;
    for (k = 1; k <= NumWarps; k = k + 1) begin
      cand = rr_q + k[WarpW-1:0];
      if (!pick_found && ready[cand]) begin
        pick_found = 1'b1;
        pick       = cand;
      end
    end
  end

  // A W slot for the LLU (writeback buffer).
  wire bubble = run_q != 2'b00 && llu_need_slot && wb_old_q && !llu_bub_sent_q;
  wire issue  = run_q != 2'b00 && !bubble && pick_found;

  // Stage registers. Each stage: valid (v), bubble marker (bub), warp (w), pc, active lanes.
  reg              s_v, f_v, r_v, x_v, m_v, w_v;
  reg              s_bub, f_bub, r_bub, x_bub, m_bub, w_bub;
  reg [WarpW-1:0]  s_w, f_w, r_w, x_w, m_w, w_w;
  reg [ImemAw-1:0] f_pc, r_pc, x_pc, m_pc;
  /* verilator lint_off UNUSEDSIGNAL */   // used by the retire trace only
  reg [ImemAw-1:0] w_pc;
  /* verilator lint_on UNUSEDSIGNAL */
  reg [NL-1:0]     f_act, r_act, x_act, m_act, w_act;
  reg [31:0]       r_instr;
  /* verilator lint_off UNUSEDSIGNAL */   // X uses register and funct fields; R decodes the rest
  reg [31:0]       x_instr;
  /* verilator lint_on UNUSEDSIGNAL */

  // S registers only the picked warp (v6 timing); its issue PC and mask are read in this
  // cycle. They cannot change meanwhile: a warp is not picked while its selection is pending.
  wire [ImemAw-1:0] s_pc  = wpc_m[s_w];
  wire [NL-1:0]     s_act = wact_q[s_w*NL +: NL];
  assign imem_addr_o = s_pc;   // F: the fetch address

  // ---------------------------------------------------------------------------------------
  // R: operand select from the register file.
  // ---------------------------------------------------------------------------------------
  wire [NL*32-1:0] rs1_data, rs2_data;
  wire [NL-1:0]    rf_we;
  wire [WarpW+4:0] rf_waddr;
  wire [NL*32-1:0] rf_wdata;

  // Decode once, in R (v6): X gets the control bits from registers (d_*).
  wire        rd_b_imm;
  wire [1:0]  rd_a_sel;
  wire [31:0] rd_imm;
  wire        rd_illegal, rd_rd_we, rd_load, rd_store, rd_unsigned, rd_branch;
  wire        rd_jal, rd_jalr, rd_exit, rd_bar, rd_ecall, rd_ebreak, rd_mul, rd_div, rd_fence;
  wire        rd_use1, rd_use2, rd_use3, rd_csrfp;
  wire        rd_amo;
  wire [3:0]  rd_alu_op;
  wire [1:0]  rd_res_sel, rd_size;
  wire [11:0] rd_csr;
  wire        rd_fpl, rd_fpd, rd_fps, rd_fprm;
  wire [6:0]  rd_fpctrl;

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

  // Per-lane rounding mode (the instruction's, or frm for dynamic, funct3 = 7) and the
  // illegal-frm check (frm 5-7), computed in R for X (v6 timing).
  reg  [NL*3-1:0]  r_frm, r_lane_rm;
  reg  [LaneW-1:0] r_first_rm;
  reg              r_badrm;
  wire             r_dyn = r_instr[14:12] == 3'b111;
  integer rw, rl;
  always @(*) begin
    r_frm = {NL*3{1'b0}};
    for (rw = 0; rw < NumWarps; rw = rw + 1)
      if (r_w == rw[WarpW-1:0]) r_frm = frm_q[rw*NL*3 +: NL*3];
    r_badrm    = 1'b0;
    r_first_rm = {LaneW{1'b0}};
    for (rl = NL - 1; rl >= 0; rl = rl - 1) begin
      r_lane_rm[rl*3 +: 3] = r_dyn ? r_frm[rl*3 +: 3] : r_instr[14:12];
      if (rd_fprm && r_dyn && r_act[rl] && r_frm[rl*3 +: 3] > 3'd4) begin
        r_badrm    = 1'b1;
        r_first_rm = rl[LaneW-1:0];
      end
    end
  end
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
  // X: execute, with the control bits that R decoded.
  // ---------------------------------------------------------------------------------------
  reg         d_illegal, d_rd_we, d_load, d_store, d_unsigned, d_branch;
  reg         d_jal, d_jalr, d_exit, d_bar, d_ecall, d_ebreak, d_mul, d_div, d_fence;
  reg         d_use1, d_use2, d_use3, d_fpl, d_fpd, d_fps, d_csrfp, d_amo;
  reg  [6:0]  d_fpctrl;
  reg  [3:0]  d_alu_op;
  reg  [1:0]  d_res_sel, d_size;
  reg  [31:0] d_imm;
  reg  [11:0] d_csr;
  reg  [NL*3-1:0]  lane_rm;      // per-lane rounding mode (from R)
  reg              any_badrm;    // an active lane has dynamic rounding with frm 5-7 (from R)
  reg  [LaneW-1:0] first_rm;
  reg              x_pclast;     // the next PC (pc + 4) is outside IMEM (from R)

  wire [31:0] x_pc32 = {{(30-ImemAw){1'b0}}, x_pc, 2'b00};
  wire [31:0] pc_imm = x_pc32 + d_imm;   // one branch/jal target adder for the warp

  wire [WarpW-1:0] x_lw = x_w & (HW[WarpW-1:0] - 1'b1);   // warp in its block (v6)
  reg [31:0] csr_uni;                    // uniform CSR values: one mux for the warp
  always @(*) begin
    case (d_csr)
      CSR_BID:  csr_uni = bid_m[x_w[WarpW-1]];
      CSR_BDIM: csr_uni = bdim_q;
      CSR_GDIM: csr_uni = gdim_q;
      CSR_ARGP: csr_uni = argp_q;
      CSR_WARP: csr_uni = {{(32-WarpW){1'b0}}, x_lw};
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
  wire [NL-1:0]    lane_fpnv;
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

    wire [31:0] tid  = x_lw * NL + gl;                               // in the block
    wire [31:0] slot = CoreId * NumWarps * NL + x_w * NL + gl;      // stack: unique per half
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
    // Shared memory: bit 14 selects the half's 16 KB (v6).
    assign lane_phys[gl*26 +: 26] = in_local ? (LOCAL_PHYS | {6'd0, lmap}) :
                                    in_shared ? {agen[25:15], x_w[WarpW-1], agen[13:0]} :
                                    agen[25:0];
    assign lane_shm[gl] = in_shared;
    // An AMO is legal on shared memory only (D-15).
    assign lane_acc[gl] = d_amo ? !in_shared : !(in_global || in_local || in_shared);
    assign lane_mis[gl] = (d_size == 2'd1 && agen[0]) || (d_size == 2'd2 && agen[1:0] != 2'b00);
  end
  endgenerate

  wire [NL-1:0] lane_mf = x_act & (lane_mis | lane_acc);   // memory fault per lane
  wire          any_mf  = lane_mf != {NL{1'b0}};
  wire          is_mem  = d_load || d_store || d_amo;
  wire          d_ld    = d_load || d_amo;       // holds an LSU slot and writes rd later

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

  wire [NL-1:0] lane_ff = lane_fmis | lane_facc;   // fetch fault of the next PC per lane
  wire          any_ff  = lane_ff != {NL{1'b0}};

  // Call depth from the return-address-stack hints: x1 and x5 are link registers.
  wire       rd_link  = x_instr[11:7] == 5'd1 || x_instr[11:7] == 5'd5;
  wire       rs1_link = x_instr[19:15] == 5'd1 || x_instr[19:15] == 5'd5;
  wire       rd_rs1   = x_instr[11:7] == x_instr[19:15];
  wire [1:0] dd = d_jal  ? (rd_link ? 2'b01 : 2'b00) :
                  d_jalr ? ((rd_link && rs1_link) ? (rd_rs1 ? 2'b01 : 2'b00) :
                            rd_link ? 2'b01 : rs1_link ? 2'b11 : 2'b00) : 2'b00;

  // Faults (v6): X registers the per-lane flags; M finds the cause and the reporting lane
  // (section "M fault"). The long-instruction starts use short forms of the check.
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

  wire x_halt    = halt_q[x_w[WarpW-1]];           // its half faulted
  wire x_ok      = x_v && !x_halt && !x_haz;       // the operands are current
  // Any fault, for formal (the short forms below must equal it) and the probe counters.
  /* verilator lint_off UNUSEDSIGNAL */
  wire x_go      = x_ok && !(d_illegal || any_badrm || d_ecall || d_ebreak ||
                             (is_mem && any_mf) || (!d_exit && any_ff));
  /* verilator lint_on UNUSEDSIGNAL */
  wire x_mem     = is_mem || d_fence;              // it goes to the LSU
  // Long instructions start from short fault checks (v6 timing). FP and divide instructions
  // can only be illegal (also a bad rounding mode) or end IMEM (pc + 4): registered terms.
  // A memory instruction adds its address faults. Formal checks the short forms.
  wire x_sfault  = d_illegal || any_badrm || x_pclast;
  wire x_mfault  = x_sfault || (is_mem && any_mf);
  wire x_lgo     = x_ok && !x_mfault;              // a memory instruction may start
  wire x_sgo     = x_ok && !x_sfault;              // an FP or divide instruction may start
  // A memory instruction goes into the skid buffer (v6: always; D-37), a one-entry register in
  // front of the LSU: its registers load without the fault check when it is free or empties
  // in this cycle; the valid bit waits for the check. The skid buffer starts the LSU from
  // registers as soon as the front end is ready. With the skid buffer full the instruction is
  // replayed. A divide enters the divider slot when it is free. Else it is replayed.
  reg  sk_v_q, sk_load_q;
  reg  div_busy_q;                                 // a divide runs or waits for writeback
  wire d_dv      = d_div || d_fpd;                 // divider slot: RV32M divide, fdiv, fsqrt
  wire fpu_rdy;
  wire lsu_rdy, lsu_rdy_ld;
  wire sk_go     = sk_v_q && (sk_load_q ? lsu_rdy_ld : lsu_rdy);   // the LSU takes it now
  wire sk_free   = !sk_v_q || sk_go;
  wire sk_lat    = x_v && x_mem && sk_free;
  wire x_park    = x_lgo && x_mem && sk_free;
  wire div_start = x_sgo && d_dv && !div_busy_q;
  wire fpu_go    = x_sgo && d_fpl && fpu_rdy;
  wire fp_issue  = fpu_go || (div_start && d_fpd);  // FP instructions in flight per warp
  wire x_replay  = (x_v && !x_halt && x_haz) || (x_ok && x_mem && !sk_free) ||
                   (x_ok && d_dv && div_busy_q) || (x_ok && d_fpl && !fpu_rdy);
  // A load, divide or FP long instruction that starts (or parks) sets the pending bit of its
  // rd, in M (m_sb).
  wire x_sb_set  = d_rd_we && x_instr[11:7] != 5'd0 &&
                   ((d_ld && x_park) || div_start || fpu_go);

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
  reg                 m_sb;           // set the scoreboard bit of m_rd (x_sb_set)
  reg                 w_flt;          // the W instruction faulted: it does not retire

  // M fault: from the X flags, the cause and the lowest reporting lane. The first fault wins
  // (halt_q); a faulting instruction goes on to W but does not retire.
  reg                 m_fv;           // the X checks are valid (x_ok)
  reg                 m_ill, m_brm, m_ecall, m_ebreak, m_mem, m_load;
  reg [NL-1:0]        m_lmf, m_lmis, m_lff, m_lfmis;
  reg [LaneW-1:0]     m_frm;
  wire [LaneW-1:0]    m_fact = lowest(m_act), m_fmf = lowest(m_lmf), m_fff = lowest(m_lff);
  wire                m_anymf = m_mem && m_lmf != {NL{1'b0}};
  wire                m_anyff = !m_exit && m_lff != {NL{1'b0}};
  reg                 m_fault;
  reg [4:0]           m_cause;
  always @(*) begin
    m_fault = 1'b1;
    m_cause = CAUSE_ILLEGAL;
    if (m_ill || m_brm)  m_cause = CAUSE_ILLEGAL;
    else if (m_ecall)    m_cause = CAUSE_ECALL;
    else if (m_ebreak)   m_cause = CAUSE_BREAKPOINT;
    else if (m_anymf)    m_cause = m_load ? (m_lmis[m_fmf] ? CAUSE_LOAD_MISALIGNED
                                                           : CAUSE_LOAD_ACCESS)
                                          : (m_lmis[m_fmf] ? CAUSE_STORE_MISALIGNED
                                                           : CAUSE_STORE_ACCESS);
    else if (m_anyff)    m_cause = m_lfmis[m_fff] ? CAUSE_FETCH_MISALIGNED : CAUSE_FETCH_ACCESS;
    else                 m_fault = 1'b0;
  end
  wire [LaneW-1:0]    m_flane = (m_ill || m_ecall || m_ebreak) ? m_fact : m_brm ? m_frm :
                                m_anymf ? m_fmf : m_anyff ? m_fff : m_fact;
  // Bit 0: an FP CSR access waits for the warp's FP instructions (see sb_wait).
  wire [31:0]         x_hzm = ((({31'd0, d_use1} << x_instr[19:15]) |
                                ({31'd0, d_use2} << x_instr[24:20]) |
                                ({31'd0, d_use3} << x_instr[31:27]) |
                                ({31'd0, d_rd_we} << x_instr[11:7])) & 32'hFFFF_FFFE) |
                              {31'd0, d_csrfp};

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
  wire w_retire   = w_v && !w_rep && !w_flt;               // every instruction commits in W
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

  wire             lsu_idle, lsu_cv, lsu_cwe;
  wire [WarpW-1:0] lsu_cw;
  wire [4:0]       lsu_crd;
  wire [NL-1:0]    lsu_cact;
  wire [NL*32-1:0] lsu_cdata;
  wire             take_div, take_lsu, take_fpu;

  mgpu_lsu #(.NumLanes(NL), .WarpW(WarpW), .Slots(LsuSlots), .L1Lines(L1Lines),
             .ShWords(2 * ShWords)) u_lsu (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .lat_i       (sk_go),
    .go_i        (sk_go),
    .load_i      (sk_load_q),
    .store_i     (sk_store_q),
    .amo_i       (sk_amo_q),
    .aop_i       (sk_aop_q),
    .size_i      (sk_size_q),
    .uns_i       (sk_uns_q),
    .act_i       (sk_act_q),
    .addr_i      (sk_addr_q),
    .shm_i       (sk_shm_q),
    .sdata_i     (sk_sdata_q),
    .w_i         (sk_w_q),
    .rd_i        (sk_rd_q),
    .we_i        (sk_we_q),
    .inval_i     (start_i && bid_i == 32'd0),   // the first block of a launch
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

  // Divider slot (v6, D-55): one mgpu_divsq for RV32M divides, fdiv.s and fsqrt.s. A start
  // holds the operands of all lanes in two rotating registers: lane 0 is at the bottom. Each
  // step runs the bottom lane through the unit (an inactive lane takes one cycle), shifts its
  // result in at the top of dv_a_q and rotates the other registers. After NL steps dv_a_q
  // holds the results in lane order. The slot is then ready; the results hold until the
  // writeback buffer takes them.
  reg              div_rdy_q;
  reg [WarpW-1:0]  dv_w_q;
  reg [NL-1:0]     dv_act_q;
  reg [4:0]        dv_rd_q;
  reg              dv_we_q, dv_fp_q;
  reg [NL*32-1:0]  dv_a_q, dv_b_q;   // lane operands; dv_a_q then the results
  reg [NL*3-1:0]   dv_rm_q;
  reg [NL*5-1:0]   dv_fl_q;          // flags of each lane
  reg [NL-1:0]     dv_m_q;           // active-lane mask, rotated with the operands
  reg [LaneW:0]    dv_n_q;           // steps left
  reg              dv_run_q;         // the bottom lane is in the unit
  reg [1:0]        dv_op_q, dv_mode_q;
  wire [1:0]       dv_mode = !d_fpd ? 2'd0 : (x_instr[31:27] == 5'b01011) ? 2'd2 : 2'd1;
  wire             dv_step = dv_n_q != {(LaneW+1){1'b0}} && !dv_run_q;
  wire             dv_done;
  wire [31:0]      dv_y;
  wire [4:0]       dv_fl;
  /* verilator lint_off UNUSEDSIGNAL */
  wire             dv_busy;
  /* verilator lint_on UNUSEDSIGNAL */
  mgpu_divsq #(.HasFp(HasF)) u_div (
    .clk_i   (clk_i),
    .rst_ni  (rst_ni),
    .start_i (dv_step && dv_m_q[0]),
    .a_i     (dv_a_q[31:0]),
    .b_i     (dv_b_q[31:0]),
    .op_i    (dv_op_q),
    .fp_i    (dv_mode_q),
    .rm_i    (dv_rm_q[2:0]),
    .done_o  (dv_done),
    .busy_o  (dv_busy),
    .y_o     (dv_y),
    .fl_o    (dv_fl)
  );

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
  // Commit: W retire. One warp per cycle: update its lane PCs, depths and live bits, then
  // select its next issue PC and mask.
  // ---------------------------------------------------------------------------------------
  localparam integer KeyW = 4 + ImemAw;

  // Cycle 1, commit (W retire): write the lane PCs, depths and live bits.
  // Lane PCs and call depths of all warps in block RAM (v6): the commit reads the row of the
  // M warp (data in W) and writes the row of the W warp. A block start marks its warps fresh
  // (every lane at the entry, depth 0) instead of writing their rows. The same warp cannot
  // commit in two cycles in a row, so the row read in M is current.
  wire [NL*(ImemAw+4)-1:0] lrow;
  wire [NL*ImemAw-1:0]     new_pc_w;
  wire [NL*4-1:0]          new_dep_w;
  ram_sdp #(.Width(NL*(ImemAw+4)), .Depth(NumWarps)) u_lane (
    .clk_i (clk_i), .we_i (w_retire), .waddr_i (w_w), .wdata_i ({new_dep_w, new_pc_w}),
    .raddr_i (m_w), .rdata_o (lrow)
  );
  wire [NL*ImemAw-1:0] old_pc   = fresh_q[w_w] ? {NL{entry_q}} : lrow[NL*ImemAw-1:0];
  wire [NL*4-1:0]      old_dep  = fresh_q[w_w] ? {NL*4{1'b0}} : lrow[NL*ImemAw +: NL*4];
  wire [NL-1:0]        old_live = live_q[w_w*NL +: NL];
  reg  [NL*ImemAw-1:0] new_pc;
  reg  [NL*4-1:0]      new_dep;
  reg  [NL-1:0]        new_live;
  reg  [3:0]           dep;
  integer cl;
  always @(*) begin
    for (cl = 0; cl < NL; cl = cl + 1) begin
      new_pc[cl*ImemAw +: ImemAw] = w_act[cl] ? w_npcs[cl*ImemAw +: ImemAw]
                                              : old_pc[cl*ImemAw +: ImemAw];
      dep = old_dep[cl*4 +: 4];
      if (w_act[cl] && w_dd == 2'b01 && dep != 4'd15) dep = dep + 4'd1;
      if (w_act[cl] && w_dd == 2'b11 && dep != 4'd0)  dep = dep - 4'd1;
      new_dep[cl*4 +: 4] = dep;
      new_live[cl] = old_live[cl] && !(w_exit && w_act[cl]);
    end
  end
  assign new_pc_w  = new_pc;
  assign new_dep_w = new_dep;
  // Barrier (v6, D-59): a lane that retires `bar` waits (it leaves the selection) until all
  // live lanes of its warp have; then the warp is at the barrier and its lanes are free again.
  wire [NL-1:0] park_new = (park_q[w_w*NL +: NL] | (w_bar ? w_act : {NL{1'b0}})) & new_live;
  wire          at_bar   = park_new != {NL{1'b0}} && (new_live & ~park_new) == {NL{1'b0}};

  // Cycle 2, select: from the lane state that the commit registered (v6: a copy for this
  // stage, no warp multiplexer), choose the warp's next issue PC and mask. The split keeps
  // the min-key tree off the writeback path (v2 critical path). A warp is not ready while
  // its selection is pending (sel_pend_q).
  reg                  sel_v_q;
  reg [WarpW-1:0]      sel_w_q;
  reg [NL*ImemAw-1:0]  cur_pc;
  reg [NL*4-1:0]       cur_dep;
  reg [NL-1:0]         cur_live;       // the lanes that may issue: live and not waiting

  reg [NL*KeyW-1:0] keys;
  integer kl;
  always @(*) begin
    for (kl = 0; kl < NL; kl = kl + 1)
      keys[kl*KeyW +: KeyW] = {~cur_dep[kl*4 +: 4], cur_pc[kl*ImemAw +: ImemAw]};
  end
  /* verilator lint_off UNUSEDSIGNAL */
  wire [KeyW-1:0] min_key;   // the depth bits only order the selection
  wire            any_elig;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [NL-1:0]   issue_mask;
  // The selected warp is ready in the next cycle unless it waits (registers set at its commit).
  wire sel_ready = sel_v_q && issue_mask != {NL{1'b0}} && !wait_q[sel_w_q] &&
                   !waitd_q[sel_w_q] && !waitf_q[sel_w_q] && !bar_q[sel_w_q] &&
                   !sb_wait[sel_w_q] && !halt_q[sel_w_q[WarpW-1]];
  mgpu_minkey #(.N(NL), .KeyW(KeyW)) u_minkey (
    .keys_i (keys),
    .elig_i (cur_live),
    .min_o  (min_key),
    .any_o  (any_elig),
    .mask_o (issue_mask)
  );

  // ---------------------------------------------------------------------------------------
  // Sequential logic
  // ---------------------------------------------------------------------------------------
  wire pipe_empty = !(s_v || f_v || r_v || x_v || m_v || w_v ||
                      s_bub || f_bub || r_bub || x_bub || m_bub || w_bub);
  // Barrier release: every warp with live threads waits at a barrier.
  reg [NumWarps-1:0] wlive;
  integer bw;
  always @(*)
    for (bw = 0; bw < NumWarps; bw = bw + 1) wlive[bw] = |live_q[bw*NL +: NL];
  // Per half (v6): every warp of the half with live threads waits.
  reg [NumWarps-1:0] bar_rel;
  integer bh;
  always @(*)
    for (bh = 0; bh < NumWarps; bh = bh + 1)
      bar_rel[bh] = (bar_q[(bh/HW)*HW +: HW] != {HW{1'b0}}) &&
                    ((bar_q[(bh/HW)*HW +: HW] | ~wlive[(bh/HW)*HW +: HW]) == {HW{1'b1}});

  // A half ends its block when its warps have no live thread and nothing in flight or
  // pending (instruction, selection, register result, FP instruction).
  wire       core_empty = lsu_idle && fpu_idle && !sk_v_q && !div_busy_q && !wb_v_q &&
                          pipe_empty && !sel_v_q;
  reg  [1:0] hdone;
  integer hh, hw2;
  always @(*)
    for (hh = 0; hh < 2; hh = hh + 1) begin
      hdone[hh] = run_q[hh] && !halt_q[hh];
      for (hw2 = hh * HW; hw2 < hh * HW + HW; hw2 = hw2 + 1)
        if (wlive[hw2] || infl_q[hw2] || sel_pend_q[hw2] || fpc_nz[hw2] ||
            sb_q[hw2*32 +: 32] != 32'd0)
          hdone[hh] = 1'b0;
    end
  assign idle_o = run_q == 2'b00 && core_empty;

  // Ready bits of the next cycle (S, above). The warp of this cycle's writeback stops waiting
  // for registers when no register it waits for stays pending (one copy for that warp).
  wire [31:0] wb_sbrow = sb_q[wb_w_q*32 +: 32] & ~(wb_we_q ? (32'd1 << wb_rd_q) : 32'd0);
  wire        wb_fpcnz = fpc_q[wb_w_q*FcW +: FcW] != {{(FcW-1){1'b0}}, wb_fp_q};
  wire        wb_sbok  = ((wb_sbrow | {31'd0, wb_fpcnz}) & hzm_q[wb_w_q*32 +: 32]) == 32'd0;
  genvar gr2;
  generate
  for (gr2 = 0; gr2 < NumWarps; gr2 = gr2 + 1) begin : g_ready
    // Readiness in the next cycle: the waits that end in this cycle (skid buffer, divider or
    // FPU queue free, barrier release, register written back) already count.
    assign ready_c[gr2] = (|wact_q[gr2*NL +: NL]) && !infl_q[gr2] && !sel_pend_q[gr2] &&
                          !(wait_q[gr2] && !sk_free) && !(waitd_q[gr2] && div_busy_q) &&
                          !(waitf_q[gr2] && !fpu_rdy) && !(bar_q[gr2] && !bar_rel[gr2]) &&
                          !sb_wait_nx[gr2] && !halt_q[gr2 / HW];
    assign sb_wait_nx[gr2] = sb_wait[gr2] && !(llu_commit && wb_w_q == gr2[WarpW-1:0] && wb_sbok);
  end
  endgenerate
  // Ready bits of the next cycle (S, above).
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) ready <= {NumWarps{1'b0}};
    else         ready <= (ready_c & ~({{(NumWarps-1){1'b0}}, issue} << pick)) |
                         ({{(NumWarps-1){1'b0}}, sel_ready} << sel_w_q);

  assign halt_o = halt_q != 2'b00;

  integer w, l;
  // The half whose fault is reported: the faulted one, or the lower block number of two.
  wire fh = halt_q == 2'b10 || (halt_q == 2'b11 && bid_m[1] < bid_m[0]);
  wire [31:0] start_h = {31'd0, bid_i[0]};   // the half of the block that starts
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      run_q <= 2'b00; halt_q <= 2'b00; done_o <= 2'b00; fault_o <= 1'b0;
      live_q <= {NumWarps*NL{1'b0}}; infl_q <= {NumWarps{1'b0}}; wait_q <= {NumWarps{1'b0}};
      waitd_q <= {NumWarps{1'b0}}; waitf_q <= {NumWarps{1'b0}}; fpc_q <= {NumWarps*FcW{1'b0}};
      llu_bub_sent_q <= 1'b0; wb_old_q <= 1'b0; ev_replay_q <= 1'b0; wb_v_q <= 1'b0;
      sk_v_q <= 1'b0; m_sb <= 1'b0; bar_q <= {NumWarps{1'b0}};
      div_busy_q <= 1'b0; div_rdy_q <= 1'b0;
      sb_q <= {NumWarps*32{1'b0}}; sbw_q <= {NumWarps{1'b0}};
      dv_n_q <= {(LaneW+1){1'b0}}; dv_run_q <= 1'b0;
      x_haz <= 1'b0;
      s_v <= 1'b0; f_v <= 1'b0; r_v <= 1'b0; x_v <= 1'b0; m_v <= 1'b0; w_v <= 1'b0;
      s_bub <= 1'b0; f_bub <= 1'b0; r_bub <= 1'b0; x_bub <= 1'b0; m_bub <= 1'b0; w_bub <= 1'b0;
      rr_q <= {WarpW{1'b0}};
      sel_v_q <= 1'b0;
    end else begin
      done_o  <= 2'b00;
      fault_o <= 1'b0;

      // Block start (in half bid_i[0]) and end (hdone). After a fault the core drains, then
      // reports it and stops both halves.
      if (start_i) begin
        for (w = 0; w < NumWarps; w = w + 1)
          if (w / HW == start_h) begin
            wpc_m[w] <= entry_i;
            for (l = 0; l < NL; l = l + 1) begin
              live_q[w*NL + l] <= ((w % HW) * NL + l) < bdim_i;
              wact_q[w*NL + l] <= ((w % HW) * NL + l) < bdim_i;
              park_q[w*NL + l] <= 1'b0;
            end
            bar_q[w]   <= 1'b0;
            sbw_q[w]   <= 1'b0;
            fresh_q[w] <= 1'b1;
          end
        argp_q <= argp_i; bdim_q <= bdim_i; gdim_q <= gdim_i; entry_q <= entry_i;
        bid_m[bid_i[0]] <= bid_i;
        run_q[bid_i[0]] <= 1'b1;
        if (run_q == 2'b00) begin   // the first block of a launch
          halt_q <= 2'b00;
          rr_q   <= {WarpW{1'b1}};
        end
      end
      for (w = 0; w < 2; w = w + 1)
        if (hdone[w]) begin
          run_q[w]  <= 1'b0;
          done_o[w] <= 1'b1;
        end
      // After a fault: when no half still runs without a fault and the core is empty, report
      // the fault of the lower block number (the ISA simulator runs the blocks in order).
      if (halt_q != 2'b00 && (run_q & ~halt_q) == 2'b00 && run_q != 2'b00 && core_empty) begin
        run_q         <= 2'b00;
        infl_q        <= {NumWarps{1'b0}};
        fault_o       <= 1'b1;
        fault_cause_o <= f_cause_m[fh];
        fault_pc_o    <= f_pc_m[fh];
        fault_slot_o  <= f_slot_m[fh];
        fault_bid_o   <= bid_m[fh];
      end

      // S
      s_v   <= issue;
      s_bub <= bubble;
      if (bubble) llu_bub_sent_q <= 1'b1;
      if (issue) begin
        rr_q         <= pick;
        infl_q[pick] <= 1'b1;
        s_w          <= pick;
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
      d_illegal <= rd_illegal; d_rd_we <= rd_rd_we; d_load <= rd_load; d_store <= rd_store;
      d_unsigned <= rd_unsigned; d_branch <= rd_branch; d_jal <= rd_jal; d_jalr <= rd_jalr;
      d_exit <= rd_exit; d_bar <= rd_bar; d_ecall <= rd_ecall; d_ebreak <= rd_ebreak;
      d_mul <= rd_mul; d_div <= rd_div; d_fence <= rd_fence; d_use1 <= rd_use1;
      d_use2 <= rd_use2; d_use3 <= rd_use3; d_fpl <= rd_fpl; d_fpd <= rd_fpd; d_fps <= rd_fps;
      d_csrfp <= rd_csrfp; d_amo <= rd_amo; d_fpctrl <= rd_fpctrl;
      d_alu_op <= rd_alu_op; d_res_sel <= rd_res_sel; d_size <= rd_size; d_imm <= rd_imm;
      d_csr <= rd_csr;
      lane_rm <= r_lane_rm; any_badrm <= r_badrm; first_rm <= r_first_rm;
      x_pclast <= r_pc == {ImemAw{1'b1}};
      x_haz   <= r_v && r_haz;
      x_opa <= r_opa; x_opb <= r_opb; x_opc <= rs3_data;
      // X
      m_v <= x_v && !x_halt; m_bub <= x_bub; m_w <= x_w; m_pc <= x_pc; m_act <= x_act;
      m_res <= lane_res; m_npcs <= lane_npc; m_dd <= dd; m_rd <= x_instr[11:7];
      m_we <= d_rd_we; m_exit <= d_exit; m_mul <= d_mul; m_long <= d_ld || d_dv || d_fpl;
      m_rep <= x_replay; m_bar <= d_bar; m_haz <= x_haz; m_dv <= d_dv; m_hzm <= x_hzm;
      m_fq <= d_fpl; m_fps <= d_fps; m_fpnv <= lane_fpnv; m_csrw <= d_csrfp; m_csrv <= lane_csrw;
      m_sb <= x_sb_set;
      m_fv <= x_ok; m_ill <= d_illegal; m_brm <= any_badrm; m_ecall <= d_ecall;
      m_ebreak <= d_ebreak; m_mem <= is_mem; m_load <= d_load; m_frm <= first_rm;
      m_lmf <= lane_mf; m_lmis <= lane_mis; m_lff <= lane_ff; m_lfmis <= lane_fmis;
      // M
      w_flt <= m_fv && m_fault;
      if (m_fv && m_fault && !halt_q[m_w[WarpW-1]]) begin   // the first fault of the half
        halt_q[m_w[WarpW-1]]    <= 1'b1;
        f_cause_m[m_w[WarpW-1]] <= m_cause;
        f_pc_m[m_w[WarpW-1]]    <= {{(30-ImemAw){1'b0}}, m_pc, 2'b00};
        f_slot_m[m_w[WarpW-1]]  <= {{(8-WarpW-LaneW){1'b0}}, m_w & (HW[WarpW-1:0] - 1'b1), m_flane};
      end
      w_v <= m_v; w_bub <= m_bub; w_w <= m_w; w_pc <= m_pc; w_act <= m_act; w_npcs <= m_npcs;
      w_dd <= m_dd;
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
      sel_v_q <= w_retire;
      if (w_retire) begin
        fresh_q[w_w]             <= 1'b0;
        live_q[w_w*NL +: NL]     <= new_live;
        sel_pend_q[w_w]          <= 1'b1;
        sel_w_q                  <= w_w;
        cur_pc <= new_pc; cur_dep <= new_dep;
        cur_live <= at_bar ? new_live : new_live & ~park_new;
        park_q[w_w*NL +: NL] <= at_bar ? {NL{1'b0}} : park_new;
        if (at_bar) bar_q[w_w] <= 1'b1;
      end
      // Select (cycle 2): next issue PC and mask.
      if (sel_v_q) begin
        wpc_m[sel_w_q]               <= min_key[ImemAw-1:0];
        wact_q[sel_w_q*NL +: NL]     <= issue_mask;
        sel_pend_q[sel_w_q]          <= 1'b0;
      end
      // A warp replayed for a busy LSU or divider waits until the skid buffer or the divider
      // is free. A warp replayed by the scoreboard waits until the registers that its
      // instruction uses are written (sb_wait).
      if (sk_free) wait_q <= {NumWarps{1'b0}};   // about when the skid frees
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

      // Scoreboard: set by a long instruction in M, cleared by its writeback.
      if (llu_commit && wb_we_q && wb_rd_q != 5'd0) sb_q[wb_w_q*32 + wb_rd_q] <= 1'b0;
      if (m_sb) sb_q[m_w*32 + m_rd] <= 1'b1;

      // Barrier: a warp whose live lanes all retired `bar` waits (commit, at_bar). When every
      // warp with live threads waits, all warps continue. (A warp that waits cannot retire
      // in that cycle.)
      for (w = 0; w < NumWarps; w = w + 1)   // per bit: a set by the commit stays
        if (bar_rel[w]) bar_q[w] <= 1'b0;

      // Skid buffer: the registers load without the fault check; the valid bit waits for it.
      if (sk_lat) begin
        sk_w_q <= x_w; sk_act_q <= x_act; sk_rd_q <= x_instr[11:7]; sk_we_q <= d_rd_we;
        sk_load_q <= d_ld; sk_store_q <= d_store; sk_uns_q <= d_unsigned; sk_size_q <= d_size;
        sk_amo_q <= d_amo; sk_aop_q <= x_instr[31:27];
        sk_addr_q <= lane_phys; sk_shm_q <= lane_shm; sk_sdata_q <= x_opb;
      end
      if (x_park) sk_v_q <= 1'b1;
      else if (sk_go) sk_v_q <= 1'b0;

      // Divider slot.
      if (div_start) begin
        div_busy_q <= 1'b1;
        dv_w_q <= x_w; dv_act_q <= x_act; dv_rd_q <= x_instr[11:7]; dv_we_q <= d_rd_we;
        dv_fp_q <= d_fpd; dv_op_q <= x_instr[13:12]; dv_mode_q <= HasF != 0 ? dv_mode : 2'd0;
        dv_a_q <= x_opa; dv_b_q <= x_opb; dv_rm_q <= lane_rm; dv_m_q <= x_act;
        dv_n_q <= NL[LaneW:0];
      end else if ((dv_step && !dv_m_q[0]) || dv_done) begin   // one lane step
        dv_a_q  <= {dv_done ? dv_y : dv_a_q[31:0], dv_a_q[NL*32-1:32]};
        dv_fl_q <= {dv_done ? dv_fl : 5'd0, dv_fl_q[NL*5-1:5]};
        dv_b_q  <= dv_b_q >> 32;
        dv_rm_q <= dv_rm_q >> 3;
        dv_m_q  <= dv_m_q >> 1;
        dv_n_q  <= dv_n_q - 1'b1;
      end
      if (dv_step && dv_m_q[0]) dv_run_q <= 1'b1;
      else if (dv_done)         dv_run_q <= 1'b0;
      if (div_busy_q && !div_rdy_q && dv_n_q == {(LaneW+1){1'b0}} && !dv_run_q)
        div_rdy_q <= 1'b1;
      if (take_div) begin
        div_rdy_q  <= 1'b0;
        div_busy_q <= 1'b0;
      end

      // Writeback buffer.
      if (llu_commit) wb_v_q <= 1'b0;
      if (take_div) begin
        wb_v_q <= 1'b1; wb_w_q <= dv_w_q; wb_act_q <= dv_act_q; wb_rd_q <= dv_rd_q;
        wb_we_q <= dv_we_q; wb_res_q <= dv_a_q; wb_fp_q <= dv_fp_q; wb_fl_q <= dv_fl_q;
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
        if (start_i && w / HW == start_h) begin   // a block starts in this half
          ffl_q[w*NL*5 +: NL*5] <= {NL*5{1'b0}};
          frm_q[w*NL*3 +: NL*3] <= {NL*3{1'b0}};
        end else begin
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
  wire no_issue  = run_q != 2'b00 && !issue && !bubble;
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
    if (x_v && !x_halt && x_haz) begin
      pr_haz = pr_haz + 1;
      if (d_fpl) pr_hazfp = pr_hazfp + 1;
      if (d_load || d_store) pr_hazld = pr_hazld + 1;
    end
    if (x_go && x_mem && sk_v_q) pr_skid = pr_skid + 1;
    if (x_go && d_dv && div_busy_q) pr_div = pr_div + 1;
    if (x_go && d_fpl && !fpu_rdy) pr_fpu = pr_fpu + 1;
    if (done_o != 2'b00 && HasF != 0)
      $display("FPUPROBE starve=%0d back=%0d busy=%0d", g_fpu.u_fpu.pr_starve,
               g_fpu.u_fpu.pr_back, g_fpu.u_fpu.pr_busy);
    if (done_o != 2'b00) begin
      $write("PROBE haz=%0d (fp %0d, mem %0d) skid=%0d div=%0d fpu=%0d ",
             pr_haz, pr_hazfp, pr_hazld, pr_skid, pr_div, pr_fpu);
      $display("skfe=%0d skslot=%0d wbwait=%0d lsucv_wait=%0d", pr_skfe, pr_skslot, pr_wbv, pr_lcv);
    end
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
      // its selection is pending, and then it is not ready).
      for (fw = 0; fw < NumWarps; fw = fw + 1)
        if (!sel_pend_q[fw]) assert ((wact_q[fw*NL +: NL] & ~live_q[fw*NL +: NL]) == {NL{1'b0}});
      for (fw = 0; fw < NumWarps; fw = fw + 1) begin
        fcnt = (s_v && s_w == fw) + (f_v && f_w == fw) + (r_v && r_w == fw) +
               (x_v && x_w == fw) + (m_v && m_w == fw) + (w_v && w_w == fw);
        assert (fcnt <= 1);
        if (fcnt != 0) assert (infl_q[fw]);
        // v3: a warp that waits at a barrier has no instruction in flight.
        if (bar_q[fw]) assert (!infl_q[fw]);
        // v6: only live lanes wait for their warp, and a warp at the barrier has none waiting.
        assert ((park_q[fw*NL +: NL] & ~live_q[fw*NL +: NL]) == {NL{1'b0}});
        if (bar_q[fw]) assert (park_q[fw*NL +: NL] == {NL{1'b0}});
      end
      // The short starts equal the general ones (v6: from registered fault terms).
      assert (x_park == (x_go && x_mem && sk_free));
      assert (div_start == (x_go && d_dv && !div_busy_q));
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
  wire [31:0]     tr_lw   = {{(32-WarpW){1'b0}}, w_w & (HW[WarpW-1:0] - 1'b1)};     // in the block
  wire [31:0]     tr_wblw = {{(32-WarpW){1'b0}}, wb_w_q & (HW[WarpW-1:0] - 1'b1)};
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
                    bid_m[w_w[WarpW-1]], tr_lw * NL + t,
                    {{(30-ImemAw){1'b0}}, w_pc, 2'b00},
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
                  bid_m[wb_w_q[WarpW-1]], tr_wblw * NL + t,
                  tr_pc[wb_w_q*32 + wb_rd_q], wb_rd_q,
                  wb_res_q[t*32 +: 32], 32'd0, 0, 32'd0, tr_seq[wb_w_q*32 + wb_rd_q]);
    end
  end
`endif
endmodule
`default_nettype wire
