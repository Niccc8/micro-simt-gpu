`default_nettype none
// mgpu_core - v1 pipelined, multithreaded SIMT core (docs/v1.md).
//
// Purpose:     Runs one block of up to NumWarps x NumLanes threads. The warps share a 7-stage
//              pipeline: S schedule, F fetch, D decode, R register read, X execute, M multiply,
//              W writeback. A warp has at most one instruction in the pipeline (D-10), so there
//              are no data or control hazards and no forwarding.
//              Loads, stores and divides go to the long-latency unit (LLU) at X. The LLU writes
//              its result in a W slot that it reserves by asking S for a bubble.
// Ports:       start_i starts a block with bid_i. done_o or fault_o pulses when the block ends.
//              imem_*: fetch port, 1-cycle read latency.
//              mem_*: 16-byte line requests, valid/grant, then one rvalid per request.
//              ev_*: one-cycle events for the performance counters.
// Latency:     Issue to writeback: 7 cycles. A warp can issue again on the cycle after its W.
//              Loads/stores: the LLU accesses SDRAM once per active lane (no cache in v1).
//              Divide: 34 cycles in the LLU.
// Assumptions: NumWarps and NumLanes are powers of two, NumWarps >= 2.
//              v1 has one PC per warp: a branch that splits the active lanes is a fault.
//              IMEM holds 2^ImemAw words (11 = 8 KB on the board).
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
  output wire                   ev_replay_o     // an instruction was replayed (LLU busy)
);
  `include "mgpu_defs.vh"

  localparam integer WarpW      = $clog2(NumWarps);
  localparam integer LaneW      = $clog2(NumLanes);
  localparam integer LocalBytes = NumWarps * NumLanes * StackBytes;
  localparam integer NL         = NumLanes;

  // ---------------------------------------------------------------------------------------
  // Warp state
  // ---------------------------------------------------------------------------------------
  reg                         run_q;       // a block is running
  reg                         halt_q;      // a fault was seen: issue stops, then drain
  reg [NumWarps*NL-1:0]       live_q;
  reg [NumWarps*ImemAw-1:0]   pc_q;
  reg [NumWarps-1:0]          infl_q;      // warp has an instruction in the pipeline or LLU
  reg [NumWarps-1:0]          wait_q;      // warp was replayed; waits until the LLU is free
  reg [WarpW-1:0]             rr_q;
  reg [31:0]                  argp_q, bid_q, bdim_q, gdim_q;
  reg [4:0]                   f_cause_q;
  reg [31:0]                  f_pc_q;
  reg [7:0]                   f_slot_q;

  wire llu_idle, llu_need_slot;
  reg  llu_bub_sent_q;

  // ---------------------------------------------------------------------------------------
  // S: schedule. Round-robin over ready warps; the pick is registered (D-09).
  // ---------------------------------------------------------------------------------------
  wire [NumWarps-1:0] warp_live, ready;
  genvar gw;
  generate
  for (gw = 0; gw < NumWarps; gw = gw + 1) begin : g_warp
    assign warp_live[gw] = |live_q[gw*NL +: NL];
    assign ready[gw]     = warp_live[gw] && !infl_q[gw] && !wait_q[gw];
  end
  endgenerate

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

  wire bubble = run_q && llu_need_slot && !llu_bub_sent_q;   // reserve a W slot for the LLU
  wire issue  = run_q && !halt_q && !bubble && pick_found;

  // Stage registers. Each stage: valid (v), bubble marker (bub), warp (w), pc, active lanes.
  reg              s_v, f_v, r_v, x_v, m_v, w_v;
  reg              s_bub, f_bub, r_bub, x_bub, m_bub, w_bub;
  reg [WarpW-1:0]  s_w, f_w, r_w, x_w, m_w, w_w;
  reg [ImemAw-1:0] s_pc, f_pc, r_pc, x_pc, m_pc;
  /* verilator lint_off UNUSEDSIGNAL */
  reg [ImemAw-1:0] w_pc;        // used by the simulation trace only
  /* verilator lint_on UNUSEDSIGNAL */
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
  wire        rd_jal, rd_jalr, rd_exit, rd_bar, rd_ecall, rd_ebreak, rd_mul, rd_div;
  wire [3:0]  rd_alu_op;
  wire [1:0]  rd_res_sel, rd_size;
  wire [11:0] rd_csr;
  /* verilator lint_on UNUSEDSIGNAL */

  mgpu_decode #(.HasM(1), .HasBar(0)) u_dec_r (
    .instr_i (r_instr), .illegal_o (rd_illegal), .alu_op_o (rd_alu_op), .a_sel_o (rd_a_sel),
    .b_imm_o (rd_b_imm), .imm_o (rd_imm), .res_sel_o (rd_res_sel), .rd_we_o (rd_rd_we),
    .is_load_o (rd_load), .is_store_o (rd_store), .mem_size_o (rd_size),
    .mem_unsigned_o (rd_unsigned), .is_branch_o (rd_branch), .is_jal_o (rd_jal),
    .is_jalr_o (rd_jalr), .is_exit_o (rd_exit), .is_bar_o (rd_bar), .is_ecall_o (rd_ecall),
    .is_ebreak_o (rd_ebreak), .is_mul_o (rd_mul), .is_div_o (rd_div), .csr_o (rd_csr)
  );

  mgpu_regfile #(.NumWarps(NumWarps), .NumLanes(NL)) u_regfile (
    .clk_i     (clk_i),
    .raddr_a_i ({f_w, imem_rdata_i[19:15]}),   // D: addresses from the fetched instruction
    .raddr_b_i ({f_w, imem_rdata_i[24:20]}),
    .rdata_a_o (rs1_data),
    .rdata_b_o (rs2_data),
    .we_i      (rf_we),
    .waddr_i   (rf_waddr),
    .wdata_i   (rf_wdata)
  );

  wire [31:0]      r_pc32 = {{(30-ImemAw){1'b0}}, r_pc, 2'b00};
  wire [NL*32-1:0] r_opa, r_opb;
  reg  [NL*32-1:0] x_opa, x_opb;   // rs1 and rs2 for loads, stores, jalr and RV32M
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
  wire        d_jal, d_jalr, d_exit, d_ecall, d_ebreak, d_mul, d_div;
  wire [3:0]  d_alu_op;
  wire [1:0]  d_res_sel, d_size;
  wire [31:0] d_imm;
  wire [11:0] d_csr;
  /* verilator lint_off UNUSEDSIGNAL */   // X does not use the operand-select outputs; no bar yet
  wire        d_b_imm, d_bar;
  wire [1:0]  d_a_sel;
  /* verilator lint_on UNUSEDSIGNAL */

  mgpu_decode #(.HasM(1), .HasBar(0)) u_dec_x (
    .instr_i (x_instr), .illegal_o (d_illegal), .alu_op_o (d_alu_op), .a_sel_o (d_a_sel),
    .b_imm_o (d_b_imm), .imm_o (d_imm), .res_sel_o (d_res_sel), .rd_we_o (d_rd_we),
    .is_load_o (d_load), .is_store_o (d_store), .mem_size_o (d_size),
    .mem_unsigned_o (d_unsigned), .is_branch_o (d_branch), .is_jal_o (d_jal),
    .is_jalr_o (d_jalr), .is_exit_o (d_exit), .is_bar_o (d_bar), .is_ecall_o (d_ecall),
    .is_ebreak_o (d_ebreak), .is_mul_o (d_mul), .is_div_o (d_div), .csr_o (d_csr)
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

  wire [NL*32-1:0] lane_res, lane_agen, mul_y;
  wire [NL*26-1:0] lane_phys;
  wire [NL-1:0]    lane_taken, lane_mis, lane_acc;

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
    wire [31:0] csr_val = (d_csr == CSR_TID)  ? tid :
                          (d_csr == CSR_LANE) ? gl :
                          (d_csr == CSR_SP0)  ? LOCAL_BASE + (slot + 32'd1) * StackBytes :
                          csr_uni;

    assign lane_res[gl*32 +: 32]  = (d_res_sel == RES_LINK) ? x_pc32 + 32'd4 :
                                    (d_res_sel == RES_CSR)  ? csr_val : y;
    assign lane_agen[gl*32 +: 32] = agen;
    assign lane_taken[gl]         = taken;

    // LOCAL_PHYS is aligned to 1 MB and LOCAL is at most 1 MB: the mapping is an OR.
    wire in_global = (agen[31:26] == 6'b100000) && (agen[25:0] < LOCAL_PHYS);
    wire in_local  = (agen[31:28] == REGION_LOCAL) && ({4'd0, agen[27:0]} < LocalBytes);
    assign lane_phys[gl*26 +: 26] = in_local ? (LOCAL_PHYS | {6'd0, agen[19:0]}) : agen[25:0];
    assign lane_acc[gl] = !(in_global || in_local);
    assign lane_mis[gl] = (d_size == 2'd1 && agen[0]) || (d_size == 2'd2 && agen[1:0] != 2'b00);
  end
  endgenerate

  reg [LaneW-1:0] first_act, first_mf;
  reg             any_mf;
  integer j;
  always @(*) begin
    first_act = {LaneW{1'b0}};
    first_mf  = {LaneW{1'b0}};
    any_mf    = 1'b0;
    for (j = NL - 1; j >= 0; j = j - 1) begin
      if (x_act[j]) first_act = j[LaneW-1:0];
      if (x_act[j] && (lane_mis[j] || lane_acc[j])) begin
        first_mf = j[LaneW-1:0];
        any_mf   = 1'b1;
      end
    end
  end

  wire       is_mem   = d_load || d_store;
  wire       mf_mis   = lane_mis[first_mf];
  wire [4:0] mf_cause = d_load ? (mf_mis ? CAUSE_LOAD_MISALIGNED : CAUSE_LOAD_ACCESS)
                               : (mf_mis ? CAUSE_STORE_MISALIGNED : CAUSE_STORE_ACCESS);

  wire [NL-1:0] t_act   = lane_taken & x_act;
  wire          any_t   = |t_act;
  wire [31:0]   jalr_t0 = {lane_agen[first_act*32 + 1 +: 31], 1'b0};
  reg           jalr_div;
  integer m;
  always @(*) begin
    jalr_div = 1'b0;
    for (m = 0; m < NL; m = m + 1)
      if (x_act[m] && lane_agen[m*32 + 1 +: 31] != jalr_t0[31:1]) jalr_div = 1'b1;
  end
  wire        diverge = (d_branch && any_t && t_act != x_act) || (d_jalr && jalr_div);
  wire [31:0] npc     = d_jalr ? jalr_t0 : (d_jal || (d_branch && any_t)) ? pc_imm :
                        x_pc32 + 32'd4;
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

  wire x_go      = x_v && !halt_q && !exe_fault;   // the instruction proceeds
  wire x_long    = is_mem || d_div;                // it goes to the LLU
  wire llu_start = x_go && x_long && llu_idle;
  wire x_replay  = x_go && x_long && !llu_idle;

  // ---------------------------------------------------------------------------------------
  // M and W pipeline registers
  // ---------------------------------------------------------------------------------------
  reg [NL*32-1:0]  m_res, w_res;
  reg [ImemAw-1:0] m_npc, w_npc;
  reg [4:0]        m_rd, w_rd;
  reg              m_we, w_we, m_exit, w_exit, m_mul, m_llu, w_llu, m_rep, w_rep;

  // ---------------------------------------------------------------------------------------
  // Long-latency unit: loads, stores (one lane at a time, as v0) and divides.
  // ---------------------------------------------------------------------------------------
  localparam [1:0] L_IDLE = 2'd0, L_MEM = 2'd1, L_DIV = 2'd2, L_SLOT = 2'd3;
  reg [1:0]        llu_state_q;
  reg [WarpW-1:0]  llu_w_q;
  reg [NL-1:0]     llu_act_q, llu_pend_q;
  reg [ImemAw-1:0] llu_npc_q;
  /* verilator lint_off UNUSEDSIGNAL */
  reg [ImemAw-1:0] llu_pc_q;    // used by the simulation trace only
  /* verilator lint_on UNUSEDSIGNAL */
  reg [4:0]        llu_rd_q;
  reg              llu_we_q, llu_load_q, llu_store_q, llu_uns_q, llu_out_q;
  reg [1:0]        llu_size_q;
  reg [NL*26-1:0]  llu_addr_q;
  reg [NL*32-1:0]  llu_res_q;     // load data or quotient; the virtual address for stores
  reg [NL*32-1:0]  llu_sdata_q;

  assign llu_idle      = llu_state_q == L_IDLE;
  assign llu_need_slot = llu_state_q == L_SLOT;

  reg [LaneW-1:0] sel;
  integer n;
  always @(*) begin
    sel = {LaneW{1'b0}};
    for (n = NL - 1; n >= 0; n = n - 1)
      if (llu_pend_q[n]) sel = n[LaneW-1:0];
  end
  wire [25:0] sel_addr  = llu_addr_q[sel*26 +: 26];
  wire [31:0] sel_data  = llu_sdata_q[sel*32 +: 32] << {sel_addr[1:0], 3'b000};
  wire [15:0] size_mask = (llu_size_q == 2'd0) ? 16'h0001 :
                          (llu_size_q == 2'd1) ? 16'h0003 : 16'h000F;

  assign mem_req_o   = (llu_state_q == L_MEM) && !llu_out_q && (llu_pend_q != {NL{1'b0}});
  assign mem_we_o    = llu_store_q;
  assign mem_line_o  = sel_addr[25:4];
  assign mem_wdata_o = {4{sel_data}};
  assign mem_wmask_o = size_mask << sel_addr[3:0];

  wire [31:0] ld_word  = mem_rdata_i[sel_addr[3:2]*32 +: 32];
  wire [31:0] ld_shift = ld_word >> {sel_addr[1:0], 3'b000};
  wire [31:0] ld_val   = (llu_size_q == 2'd0) ? {{24{!llu_uns_q & ld_shift[7]}},  ld_shift[7:0]}  :
                         (llu_size_q == 2'd1) ? {{16{!llu_uns_q & ld_shift[15]}}, ld_shift[15:0]} :
                         ld_shift;

  // Lane dividers run in lockstep; lane 0 signals the end.
  /* verilator lint_off UNUSEDSIGNAL */
  wire [NL-1:0]    div_done;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [NL*32-1:0] div_y;
  genvar gd;
  generate
  for (gd = 0; gd < NL; gd = gd + 1) begin : g_div
    mgpu_div u_div (
      .clk_i   (clk_i),
      .rst_ni  (rst_ni),
      .start_i (llu_idle && x_v && d_div),   // no fault check: a faulting divide is discarded
      .a_i     (x_opa[gd*32 +: 32]),
      .b_i     (x_opb[gd*32 +: 32]),
      .op_i    (x_instr[13:12]),
      .done_o  (div_done[gd]),
      .y_o     (div_y[gd*32 +: 32])
    );
  end
  endgenerate

  wire llu_commit = w_bub && llu_need_slot;   // the reserved slot has reached W

  // ---------------------------------------------------------------------------------------
  // Register file write: the W stage, or the LLU in its reserved slot.
  // ---------------------------------------------------------------------------------------
  wire w_retire = w_v && !w_llu && !w_rep;
  assign rf_we    = (w_retire && w_we && w_rd != 5'd0) ? w_act :
                    (llu_commit && llu_we_q && llu_rd_q != 5'd0) ? llu_act_q : {NL{1'b0}};
  assign rf_waddr = llu_commit ? {llu_w_q, llu_rd_q} : {w_w, w_rd};
  assign rf_wdata = llu_commit ? llu_res_q : w_res;

  // ---------------------------------------------------------------------------------------
  // Sequential logic
  // ---------------------------------------------------------------------------------------
  wire pipe_empty = !(s_v || f_v || r_v || x_v || m_v || w_v ||
                      s_bub || f_bub || r_bub || x_bub || m_bub || w_bub);
  integer w, l;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      run_q <= 1'b0; halt_q <= 1'b0; done_o <= 1'b0; fault_o <= 1'b0;
      live_q <= {NumWarps*NL{1'b0}}; infl_q <= {NumWarps{1'b0}}; wait_q <= {NumWarps{1'b0}};
      llu_state_q <= L_IDLE; llu_out_q <= 1'b0; llu_bub_sent_q <= 1'b0;
      s_v <= 1'b0; f_v <= 1'b0; r_v <= 1'b0; x_v <= 1'b0; m_v <= 1'b0; w_v <= 1'b0;
      s_bub <= 1'b0; f_bub <= 1'b0; r_bub <= 1'b0; x_bub <= 1'b0; m_bub <= 1'b0; w_bub <= 1'b0;
      rr_q <= {WarpW{1'b0}};
    end else begin
      done_o  <= 1'b0;
      fault_o <= 1'b0;

      // Block start and end. The block ends when no thread is live (or after a fault), the
      // pipeline is empty and the LLU is idle.
      if (start_i && !run_q) begin
        for (w = 0; w < NumWarps; w = w + 1) begin
          pc_q[w*ImemAw +: ImemAw] <= entry_i;
          for (l = 0; l < NL; l = l + 1)
            live_q[w*NL + l] <= (w * NL + l) < bdim_i;
        end
        rr_q   <= {WarpW{1'b1}};
        argp_q <= argp_i; bid_q <= bid_i; bdim_q <= bdim_i; gdim_q <= gdim_i;
        run_q  <= 1'b1;
        halt_q <= 1'b0;
      end else if (run_q && llu_idle && pipe_empty &&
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
        s_pc         <= pc_q[pick*ImemAw +: ImemAw];
        s_act        <= live_q[pick*NL +: NL];
      end
      // F
      f_v <= s_v; f_bub <= s_bub; f_w <= s_w; f_pc <= s_pc; f_act <= s_act;
      // D (the instruction arrives from IMEM)
      r_v <= f_v; r_bub <= f_bub; r_w <= f_w; r_pc <= f_pc; r_act <= f_act;
      r_instr <= imem_rdata_i;
      // R
      x_v <= r_v; x_bub <= r_bub; x_w <= r_w; x_pc <= r_pc; x_act <= r_act;
      x_instr <= r_instr;
      x_opa <= r_opa; x_opb <= r_opb;
      // X
      m_v <= x_go; m_bub <= x_bub; m_w <= x_w; m_pc <= x_pc; m_act <= x_act;
      m_res <= lane_res; m_npc <= npc[ImemAw+1:2]; m_rd <= x_instr[11:7];
      m_we <= d_rd_we; m_exit <= d_exit; m_mul <= d_mul; m_llu <= llu_start;
      m_rep <= x_replay;
      if (x_v && !halt_q && exe_fault) begin
        halt_q    <= 1'b1;
        f_cause_q <= exe_cause;
        f_pc_q    <= x_pc32;
        f_slot_q  <= {{(8-WarpW-LaneW){1'b0}}, x_w, fault_lane};
      end
      // M
      w_v <= m_v; w_bub <= m_bub; w_w <= m_w; w_pc <= m_pc; w_act <= m_act; w_npc <= m_npc;
      w_rd <= m_rd; w_we <= m_we; w_exit <= m_exit; w_llu <= m_llu; w_rep <= m_rep;
      w_res <= m_mul ? mul_y : m_res;
      // W
      if (w_retire) begin
        pc_q[w_w*ImemAw +: ImemAw] <= w_npc;
        infl_q[w_w] <= 1'b0;
        if (w_exit) live_q[w_w*NL +: NL] <= live_q[w_w*NL +: NL] & ~w_act;
      end
      if (w_v && w_rep) infl_q[w_w] <= 1'b0;     // replay: the warp keeps its PC
      if (llu_commit) begin
        pc_q[llu_w_q*ImemAw +: ImemAw] <= llu_npc_q;
        infl_q[llu_w_q] <= 1'b0;
        llu_bub_sent_q  <= 1'b0;
      end
      // A replayed warp waits until the LLU is idle, so it does not replay again at once.
      if (llu_idle)          wait_q <= {NumWarps{1'b0}};
      else if (w_v && w_rep) wait_q[w_w] <= 1'b1;

      // LLU
      // The LLU data registers load whenever a long instruction is in X and the LLU is free.
      // Only the state change waits for the fault check, which keeps the fault logic off
      // the enable of these wide registers (v1 critical path).
      if (llu_idle && x_v && x_long) begin
        llu_w_q <= x_w; llu_act_q <= x_act; llu_pend_q <= x_act;
        llu_pc_q <= x_pc; llu_npc_q <= npc[ImemAw+1:2]; llu_rd_q <= x_instr[11:7];
        llu_we_q <= d_rd_we; llu_load_q <= d_load; llu_store_q <= d_store;
        llu_uns_q <= d_unsigned; llu_size_q <= d_size;
        llu_addr_q <= lane_phys; llu_sdata_q <= x_opb;
        llu_res_q <= lane_agen;   // stores keep the virtual address for the trace
      end
      case (llu_state_q)
        L_IDLE: if (llu_start) llu_state_q <= d_div ? L_DIV : L_MEM;
        L_MEM: begin
          if (mem_req_o && mem_gnt_i) llu_out_q <= 1'b1;
          if (mem_rvalid_i) begin
            llu_out_q       <= 1'b0;
            llu_pend_q[sel] <= 1'b0;
            if (llu_load_q) llu_res_q[sel*32 +: 32] <= ld_val;
          end
          if (llu_pend_q == {NL{1'b0}}) llu_state_q <= L_SLOT;
        end
        L_DIV: if (div_done[0]) begin
          llu_res_q   <= div_y;
          llu_state_q <= L_SLOT;
        end
        L_SLOT: if (llu_commit) llu_state_q <= L_IDLE;
        default: llu_state_q <= L_IDLE;
      endcase
    end
  end

  // ---------------------------------------------------------------------------------------
  // Counter events
  // ---------------------------------------------------------------------------------------
  function [3:0] popcount(input [NL-1:0] v);
    integer i;
    begin
      popcount = 4'd0;
      for (i = 0; i < NL; i = i + 1) popcount = popcount + {3'd0, v[i]};
    end
  endfunction

  wire waits_llu = !llu_idle || (wait_q != {NumWarps{1'b0}});
  wire no_issue  = run_q && !issue && !bubble;
  assign ev_issue_o     = w_retire || llu_commit;
  assign ev_lanes_o     = popcount(llu_commit ? llu_act_q : w_act);
  assign ev_mem_o       = !llu_idle;
  assign ev_stall_wb_o  = bubble;
  assign ev_stall_mem_o = no_issue && waits_llu;
  assign ev_stall_dep_o = no_issue && !waits_llu && (infl_q != {NumWarps{1'b0}});
  assign ev_idle_o      = no_issue && !waits_llu && (infl_q == {NumWarps{1'b0}});
  assign ev_replay_o    = x_replay;

`ifdef FORMAL
  // Barrel rule (D-10): a warp is never issued while it has an instruction in flight.
  always @(*) if (rst_ni && issue) assert (!infl_q[pick]);
  // The LLU commits only in a reserved bubble slot, never on top of a valid W instruction.
  always @(*) if (rst_ni && llu_commit) assert (!w_v);
  // Each warp has at most one instruction in the pipeline or the LLU, and then it is marked
  // in flight. (An instruction handed to the LLU is counted in the LLU, not in M or W.)
  integer fw, fcnt;
  always @(*) begin
    if (rst_ni) begin
      for (fw = 0; fw < NumWarps; fw = fw + 1) begin
        fcnt = (s_v && s_w == fw) + (f_v && f_w == fw) + (r_v && r_w == fw) +
               (x_v && x_w == fw) + (m_v && !m_llu && m_w == fw) +
               (w_v && !w_llu && w_w == fw) + (!llu_idle && llu_w_q == fw);
        assert (fcnt <= 1);
        if (fcnt != 0) assert (infl_q[fw]);
      end
    end
  end
`endif

  // ---------------------------------------------------------------------------------------
  // Retire trace (simulation only): one line per active lane per warp instruction.
  // Format: bid tid pc rd wdata saddr ssize sdata.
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
    if (trace_fd != 0 && w_retire) begin
      for (t = 0; t < NL; t = t + 1)
        if (w_act[t])
          $fwrite(trace_fd, "%0d %0d %08x %0d %08x %08x %0d %08x\n",
                  bid_q, w_w * NL + t, {{(30-ImemAw){1'b0}}, w_pc, 2'b00},
                  (w_we ? w_rd : 5'd0), (w_we && w_rd != 5'd0) ? w_res[t*32 +: 32] : 32'd0,
                  32'd0, 32'd0, 32'd0);
    end
    if (trace_fd != 0 && llu_commit) begin
      for (t = 0; t < NL; t = t + 1)
        if (llu_act_q[t]) begin
          t_sdata = llu_sdata_q[t*32 +: 32] & ((llu_size_q == 2'd0) ? 32'hFF :
                                               (llu_size_q == 2'd1) ? 32'hFFFF : 32'hFFFF_FFFF);
          $fwrite(trace_fd, "%0d %0d %08x %0d %08x %08x %0d %08x\n",
                  bid_q, llu_w_q * NL + t, {{(30-ImemAw){1'b0}}, llu_pc_q, 2'b00},
                  (llu_we_q ? llu_rd_q : 5'd0),
                  (llu_we_q && llu_rd_q != 5'd0) ? llu_res_q[t*32 +: 32] : 32'd0,
                  llu_store_q ? llu_res_q[t*32 +: 32] : 32'd0,
                  llu_store_q ? (32'd1 << llu_size_q) : 32'd0,
                  llu_store_q ? t_sdata : 32'd0);
        end
    end
  end
`endif
endmodule
`default_nettype wire
