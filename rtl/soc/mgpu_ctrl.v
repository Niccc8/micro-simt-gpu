`default_nettype none
// mgpu_ctrl - Control and status registers, block dispatcher and performance counters.
//
// Purpose:     The host writes the launch parameters and starts a kernel. The dispatcher
//              gives blocks 0 .. gdim-1 to the core in order; v6: two blocks resident, block b
//              in half b % 2 of the core (D-61). The launch is done when every block is done
//              and the core is empty.
//              v6 launch queue: the controller reads 16-byte commands from SDRAM and runs
//              them without the host: LAUNCH, SHOW (framebuffer at the next vertical sync),
//              JUMP, END.
// Ports:       bus_*: register access from host_if (region 0xF); bus_req_i stays high until
//              bus_ack_o. A write acts in the first cycle; bus_ack_o pulses two cycles after
//              bus_req_i, with bus_rdata_o (v6: the counter word is registered first).
//              core_*: block start and completion. ev_*: counter events.
// Latency:     Register access: 2 cycles. Block dispatch: 1 cycle after the previous block.
// Assumptions: The host does not write launch parameters while status.busy is 1.
//
// Register map (byte offset from 0xF000_0000):
//   0x000 ID = "MGPU"   0x004 VERSION   0x008 CTRL (write 1: launch)   0x00C STATUS
//   0x010 ENTRY   0x014 ARGP   0x018 BDIM   0x01C GDIM
//   0x020 FAULT_CAUSE   0x024 FAULT_PC   0x028 FAULT_SLOT   0x02C FAULT_BID
//   0x030 VGA_CTRL {en}   0x034 FB (scan-out address)   0x038 FRAMES (vertical syncs)
//   0x040 QADDR (command address)   0x044 QCTRL (write 1: start, 0: stop)
//   0x048 SHOWN (framebuffers shown by SHOW commands)
//   STATUS = {queue running, fault, done, busy}.
//   Command (4 words, w0 first): w0[3:0] op, w0[15:8] bdim, w0[31:16] gdim; w1, w2 operands.
//     op 0 END. 1 LAUNCH: entry w1, argp w2. 2 SHOW: framebuffer w1; waits until the
//     framebuffer of the previous SHOW is on the screen. 3 JUMP: next command at w1.
//     A launch fault stops the queue. Counters are cleared when the queue starts, not at
//     each queued launch.
//   0x100 + 8*i: counter i bits [31:0]; 0x104 + 8*i: counter i bits [39:32]
//   Counters: 0 cycles, 1 warp-instructions retired, 2 active-lane sum, 3 cycles with memory
//             work in progress, 4 DRAM read bytes, 5 DRAM write bytes, 6 blocks done,
//             7..10 no-issue cycles by cause (mem, dep, wb, idle; SPEC section 8), 11 replays,
//             12 L1 load hits, 13 L1 load misses, 14 SDRAM transactions of the core,
//             15 bank conflicts, 16 no-issue cycles at a barrier (v3), 17 cycles with the FPU
//             busy (v5).
module mgpu_ctrl #(
  parameter integer Version  = 0,
  parameter integer NumWarps = 8,
  parameter integer NumLanes = 8,
  parameter integer ImemAw   = 11
) (
  input  wire        clk_i,
  input  wire        rst_ni,
  input  wire        bus_req_i,
  input  wire        bus_we_i,
  input  wire [11:0] bus_addr_i,
  input  wire [31:0] bus_wdata_i,
  output reg         bus_ack_o,
  output reg  [31:0] bus_rdata_o,
  output reg         core_start_o,
  output wire [ImemAw-1:0] entry_o,   // IMEM word index
  output reg  [31:0] argp_o,
  output reg  [31:0] bid_o,
  output reg  [31:0] bdim_o,
  output reg  [31:0] gdim_o,
  input  wire [1:0]  core_done_i,        // per half
  input  wire        core_idle_i,
  input  wire        core_halt_i,        // a block faulted: start no further block
  input  wire        core_fault_i,
  input  wire [31:0] core_fault_bid_i,
  input  wire [4:0]  core_fault_cause_i,
  input  wire [31:0] core_fault_pc_i,
  input  wire [7:0]  core_fault_slot_i,
  input  wire        ev_issue_i,
  input  wire [3:0]  ev_lanes_i,
  input  wire        ev_mem_i,
  input  wire        ev_dram_rd_i,
  input  wire        ev_dram_wr_i,
  input  wire        ev_stall_mem_i,
  input  wire        ev_stall_dep_i,
  input  wire        ev_stall_wb_i,
  input  wire        ev_idle_i,
  input  wire        ev_replay_i,
  input  wire        ev_l1_hit_i,
  input  wire        ev_l1_miss_i,
  input  wire        ev_txn_i,
  input  wire        ev_conf_i,
  input  wire        ev_stall_bar_i,
  input  wire        ev_fpu_i,           // v5: FPU busy
  // v5 scan-out: 0x030 vga_ctrl {en}, 0x034 framebuffer address (GLOBAL byte address,
  // 16-byte aligned), 0x038 frame count (read only, +1 per frame at vertical sync).
  output reg         vga_en_o,
  output wire [21:0] fb_line_o,
  input  wire        frame_i,
  // v6 launch queue: command reads (one 16-byte line per command).
  output reg         q_req_o,
  output wire [21:0] q_line_o,
  input  wire        q_gnt_i,
  input  wire        q_rvalid_i,
  input  wire [95:0] q_rdata_i,      // command words w0-w2 (w3 is not used)
  output wire [3:0]  status_o
);
  localparam integer NumCnt = 18;
  localparam [4:0] CAUSE_CONFIG = 5'd31;

  reg        busy_q, done_q, fault_q;
  reg [31:0] next_q, left_q;          // next block to start; blocks not yet done
  reg [1:0]  hbusy_q;                 // half h of the core has a block
  reg [31:0] entry_q;
  reg [4:0]  fault_cause_q;
  reg [31:0] fault_pc_q, fault_bid_q;
  reg [7:0]  fault_slot_q;
  reg [NumCnt*40-1:0] cnt_q;
  integer k;
  reg [31:0] fb_q, frames_q;
  assign fb_line_o = fb_q[25:4];

  // Launch queue state.
  localparam [1:0] Q_FETCH = 2'd0, Q_WAIT = 2'd1, Q_EXEC = 2'd2, Q_RUN = 2'd3;
  reg        q_on_q, q_launch_q, show_pend_q;
  reg [1:0]  q_st_q;
  reg [31:0] q_pc_q, shown_q, fb_next_q;
  /* verilator lint_off UNUSEDSIGNAL */
  reg [95:0] q_cmd_q;                      // w0, w1, w2 (w0[7:4] is not used)
  /* verilator lint_on UNUSEDSIGNAL */
  wire [3:0] q_op = q_cmd_q[3:0];
  assign q_line_o = q_pc_q[25:4];

  assign status_o = {q_on_q, fault_q, done_q, busy_q};
  assign entry_o  = entry_q[ImemAw+1:2];

  // The first cycle of a register access (writes act in it); ph_q marks the second.
  reg  ph_q;
  wire first = bus_req_i && !bus_ack_o && !ph_q;
  wire host_launch = first && bus_we_i && bus_addr_i == 12'h008 &&
                     bus_wdata_i[0] && !busy_q && !q_on_q;
  wire launch = host_launch || q_launch_q;
  // Counters clear at a host launch and when the queue starts.
  wire cnt_clr = host_launch ||
                 (first && bus_we_i && bus_addr_i == 12'h044 && bus_wdata_i[0]);

  // Counter increments, registered (v6 timing: the events come from deep core logic). An
  // event counts one cycle late, and only if it came while busy.
  reg [NumCnt*5-1:0] inc_q;
  wire [1:0] done_n = {1'b0, core_done_i[0]} + {1'b0, core_done_i[1]};   // blocks done now
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) inc_q <= {NumCnt*5{1'b0}};
    else inc_q <= !busy_q ? {NumCnt*5{1'b0}} : {
      4'd0, ev_fpu_i,       4'd0, ev_stall_bar_i, 4'd0, ev_conf_i,     4'd0, ev_txn_i,
      4'd0, ev_l1_miss_i,   4'd0, ev_l1_hit_i,    4'd0, ev_replay_i,   4'd0, ev_idle_i,
      4'd0, ev_stall_wb_i,  4'd0, ev_stall_dep_i, 4'd0, ev_stall_mem_i, 3'd0, done_n,
      ev_dram_wr_i, 4'd0,   ev_dram_rd_i, 4'd0,   4'd0, ev_mem_i,
      ev_issue_i ? {1'b0, ev_lanes_i} : 5'd0,     4'd0, ev_issue_i,    5'd1};
  end
  wire bad_cfg = bdim_o == 32'd0 || bdim_o > (NumWarps / 2) * NumLanes ||
                 entry_q[31:ImemAw+2] != {(30-ImemAw){1'b0}} || entry_q[1:0] != 2'd0;

  // Register read mux. The counter word is selected in the first cycle (cnt_rd_q).
  reg [31:0] cnt_rd_q;
  always @(posedge clk_i)
    cnt_rd_q <= ({27'd0, bus_addr_i[7:3]} >= NumCnt) ? 32'd0 :
                bus_addr_i[2] ? {24'd0, cnt_q[bus_addr_i[7:3]*40 + 32 +: 8]}
                              : cnt_q[bus_addr_i[7:3]*40 +: 32];
  reg [31:0] rd;
  always @(*) begin
    case (bus_addr_i)
      12'h000: rd = 32'h4D47_5055;   // "MGPU"
      12'h004: rd = {8'd0, NumWarps[7:0], NumLanes[7:0], Version[7:0]};
      12'h00C: rd = {28'd0, q_on_q, fault_q, done_q, busy_q};
      12'h010: rd = entry_q;
      12'h014: rd = argp_o;
      12'h018: rd = bdim_o;
      12'h01C: rd = gdim_o;
      12'h020: rd = {27'd0, fault_cause_q};
      12'h024: rd = fault_pc_q;
      12'h028: rd = {24'd0, fault_slot_q};
      12'h02C: rd = fault_bid_q;
      12'h030: rd = {31'd0, vga_en_o};
      12'h034: rd = fb_q;
      12'h038: rd = frames_q;
      12'h040: rd = q_pc_q;
      12'h048: rd = shown_q;
      default: begin
        rd = (bus_addr_i[11:8] == 4'h1) ? cnt_rd_q : 32'd0;
      end
    endcase
  end

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      bus_ack_o    <= 1'b0;
      ph_q         <= 1'b0;
      busy_q       <= 1'b0;
      done_q       <= 1'b0;
      fault_q      <= 1'b0;
      core_start_o <= 1'b0;
      cnt_q        <= {NumCnt*40{1'b0}};
      vga_en_o     <= 1'b0;
      fb_q         <= 32'd0;
      frames_q     <= 32'd0;
      q_on_q       <= 1'b0;
      q_req_o      <= 1'b0;
      q_launch_q   <= 1'b0;
      show_pend_q  <= 1'b0;
      shown_q      <= 32'd0;
    end else begin
      if (frame_i) frames_q <= frames_q + 32'd1;
      q_launch_q <= 1'b0;
      ph_q         <= first;
      bus_ack_o    <= ph_q;
      bus_rdata_o  <= rd;
      core_start_o <= 1'b0;

      if (first && bus_we_i) begin
        case (bus_addr_i)
          12'h010: entry_q <= bus_wdata_i;
          12'h014: argp_o  <= bus_wdata_i;
          12'h018: bdim_o  <= bus_wdata_i;
          12'h01C: gdim_o  <= bus_wdata_i;
          12'h030: vga_en_o <= bus_wdata_i[0];
          12'h034: fb_q    <= bus_wdata_i;
          12'h040: q_pc_q  <= bus_wdata_i;
          12'h044: begin
            q_on_q <= bus_wdata_i[0];
            q_st_q <= Q_FETCH;
            if (bus_wdata_i[0]) begin
              shown_q <= 32'd0;
            end
          end
          default: ;
        endcase
      end

      // Scan-out: a shown framebuffer takes effect at the vertical sync.
      if (frame_i && show_pend_q) begin
        fb_q        <= fb_next_q;
        show_pend_q <= 1'b0;
        shown_q     <= shown_q + 32'd1;
      end

      // Launch queue: fetch a command, then run it.
      if (q_on_q) begin
        case (q_st_q)
          Q_FETCH: begin
            q_req_o <= 1'b1;
            if (q_req_o && q_gnt_i) begin
              q_req_o <= 1'b0;
              q_st_q  <= Q_WAIT;
            end
          end
          Q_WAIT: if (q_rvalid_i) begin
            q_cmd_q <= q_rdata_i;
            q_st_q  <= Q_EXEC;
          end
          Q_EXEC: begin
            q_st_q <= Q_FETCH;
            q_pc_q <= q_pc_q + 32'd16;
            case (q_op)
              4'd1: begin
                entry_q    <= q_cmd_q[63:32];
                argp_o     <= q_cmd_q[95:64];
                bdim_o     <= {24'd0, q_cmd_q[15:8]};
                gdim_o     <= {16'd0, q_cmd_q[31:16]};
                q_launch_q <= 1'b1;
                q_st_q     <= Q_RUN;
              end
              4'd2: if (show_pend_q) begin
                q_st_q <= Q_EXEC;          // wait for the previous SHOW
                q_pc_q <= q_pc_q;
              end else begin
                fb_next_q   <= q_cmd_q[63:32];
                show_pend_q <= 1'b1;
              end
              4'd3: q_pc_q <= q_cmd_q[63:32];
              default: q_on_q <= 1'b0;     // END
            endcase
          end
          default: if (!busy_q && !q_launch_q) begin   // Q_RUN: the launch has ended
            q_st_q <= Q_FETCH;
            if (fault_q) q_on_q <= 1'b0;
          end
        endcase
      end

      // Dispatcher: start the next block when its half is free; count the blocks done.
      if (launch) begin
        done_q  <= 1'b0;
        fault_q <= 1'b0;
        next_q  <= 32'd0;
        left_q  <= gdim_o;
        hbusy_q <= 2'b00;
        if (bad_cfg) begin
          fault_q       <= 1'b1;
          fault_cause_q <= CAUSE_CONFIG;
        end else if (gdim_o == 32'd0) begin
          done_q <= 1'b1;
        end else begin
          busy_q <= 1'b1;
        end
      end else if (busy_q && core_fault_i) begin
        busy_q        <= 1'b0;
        fault_q       <= 1'b1;
        fault_cause_q <= core_fault_cause_i;
        fault_pc_q    <= core_fault_pc_i;
        fault_slot_q  <= core_fault_slot_i;
        fault_bid_q   <= core_fault_bid_i;
      end else if (busy_q) begin
        if (next_q != gdim_o && !hbusy_q[next_q[0]] && !core_start_o && !core_halt_i) begin
          core_start_o      <= 1'b1;
          bid_o             <= next_q;
          next_q            <= next_q + 32'd1;
          hbusy_q[next_q[0]] <= 1'b1;
        end
        for (k = 0; k < 2; k = k + 1)
          if (core_done_i[k]) hbusy_q[k] <= 1'b0;
        left_q <= left_q - {30'd0, done_n};
        if (left_q == 32'd0 && core_idle_i) begin
          busy_q <= 1'b0;
          done_q <= 1'b1;
        end
      end

      // Counters (increments of the previous cycle).
      for (k = 0; k < NumCnt; k = k + 1)
        cnt_q[k*40 +: 40] <= cnt_clr ? 40'd0 : cnt_q[k*40 +: 40] + {35'd0, inc_q[k*5 +: 5]};
    end
  end
endmodule
`default_nettype wire
