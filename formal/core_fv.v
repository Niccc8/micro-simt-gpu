`default_nettype none
// core_fv - Formal harness for mgpu_core (small: 2 warps x 2 lanes, 16-word IMEM, 4-line L1, 2 LSU slots,
// 2-word shared banks; v5: FP on, one FMA unit, FPU queues of 4).
// The solver chooses every instruction word, every grant and every memory response, within
// the memory protocol: in-order responses, one per granted request, never more than 4 in
// flight, never a response without a request.
// The properties are the immediate assertions inside mgpu_core and mgpu_lsu (`ifdef FORMAL).
module core_fv #(
  parameter integer Reconv = 0
) (
  input wire         clk_i,
  input wire         rst_ni,
  input wire         start_i,
  input wire [3:0]   entry_i,
  input wire [31:0]  bdim_i,
  input wire [31:0]  imem_rdata_i,
  input wire         mem_gnt_i,
  input wire         mem_rvalid_i,
  input wire [127:0] mem_rdata_i
);
  wire        done, fault, mem_req, mem_we;
  wire [3:0]  imem_addr;
  wire [21:0] mem_line;
  wire [127:0] mem_wdata;
  wire [15:0] mem_wmask;
  wire [4:0]  fault_cause;
  wire [31:0] fault_pc;
  wire [7:0]  fault_slot;
  wire [3:0]  ev_lanes;
  wire        ev_issue, ev_mem, ev_sm, ev_sd, ev_sw, ev_idle, ev_rep;
  wire        ev_sb, ev_hit, ev_miss, ev_txn, ev_conf, ev_fpu;

  mgpu_core #(.NumWarps(2), .NumLanes(2), .ImemAw(4), .Reconv(Reconv), .L1Lines(4),
              .ShWords(2), .LsuSlots(2), .HasF(1), .FpuDepth(4), .FpuOut(4)) u_dut (
    .clk_i (clk_i), .rst_ni (rst_ni), .start_i (start_i), .entry_i (entry_i),
    .argp_i (32'h8000_0000), .bid_i (32'd0), .bdim_i (bdim_i), .gdim_i (32'd1),
    .done_o (done), .fault_o (fault), .fault_cause_o (fault_cause), .fault_pc_o (fault_pc),
    .fault_slot_o (fault_slot), .imem_addr_o (imem_addr), .imem_rdata_i (imem_rdata_i),
    .tab_we_i (1'b0), .tab_waddr_i (4'd0), .tab_wdata_i (5'd0),
    .mem_req_o (mem_req), .mem_we_o (mem_we), .mem_line_o (mem_line),
    .mem_wdata_o (mem_wdata), .mem_wmask_o (mem_wmask), .mem_gnt_i (mem_gnt_i),
    .mem_rvalid_i (mem_rvalid_i), .mem_rdata_i (mem_rdata_i),
    .ev_issue_o (ev_issue), .ev_lanes_o (ev_lanes), .ev_mem_o (ev_mem),
    .ev_stall_mem_o (ev_sm), .ev_stall_dep_o (ev_sd), .ev_stall_wb_o (ev_sw),
    .ev_idle_o (ev_idle), .ev_replay_o (ev_rep), .ev_stall_bar_o (ev_sb),
    .ev_l1_hit_o (ev_hit), .ev_l1_miss_o (ev_miss), .ev_txn_o (ev_txn), .ev_conf_o (ev_conf),
    .ev_fpu_o (ev_fpu)
  );

  reg init = 1'b1;
  always @(posedge clk_i) init <= 1'b0;
  always @(*) if (init) assume (!rst_ni);
  always @(*) if (!init) assume (rst_ni);
  always @(*) assume (bdim_i >= 32'd1 && bdim_i <= 32'd4);

  // Memory protocol: grant only a request; respond once per grant, in order, never before it.
  reg [2:0] out_q = 3'd0;
  always @(posedge clk_i)
    out_q <= out_q + {2'd0, mem_req && mem_gnt_i} - {2'd0, mem_rvalid_i};
  // Two read responses never come in consecutive cycles (the SDRAM sends a burst per 8).
  // The harness keeps its own queue of request types (write flags), in request order.
  reg [3:0] qwe = 4'd0;
  reg [1:0] qwp = 2'd0, qrp = 2'd0;
  reg       rd_last = 1'b0;
  wire      head_rd = !qwe[qrp];
  always @(posedge clk_i) begin
    if (mem_req && mem_gnt_i) begin qwe[qwp] <= mem_we; qwp <= qwp + 2'd1; end
    if (mem_rvalid_i) qrp <= qrp + 2'd1;
    rd_last <= mem_rvalid_i && head_rd;
  end
  always @(*) begin
    if (mem_gnt_i) assume (mem_req && out_q < 3'd4);
    if (mem_rvalid_i) assume (out_q != 3'd0);
    if (rd_last && head_rd) assume (!mem_rvalid_i);
  end
endmodule
`default_nettype wire
