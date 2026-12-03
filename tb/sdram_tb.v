`default_nettype none
// sdram_tb - Unit-test top: sdram_ctrl connected to the SDRAM model (simulation only).
module sdram_tb #(
  parameter integer BankHash = 1
) (
  input  wire         clk_i,
  input  wire         rst_ni,
  input  wire         req_valid_i,
  output wire         req_ready_o,
  input  wire         req_we_i,
  input  wire [21:0]  req_line_i,
  input  wire [127:0] req_wdata_i,
  input  wire [15:0]  req_wmask_i,
  output wire         rsp_valid_o,
  output wire [127:0] rsp_rdata_o,
  output wire [31:0]  errors_o
);
  wire        cke, cs_n, ras_n, cas_n, we_n, dq_oe;
  wire [1:0]  ba, dqm;
  wire [12:0] a;
  wire [15:0] dq_to_mem, dq_from_mem;

  sdram_ctrl #(.InitCycles(100), .BankHash(BankHash)) u_ctrl (
    .clk_i (clk_i), .rst_ni (rst_ni),
    .req_valid_i (req_valid_i), .req_ready_o (req_ready_o), .req_we_i (req_we_i),
    .req_line_i (req_line_i), .req_wdata_i (req_wdata_i), .req_wmask_i (req_wmask_i),
    .rsp_valid_o (rsp_valid_o), .rsp_rdata_o (rsp_rdata_o),
    .sd_cke_o (cke), .sd_cs_no (cs_n), .sd_ras_no (ras_n), .sd_cas_no (cas_n),
    .sd_we_no (we_n), .sd_ba_o (ba), .sd_a_o (a), .sd_dqm_o (dqm),
    .sd_dq_o (dq_to_mem), .sd_dq_oe_o (dq_oe), .sd_dq_i (dq_from_mem)
  );

  sdram_model #(.BankHash(BankHash)) u_sdram (
    .clk_i (clk_i), .rst_ni (rst_ni), .cke_i (cke), .cs_ni (cs_n), .ras_ni (ras_n),
    .cas_ni (cas_n),
    .we_ni (we_n), .ba_i (ba), .a_i (a), .dqm_i (dqm), .dq_i (dq_to_mem),
    .dq_oe_i (dq_oe), .dq_o (dq_from_mem), .dump_i (1'b0), .dump_lo_i (32'd0),
    .dump_hi_i (32'd0), .errors_o (errors_o)
  );
endmodule
`default_nettype wire
