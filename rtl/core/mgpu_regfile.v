`default_nettype none
// mgpu_regfile - Register file for all lanes of one core.
//
// Purpose:     32 x 32-bit registers per thread. Each lane holds NumWarps threads.
//              Two RAM copies per lane give two read ports (D-07). Ports = 3 adds a third
//              copy for rs3 of the R4 FP instructions (v5, D-46).
// Ports:       raddr_a_i/raddr_b_i/raddr_c_i = {warp, reg}; rdata_*_o = NumLanes x 32 bits,
//              lane 0 in the LSBs. With Ports = 2, rdata_c_o is 0.
//              we_i has one bit per lane; all lanes write the same address.
// Latency:     Read: 1 cycle. Write: visible to a read that starts on the next cycle.
// Assumptions: The caller never writes register x0, and the RAMs start at zero, so x0 reads zero.
module mgpu_regfile #(
  parameter integer NumWarps = 8,
  parameter integer NumLanes = 8,
  parameter integer AddrW    = $clog2(NumWarps) + 5,
  parameter integer Ports    = 2
) (
  input  wire                     clk_i,
  input  wire [AddrW-1:0]         raddr_a_i,
  input  wire [AddrW-1:0]         raddr_b_i,
  /* verilator lint_off UNUSEDSIGNAL */   // used only with Ports = 3
  input  wire [AddrW-1:0]         raddr_c_i,
  /* verilator lint_on UNUSEDSIGNAL */
  output wire [NumLanes*32-1:0]   rdata_a_o,
  output wire [NumLanes*32-1:0]   rdata_b_o,
  output wire [NumLanes*32-1:0]   rdata_c_o,
  input  wire [NumLanes-1:0]      we_i,
  input  wire [AddrW-1:0]         waddr_i,
  input  wire [NumLanes*32-1:0]   wdata_i
);
  genvar l;
  generate
  for (l = 0; l < NumLanes; l = l + 1) begin : g_lane
    ram_sdp #(.Width(32), .Depth(NumWarps * 32)) u_copy_a (
      .clk_i   (clk_i),
      .we_i    (we_i[l]),
      .waddr_i (waddr_i),
      .wdata_i (wdata_i[l*32 +: 32]),
      .raddr_i (raddr_a_i),
      .rdata_o (rdata_a_o[l*32 +: 32])
    );
    ram_sdp #(.Width(32), .Depth(NumWarps * 32)) u_copy_b (
      .clk_i   (clk_i),
      .we_i    (we_i[l]),
      .waddr_i (waddr_i),
      .wdata_i (wdata_i[l*32 +: 32]),
      .raddr_i (raddr_b_i),
      .rdata_o (rdata_b_o[l*32 +: 32])
    );
    if (Ports > 2) begin : g_c
      ram_sdp #(.Width(32), .Depth(NumWarps * 32)) u_copy_c (
        .clk_i   (clk_i),
        .we_i    (we_i[l]),
        .waddr_i (waddr_i),
        .wdata_i (wdata_i[l*32 +: 32]),
        .raddr_i (raddr_c_i),
        .rdata_o (rdata_c_o[l*32 +: 32])
      );
    end else begin : g_no_c
      assign rdata_c_o[l*32 +: 32] = 32'd0;
    end
  end
  endgenerate
endmodule
`default_nettype wire
