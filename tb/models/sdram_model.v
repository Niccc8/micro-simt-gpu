`default_nettype none
// sdram_model - Behavioral model of a 32M x 16 SDR SDRAM with timing checks (simulation only).
//
// Purpose:     Stores data like the device and reports protocol and timing violations:
//              tRCD, tRP, tRC, tRAS, tWR, refresh interval, access to a closed bank,
//              activate of an open bank, refresh with open banks, bus contention.
// Ports:       Device pins with DQ split into dq_i (from the controller), dq_oe_i, dq_o.
//              rst_ni: the controller's reset; the refresh checks pause until its next mode
//              register set (a test that resets the controller re-runs its power-up).
//              errors_o counts violations. load/dump use $readmemh/$writememh with plusargs
//              +sdram_load=<file> (at time 0) and +sdram_dump=<file> (on dump_i rising edge,
//              half-word range dump_lo_i .. dump_hi_i).
// Latency:     A beat for a READ seen at edge s is on dq_o during the cycle before edge
//              s + CasLat, so a registered input in the controller captures it at that edge.
// Assumptions: Burst length 8, sequential, burst writes (the controller's mode). The device
//              clock equals the controller clock (no phase shift in simulation).
module sdram_model #(
  parameter integer ClkKhz  = 50000,
  parameter integer TrcdNs  = 20,
  parameter integer TrpNs   = 20,
  parameter integer TrcNs   = 66,
  parameter integer TrasNs  = 42,
  parameter integer TwrNs   = 14,
  parameter integer TrefiNs = 7813,
  parameter integer Words   = 1 << 25,
  // The controller XORs the bank bits with the folded row bits (sdram_ctrl). The model undoes
  // it, so it stores every word at the controller's byte address and image files stay linear.
  parameter integer BankHash = 1
) (
  input  wire        clk_i,
  input  wire        rst_ni,
  input  wire        cke_i,
  input  wire        cs_ni,
  input  wire        ras_ni,
  input  wire        cas_ni,
  input  wire        we_ni,
  input  wire [1:0]  ba_i,
  input  wire [12:0] a_i,
  input  wire [1:0]  dqm_i,
  input  wire [15:0] dq_i,
  input  wire        dq_oe_i,
  output reg  [15:0] dq_o,
  input  wire        dump_i,
  input  wire [31:0] dump_lo_i,
  input  wire [31:0] dump_hi_i,
  output reg  [31:0] errors_o
);
  // Datasheet minimums in cycles (rounded up). The checks use the -7 grade, which is looser
  // than the controller's own conservative settings, so a violation is a real bug.
  function integer cyc(input integer ns);
    cyc = (ns * ClkKhz + 999999) / 1000000;
  endfunction
  localparam integer TRCD = cyc(TrcdNs), TRP = cyc(TrpNs), TRC = cyc(TrcNs),
                     TRAS = cyc(TrasNs), TWR = cyc(TwrNs), TREFI = cyc(TrefiNs);

  reg [15:0] mem [0:Words-1];

  reg [8*256-1:0] fname;
  initial begin
    errors_o = 32'd0;
    dq_o     = 16'd0;
    if ($value$plusargs("sdram_load=%s", fname)) $readmemh(fname, mem);
  end

  reg dump_q = 1'b0;
  always @(posedge clk_i) begin
    dump_q <= dump_i;
    if (dump_i && !dump_q && $value$plusargs("sdram_dump=%s", fname))
      $writememh(fname, mem, dump_lo_i, dump_hi_i);
  end

  // Linear bank of a device bank (sdram_ctrl bank hash, D-38).
  function [1:0] lin_bank(input [12:0] r, input [1:0] b);
    begin
      lin_bank = (BankHash != 0) ? b ^ r[1:0] ^ r[3:2] ^ r[5:4] ^ r[7:6] ^ r[9:8] ^ r[11:10] ^
                                   {1'b0, r[12]} : b;
    end
  endfunction

  // Bank state and history (cycle numbers).
  integer cyc_n = 0;
  reg [3:0]  open;
  reg [12:0] row [0:3];
  integer t_act [0:3], t_pre [0:3], t_wr [0:3];
  integer t_ref, t_mrs, cas_lat;
  integer i;
  initial begin
    open = 4'd0; t_ref = 0; t_mrs = -1; cas_lat = 2;
    for (i = 0; i < 4; i = i + 1) begin t_act[i] = -1000; t_pre[i] = -1000; t_wr[i] = -1000; end
  end

  // Write burst state
  integer    wr_left = 0;
  reg [24:0] wr_addr;
  reg [1:0]  wr_bank;
  // Read burst state: beats are placed in a delay line indexed by output cycle.
  reg [24:0] rd_addr [0:15];
  reg [15:0] rd_valid;

  task automatic fail(input [8*64-1:0] what);
    begin
      errors_o = errors_o + 1;
      $display("SDRAM_MODEL_ERROR cycle %0d: %0s", cyc_n, what);
    end
  endtask

  wire [2:0] cmd = {ras_ni, cas_ni, we_ni};
  localparam [2:0] NOP = 3'b111, ACT = 3'b011, RD = 3'b101, WR = 3'b100, PRE = 3'b010,
                   REF = 3'b001, MRS = 3'b000;

  integer b;
  always @(posedge clk_i) begin
    cyc_n = cyc_n + 1;

    if (!rst_ni) t_mrs = -1;
    // Continue a write burst.
    if (wr_left > 0) begin
      if (!cs_ni && cmd != NOP) fail("command during write burst");
      if (!dq_oe_i) fail("write burst without DQ drive");
      if (!dqm_i[0]) mem[wr_addr][7:0]  = dq_i[7:0];
      if (!dqm_i[1]) mem[wr_addr][15:8] = dq_i[15:8];
      wr_addr = {wr_addr[24:3], wr_addr[2:0] + 3'd1};
      wr_left = wr_left - 1;
      t_wr[wr_bank] = cyc_n;
    end

    if (!cs_ni && cke_i) begin
      case (cmd)
        ACT: begin
          if (t_mrs < 0) fail("ACT before mode register set");
          if (open[ba_i]) fail("ACT to an open bank");
          if (cyc_n - t_act[ba_i] < TRC) fail("tRC violated");
          if (cyc_n - t_pre[ba_i] < TRP) fail("tRP violated before ACT");
          if (cyc_n - t_ref < TRC) fail("tRFC violated");
          open[ba_i] = 1'b1;
          row[ba_i]  = a_i;
          t_act[ba_i] = cyc_n;
        end
        RD, WR: begin
          if (!open[ba_i]) fail("READ/WRITE to a closed bank");
          if (cyc_n - t_act[ba_i] < TRCD) fail("tRCD violated");
          if (a_i[10]) fail("auto-precharge not expected");
          if (a_i[2:0] != 3'd0) fail("burst not aligned to 8");
          if (cmd == WR) begin
            if (!dq_oe_i) fail("WRITE without DQ drive");
            wr_addr = {row[ba_i], lin_bank(row[ba_i], ba_i), a_i[9:0]};
            wr_bank = ba_i;
            if (!dqm_i[0]) mem[wr_addr][7:0]  = dq_i[7:0];
            if (!dqm_i[1]) mem[wr_addr][15:8] = dq_i[15:8];
            wr_addr = {wr_addr[24:3], wr_addr[2:0] + 3'd1};
            wr_left = 7;
            t_wr[ba_i] = cyc_n;
          end else begin
            for (b = 0; b < 8; b = b + 1)
              rd_addr[(cyc_n + cas_lat - 1 + b) % 16] = {row[ba_i], lin_bank(row[ba_i], ba_i),
                                                         a_i[9:3], b[2:0]};
            for (b = 0; b < 8; b = b + 1)
              rd_valid[(cyc_n + cas_lat - 1 + b) % 16] = 1'b1;
          end
        end
        PRE: begin
          for (b = 0; b < 4; b = b + 1) begin
            if ((a_i[10] || ba_i == b[1:0]) && open[b]) begin
              if (cyc_n - t_act[b] < TRAS) fail("tRAS violated");
              if (cyc_n - t_wr[b] < TWR) fail("tWR violated");
              open[b]  = 1'b0;
              t_pre[b] = cyc_n;
            end
          end
        end
        REF: begin
          if (open != 4'd0) fail("REFRESH with open banks");
          for (b = 0; b < 4; b = b + 1) if (cyc_n - t_pre[b] < TRP) fail("tRP violated before REF");
          if (cyc_n - t_ref < TRC) fail("tRFC violated (REF to REF)");
          // Allow 64 cycles of slack for a request in progress when refresh falls due.
          if (t_mrs >= 0 && cyc_n - t_ref > TREFI + 64) fail("refresh interval exceeded");
          t_ref = cyc_n;
        end
        MRS: begin
          if (open != 4'd0) fail("MRS with open banks");
          if (a_i[2:0] != 3'b011 || a_i[3] || a_i[9]) fail("unexpected mode (need BL8 seq)");
          cas_lat = a_i[6:4];
          t_mrs   = cyc_n;
        end
        default: ;
      endcase
    end
    if (t_mrs >= 0 && cyc_n - t_ref > TREFI + 64 && t_ref != 0) begin
      fail("refresh overdue");
      t_ref = cyc_n;   // report once per interval
    end

    // Drive read data for the cycle that ends at the next edge.
    if (rd_valid[cyc_n % 16]) begin
      if (dq_oe_i) fail("bus contention: read data while controller drives DQ");
      dq_o <= mem[rd_addr[cyc_n % 16]];   // non-blocking: the controller samples at this edge
      rd_valid[cyc_n % 16] = 1'b0;
    end else begin
      dq_o <= 16'h0000;
    end
  end

  initial rd_valid = 16'd0;
endmodule
`default_nettype wire
