`default_nettype none
// lsu_fv - Formal harness for mgpu_lsu (4 lanes, 2 slots, 4-line L1, 2-word shared banks).
// The solver chooses every operation, lane address, grant, response and completion
// acknowledge, within the protocols: go_i only when the matching ready is high; in-order
// responses, one per granted request.
// The properties are the immediate assertions inside mgpu_lsu, plus: with a fair memory and
// a core that takes every completion, the LSU becomes idle within a bound.
module lsu_fv (
  input wire         clk_i,
  input wire         rst_ni,
  input wire         go_i,
  input wire         load_i,
  input wire         store_i,
  input wire         amo_i,          // v5: AMO (shared lanes only, as the core checks)
  input wire [4:0]   aop_i,
  input wire [1:0]   size_i,
  input wire         uns_i,
  input wire [3:0]   act_i,
  input wire [103:0] addr_i,
  input wire [3:0]   shm_i,
  input wire [127:0] sdata_i,
  input wire [4:0]   rd_i,
  input wire         inval_i,
  input wire         cack_i,
  input wire         mem_gnt_i,
  input wire         mem_rvalid_i,
  input wire [127:0] mem_rdata_i
);
  wire        rdy, rdy_ld, idle, cv, cwe, mem_req, mem_we;
  wire [1:0]  cw;
  wire [4:0]  crd;
  wire [3:0]  cact;
  wire [127:0] cdata, mem_wdata;
  wire [21:0] mem_line;
  wire [15:0] mem_wmask;
  wire        ev_hit, ev_miss, ev_txn, ev_conf;

  mgpu_lsu #(.NumLanes(4), .WarpW(2), .Slots(2), .L1Lines(4), .ShWords(2)) u_dut (
    .clk_i (clk_i), .rst_ni (rst_ni), .lat_i (go_i), .go_i (go_i), .load_i (load_i),
    .store_i (store_i), .amo_i (amo_i), .aop_i (aop_i), .size_i (size_i), .uns_i (uns_i), .act_i (act_i), .addr_i (addr_i),
    .shm_i (shm_i), .sdata_i (sdata_i), .w_i (2'd0), .rd_i (rd_i), .we_i (1'b1),
    .inval_i (inval_i), .rdy_o (rdy), .rdy_ld_o (rdy_ld), .idle_o (idle), .cv_o (cv),
    .cw_o (cw), .crd_o (crd), .cwe_o (cwe), .cact_o (cact), .cdata_o (cdata),
    .cack_i (cack_i), .mem_req_o (mem_req), .mem_we_o (mem_we), .mem_line_o (mem_line),
    .mem_wdata_o (mem_wdata), .mem_wmask_o (mem_wmask), .mem_gnt_i (mem_gnt_i),
    .mem_rvalid_i (mem_rvalid_i), .mem_rdata_i (mem_rdata_i),
    .ev_hit_o (ev_hit), .ev_miss_o (ev_miss), .ev_txn_o (ev_txn), .ev_conf_o (ev_conf)
  );

  reg init = 1'b1;
  always @(posedge clk_i) init <= 1'b0;
  always @(*) if (init) assume (!rst_ni);
  always @(*) if (!init) assume (rst_ni);
  always @(*) if (go_i) assume (!(load_i && store_i) && (load_i ? rdy_ld : rdy));
  // An AMO is a word load whose active lanes are all shared (the core faults otherwise).
  always @(*) if (go_i && amo_i) assume (load_i && size_i == 2'd2 && (act_i & ~shm_i) == 4'd0);
  always @(*) if (cack_i) assume (cv);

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

  // Liveness within the bound: with a fair memory (grant and answer at once), a core that
  // takes every completion, and no new operation, the LSU is idle within 40 cycles.
  reg [5:0] busy_q = 6'd0;
  always @(posedge clk_i) busy_q <= (idle || go_i) ? 6'd0 : busy_q + 6'd1;
  always @(*) if (rst_ni && !init) begin
    assume (!mem_req || mem_gnt_i || out_q == 3'd4);
    assume (out_q == 3'd0 || mem_rvalid_i);
    assume (!cv || cack_i);
    assert (busy_q < 6'd40);
  end
endmodule
`default_nettype wire
