`default_nettype none
// sdram_ctrl - SDR SDRAM controller for one 32M x 16 device (IS42S16320D class).
//
// Purpose:     Reads and writes 16-byte lines (one burst of 8 half-words). Keeps one row open
//              per bank. Inserts auto-refresh every TrefiNs.
//              v3: the controller accepts the next request in the last cycle of a burst. A
//              row hit then starts 8 cycles after the previous READ or WRITE, so the data
//              bursts are back to back. A delay line captures the read data, so two reads
//              can be in flight.
// Ports:       req_*: valid/ready request. req_line_i is the 16-byte line number (byte address
//              bits [25:4]). req_wmask_i has one bit per byte; 1 = write the byte.
//              rsp_valid_o pulses once per request, in request order: with read data for
//              reads, as an acknowledge for writes (in the cycle after the last write beat).
//              sd_*: device pins. DQ is split into sd_dq_o/sd_dq_oe_o/sd_dq_i; the board top
//              makes the tri-state buffer.
// Latency:     Row hit read from idle: request accept to rsp_valid_o = CasLat + RdExtra + 10
//              cycles; the READ of a row hit leaves in the cycle after the accept.
//              Back-to-back row hits: one line every 8 cycles. Row miss adds tRP + tRCD.
// Assumptions: All outputs are registered, and sd_dq_i is registered once, so a beat sent by
//              the device CasLat edges after it sees READ is captured CasLat + 2 edges after
//              the controller drives READ. RdExtra adds board delay cycles.
//              Address map: column = addr[10:1], row = addr[25:13], bank = addr[12:11] XOR
//              the folded row bits (D-38).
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
  parameter integer TrefiNs    = 7800,
  parameter integer BankHash   = 1      // 1: XOR the bank bits with the row bits (D-38)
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
                   ST_IDLE = 4'd4, ST_WAIT = 4'd5, ST_ACCESS = 4'd6, ST_BURST = 4'd7,
                   ST_REF = 4'd9;

  reg [3:0]   state_q, next_q;     // next_q: state after ST_WAIT
  reg [15:0]  wait_q;
  reg [2:0]   cmd_q;
  reg [3:0]   open_q;              // bank has an open row
  reg [51:0]  row_q;               // open row per bank, 13 bits each
  reg [15:0]  trc_q, tras_q;       // per-bank counters, 4 bits each
  reg [3:0]   twr_q;               // cycles until a precharge may follow the last write
  reg [15:0]  refi_q;
  reg         ref_due_q;
  reg [1:0]   init_ref_q;
  reg [2:0]   cnt_q;               // beat counter of the current burst
  reg         bwe_q;               // the current burst is a write
  reg [15:0]  dq_in_q;

  // Read capture: a delay line from READ to beat 0, then 8 beats.
  reg [RDCAP-1:0] rdl_q;
  reg             cap_on_q;
  reg [2:0]       cap_cnt_q;
  wire            rd_busy = (rdl_q != {RDCAP{1'b0}}) || cap_on_q;   // read data on the bus

  // Latched request
  reg         we_q;
  /* verilator lint_off UNUSEDSIGNAL */   // bits [8:7] (bank) go through the hash at the latch
  reg [21:0]  line_q;
  /* verilator lint_on UNUSEDSIGNAL */
  reg [127:0] wdata_q;
  reg [15:0]  wmask_q;

  // Bank hash (D-38): XOR the bank bits with the folded row bits, so arrays whose distance is
  // a multiple of 8 KB (one row in all banks) fall into different banks. The map is one to
  // one: the row and column bits are unchanged.
  wire [12:0] row  = line_q[21:9];
  // v6 timing: the bank and the row-hit bit of the latched request are registered when it is
  // latched (from the request inputs); ACT sets the hit bit.
  reg  [1:0]  bank;
  reg         row_hit;
  wire [6:0]  col8 = line_q[6:0];  // column / 8

  assign sd_cke_o  = 1'b1;
  assign sd_cs_no  = 1'b0;
  assign sd_ras_no = cmd_q[2];
  assign sd_cas_no = cmd_q[1];
  assign sd_we_no  = cmd_q[0];

  // Accept a request when idle, or in the last beat cycle of a burst.
  wire last_beat   = (state_q == ST_BURST) && cnt_q == 3'd7;
  assign req_ready_o = ((state_q == ST_IDLE) || last_beat) && !ref_due_q;

  wire [3:0] bank_onehot = 4'b0001 << bank;
  wire       all_ras_ok  = tras_q == 16'd0;
  wire       pre_ok      = twr_q == 4'd0 && !rd_busy;   // no write recovery, no read data
  // A new read in ST_IDLE that hits an open row issues its READ at once. Writes take the
  // ST_ACCESS cycle: they are posted, and their data and mask stay off this path (timing).
  wire [12:0] in_row  = req_line_i[21:9];
  wire [1:0]  in_bank = req_line_i[8:7] ^ ((BankHash != 0) ? (in_row[1:0] ^ in_row[3:2] ^
                        in_row[5:4] ^ in_row[7:6] ^ in_row[9:8] ^ in_row[11:10] ^
                        {1'b0, in_row[12]}) : 2'b00);
  wire        in_go   = (state_q == ST_IDLE) && !ref_due_q && req_valid_i && open_q[in_bank] &&
                        row_q[in_bank*13 +: 13] == in_row && !req_we_i;
  wire        issue_rd = ((state_q == ST_ACCESS) && row_hit && !we_q) || in_go;

  integer b;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= ST_INIT;
      wait_q      <= InitCycles[15:0];
      cmd_q       <= CMD_NOP;
      open_q      <= 4'd0;
      trc_q       <= 16'd0;
      tras_q      <= 16'd0;
      twr_q       <= 4'd0;
      refi_q      <= TREFI[15:0];
      ref_due_q   <= 1'b0;
      rsp_valid_o <= 1'b0;
      sd_dq_oe_o  <= 1'b0;
      sd_dqm_o    <= 2'b11;
      rdl_q       <= {RDCAP{1'b0}};
      cap_on_q    <= 1'b0;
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
      if (twr_q != 4'd0) twr_q <= twr_q - 4'd1;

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

      // Read capture, independent of the command state machine.
      rdl_q <= {rdl_q[RDCAP-2:0], issue_rd};
      if (rdl_q[RDCAP-1]) begin
        rsp_rdata_o[15:0] <= dq_in_q;
        cap_cnt_q         <= 3'd1;
        cap_on_q          <= 1'b1;
      end else if (cap_on_q) begin
        rsp_rdata_o[cap_cnt_q*16 +: 16] <= dq_in_q;
        cap_cnt_q <= cap_cnt_q + 3'd1;
        if (cap_cnt_q == 3'd7) begin
          cap_on_q    <= 1'b0;
          rsp_valid_o <= 1'b1;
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
              if (all_ras_ok && pre_ok) begin
                cmd_q   <= CMD_PRE;
                sd_a_o  <= 13'h0400;
                open_q  <= 4'd0;
                wait_q  <= TRP[15:0] - 16'd1;
                next_q  <= ST_REF;
                state_q <= ST_WAIT;
              end
            end else if (!rd_busy) begin
              state_q <= ST_REF;
            end
          end else if (req_valid_i) begin
            we_q    <= req_we_i;
            line_q  <= req_line_i;
            bank    <= in_bank;
            row_hit <= open_q[in_bank] && row_q[in_bank*13 +: 13] == in_row;
            wdata_q <= req_wdata_i;
            wmask_q <= req_wmask_i;
            state_q <= ST_ACCESS;
            if (in_go) begin
              // Row hit: issue the READ now (as ST_ACCESS would one cycle later).
              sd_ba_o <= in_bank;
              cmd_q   <= CMD_RD;
              sd_a_o  <= {3'b000, req_line_i[6:0], 3'b000};
              cnt_q   <= 3'd1;
              bwe_q   <= 1'b0;
              state_q <= ST_BURST;
            end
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

        // Open the right row, then issue the burst. A write waits until the read data of an
        // earlier read has left the bus (turnaround).
        ST_ACCESS: begin
          sd_ba_o <= bank;
          if (row_hit) begin
            if (!(we_q && rd_busy)) begin
              cmd_q  <= we_q ? CMD_WR : CMD_RD;
              sd_a_o <= {3'b000, col8, 3'b000};   // A10 = 0: no auto-precharge
              cnt_q  <= 3'd1;
              bwe_q  <= we_q;
              if (we_q) begin
                sd_dq_o    <= wdata_q[15:0];
                sd_dqm_o   <= ~wmask_q[1:0];
                sd_dq_oe_o <= 1'b1;
              end
              state_q <= ST_BURST;
            end
          end else if (open_q[bank]) begin
            if (tras_q[bank*4 +: 4] == 4'd0 && pre_ok) begin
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
            row_hit <= 1'b1;
            trc_q[bank*4 +: 4]    <= TRC[3:0];
            tras_q[bank*4 +: 4]   <= TRAS[3:0];
            wait_q  <= TRCD[15:0] - 16'd1;
            next_q  <= ST_ACCESS;
            state_q <= ST_WAIT;
          end
        end

        // Beats 1..7 of the burst (a write drives them). In the last beat cycle, take the
        // next request: its READ or WRITE can then follow in the next cycle.
        ST_BURST: begin
          cnt_q <= cnt_q + 3'd1;
          if (bwe_q) begin
            sd_dq_o    <= wdata_q[cnt_q*16 +: 16];
            sd_dqm_o   <= ~wmask_q[cnt_q*2 +: 2];
            sd_dq_oe_o <= 1'b1;
          end
          if (cnt_q == 3'd7) begin
            if (bwe_q) begin
              rsp_valid_o <= 1'b1;
              twr_q       <= TWR[3:0];
            end
            if (req_valid_i && !ref_due_q) begin
              we_q    <= req_we_i;
              line_q  <= req_line_i;
              bank    <= in_bank;
              row_hit <= open_q[in_bank] && row_q[in_bank*13 +: 13] == in_row;
              wdata_q <= req_wdata_i;
              wmask_q <= req_wmask_i;
              state_q <= ST_ACCESS;
            end else begin
              state_q <= ST_IDLE;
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
