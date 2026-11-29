`default_nettype none
// rr_arb - Round-robin arbiter.
//
// Purpose:     Grants one of N requesters. After a grant is used (en_i), the granted
//              requester gets the lowest priority on the next cycle.
// Ports:       req_i: one bit per requester. en_i: the grant is used this cycle.
//              gnt_o: one-hot grant (zero when no request). Combinational from req_i.
// Latency:     Combinational grant; the priority pointer moves on the clock edge.
// Assumptions: N is a power of two, N >= 2. A requester holds req_i until its grant is used.
module rr_arb #(
  parameter integer N = 2
) (
  input  wire         clk_i,
  input  wire         rst_ni,
  input  wire [N-1:0] req_i,
  input  wire         en_i,
  output reg  [N-1:0] gnt_o
`ifdef FORMAL
  ,
  output wire [$clog2(N)-1:0] last_o   // formal only: priority pointer for the fairness proof
`endif
);
  localparam integer W = $clog2(N);

  reg [W-1:0] last_q;   // requester granted last
  reg         found;
  reg [W-1:0] idx;
  integer     k;

  always @(*) begin
    gnt_o = {N{1'b0}};
    found = 1'b0;
    for (k = 1; k <= N; k = k + 1) begin
      idx = last_q + k[W-1:0];   // wraps because N is a power of two
      if (!found && req_i[idx]) begin
        gnt_o[idx] = 1'b1;
        found      = 1'b1;
      end
    end
  end

  integer i;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      last_q <= {W{1'b0}};
    end else if (en_i) begin
      for (i = 0; i < N; i = i + 1)
        if (gnt_o[i]) last_q <= i[W-1:0];
    end
  end

`ifdef FORMAL
  assign last_o = last_q;
  // Grant is one-hot or zero, and only goes to a requester.
  always @(*) begin
    assert ((gnt_o & (gnt_o - 1'b1)) == {N{1'b0}});
    assert ((gnt_o & ~req_i) == {N{1'b0}});
    assert ((req_i != {N{1'b0}}) == (gnt_o != {N{1'b0}}));
  end
`endif
endmodule
`default_nettype wire
