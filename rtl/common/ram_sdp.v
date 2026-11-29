`default_nettype none
// ram_sdp - Simple dual-port RAM: one write port, one synchronous read port.
//
// Purpose:     Generic memory that Quartus maps to M9K and Yosys maps to block RAM.
// Ports:       we_i/waddr_i/wdata_i write on the rising edge.
//              raddr_i is sampled on the rising edge; rdata_o is valid after that edge.
// Latency:     Read: 1 cycle. A read of the address being written returns the old data.
// Assumptions: Contents start at zero (FPGA configuration and simulation agree).
module ram_sdp #(
  parameter integer Width = 32,
  parameter integer Depth = 256,
  parameter integer AddrW = $clog2(Depth)
) (
  input  wire             clk_i,
  input  wire             we_i,
  input  wire [AddrW-1:0] waddr_i,
  input  wire [Width-1:0] wdata_i,
  input  wire [AddrW-1:0] raddr_i,
  output reg  [Width-1:0] rdata_o
);
  reg [Width-1:0] mem [0:Depth-1];

  integer i;
  initial begin
    for (i = 0; i < Depth; i = i + 1) mem[i] = {Width{1'b0}};
    rdata_o = {Width{1'b0}};
  end

  always @(posedge clk_i) begin
    if (we_i) mem[waddr_i] <= wdata_i;
    rdata_o <= mem[raddr_i];
  end
endmodule
`default_nettype wire
