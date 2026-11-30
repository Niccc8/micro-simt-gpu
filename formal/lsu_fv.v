`default_nettype none
// lsu_fv - Formal harness for mgpu_lsu (4 lanes, 4-line L1, 2-word shared banks).
// The solver chooses every operation, lane address, grant and response, within the
// protocols: go_i only when the LSU is idle; in-order responses, one per granted request.
// The properties are the immediate assertions inside mgpu_lsu, plus: every operation ends.
module lsu_fv (
  input wire         clk_i,
  input wire         rst_ni,
  input wire         go_i,
  input wire         load_i,
  input wire         store_i,
  input wire [1:0]   size_i,
  input wire         uns_i,
  input wire [3:0]   act_i,
  input wire [103:0] addr_i,
  input wire [3:0]   shm_i,
  input wire [127:0] sdata_i,
  input wire         inval_i,
  input wire         mem_gnt_i,
  input wire         mem_rvalid_i,
  input wire [127:0] mem_rdata_i
);
  wire        idle, done, drained, mem_req, mem_we;
  wire [127:0] rdata, mem_wdata;
  wire [21:0] mem_line;
  wire [15:0] mem_wmask;
  wire        ev_hit, ev_miss, ev_txn, ev_conf;

  mgpu_lsu #(.NumLanes(4), .L1Lines(4), .ShWords(2)) u_dut (
    .clk_i (clk_i), .rst_ni (rst_ni), .lat_i (go_i), .go_i (go_i), .load_i (load_i),
    .store_i (store_i), .size_i (size_i), .uns_i (uns_i), .act_i (act_i), .addr_i (addr_i),
    .shm_i (shm_i), .sdata_i (sdata_i), .inval_i (inval_i), .idle_o (idle), .done_o (done),
    .rdata_o (rdata), .drained_o (drained), .mem_req_o (mem_req), .mem_we_o (mem_we),
    .mem_line_o (mem_line), .mem_wdata_o (mem_wdata), .mem_wmask_o (mem_wmask),
    .mem_gnt_i (mem_gnt_i), .mem_rvalid_i (mem_rvalid_i), .mem_rdata_i (mem_rdata_i),
    .ev_hit_o (ev_hit), .ev_miss_o (ev_miss), .ev_txn_o (ev_txn), .ev_conf_o (ev_conf)
  );

  reg init = 1'b1;
  always @(posedge clk_i) init <= 1'b0;
  always @(*) if (init) assume (!rst_ni);
  always @(*) if (!init) assume (rst_ni);
  always @(*) if (go_i) assume (idle && !(load_i && store_i));

  reg [2:0] out_q = 3'd0;
  always @(posedge clk_i)
    out_q <= out_q + {2'd0, mem_req && mem_gnt_i} - {2'd0, mem_rvalid_i};
  always @(*) begin
    if (mem_gnt_i) assume (mem_req && out_q < 3'd4);
    if (mem_rvalid_i) assume (out_q != 3'd0);
  end

  // Liveness within the bound: with a fair memory (grant and answer at once), an operation
  // ends in at most 40 cycles.
  reg [5:0] busy_q = 6'd0;
  always @(posedge clk_i) busy_q <= (idle || done) ? 6'd0 : busy_q + 6'd1;
  always @(*) if (rst_ni && !init) assume (!mem_req || mem_gnt_i || out_q == 3'd4);
  always @(*) if (rst_ni && !init) assume (out_q == 3'd0 || mem_rvalid_i);
  always @(*) if (rst_ni && !init) assert (busy_q < 6'd40);
endmodule
`default_nettype wire
