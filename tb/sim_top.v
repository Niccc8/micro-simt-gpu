`default_nettype none
// sim_top - Simulation top: mgpu_top connected to the SDRAM model (simulation only).
//
// Purpose:     cocotb drives the host byte stream and reads status. The SDRAM model holds
//              global memory and checks the controller timing.
// Ports:       As mgpu_top, without the SDRAM pins, plus the model's dump and error ports.
// Assumptions: InitCycles is short in simulation; the model does not check the 200 us wait.
module sim_top #(
  parameter integer NumWarps   = 16,
  parameter integer NumLanes   = 8,
  parameter integer InitCycles = 100,
  parameter integer ClkKhz     = 75000,   // v6: the board clock (SDRAM timing, scan-out)
  parameter integer ImemAw     = 11,
  parameter integer LsuSlots   = 4,
  parameter integer FpuDepth   = 64,
  parameter integer FpuOut     = 16
) (
  input  wire        clk_i,
  input  wire        rst_ni,
  input  wire        rx_valid_i,
  input  wire [7:0]  rx_data_i,
  output wire        rx_ready_o,
  output wire        tx_valid_o,
  output wire [7:0]  tx_data_o,
  input  wire        tx_ready_i,
  output wire [3:0]  status_o,
  output wire [3:0]  vga_r_o,
  output wire [3:0]  vga_g_o,
  output wire [3:0]  vga_b_o,
  output wire        vga_hs_o,
  output wire        vga_vs_o,
  input  wire        dump_i,
  input  wire [31:0] dump_lo_i,
  input  wire [31:0] dump_hi_i,
  output wire [31:0] sdram_errors_o
);
  wire        cke, cs_n, ras_n, cas_n, we_n, dq_oe;
  wire [1:0]  ba, dqm;
  wire [12:0] a;
  wire [15:0] dq_to_mem, dq_from_mem;

  mgpu_top #(.NumWarps(NumWarps), .NumLanes(NumLanes), .InitCycles(InitCycles), .ClkKhz(ClkKhz),
             .ImemAw(ImemAw), .LsuSlots(LsuSlots),
             .FpuDepth(FpuDepth), .FpuOut(FpuOut)) u_dut (
    .clk_i      (clk_i),
    .rst_ni     (rst_ni),
    .rx_valid_i (rx_valid_i),
    .rx_data_i  (rx_data_i),
    .rx_ready_o (rx_ready_o),
    .tx_valid_o (tx_valid_o),
    .tx_data_o  (tx_data_o),
    .tx_ready_i (tx_ready_i),
    .sd_cke_o   (cke),
    .sd_cs_no   (cs_n),
    .sd_ras_no  (ras_n),
    .sd_cas_no  (cas_n),
    .sd_we_no   (we_n),
    .sd_ba_o    (ba),
    .sd_a_o     (a),
    .sd_dqm_o   (dqm),
    .sd_dq_o    (dq_to_mem),
    .sd_dq_oe_o (dq_oe),
    .sd_dq_i    (dq_from_mem),
    .vga_r_o    (vga_r_o),
    .vga_g_o    (vga_g_o),
    .vga_b_o    (vga_b_o),
    .vga_hs_o   (vga_hs_o),
    .vga_vs_o   (vga_vs_o),
    .status_o   (status_o)
  );

  sdram_model #(.ClkKhz(ClkKhz)) u_sdram (
    .clk_i     (clk_i),
    .rst_ni    (rst_ni),
    .cke_i     (cke),
    .cs_ni     (cs_n),
    .ras_ni    (ras_n),
    .cas_ni    (cas_n),
    .we_ni     (we_n),
    .ba_i      (ba),
    .a_i       (a),
    .dqm_i     (dqm),
    .dq_i      (dq_to_mem),
    .dq_oe_i   (dq_oe),
    .dq_o      (dq_from_mem),
    .dump_i    (dump_i),
    .dump_lo_i (dump_lo_i),
    .dump_hi_i (dump_hi_i),
    .errors_o  (sdram_errors_o)
  );
endmodule
`default_nettype wire
