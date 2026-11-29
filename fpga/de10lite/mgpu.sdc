# mgpu.sdc - Timing constraints for MGPU on the DE10-Lite.
create_clock -name clk50 -period 20.000 [get_ports {MAX10_CLK1_50}]
derive_pll_clocks
derive_clock_uncertainty

# JTAG (USB Blaster) clock, asynchronous to the core.
create_clock -name altera_reserved_tck -period 100.000 [get_ports {altera_reserved_tck}]
set_clock_groups -asynchronous -group [get_clocks {altera_reserved_tck}]

# SDRAM I/O, relative to the clock at the DRAM_CLK pin.
# IS42S16320D -7 at CL2: tAC <= 6.0 ns, tOH >= 2.7 ns, tIS = 1.5 ns, tIH = 0.8 ns.
# Board trace delay is taken as 0.5 ns each way. These values set up the input and output
# paths; the board test (docs/v0.md) confirms the read capture cycle (RdExtra).
create_generated_clock -name sdram_clk -source [get_pins {u_pll|auto_generated|pll1|clk[1]}] \
    [get_ports {DRAM_CLK}]
set_output_delay -clock sdram_clk -max  2.0 [get_ports {DRAM_ADDR[*] DRAM_BA[*] DRAM_CAS_N DRAM_CKE DRAM_CS_N DRAM_DQ[*] DRAM_LDQM DRAM_RAS_N DRAM_UDQM DRAM_WE_N}]
set_output_delay -clock sdram_clk -min -1.3 [get_ports {DRAM_ADDR[*] DRAM_BA[*] DRAM_CAS_N DRAM_CKE DRAM_CS_N DRAM_DQ[*] DRAM_LDQM DRAM_RAS_N DRAM_UDQM DRAM_WE_N}]
set_input_delay  -clock sdram_clk -max  6.5 [get_ports {DRAM_DQ[*]}]
set_input_delay  -clock sdram_clk -min  3.2 [get_ports {DRAM_DQ[*]}]

# Keys and LEDs are slow human interfaces.
set_false_path -from [get_ports {KEY[*]}]
set_false_path -to   [get_ports {LEDR[*]}]

# Read data launched by a DRAM_CLK edge is captured by the core register one core cycle
# later than the nearest edge pair (sdram_ctrl captures CasLat + 2 cycles after READ).
set core_clk [get_clocks {u_pll|auto_generated|pll1|clk[0]}]
set_multicycle_path -setup -end 2 -from [get_clocks {sdram_clk}] -to $core_clk
set_multicycle_path -hold  -end 1 -from [get_clocks {sdram_clk}] -to $core_clk
