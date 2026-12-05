`default_nettype none
// mgpu_minkey - Minimum key over the lanes of a warp (MinSP-PC and IPDOM selection).
//
// Purpose:     Finds the eligible lanes that hold the smallest key (the lanes that issue
//              next), and that key.
// Ports:       keys_i: N keys of KeyW bits, lane 0 in the LSBs. elig_i: eligible lanes.
//              mask_o: eligible lanes whose key is the minimum. any_o: some lane is eligible.
//              min_o: the minimum key (valid when any_o is 1).
// Latency:     Combinational, one compare level: all N x (N - 1) lane-pair compares run in
//              parallel (v2 timing fix; a log2(N)-level tree was the critical path). The
//              compares depend only on keys_i, so they overlap the logic that makes elig_i.
// Assumptions: N is a power of two, N >= 2.
module mgpu_minkey #(
  parameter integer N    = 8,
  parameter integer KeyW = 15
) (
  input  wire [N*KeyW-1:0] keys_i,
  input  wire [N-1:0]      elig_i,
  output wire [KeyW-1:0]   min_o,
  output wire              any_o,
  output wire [N-1:0]      mask_o
);
  // lt[i*N + j] = key j < key i. One less-than and one equal compare per lane pair (v6
  // area): for j > i, key j < key i is not (key i < key j) and not equal.
  wire [N*N-1:0] lt;
  genvar i, j;
  generate
  for (i = 0; i < N; i = i + 1) begin : g_row
    for (j = 0; j < N; j = j + 1) begin : g_col
      if (i == j) begin : g_self
        assign lt[i*N + j] = 1'b0;
      end else if (j < i) begin : g_cmp
        assign lt[i*N + j] = keys_i[j*KeyW +: KeyW] < keys_i[i*KeyW +: KeyW];
      end else begin : g_rev
        assign lt[i*N + j] = !lt[j*N + i] &&
                             keys_i[j*KeyW +: KeyW] != keys_i[i*KeyW +: KeyW];
      end
    end
    // Lane i issues when it is eligible and no eligible lane has a smaller key.
    assign mask_o[i] = elig_i[i] && (lt[i*N +: N] & elig_i) == {N{1'b0}};
  end
  endgenerate

  // The minimum key is the key of any lane in the mask; take the lowest such lane.
  reg [KeyW-1:0] min_r;
  integer k;
  always @(*) begin
    min_r = {KeyW{1'b0}};
    for (k = N - 1; k >= 0; k = k - 1)
      if (mask_o[k]) min_r = keys_i[k*KeyW +: KeyW];
  end
  assign min_o = min_r;
  assign any_o = elig_i != {N{1'b0}};

`ifdef FORMAL
  // The selector picks a minimum: no eligible lane has a smaller key, the mask is exactly the
  // eligible lanes at that key, and it is empty only when no lane is eligible.
  integer f;
  always @(*) begin
    assert (any_o == (elig_i != {N{1'b0}}));
    assert ((mask_o != {N{1'b0}}) == any_o);
    for (f = 0; f < N; f = f + 1) begin
      if (elig_i[f] && any_o) assert (keys_i[f*KeyW +: KeyW] >= min_o);
      if (any_o) assert (mask_o[f] == (elig_i[f] && keys_i[f*KeyW +: KeyW] == min_o));
    end
  end
`endif
endmodule
`default_nettype wire
