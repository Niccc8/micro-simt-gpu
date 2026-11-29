`default_nettype none
// sdram_ctrl - SDR SDRAM controller for one 32M x 16 device (IS42S16320D class).
//
// Purpose:     Reads and writes 16-byte lines (one burst of 8 half-words). Keeps one row open
//              per bank. Inserts auto-refresh every TrefiNs.
// Ports:       req_*: valid/ready request. req_line_i is the 16-byte line number (byte address
//              bits [25:4]). req_wmask_i has one bit per byte; 1 = write the byte.
//              rsp_valid_o pulses once per request: with read data for reads, as an
//              acknowledge for writes.
//              sd_*: device pins. DQ is split into sd_dq_o/sd_dq_oe_o/sd_dq_i; the board top
//              makes the tri-state buffer.
// Latency:     Row hit read: request accept to rsp_valid_o = CasLat + RdExtra + 10 cycles.
//              Row miss adds tRP + tRCD. One request is served at a time (v0).
// Assumptions: All outputs are registered, and sd_dq_i is registered once, so a beat sent by
//              the device CasLat edges after it sees READ is captured CasLat + 2 edges after
//              the controller drives READ. RdExtra adds board delay cycles.
//              Address map: column = addr[10:1], bank = addr[12:11], row = addr[25:13].
//              Timing defaults are the slowest IS42S16320D grade, rounded up to cycles (D-05).
module sdram_ctrl #(
  parameter integer ClkKhz     = 50000,
  parameter integer CasLat     = 2,
  parameter integer RdExtra    = 0,
  parameter integer InitCycles = 10000,  // >= 200 us at ClkKhz on the board
  parameter integer TrcdNs     = 20,
  parameter integer TrpNs      = 20,
  parameter integer TrcNs      = 70,
  parameter integer TrasNs     = 49,
  parameter integer TwrNs      = 15,
  parameter integer TrefiNs    = 7800
) (
  input  wire         clk_i,
  input  wire         rst_ni,
  // Request
  input  wire         req_valid_i,
  output wire         req_ready_o,
  input  wire         req_we_i,
  input  wire [21:0]  req_line_i,
  input  wire [127:0] req_wdata_i,
  input  wire [15:0]  req_wmask_i,
  // Response
  output reg          rsp_valid_o,
  output reg  [127:0] rsp_rdata_o,
  // Device
  output wire         sd_cke_o,
  output wire         sd_cs_no,
  output wire         sd_ras_no,
  output wire         sd_cas_no,
  output wire         sd_we_no,
  output reg  [1:0]   sd_ba_o,
  output reg  [12:0]  sd_a_o,
  output reg  [1:0]   sd_dqm_o,
  output reg  [15:0]  sd_dq_o,
  output reg          sd_dq_oe_o,
  input  wire [15:0]  sd_dq_i
);
  // Nanoseconds to cycles, rounded up, at least 1.
  function integer cyc(input integer ns);
    begin
      cyc = (ns * ClkKhz + 999999) / 1000000;
      if (cyc < 1) cyc = 1;
    end
  endfunction

  localparam integer TRCD  = cyc(TrcdNs);
  localparam integer TRP   = cyc(TrpNs);
  localparam integer TRC   = cyc(TrcNs);
  localparam integer TRAS  = cyc(TrasNs);
  localparam integer TWR   = cyc(TwrNs) + 1;   // + 1: count from the last data beat
  localparam integer TREFI = cyc(TrefiNs) - 1;
  localparam integer TMRD  = 2;
  localparam integer RDCAP = CasLat + 2 + RdExtra;  // cycles from READ to beat 0 capture

  // Commands {ras_n, cas_n, we_n}; cs_n is always 0.
  localparam [2:0] CMD_NOP = 3'b111, CMD_ACT = 3'b011, CMD_RD = 3'b101, CMD_WR = 3'b100,
                   CMD_PRE = 3'b010, CMD_REF = 3'b001, CMD_MRS = 3'b000;

  localparam [3:0] ST_INIT = 4'd0, ST_INIT_PRE = 4'd1, ST_INIT_REF = 4'd2, ST_INIT_MRS = 4'd3,
                   ST_IDLE = 4'd4, ST_WAIT = 4'd5, ST_ACCESS = 4'd6, ST_READ = 4'd7,
                   ST_WRITE = 4'd8, ST_REF = 4'd9;

  reg [3:0]   state_q, next_q;     // next_q: state after ST_WAIT
  reg [15:0]  wait_q;
  reg [2:0]   cmd_q;
  reg [3:0]   open_q;              // bank has an open row
  reg [51:0]  row_q;               // open row per bank, 13 bits each
  reg [15:0]  trc_q, tras_q;       // per-bank counters, 4 bits each
  reg [15:0]  refi_q;
  reg         ref_due_q;
  reg [1:0]   init_ref_q;
  reg [4:0]   cnt_q;               // burst beat counter
  reg [15:0]  dq_in_q;

  // Latched request
  reg         we_q;
  reg [21:0]  line_q;
  reg [127:0] wdata_q;
  reg [15:0]  wmask_q;

  wire [1:0]  bank = line_q[8:7];
  wire [12:0] row  = line_q[21:9];
  wire [6:0]  col8 = line_q[6:0];  // column / 8

  assign sd_cke_o  = 1'b1;
  assign sd_cs_no  = 1'b0;
  assign sd_ras_no = cmd_q[2];
  assign sd_cas_no = cmd_q[1];
  assign sd_we_no  = cmd_q[0];

  assign req_ready_o = (state_q == ST_IDLE) && !ref_due_q;

  wire [3:0] bank_onehot = 4'b0001 << bank;
  wire       row_hit     = open_q[bank] && row_q[bank*13 +: 13] == row;
  wire       all_ras_ok  = tras_q == 16'd0;
  wire [2:0] beat        = cnt_q[2:0];
  wire [4:0] rd_beat     = cnt_q - RDCAP[4:0];

  integer b;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= ST_INIT;
      wait_q      <= InitCycles[15:0];
      cmd_q       <= CMD_NOP;
      open_q      <= 4'd0;
      trc_q       <= 16'd0;
      tras_q      <= 16'd0;
      refi_q      <= TREFI[15:0];
      ref_due_q   <= 1'b0;
      rsp_valid_o <= 1'b0;
      sd_dq_oe_o  <= 1'b0;
      sd_dqm_o    <= 2'b11;
    end else begin
      cmd_q       <= CMD_NOP;
      rsp_valid_o <= 1'b0;
      sd_dq_oe_o  <= 1'b0;
      // DQM stays high during power-up, as the datasheet recommends.
      sd_dqm_o    <= (state_q == ST_INIT) ? 2'b11 : 2'b00;

      // Per-bank timers count down to zero.
      for (b = 0; b < 4; b = b + 1) begin
        if (trc_q[b*4 +: 4] != 4'd0)  trc_q[b*4 +: 4]  <= trc_q[b*4 +: 4] - 4'd1;
        if (tras_q[b*4 +: 4] != 4'd0) tras_q[b*4 +: 4] <= tras_q[b*4 +: 4] - 4'd1;
      end

      // Refresh timer. The request path yields while ref_due_q is set.
      if (state_q != ST_INIT && state_q != ST_INIT_PRE && state_q != ST_INIT_REF &&
          state_q != ST_INIT_MRS) begin
        if (refi_q == 16'd0) begin
          refi_q    <= TREFI[15:0];
          ref_due_q <= 1'b1;
        end else begin
          refi_q <= refi_q - 16'd1;
        end
      end

      case (state_q)
        // Power-up: wait, precharge all, two refreshes, load mode register.
        ST_INIT: begin
          if (wait_q == 16'd0) begin
            cmd_q      <= CMD_PRE;
            sd_a_o     <= 13'h0400;   // A10 = 1: all banks
            wait_q     <= TRP[15:0];
            init_ref_q <= 2'd2;
            state_q    <= ST_INIT_PRE;
          end else begin
            wait_q <= wait_q - 16'd1;
          end
        end
        ST_INIT_PRE, ST_INIT_REF: begin
          if (wait_q != 16'd0) begin
            wait_q <= wait_q - 16'd1;
          end else if (init_ref_q != 2'd0) begin
            cmd_q      <= CMD_REF;
            wait_q     <= TRC[15:0];
            init_ref_q <= init_ref_q - 2'd1;
            state_q    <= ST_INIT_REF;
          end else begin
            // Mode: burst length 8, sequential, CAS latency, burst writes.
            cmd_q   <= CMD_MRS;
            sd_ba_o <= 2'b00;
            sd_a_o  <= {6'd0, CasLat[2:0], 1'b0, 3'b011};
            wait_q  <= TMRD[15:0];
            state_q <= ST_INIT_MRS;
          end
        end
        ST_INIT_MRS: begin
          if (wait_q == 16'd0) state_q <= ST_IDLE;
          else wait_q <= wait_q - 16'd1;
        end

        ST_IDLE: begin
          if (ref_due_q) begin
            // Close all rows, then refresh.
            if (open_q != 4'd0) begin
              if (all_ras_ok) begin
                cmd_q   <= CMD_PRE;
                sd_a_o  <= 13'h0400;
                open_q  <= 4'd0;
                wait_q  <= TRP[15:0] - 16'd1;
                next_q  <= ST_REF;
                state_q <= ST_WAIT;
              end
            end else begin
              state_q <= ST_REF;
            end
          end else if (req_valid_i) begin
            we_q    <= req_we_i;
            line_q  <= req_line_i;
            wdata_q <= req_wdata_i;
            wmask_q <= req_wmask_i;
            state_q <= ST_ACCESS;
          end
        end

        ST_REF: begin
          if (trc_q == 16'd0) begin
            cmd_q     <= CMD_REF;
            ref_due_q <= 1'b0;
            trc_q     <= {4{TRC[3:0]}};
            wait_q    <= TRC[15:0] - 16'd1;
            next_q    <= ST_IDLE;
            state_q   <= ST_WAIT;
          end
        end

        ST_WAIT: begin
          if (wait_q == 16'd0) state_q <= next_q;
          else wait_q <= wait_q - 16'd1;
        end

        // Open the right row, then issue the burst.
        ST_ACCESS: begin
          sd_ba_o <= bank;
          if (row_hit) begin
            cmd_q  <= we_q ? CMD_WR : CMD_RD;
            sd_a_o <= {3'b000, col8, 3'b000};   // A10 = 0: no auto-precharge
            cnt_q  <= 5'd1;
            if (we_q) begin
              sd_dq_o    <= wdata_q[15:0];
              sd_dqm_o   <= ~wmask_q[1:0];
              sd_dq_oe_o <= 1'b1;
            end
            state_q <= we_q ? ST_WRITE : ST_READ;
          end else if (open_q[bank]) begin
            if (tras_q[bank*4 +: 4] == 4'd0) begin
              cmd_q   <= CMD_PRE;
              sd_a_o  <= 13'h0000;               // A10 = 0: this bank only
              open_q  <= open_q & ~bank_onehot;
              wait_q  <= TRP[15:0] - 16'd1;
              next_q  <= ST_ACCESS;
              state_q <= ST_WAIT;
            end
          end else if (trc_q[bank*4 +: 4] == 4'd0) begin
            cmd_q  <= CMD_ACT;
            sd_a_o <= row;
            open_q <= open_q | bank_onehot;
            row_q[bank*13 +: 13]  <= row;
            trc_q[bank*4 +: 4]    <= TRC[3:0];
            tras_q[bank*4 +: 4]   <= TRAS[3:0];
            wait_q  <= TRCD[15:0] - 16'd1;
            next_q  <= ST_ACCESS;
            state_q <= ST_WAIT;
          end
        end

        // Send beats 1..7, then wait tWR before the bank may be precharged.
        ST_WRITE: begin
          cnt_q <= cnt_q + 5'd1;
          if (cnt_q[3]) begin
            rsp_valid_o <= 1'b1;
            wait_q      <= TWR[15:0] - 16'd2;
            next_q      <= ST_IDLE;
            state_q     <= ST_WAIT;
          end else begin
            sd_dq_o    <= wdata_q[beat*16 +: 16];
            sd_dqm_o   <= ~wmask_q[beat*2 +: 2];
            sd_dq_oe_o <= 1'b1;
          end
        end

        // Capture beats at RDCAP .. RDCAP + 7 cycles after READ.
        ST_READ: begin
          cnt_q <= cnt_q + 5'd1;
          if (cnt_q >= RDCAP[4:0]) begin
            rsp_rdata_o[rd_beat[2:0]*16 +: 16] <= dq_in_q;
            if (rd_beat == 5'd7) begin
              rsp_valid_o <= 1'b1;
              state_q     <= ST_IDLE;
            end
          end
        end

        default: state_q <= ST_IDLE;
      endcase
    end
  end

  // Input register for DQ. On the board this register goes into the I/O element.
  always @(posedge clk_i) dq_in_q <= sd_dq_i;

`ifdef FORMAL
  // The controller never reads or writes a bank without an open row.
  always @(posedge clk_i) begin
    if (rst_ni && (cmd_q == CMD_RD || cmd_q == CMD_WR)) assert (open_q[sd_ba_o]);
    if (rst_ni && cmd_q == CMD_ACT) assert (trc_q[sd_ba_o*4 +: 4] == TRC[3:0]);
  end
`endif
endmodule
`default_nettype wire
