`default_nettype none
// mgpu_ctrl - Control and status registers, block dispatcher and performance counters.
//
// Purpose:     The host writes the launch parameters and starts a kernel. The dispatcher
//              gives blocks 0 .. gdim-1 to the core, one at a time (v0 has one core).
// Ports:       bus_*: register access from host_if (region 0xF). bus_ack_o pulses one cycle
//              after bus_req_i, with bus_rdata_o.
//              core_*: block start and completion. ev_*: counter events.
// Latency:     Register access: 1 cycle. Block dispatch: 1 cycle after the previous block.
// Assumptions: The host does not write launch parameters while status.busy is 1.
//
// Register map (byte offset from 0xF000_0000):
//   0x000 ID = "MGPU"   0x004 VERSION   0x008 CTRL (write 1: launch)   0x00C STATUS
//   0x010 ENTRY   0x014 ARGP   0x018 BDIM   0x01C GDIM
//   0x020 FAULT_CAUSE   0x024 FAULT_PC   0x028 FAULT_SLOT   0x02C FAULT_BID
//   0x100 + 8*i: counter i bits [31:0]; 0x104 + 8*i: counter i bits [39:32]
//   Counters: 0 cycles, 1 warp-instructions retired, 2 active-lane sum, 3 cycles with memory
//             work in progress, 4 DRAM read bytes, 5 DRAM write bytes, 6 blocks done,
//             7..10 no-issue cycles by cause (mem, dep, wb, idle; SPEC section 8), 11 replays,
//             12 L1 load hits, 13 L1 load misses, 14 SDRAM transactions of the core,
//             15 bank conflicts, 16 no-issue cycles at a barrier (v3).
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
  input  wire        core_done_i,
  input  wire        core_fault_i,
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
  output wire [2:0]  status_o
);
  localparam integer NumCnt = 18;
  localparam [4:0] CAUSE_CONFIG = 5'd31;

  reg        busy_q, done_q, fault_q;
  reg [31:0] entry_q;
  reg [4:0]  fault_cause_q;
  reg [31:0] fault_pc_q, fault_bid_q;
  reg [7:0]  fault_slot_q;
  reg [NumCnt*40-1:0] cnt_q;
  reg [31:0] fb_q, frames_q;
  assign fb_line_o = fb_q[25:4];

  assign status_o = {fault_q, done_q, busy_q};
  assign entry_o  = entry_q[ImemAw+1:2];

  wire launch = bus_req_i && !bus_ack_o && bus_we_i && bus_addr_i == 12'h008 &&
                bus_wdata_i[0] && !busy_q;
  wire bad_cfg = bdim_o == 32'd0 || bdim_o > NumWarps * NumLanes ||
                 entry_q[31:ImemAw+2] != {(30-ImemAw){1'b0}} || entry_q[1:0] != 2'd0;

  // Register read mux.
  reg [31:0] rd;
  always @(*) begin
    case (bus_addr_i)
      12'h000: rd = 32'h4D47_5055;   // "MGPU"
      12'h004: rd = {8'd0, NumWarps[7:0], NumLanes[7:0], Version[7:0]};
      12'h00C: rd = {29'd0, fault_q, done_q, busy_q};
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
      default: begin
        rd = 32'd0;
        if (bus_addr_i[11:8] == 4'h1 && {27'd0, bus_addr_i[7:3]} < NumCnt)
          rd = bus_addr_i[2] ? {24'd0, cnt_q[bus_addr_i[7:3]*40 + 32 +: 8]}
                             : cnt_q[bus_addr_i[7:3]*40 +: 32];
      end
    endcase
  end

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      bus_ack_o    <= 1'b0;
      busy_q       <= 1'b0;
      done_q       <= 1'b0;
      fault_q      <= 1'b0;
      core_start_o <= 1'b0;
      cnt_q        <= {NumCnt*40{1'b0}};
      vga_en_o     <= 1'b0;
      fb_q         <= 32'd0;
      frames_q     <= 32'd0;
    end else begin
      if (frame_i) frames_q <= frames_q + 32'd1;
      bus_ack_o    <= bus_req_i && !bus_ack_o;
      bus_rdata_o  <= rd;
      core_start_o <= 1'b0;

      if (bus_req_i && !bus_ack_o && bus_we_i) begin
        case (bus_addr_i)
          12'h010: entry_q <= bus_wdata_i;
          12'h014: argp_o  <= bus_wdata_i;
          12'h018: bdim_o  <= bus_wdata_i;
          12'h01C: gdim_o  <= bus_wdata_i;
          12'h030: vga_en_o <= bus_wdata_i[0];
          12'h034: fb_q    <= bus_wdata_i;
          default: ;
        endcase
      end

      // Dispatcher
      if (launch) begin
        done_q  <= 1'b0;
        fault_q <= 1'b0;
        cnt_q   <= {NumCnt*40{1'b0}};
        bid_o   <= 32'd0;
        if (bad_cfg) begin
          fault_q       <= 1'b1;
          fault_cause_q <= CAUSE_CONFIG;
        end else if (gdim_o == 32'd0) begin
          done_q <= 1'b1;
        end else begin
          busy_q       <= 1'b1;
          core_start_o <= 1'b1;
        end
      end else if (busy_q && core_fault_i) begin
        busy_q        <= 1'b0;
        fault_q       <= 1'b1;
        fault_cause_q <= core_fault_cause_i;
        fault_pc_q    <= core_fault_pc_i;
        fault_slot_q  <= core_fault_slot_i;
        fault_bid_q   <= bid_o;
      end else if (busy_q && core_done_i) begin
        if (bid_o + 32'd1 == gdim_o) begin
          busy_q <= 1'b0;
          done_q <= 1'b1;
        end else begin
          bid_o        <= bid_o + 32'd1;
          core_start_o <= 1'b1;
        end
      end

      // Counters run while a kernel is busy.
      if (busy_q) begin
        cnt_q[0*40 +: 40] <= cnt_q[0*40 +: 40] + 40'd1;
        cnt_q[1*40 +: 40] <= cnt_q[1*40 +: 40] + {39'd0, ev_issue_i};
        cnt_q[2*40 +: 40] <= cnt_q[2*40 +: 40] + (ev_issue_i ? {36'd0, ev_lanes_i} : 40'd0);
        cnt_q[3*40 +: 40] <= cnt_q[3*40 +: 40] + {39'd0, ev_mem_i};
        cnt_q[4*40 +: 40] <= cnt_q[4*40 +: 40] + (ev_dram_rd_i ? 40'd16 : 40'd0);
        cnt_q[5*40 +: 40] <= cnt_q[5*40 +: 40] + (ev_dram_wr_i ? 40'd16 : 40'd0);
        cnt_q[6*40 +: 40] <= cnt_q[6*40 +: 40] + {39'd0, core_done_i};
        cnt_q[7*40 +: 40] <= cnt_q[7*40 +: 40] + {39'd0, ev_stall_mem_i};
        cnt_q[8*40 +: 40] <= cnt_q[8*40 +: 40] + {39'd0, ev_stall_dep_i};
        cnt_q[9*40 +: 40] <= cnt_q[9*40 +: 40] + {39'd0, ev_stall_wb_i};
        cnt_q[10*40 +: 40] <= cnt_q[10*40 +: 40] + {39'd0, ev_idle_i};
        cnt_q[11*40 +: 40] <= cnt_q[11*40 +: 40] + {39'd0, ev_replay_i};
        cnt_q[12*40 +: 40] <= cnt_q[12*40 +: 40] + {39'd0, ev_l1_hit_i};
        cnt_q[13*40 +: 40] <= cnt_q[13*40 +: 40] + {39'd0, ev_l1_miss_i};
        cnt_q[14*40 +: 40] <= cnt_q[14*40 +: 40] + {39'd0, ev_txn_i};
        cnt_q[15*40 +: 40] <= cnt_q[15*40 +: 40] + {39'd0, ev_conf_i};
        cnt_q[16*40 +: 40] <= cnt_q[16*40 +: 40] + {39'd0, ev_stall_bar_i};
        cnt_q[17*40 +: 40] <= cnt_q[17*40 +: 40] + {39'd0, ev_fpu_i};
      end
    end
  end
endmodule
`default_nettype wire
