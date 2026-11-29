`default_nettype none
// rr_arb_fv - Formal harness for rr_arb (N = 4).
// Properties: grant is one-hot and goes to a requester (inside rr_arb), and fairness:
// a requester that keeps its request is passed over at most N - 1 times.
module rr_arb_fv (
  input wire       clk_i,
  input wire       rst_ni,
  input wire [3:0] req_i,
  input wire       en_i
);
  wire [3:0] gnt;
  wire [1:0] last;
  rr_arb #(.N(4)) u_dut (.clk_i(clk_i), .rst_ni(rst_ni), .req_i(req_i), .en_i(en_i),
                         .gnt_o(gnt), .last_o(last));

  reg init = 1'b1;
  always @(posedge clk_i) init <= 1'b0;
  always @(*) if (init) assume (!rst_ni);
  always @(*) if (!init) assume (rst_ni);   // one reset at the start

  // A requester keeps its request until its grant is used.
  reg [3:0] req_q = 4'd0, used_q = 4'd0;
  always @(posedge clk_i) begin
    req_q  <= req_i;
    used_q <= en_i ? gnt : 4'd0;
  end
  always @(*) if (!init) assume ((req_q & ~used_q & ~req_i) == 4'd0);

  reg [2:0] passed [0:3];
  integer i;
  initial for (i = 0; i < 4; i = i + 1) passed[i] = 3'd0;
  always @(posedge clk_i) begin
    for (i = 0; i < 4; i = i + 1) begin
      if (!rst_ni || !req_i[i] || (en_i && gnt[i])) passed[i] <= 3'd0;
      else if (en_i && gnt != 4'd0) passed[i] <= passed[i] + 3'd1;
    end
  end
  // ahead(i): requesters with higher priority than i. A grant to one of them moves the
  // pointer past it, so passed + ahead never grows; this makes the bound inductive.
  reg [1:0] ahead;
  always @(*) begin
    for (i = 0; i < 4; i = i + 1) begin
      ahead = i[1:0] - last - 2'd1;
      assert ({1'b0, passed[i]} + {2'b00, ahead} <= 4'd3);
      assert (passed[i] < 3'd4);
    end
  end
endmodule
`default_nettype wire
