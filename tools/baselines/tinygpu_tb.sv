// Harness for tiny-gpu (adam-maj/tiny-gpu 02b6c2c): its two test kernels, with the memory
// behaviour of its cocotb testbench (requests answered one cycle later, 4 data channels).
// Prints the cycles from start to done and checks the results.
`timescale 1ns/1ns
module tb;
  reg clk = 0, reset = 1, start = 0, dcr_we = 0;
  reg [7:0] dcr_data = 0;
  wire done;
  wire [0:0] prv; wire [7:0] pra [0:0]; reg [0:0] prr = 0; reg [15:0] prd [0:0];
  wire [3:0] drv; wire [7:0] dra [3:0]; reg [3:0] drr = 0; reg [7:0] drd [3:0];
  wire [3:0] dwv; wire [7:0] dwa [3:0]; wire [7:0] dwd [3:0]; reg [3:0] dwr = 0;
  gpu dut (.clk(clk), .reset(reset), .start(start), .done(done),
           .device_control_write_enable(dcr_we), .device_control_data(dcr_data),
           .program_mem_read_valid(prv), .program_mem_read_address(pra),
           .program_mem_read_ready(prr), .program_mem_read_data(prd),
           .data_mem_read_valid(drv), .data_mem_read_address(dra),
           .data_mem_read_ready(drr), .data_mem_read_data(drd),
           .data_mem_write_valid(dwv), .data_mem_write_address(dwa),
           .data_mem_write_data(dwd), .data_mem_write_ready(dwr));
  reg [15:0] pmem [0:255];
  reg [7:0]  dmem [0:255];
  always #5 clk = ~clk;
  integer i;
  always @(posedge clk) begin
    prr[0] <= prv[0]; prd[0] <= pmem[pra[0]];
    for (i = 0; i < 4; i = i + 1) begin
      drr[i] <= drv[i]; drd[i] <= dmem[dra[i]];
      dwr[i] <= dwv[i]; if (dwv[i]) dmem[dwa[i]] <= dwd[i];
    end
  end
  integer cycles, k, err;
  reg mm;
  initial begin
    for (k = 0; k < 256; k = k + 1) begin pmem[k] = 0; dmem[k] = 0; end
    mm = $test$plusargs("matmul");
    if (mm) begin
      pmem[0]=16'b0101000011011110; pmem[1]=16'b0011000000001111; pmem[2]=16'b1001000100000001;
      pmem[3]=16'b1001001000000010; pmem[4]=16'b1001001100000000; pmem[5]=16'b1001010000000100;
      pmem[6]=16'b1001010100001000; pmem[7]=16'b0110011000000010; pmem[8]=16'b0101011101100010;
      pmem[9]=16'b0100011100000111; pmem[10]=16'b1001100000000000; pmem[11]=16'b1001100100000000;
      pmem[12]=16'b0101101001100010; pmem[13]=16'b0011101010101001; pmem[14]=16'b0011101010100011;
      pmem[15]=16'b0111101010100000; pmem[16]=16'b0101101110010010; pmem[17]=16'b0011101110110111;
      pmem[18]=16'b0011101110110100; pmem[19]=16'b0111101110110000; pmem[20]=16'b0101110010101011;
      pmem[21]=16'b0011100010001100; pmem[22]=16'b0011100110010001; pmem[23]=16'b0010000010010010;
      pmem[24]=16'b0001100000001100; pmem[25]=16'b0011100101010000; pmem[26]=16'b1000000010011000;
      pmem[27]=16'b1111000000000000;
      for (k = 0; k < 4; k = k + 1) begin dmem[k] = k + 1; dmem[4 + k] = k + 1; end
      dcr_data = 4;
    end else begin
      pmem[0]=16'b0101000011011110; pmem[1]=16'b0011000000001111; pmem[2]=16'b1001000100000000;
      pmem[3]=16'b1001001000001000; pmem[4]=16'b1001001100010000; pmem[5]=16'b0011010000010000;
      pmem[6]=16'b0111010001000000; pmem[7]=16'b0011010100100000; pmem[8]=16'b0111010101010000;
      pmem[9]=16'b0011011001000101; pmem[10]=16'b0011011100110000; pmem[11]=16'b1000000001110110;
      pmem[12]=16'b1111000000000000;
      for (k = 0; k < 8; k = k + 1) begin dmem[k] = k; dmem[8 + k] = k; end
      dcr_data = 8;
    end
    @(posedge clk); reset = 0;
    dcr_we = 1; @(posedge clk); dcr_we = 0;
    start = 1; cycles = 0;
    while (done !== 1'b1 && cycles < 100000) begin @(posedge clk); cycles = cycles + 1; end
    err = 0;
    if (!mm) begin
      for (k = 0; k < 8; k = k + 1) if (dmem[16 + k] != 2 * k) err = err + 1;
    end else begin
      // C = A * B with A = B = [[1, 2], [3, 4]]: [[7, 10], [15, 22]]
      if (dmem[8] != 7 || dmem[9] != 10 || dmem[10] != 15 || dmem[11] != 22) err = 1;
    end
    $display("tiny-gpu %0s: %0d cycles, %0d errors", mm ? "matmul 2x2" : "matadd 1x8", cycles, err);
    $finish;
  end
endmodule
