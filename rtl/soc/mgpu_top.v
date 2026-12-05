`default_nettype none
// mgpu_top - MGPU system: host interface, control, one core, IMEM, SDRAM controller.
//
// Purpose:     Technology-independent top level. The board top (fpga/de10lite) adds the
//              PLL, reset synchronizer, JTAG UART and the DQ tri-state buffer.
// Ports:       clk_i/rst_ni: core clock and asynchronous active-low reset.
//              rx_*/tx_*: host byte stream. sd_*: SDRAM pins with split DQ.
//              status_o: {queue running, fault, done, busy}.
// Latency:     See the submodules.
// Assumptions: One clock domain (D-05). Host bus regions: 0x0000_0000 IMEM (write only),
//              0x8 SDRAM, 0xF control registers. Other host addresses read 0 and ignore writes.
module mgpu_top #(
  parameter integer Version    = 6,
  parameter integer NumWarps   = 16,   // v6: two resident blocks of 8 warps
  parameter integer NumLanes   = 8,
  parameter integer StackBytes = 256,
  parameter integer ClkKhz     = 50000,
  parameter integer InitCycles = 10000,
  parameter integer RdExtra    = 0,
  parameter integer ImemAw     = 11,   // IMEM words = 2^ImemAw (11: 8 KB)
  parameter integer LsuSlots   = 4,    // load instructions in flight in the LSU (v4)
  parameter integer HasF       = 1,    // Zfinx FP32 (v5)
  parameter integer FpuDepth   = 64,    // FPU input queue entries (v5)
  parameter integer FpuOut     = 16    // FPU instructions past the input queue (v5)
) (
  input  wire        clk_i,
  input  wire        rst_ni,
  input  wire        rx_valid_i,
  input  wire [7:0]  rx_data_i,
  output wire        rx_ready_o,
  output wire        tx_valid_o,
  output wire [7:0]  tx_data_o,
  input  wire        tx_ready_i,
  output wire        sd_cke_o,
  output wire        sd_cs_no,
  output wire        sd_ras_no,
  output wire        sd_cas_no,
  output wire        sd_we_no,
  output wire [1:0]  sd_ba_o,
  output wire [12:0] sd_a_o,
  output wire [1:0]  sd_dqm_o,
  output wire [15:0] sd_dq_o,
  output wire        sd_dq_oe_o,
  input  wire [15:0] sd_dq_i,
  output wire [3:0]  vga_r_o,
  output wire [3:0]  vga_g_o,
  output wire [3:0]  vga_b_o,
  output wire        vga_hs_o,
  output wire        vga_vs_o,
  output wire [3:0]  status_o
);
  `include "mgpu_defs.vh"

  // ---------------------------------------------------------------------------------------
  // Host bus and region decode
  // ---------------------------------------------------------------------------------------
  wire        bus_req, bus_we;
  wire [31:0] bus_addr, bus_wdata;
  wire        bus_ack;
  wire [31:0] bus_rdata;
  reg         sd_ack_q, other_ack_q;   // one-cycle acknowledges per region
  reg  [31:0] sd_rdata_q;

  host_if u_host (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .rx_valid_i  (rx_valid_i),
    .rx_data_i   (rx_data_i),
    .rx_ready_o  (rx_ready_o),
    .tx_valid_o  (tx_valid_o),
    .tx_data_o   (tx_data_o),
    .tx_ready_i  (tx_ready_i),
    .bus_req_o   (bus_req),
    .bus_we_o    (bus_we),
    .bus_addr_o  (bus_addr),
    .bus_wdata_o (bus_wdata),
    .bus_ack_i   (bus_ack),
    .bus_rdata_i (bus_rdata)
  );

  wire to_ctrl  = bus_req && bus_addr[31:28] == REGION_CTRL;
  wire to_sdram = bus_req && bus_addr[31:28] == REGION_GLOBAL;
  wire to_other = bus_req && !to_ctrl && !to_sdram;

  // ---------------------------------------------------------------------------------------
  // Control
  // ---------------------------------------------------------------------------------------
  wire        ctrl_ack;
  wire [31:0] ctrl_rdata;
  wire        core_start, core_fault, core_idle, core_halt;
  wire [1:0]  core_done;
  wire [31:0] core_fault_bid;
  wire [ImemAw-1:0] entry;
  wire [31:0] argp, bid, bdim, gdim, fault_pc;
  wire [4:0]  fault_cause;
  wire [7:0]  fault_slot;
  wire        ev_issue, ev_mem, ev_dram_rd, ev_dram_wr;
  wire        ev_stall_mem, ev_stall_dep, ev_stall_wb, ev_idle, ev_replay;
  wire        ev_l1_hit, ev_l1_miss, ev_txn, ev_conf, ev_stall_bar, ev_fpu;
  wire        vga_en, vga_frame;     // v5 scan-out control
  wire [21:0] fb_line;
  wire        q_req;          // v6 launch queue: arbiter client 3
  wire [21:0] q_line;
  wire [3:0]  c_gnt, c_rvalid;
  wire [127:0] mem_rdata;
  wire [3:0]  ev_lanes;

  mgpu_ctrl #(.Version(Version), .NumWarps(NumWarps), .NumLanes(NumLanes), .ImemAw(ImemAw)) u_ctrl (
    .clk_i              (clk_i),
    .rst_ni             (rst_ni),
    .bus_req_i          (to_ctrl),
    .bus_we_i           (bus_we),
    .bus_addr_i         (bus_addr[11:0]),
    .bus_wdata_i        (bus_wdata),
    .bus_ack_o          (ctrl_ack),
    .bus_rdata_o        (ctrl_rdata),
    .core_start_o       (core_start),
    .entry_o            (entry),
    .argp_o             (argp),
    .bid_o              (bid),
    .bdim_o             (bdim),
    .gdim_o             (gdim),
    .core_done_i        (core_done),
    .core_idle_i        (core_idle),
    .core_halt_i        (core_halt),
    .core_fault_i       (core_fault),
    .core_fault_bid_i   (core_fault_bid),
    .core_fault_cause_i (fault_cause),
    .core_fault_pc_i    (fault_pc),
    .core_fault_slot_i  (fault_slot),
    .ev_issue_i         (ev_issue),
    .ev_lanes_i         (ev_lanes),
    .ev_mem_i           (ev_mem),
    .ev_dram_rd_i       (ev_dram_rd),
    .ev_dram_wr_i       (ev_dram_wr),
    .ev_stall_mem_i     (ev_stall_mem),
    .ev_stall_dep_i     (ev_stall_dep),
    .ev_stall_wb_i      (ev_stall_wb),
    .ev_idle_i          (ev_idle),
    .ev_replay_i        (ev_replay),
    .ev_l1_hit_i        (ev_l1_hit),
    .ev_l1_miss_i       (ev_l1_miss),
    .ev_txn_i           (ev_txn),
    .ev_conf_i          (ev_conf),
    .ev_stall_bar_i     (ev_stall_bar),
    .ev_fpu_i           (ev_fpu),
    .vga_en_o           (vga_en),
    .fb_line_o          (fb_line),
    .frame_i            (vga_frame),
    .q_req_o            (q_req),
    .q_line_o           (q_line),
    .q_gnt_i            (c_gnt[3]),
    .q_rvalid_i         (c_rvalid[3]),
    .q_rdata_i          (mem_rdata[95:0]),
    .status_o           (status_o)
  );

  // ---------------------------------------------------------------------------------------
  // IMEM: the host writes through region 0x0; the core reads.
  // ---------------------------------------------------------------------------------------
  wire [ImemAw-1:0] imem_raddr;
  wire [31:0] imem_rdata;
  wire        imem_we = to_other && bus_we && bus_addr[31:ImemAw+2] == {(30-ImemAw){1'b0}} &&
                        !other_ack_q;

  // SimImemLoad: simulation can fill IMEM from +imem_load=<file> (large compliance programs).
  ram_sdp #(.Width(32), .Depth(1 << ImemAw), .SimImemLoad(1)) u_imem (
    .clk_i   (clk_i),
    .we_i    (imem_we),
    .waddr_i (bus_addr[ImemAw+1:2]),
    .wdata_i (bus_wdata),
    .raddr_i (imem_raddr),
    .rdata_o (imem_rdata)
  );

  // ---------------------------------------------------------------------------------------
  // Core
  // ---------------------------------------------------------------------------------------
  wire         core_req, core_we, core_gnt, core_rvalid;
  wire [21:0]  core_line;
  wire [127:0] core_wdata;
  wire [15:0]  core_wmask;

  mgpu_core #(.NumWarps(NumWarps), .NumLanes(NumLanes), .StackBytes(StackBytes),
              .ImemAw(ImemAw), .LsuSlots(LsuSlots),
              .HasF(HasF), .FpuDepth(FpuDepth), .FpuOut(FpuOut)) u_core (
    .clk_i         (clk_i),
    .rst_ni        (rst_ni),
    .start_i       (core_start),
    .entry_i       (entry),
    .argp_i        (argp),
    .bid_i         (bid),
    .bdim_i        (bdim),
    .gdim_i        (gdim),
    .done_o        (core_done),
    .fault_o       (core_fault),
    .fault_bid_o   (core_fault_bid),
    .idle_o        (core_idle),
    .halt_o        (core_halt),
    .fault_cause_o (fault_cause),
    .fault_pc_o    (fault_pc),
    .fault_slot_o  (fault_slot),
    .imem_addr_o   (imem_raddr),
    .imem_rdata_i  (imem_rdata),
    .mem_req_o     (core_req),
    .mem_we_o      (core_we),
    .mem_line_o    (core_line),
    .mem_wdata_o   (core_wdata),
    .mem_wmask_o   (core_wmask),
    .mem_gnt_i     (core_gnt),
    .mem_rvalid_i  (core_rvalid),
    .mem_rdata_i   (mem_rdata),
    .ev_issue_o    (ev_issue),
    .ev_lanes_o    (ev_lanes),
    .ev_mem_o      (ev_mem),
    .ev_stall_mem_o (ev_stall_mem),
    .ev_stall_dep_o (ev_stall_dep),
    .ev_stall_wb_o  (ev_stall_wb),
    .ev_idle_o      (ev_idle),
    .ev_replay_o    (ev_replay),
    .ev_stall_bar_o (ev_stall_bar),
    .ev_l1_hit_o    (ev_l1_hit),
    .ev_l1_miss_o   (ev_l1_miss),
    .ev_txn_o       (ev_txn),
    .ev_conf_o      (ev_conf),
    .ev_fpu_o       (ev_fpu)
  );

  // ---------------------------------------------------------------------------------------
  // VGA scan-out (v5).
  // ---------------------------------------------------------------------------------------
  wire         vga_req;
  wire [21:0]  vga_line;
  vga_scan #(.ClkPerPix(ClkKhz / 25000)) u_vga (   // 25 MHz pixels
    .clk_i      (clk_i),
    .rst_ni     (rst_ni),
    .en_i       (vga_en),
    .fb_line_i  (fb_line),
    .frame_o    (vga_frame),
    .m_req_o    (vga_req),
    .m_line_o   (vga_line),
    .m_gnt_i    (c_gnt[2]),
    .m_rvalid_i (c_rvalid[2]),
    .m_rdata_i  (mem_rdata),
    .vga_r_o    (vga_r_o),
    .vga_g_o    (vga_g_o),
    .vga_b_o    (vga_b_o),
    .vga_hs_o   (vga_hs_o),
    .vga_vs_o   (vga_vs_o)
  );

  // ---------------------------------------------------------------------------------------
  // SDRAM path: client 0 = host, client 1 = core, client 2 = scan-out (v5),
  // client 3 = launch queue (v6).
  // ---------------------------------------------------------------------------------------
  reg          host_pend_q;   // host request granted, waiting for the response
  wire         host_req = to_sdram && !host_pend_q && !sd_ack_q;
  wire [23:0]  host_word = bus_addr[25:2];   // SDRAM word address
  wire [15:0]  host_wmask = 16'h000F << {host_word[1:0], 2'b00};

  wire         m_valid, m_ready, m_we, m_rvalid;
  wire [21:0]  m_line;
  wire [127:0] m_wdata, m_rdata;
  wire [15:0]  m_wmask;

  mem_arb #(.N(4)) u_arb (
    .clk_i      (clk_i),
    .rst_ni     (rst_ni),
    .c_req_i    ({q_req, vga_req, core_req, host_req}),
    .c_we_i     ({2'b00, core_we, bus_we}),
    .c_line_i   ({q_line, vga_line, core_line, host_word[23:2]}),
    .c_wdata_i  ({256'd0, core_wdata, {4{bus_wdata}}}),
    .c_wmask_i  ({32'd0, core_wmask, host_wmask}),
    .c_gnt_o    (c_gnt),
    .c_rvalid_o (c_rvalid),
    .c_rdata_o  (mem_rdata),
    .m_valid_o  (m_valid),
    .m_ready_i  (m_ready),
    .m_we_o     (m_we),
    .m_line_o   (m_line),
    .m_wdata_o  (m_wdata),
    .m_wmask_o  (m_wmask),
    .m_rvalid_i (m_rvalid),
    .m_rdata_i  (m_rdata),
    .ev_rd_o    (ev_dram_rd),
    .ev_wr_o    (ev_dram_wr)
  );
  assign core_gnt    = c_gnt[1];
  assign core_rvalid = c_rvalid[1];

  sdram_ctrl #(.ClkKhz(ClkKhz), .InitCycles(InitCycles), .RdExtra(RdExtra)) u_sdram (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .req_valid_i (m_valid),
    .req_ready_o (m_ready),
    .req_we_i    (m_we),
    .req_line_i  (m_line),
    .req_wdata_i (m_wdata),
    .req_wmask_i (m_wmask),
    .rsp_valid_o (m_rvalid),
    .rsp_rdata_o (m_rdata),
    .sd_cke_o    (sd_cke_o),
    .sd_cs_no    (sd_cs_no),
    .sd_ras_no   (sd_ras_no),
    .sd_cas_no   (sd_cas_no),
    .sd_we_no    (sd_we_no),
    .sd_ba_o     (sd_ba_o),
    .sd_a_o      (sd_a_o),
    .sd_dqm_o    (sd_dqm_o),
    .sd_dq_o     (sd_dq_o),
    .sd_dq_oe_o  (sd_dq_oe_o),
    .sd_dq_i     (sd_dq_i)
  );

  // ---------------------------------------------------------------------------------------
  // Host bus acknowledge. Each region acknowledges once; host_if drops bus_req_o on the
  // edge after the acknowledge, so every region masks the request during its own ack cycle.
  // ---------------------------------------------------------------------------------------
  assign bus_ack   = ctrl_ack | sd_ack_q | other_ack_q;
  assign bus_rdata = ctrl_ack ? ctrl_rdata : sd_ack_q ? sd_rdata_q : 32'd0;

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      host_pend_q <= 1'b0;
      sd_ack_q    <= 1'b0;
      other_ack_q <= 1'b0;
    end else begin
      sd_ack_q    <= 1'b0;
      other_ack_q <= to_other && !other_ack_q;
      if (c_gnt[0]) host_pend_q <= 1'b1;
      if (c_rvalid[0]) begin
        host_pend_q <= 1'b0;
        sd_ack_q    <= 1'b1;
        sd_rdata_q  <= mem_rdata[host_word[1:0]*32 +: 32];
      end
    end
  end
endmodule
`default_nettype wire
