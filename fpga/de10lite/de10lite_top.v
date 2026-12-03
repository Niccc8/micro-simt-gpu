`default_nettype none
// de10lite_top - MGPU on the Terasic DE10-Lite (MAX 10 10M50DAF484C7G).
//
// Purpose:     Board wrapper: PLL, reset synchronizer, JTAG UART host link, SDRAM DQ buffer,
//              status LEDs. Everything else is in rtl/soc/mgpu_top.v.
// Ports:       Board pin names from the Terasic DE10-Lite schematic rev B1.
// Latency:     Reset release: 2 core clock cycles after the PLL locks and KEY[0] is released.
// Assumptions: Core clock = 50 MHz * ClkMul / ClkDiv. DRAM_CLK is the same frequency, shifted by
//              DramPhasePs so that the SDRAM samples commands in the middle of their valid window.
//              KEY[0] is the reset button (active low). LEDR[2:0] = {fault, done, busy}.
module de10lite_top #(
  parameter integer ClkMul      = 1,
  parameter integer ClkDiv      = 1,
  parameter         DramPhasePs = "-3000",
  parameter integer Reconv      = 0          // 0 MinSP-PC, 1 IPDOM stack (v2)
) (
  input  wire        MAX10_CLK1_50,
  input  wire [1:0]  KEY,
  output wire [9:0]  LEDR,
  output wire [12:0] DRAM_ADDR,
  output wire [1:0]  DRAM_BA,
  output wire        DRAM_CAS_N,
  output wire        DRAM_CKE,
  output wire        DRAM_CLK,
  output wire        DRAM_CS_N,
  inout  wire [15:0] DRAM_DQ,
  output wire        DRAM_LDQM,
  output wire        DRAM_RAS_N,
  output wire        DRAM_UDQM,
  output wire        DRAM_WE_N,
  output wire [3:0]  VGA_R,
  output wire [3:0]  VGA_G,
  output wire [3:0]  VGA_B,
  output wire        VGA_HS,
  output wire        VGA_VS
);
  localparam integer ClkKhz = 50000 * ClkMul / ClkDiv;

  // ---------------------------------------------------------------------------------------
  // Clocks: c0 = core, c1 = SDRAM clock (same frequency, phase shifted).
  // ---------------------------------------------------------------------------------------
  wire [4:0] pll_clk;
  wire       pll_locked;
  altpll #(
    .intended_device_family ("MAX 10"),
    .lpm_type               ("altpll"),
    .operation_mode         ("NORMAL"),
    .compensate_clock       ("CLK0"),
    .inclk0_input_frequency (20000),
    .clk0_multiply_by       (ClkMul),
    .clk0_divide_by         (ClkDiv),
    .clk0_duty_cycle        (50),
    .clk0_phase_shift       ("0"),
    .clk1_multiply_by       (ClkMul),
    .clk1_divide_by         (ClkDiv),
    .clk1_duty_cycle        (50),
    .clk1_phase_shift       (DramPhasePs),
    .port_clk0              ("PORT_USED"),
    .port_clk1              ("PORT_USED"),
    .port_locked            ("PORT_USED"),
    .width_clock            (5)
  ) u_pll (
    .inclk  ({1'b0, MAX10_CLK1_50}),
    .clk    (pll_clk),
    .locked (pll_locked)
  );
  wire clk = pll_clk[0];
  assign DRAM_CLK = pll_clk[1];

  // Asynchronous assert, synchronous release (D-06).
  reg [1:0] rst_sync_q;
  always @(posedge clk or negedge pll_locked) begin
    if (!pll_locked) rst_sync_q <= 2'b00;
    else             rst_sync_q <= {rst_sync_q[0], KEY[0]};
  end
  wire rst_n = rst_sync_q[1];

  // ---------------------------------------------------------------------------------------
  // Host link: Intel JTAG UART (D-03). r_* = data to the host, t_* = data from the host.
  // ---------------------------------------------------------------------------------------
  wire       rx_valid, rx_ready, tx_valid, tx_ready;
  wire [7:0] rx_data, tx_data;
  alt_jtag_atlantic #(
    .INSTANCE_ID            (0),
    // 4 KB FIFOs: a 64-byte receive FIFO limits each JTAG transfer and made host writes
    // about 370 bytes/s on the board (v1 board test).
    .LOG2_RXFIFO_DEPTH      (12),
    .LOG2_TXFIFO_DEPTH      (12),
    .SLD_AUTO_INSTANCE_INDEX("YES")
  ) u_jtag (
    .clk     (clk),
    .rst_n   (rst_n),
    .r_dat   (tx_data),
    .r_val   (tx_valid),
    .r_ena   (tx_ready),
    .t_dat   (rx_data),
    .t_dav   (rx_ready),
    .t_ena   (rx_valid),
    .t_pause ()
  );

  // ---------------------------------------------------------------------------------------
  // MGPU
  // ---------------------------------------------------------------------------------------
  wire [15:0] dq_out;
  wire        dq_oe;
  wire [1:0]  dqm;
  wire [2:0]  status;

  mgpu_top #(.ClkKhz(ClkKhz), .InitCycles(ClkKhz / 5), .Reconv(Reconv)) u_mgpu (  // 200 us wait
    .clk_i      (clk),
    .rst_ni     (rst_n),
    .rx_valid_i (rx_valid),
    .rx_data_i  (rx_data),
    .rx_ready_o (rx_ready),
    .tx_valid_o (tx_valid),
    .tx_data_o  (tx_data),
    .tx_ready_i (tx_ready),
    .sd_cke_o   (DRAM_CKE),
    .sd_cs_no   (DRAM_CS_N),
    .sd_ras_no  (DRAM_RAS_N),
    .sd_cas_no  (DRAM_CAS_N),
    .sd_we_no   (DRAM_WE_N),
    .sd_ba_o    (DRAM_BA),
    .sd_a_o     (DRAM_ADDR),
    .sd_dqm_o   (dqm),
    .sd_dq_o    (dq_out),
    .sd_dq_oe_o (dq_oe),
    .sd_dq_i    (DRAM_DQ),
    .vga_r_o    (VGA_R),
    .vga_g_o    (VGA_G),
    .vga_b_o    (VGA_B),
    .vga_hs_o   (VGA_HS),
    .vga_vs_o   (VGA_VS),
    .status_o   (status)
  );
  assign DRAM_DQ   = dq_oe ? dq_out : 16'hzzzz;
  assign DRAM_LDQM = dqm[0];
  assign DRAM_UDQM = dqm[1];

  // Heartbeat on LEDR[9] shows that the core clock runs.
  reg [24:0] beat_q;
  always @(posedge clk) beat_q <= beat_q + 25'd1;
  assign LEDR = {beat_q[24], 6'd0, status};
endmodule
`default_nettype wire
