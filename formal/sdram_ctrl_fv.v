`default_nettype none
// sdram_ctrl_fv - Formal harness for sdram_ctrl.
// An independent shadow model at the device pins checks every command: no READ/WRITE to a
// closed bank, no ACTIVATE to an open bank, tRCD, tRP, tRC, tRAS, tWR, refresh only with all
// banks closed, refresh interval, no command inside a write burst. It also checks the
// request/response protocol: one response per accepted request, in order, within a bound.
// v3: up to 2 requests in flight; read data and bus turnaround (WRITE, PRECHARGE after READ).
module sdram_ctrl_fv #(
  parameter integer ClkKhz = 50000
) (
  input wire         clk_i,
  input wire         rst_ni,
  input wire         req_valid_i,
  input wire         req_we_i,
  input wire [21:0]  req_line_i,
  input wire [127:0] req_wdata_i,
  input wire [15:0]  req_wmask_i,
  input wire [15:0]  sd_dq_i
);
  function integer cyc(input integer ns);
    begin
      cyc = (ns * ClkKhz + 999999) / 1000000;
      if (cyc < 1) cyc = 1;
    end
  endfunction
  localparam integer TRCD = cyc(20), TRP = cyc(20), TRC = cyc(70), TRAS = cyc(49),
                     TWR = cyc(15), TREFI = cyc(7800);

  wire req_ready, rsp_valid, cs_n, ras_n, cas_n, we_n, cke, dq_oe;
  wire [1:0] ba, dqm;
  wire [12:0] a;
  wire [15:0] dq_o;
  wire [127:0] rsp_rdata;

  sdram_ctrl #(.ClkKhz(ClkKhz), .InitCycles(3)) u_dut (
    .clk_i (clk_i), .rst_ni (rst_ni),
    .req_valid_i (req_valid_i), .req_ready_o (req_ready), .req_we_i (req_we_i),
    .req_line_i (req_line_i), .req_wdata_i (req_wdata_i), .req_wmask_i (req_wmask_i),
    .rsp_valid_o (rsp_valid), .rsp_rdata_o (rsp_rdata),
    .sd_cke_o (cke), .sd_cs_no (cs_n), .sd_ras_no (ras_n), .sd_cas_no (cas_n),
    .sd_we_no (we_n), .sd_ba_o (ba), .sd_a_o (a), .sd_dqm_o (dqm),
    .sd_dq_o (dq_o), .sd_dq_oe_o (dq_oe), .sd_dq_i (sd_dq_i)
  );

  reg init = 1'b1;
  always @(posedge clk_i) init <= 1'b0;
  always @(*) if (init) assume (!rst_ni);
  always @(*) if (!init) assume (rst_ni);

  // A request stays valid and stable until it is accepted.
  reg         hold_q = 1'b0;
  reg [150:0] req_q;
  always @(posedge clk_i) begin
    hold_q <= req_valid_i && !req_ready;
    req_q  <= {req_we_i, req_line_i, req_wdata_i};
  end
  always @(*) if (hold_q) assume (req_valid_i && {req_we_i, req_line_i, req_wdata_i} == req_q);

  // Shadow state, from the pins.
  wire [2:0] cmd = {ras_n, cas_n, we_n};
  localparam [2:0] ACT = 3'b011, RD = 3'b101, WR = 3'b100, PRE = 3'b010, REF = 3'b001,
                   MRS = 3'b000;
  reg [3:0] open = 4'd0;
  reg       mode_set = 1'b0;
  reg [7:0] since_act [0:3];
  reg [7:0] since_pre [0:3];
  reg [7:0] since_wr  [0:3];
  reg [9:0] since_ref = 10'd0;
  reg [3:0] burst = 4'd0;      // write beats still to come
  integer b;
  initial for (b = 0; b < 4; b = b + 1) begin
    since_act[b] = 8'hFF; since_pre[b] = 8'hFF; since_wr[b] = 8'h7F;
  end

  always @(posedge clk_i) begin
    for (b = 0; b < 4; b = b + 1) begin
      if (since_act[b] != 8'hFF) since_act[b] <= since_act[b] + 8'd1;
      if (since_pre[b] != 8'hFF) since_pre[b] <= since_pre[b] + 8'd1;
      if (since_wr[b]  != 8'h7F) since_wr[b]  <= since_wr[b] + 8'd1;   // signed; saturates at +127
    end
    if (since_ref != 10'h3FF) since_ref <= since_ref + 10'd1;
    if (burst != 4'd0) burst <= burst - 4'd1;
    if (rst_ni && !cs_n) begin
      case (cmd)
        ACT: begin open[ba] <= 1'b1; since_act[ba] <= 8'd1; end
        WR:  begin burst <= 4'd7; since_wr[ba] <= 8'd1 - 8'd8; end   // counts from last beat
        PRE: for (b = 0; b < 4; b = b + 1)
               if (a[10] || ba == b[1:0]) begin
                 if (open[b]) since_pre[b] <= 8'd1;
                 open[b] <= 1'b0;
               end
        REF: since_ref <= 10'd1;
        MRS: mode_set <= 1'b1;
        default: ;
      endcase
    end
  end

  // Commands obey the device rules.
  always @(*) begin
    if (rst_ni && !init && !cs_n) begin
      if (burst != 4'd0) assert (cmd == 3'b111);
      case (cmd)
        ACT: begin
          assert (mode_set && !open[ba]);
          assert (since_act[ba] >= TRC && since_pre[ba] >= TRP && since_ref >= TRC);
        end
        RD, WR: begin
          assert (open[ba] && since_act[ba] >= TRCD && !a[10]);
        end
        PRE: begin
          for (b = 0; b < 4; b = b + 1)
            if ((a[10] || ba == b[1:0]) && open[b])
              assert (since_act[b] >= TRAS && $signed(since_wr[b]) >= TWR);
        end
        REF: begin
          assert (open == 4'd0);
        end
        default: ;
      endcase
    end
  end

  // Refresh keeps its interval once the device is set up (64 cycles of slack for an access).
  always @(*) if (mode_set && rst_ni) assert (since_ref <= TREFI + 64);

  // Read data on the bus: no WRITE until the device has driven all 8 beats and released DQ,
  // and no PRECHARGE (it would cut the burst) until the last beat minus (CL - 1).
  localparam integer CL = 2;
  reg [7:0] since_rd = 8'hFF;
  always @(posedge clk_i) begin
    if (since_rd != 8'hFF) since_rd <= since_rd + 8'd1;
    if (rst_ni && !cs_n && cmd == RD) since_rd <= 8'd1;
  end
  always @(*) begin
    if (rst_ni && !init && !cs_n) begin
      if (cmd == WR) assert (since_rd >= CL + 9);
      if (cmd == PRE || cmd == REF) assert (since_rd >= 8);
    end
  end

  // Responses: one per accepted request, in order, at most 2 in flight, each within 64 cycles
  // of the previous response (or of its own acceptance when it is the oldest).
  reg [1:0] pend = 2'd0;
  reg [6:0] pend_age = 7'd0;
  always @(posedge clk_i) begin
    pend <= pend + {1'b0, req_valid_i && req_ready} - {1'b0, rsp_valid};
    if (rsp_valid || pend == 2'd0) pend_age <= 7'd0;
    else pend_age <= pend_age + 7'd1;
  end
  always @(*) begin
    if (rst_ni && !init) begin
      if (rsp_valid) assert (pend != 2'd0);
      assert (pend <= 2'd2);
      if (pend == 2'd2) assert (!req_ready || rsp_valid);
      assert (pend_age < 7'd64);
    end
  end
endmodule
`default_nettype wire
