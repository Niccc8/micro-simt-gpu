`default_nettype none
// vga_scan - VGA scan-out of a 320 x 240 framebuffer in SDRAM at 640 x 480, 60 Hz (v5).
//
// Purpose:     Reads the framebuffer one source line ahead into a line buffer (two halves,
//              in M9K) and shows each source pixel as 2 x 2 display pixels. A framebuffer
//              pixel is 16 bits: {4'd0, R[3:0], G[3:0], B[3:0]}; a source line is 640 bytes,
//              40 SDRAM lines, row after row.
// Ports:       en_i: scan-out on (off: no SDRAM reads, black output).
//              fb_line_i: SDRAM line address (byte address / 16) of the framebuffer to show.
//              It is sampled once per frame, two lines before line 0, so a change takes
//              effect at the next frame (no tearing).
//              frame_o: pulses once per frame (at the start of vertical sync).
//              m_*: one line-read client of mem_arb (request until grant; responses in order).
//              vga_*: to the DAC pins (hs and vs active low).
// Latency:     Pixel and syncs: registered at the end of their pixel (one pixel later).
//              Row s (shown first on display line 2s) is read in the 2 lines before it.
// Assumptions: ClkPerPix >= 2 (the line buffer is read in the first cycle of a pixel).
//              clk_i = 75 MHz (v6): one pixel every ClkPerPix = 3 cycles gives 25.0 MHz
//              (v5: 50 MHz, 2 cycles): 640 x 480 at 60.1 Hz with 520 lines (D-60), inside
//              the tolerance of VGA monitors. The arbiter grants this client within a few
//              requests (round-robin), so 40 line reads fit in the 2 display lines (4,800
//              cycles at 75 MHz) of one source line.
module vga_scan #(
  parameter integer ClkPerPix = 2
) (
  input  wire         clk_i,
  input  wire         rst_ni,
  input  wire         en_i,
  input  wire [21:0]  fb_line_i,
  output reg          frame_o,
  output reg          m_req_o,
  output wire [21:0]  m_line_o,
  input  wire         m_gnt_i,
  input  wire         m_rvalid_i,
  /* verilator lint_off UNUSEDSIGNAL */   // bits [15:12] of each pixel are not used
  input  wire [127:0] m_rdata_i,
  /* verilator lint_on UNUSEDSIGNAL */
  output reg  [3:0]   vga_r_o,
  output reg  [3:0]   vga_g_o,
  output reg  [3:0]   vga_b_o,
  output reg          vga_hs_o,
  output reg          vga_vs_o
);
  // 640 x 480 timing: visible, front porch, sync, back porch (total 800 x 520). v6: the vertical
  // back porch is 28 lines (VGA: 33), so a 25.0 MHz pixel clock gives 60.1 Hz (VGA 525 lines:
  // 59.5 Hz) and the display can show 60 frames per second (D-60).
  localparam [9:0]  HVis = 10'd640, HFp = 10'd16, HSync = 10'd96, HBp = 10'd48;
  localparam [9:0]  VVis = 10'd480, VFp = 10'd10, VSync = 10'd2,  VBp = 10'd28;
  localparam [9:0]  HTot = HVis + HFp + HSync + HBp;
  localparam [9:0]  VTot = VVis + VFp + VSync + VBp;
  localparam [5:0]  LinesPerRow = 6'd40;  // SDRAM lines per source row

  // ---------------------------------------------------------------------------------------
  // Timing counters.
  // ---------------------------------------------------------------------------------------
  reg [1:0] pdiv_q;
  reg [9:0] hc_q, vc_q;
  wire      pix = pdiv_q == ClkPerPix[1:0] - 2'd1;
  wire      eol = pix && hc_q == HTot - 10'd1;

  // ---------------------------------------------------------------------------------------
  // Line fetch. Source row s goes to buffer half s[0]. Row 0 is read during display lines
  // VTot-2 and VTot-1 (blanking). Row s (s >= 1) is read during display lines 2s-1 and 2s
  // (the read starts at the end of line 2s-2), while row s-1 is shown from the other half;
  // row s is first shown on line 2s, so the read has 2 lines (3,200 cycles).
  // ---------------------------------------------------------------------------------------
  reg  [21:0] fb_q;          // framebuffer of the current frame
  reg  [7:0]  row_q;         // source row being read
  reg  [5:0]  nreq_q;        // requests sent for this row
  reg  [5:0]  nrsp_q;        // responses received for this row
  reg         fetch_q;
  wire        start_row0 = eol && vc_q == VTot - 10'd3;           // end of line VTot-3
  wire        start_row  = eol && vc_q < VVis - 10'd2 && !vc_q[0]; // end of line 2s-2
  assign m_line_o = fb_q + {14'd0, row_q} * 22'd40 + {16'd0, nreq_q};

  // Line buffer: 2 halves x 40 entries x 8 pixels x 12 bits.
  wire [95:0] wpix;
  genvar gp;
  generate
  for (gp = 0; gp < 8; gp = gp + 1) begin : g_pix
    assign wpix[gp*12 +: 12] = m_rdata_i[gp*16 +: 12];
  end
  endgenerate
  wire [6:0]  rd_addr;
  wire [95:0] rpix;
  ram_sdp #(.Width(96), .Depth(128)) u_line (
    .clk_i   (clk_i),
    .we_i    (m_rvalid_i && fetch_q),
    .waddr_i ({row_q[0], nrsp_q}),
    .wdata_i (wpix),
    .raddr_i (rd_addr),
    .rdata_o (rpix)
  );

  // ---------------------------------------------------------------------------------------
  // Pixel path. The read address changes only at pixel edges, so in the second cycle of a
  // pixel the line-buffer output is the word of that pixel. The next pixel edge registers
  // the pixel and the syncs together: the outputs are stable for the whole pixel.
  // ---------------------------------------------------------------------------------------
  wire [8:0] sx  = hc_q[9:1];             // source column
  wire [7:0] sy  = vc_q[8:1];             // source row
  wire       vis = hc_q < HVis && vc_q < VVis;
  assign rd_addr = {sy[0], sx[8:3]};
  wire [11:0] px = rpix[sx[2:0]*12 +: 12];

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pdiv_q <= 2'd0; hc_q <= 10'd0; vc_q <= 10'd0;
      fetch_q <= 1'b0; m_req_o <= 1'b0; frame_o <= 1'b0;
      vga_hs_o <= 1'b1; vga_vs_o <= 1'b1; vga_r_o <= 4'd0; vga_g_o <= 4'd0; vga_b_o <= 4'd0;
    end else begin
      frame_o <= 1'b0;
      pdiv_q  <= pix ? 2'd0 : pdiv_q + 2'd1;
      if (pix) begin
        hc_q <= (hc_q == HTot - 10'd1) ? 10'd0 : hc_q + 10'd1;
        if (hc_q == HTot - 10'd1) begin
          vc_q <= (vc_q == VTot - 10'd1) ? 10'd0 : vc_q + 10'd1;
          if (vc_q == VVis + VFp - 10'd1) frame_o <= 1'b1;   // vertical sync starts next line
        end
      end

      // Fetch engine.
      if (en_i && (start_row0 || start_row)) begin
        fetch_q <= 1'b1;
        m_req_o <= 1'b1;
        nreq_q  <= 6'd0;
        nrsp_q  <= 6'd0;
        if (start_row0) begin
          fb_q  <= fb_line_i;
          row_q <= 8'd0;
        end else begin
          row_q <= sy + 8'd1;
        end
      end else begin
        if (m_req_o && m_gnt_i) begin
          nreq_q <= nreq_q + 6'd1;
          if (nreq_q == LinesPerRow - 6'd1) m_req_o <= 1'b0;
        end
        if (m_rvalid_i && fetch_q) begin
          nrsp_q <= nrsp_q + 6'd1;
          if (nrsp_q == LinesPerRow - 6'd1) fetch_q <= 1'b0;
        end
      end

      // Pixel output.
      if (pix) begin
        vga_r_o  <= (vis && en_i) ? px[11:8] : 4'd0;
        vga_g_o  <= (vis && en_i) ? px[7:4]  : 4'd0;
        vga_b_o  <= (vis && en_i) ? px[3:0]  : 4'd0;
        vga_hs_o <= !(hc_q >= HVis + HFp && hc_q < HVis + HFp + HSync);
        vga_vs_o <= !(vc_q >= VVis + VFp && vc_q < VVis + VFp + VSync);
      end
    end
  end

`ifdef FORMAL
  always @(*) if (rst_ni) assert (nrsp_q <= nreq_q || !fetch_q);
`endif
endmodule
`default_nettype wire
