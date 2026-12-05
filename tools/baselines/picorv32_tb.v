// PicoRV32 baseline: one core, ideal memory (256 KB, answered in the same cycle).
// Prints the cycles between the MARK writes of scalar_kernels.c and the checksum.
`timescale 1ns/1ns
module tb;
  reg clk = 0, resetn = 0;
  always #5 clk = ~clk;
  wire mem_valid, mem_instr; reg mem_ready; wire [31:0] mem_addr, mem_wdata; wire [3:0] mem_wstrb;
  reg [31:0] mem_rdata;
  picorv32 #(.ENABLE_COUNTERS(0), .ENABLE_COUNTERS64(0), .BARREL_SHIFTER(1), .ENABLE_FAST_MUL(1),
             .ENABLE_DIV(1), .COMPRESSED_ISA(0)) cpu (
    .clk(clk), .resetn(resetn), .trap(), .mem_valid(mem_valid), .mem_instr(mem_instr),
    .mem_ready(mem_ready), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_wstrb(mem_wstrb),
    .mem_rdata(mem_rdata), .mem_la_read(), .mem_la_write(), .mem_la_addr(), .mem_la_wdata(),
    .mem_la_wstrb(), .pcpi_valid(), .pcpi_insn(), .pcpi_rs1(), .pcpi_rs2(), .pcpi_wr(1'b0),
    .pcpi_rd(32'd0), .pcpi_wait(1'b0), .pcpi_ready(1'b0), .irq(32'd0), .eoi(), .trace_valid(),
    .trace_data());
  reg [31:0] ram [0:65535];
  integer cyc = 0, last = 0;
  always @(posedge clk) cyc <= cyc + 1;
  always @(*) begin
    mem_ready = mem_valid;
    mem_rdata = ram[mem_addr[17:2]];
  end
  always @(posedge clk) begin
    if (mem_valid && mem_wstrb != 0) begin
      if (mem_addr == 32'h1000_0000) begin
        if (mem_wdata > 1) $display("kernel %0d: %0d cycles", mem_wdata - 1, cyc - last);
        last <= cyc;
      end else if (mem_addr == 32'h1000_0004) begin
        $display("checksum %08x", mem_wdata);
        $finish;
      end else begin
        if (mem_wstrb[0]) ram[mem_addr[17:2]][7:0]   <= mem_wdata[7:0];
        if (mem_wstrb[1]) ram[mem_addr[17:2]][15:8]  <= mem_wdata[15:8];
        if (mem_wstrb[2]) ram[mem_addr[17:2]][23:16] <= mem_wdata[23:16];
        if (mem_wstrb[3]) ram[mem_addr[17:2]][31:24] <= mem_wdata[31:24];
      end
    end
  end
  initial begin
    $readmemh("prog.hex", ram);
    repeat (4) @(posedge clk);
    resetn = 1;
    #200000000 $display("timeout"); $finish;
  end
endmodule
