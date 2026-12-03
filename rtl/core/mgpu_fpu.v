`default_nettype none
// mgpu_fpu - FP unit of the core: input queue, NumLanes/2 FMA units, output queue (v5, D-47).
//
// Purpose:     Takes one warp instruction per cycle from X (fadd, fsub, fmul, fmadd family,
//              converts) into an input queue in block RAM. The units read the queue one half
//              warp per cycle: lanes 0..U-1, then lanes U..NumLanes-1 (U = NumLanes/2). The
//              results go into an output queue in block RAM, in instruction order. The core
//              takes them into its writeback buffer.
// Ports:       go_i pushes {ctrl_i, a_i, b_i, c_i, rm_i, w_i, rd_i, we_i, act_i} when rdy_o
//              is 1. ctrl_i is the mgpu_fma control; rm_i the resolved mode of each lane.
//              cv_o: a result is at the head: cw_o, crd_o, cwe_o, cact_o, cdata_o, cfl_o
//              (flags of each lane). cack_i takes it (only while cv_o is 1).
//              idle_o: no instruction in the queues or the units.
// Latency:     go_i to cv_o: 2 cycles to the first unit read, 2 passes, the unit input
//              register (v6), 6 unit stages, 2 cycles until the output queue entry can be read:
//              13 cycles when the queues are empty. One instruction every 2 cycles.
// Assumptions: NumLanes is even. Depth and OutDepth are powers of two.
module mgpu_fpu #(
  parameter integer NumLanes = 8,
  parameter integer WarpW    = 3,
  parameter integer Depth    = 64,   // input queue entries
  parameter integer OutDepth = 16    // instructions after the input queue (units + output)
) (
  input  wire                   clk_i,
  input  wire                   rst_ni,
  input  wire                   go_i,
  input  wire [6:0]             ctrl_i,
  input  wire [NumLanes*32-1:0] a_i,
  input  wire [NumLanes*32-1:0] b_i,
  input  wire [NumLanes*32-1:0] c_i,
  input  wire [NumLanes*3-1:0]  rm_i,
  input  wire [WarpW-1:0]       w_i,
  input  wire [4:0]             rd_i,
  input  wire                   we_i,
  input  wire [NumLanes-1:0]    act_i,
  output wire                   rdy_o,
  output wire                   idle_o,
  output wire                   cv_o,
  output wire [WarpW-1:0]       cw_o,
  output wire [4:0]             crd_o,
  output wire                   cwe_o,
  output wire [NumLanes-1:0]    cact_o,
  output wire [NumLanes*32-1:0] cdata_o,
  output wire [NumLanes*5-1:0]  cfl_o,
  input  wire                   cack_i
);
  localparam integer U   = NumLanes / 2;
  localparam integer DW  = $clog2(Depth);
  localparam integer OW  = $clog2(OutDepth);
  localparam integer IEW = U * 99;            // input entry half: {rm, c, b, a} per lane
  localparam integer OEW = U * 37;            // output entry half: {flags, y} per lane
  localparam integer MW  = WarpW + 5 + 1 + NumLanes;   // {w, rd, we, act}
  localparam integer LEW = IEW + 7 + MW;      // low half with {ctrl, meta}
  localparam integer Lat = 7;                 // unit input register + mgpu_fma latency

  // ---------------------------------------------------------------------------------------
  // Input queue: two RAMs (lane halves); the low half also holds {ctrl, w, rd, we, act}.
  // ---------------------------------------------------------------------------------------
  reg  [DW-1:0] in_wp_q, in_rp_q;
  reg  [DW:0]   in_cnt_q;

  reg  [IEW-1:0] in_lo, in_hi;
  integer l;
  always @(*) begin
    for (l = 0; l < U; l = l + 1) begin
      in_lo[l*99 +: 99] = {rm_i[l*3 +: 3], c_i[l*32 +: 32], b_i[l*32 +: 32], a_i[l*32 +: 32]};
      in_hi[l*99 +: 99] = {rm_i[(l+U)*3 +: 3], c_i[(l+U)*32 +: 32], b_i[(l+U)*32 +: 32],
                           a_i[(l+U)*32 +: 32]};
    end
  end

  wire [LEW-1:0] q_lo;
  wire [IEW-1:0] q_hi;
  ram_sdp #(.Width(LEW), .Depth(Depth)) u_in_lo (
    .clk_i (clk_i), .we_i (go_i), .waddr_i (in_wp_q),
    .wdata_i ({ctrl_i, w_i, rd_i, we_i, act_i, in_lo}),
    .raddr_i (in_rp_q), .rdata_o (q_lo)
  );
  ram_sdp #(.Width(IEW), .Depth(Depth)) u_in_hi (
    .clk_i (clk_i), .we_i (go_i), .waddr_i (in_wp_q), .wdata_i (in_hi),
    .raddr_i (in_rp_q), .rdata_o (q_hi)
  );

  // Issue: cycle t starts an entry (both RAMs read in_rp_q); t+1: the low half goes to the
  // units, the high half is read again (same address, so the control fields are still at the
  // low RAM output); t+2: the high half goes to the units. An entry written in cycle t is
  // counted at t+1, so its first read sees the written data.
  reg           ph_q;        // the high half of the current entry is read in this cycle
  reg           v_lo_q, v_hi_q;
  wire [6:0]    cur_ctrl = q_lo[LEW-1 -: 7];
  reg  [OW:0]   occ_q;       // entries issued to the units and not yet taken by the core
  wire          start = !ph_q && in_cnt_q != {(DW+1){1'b0}} && occ_q != OutDepth[OW:0];

  assign rdy_o = in_cnt_q != Depth[DW:0];

  // ---------------------------------------------------------------------------------------
  // FMA units.
  // ---------------------------------------------------------------------------------------
  // The half for the units, registered (v6 timing: RAM output to the multipliers).
  reg  [IEW-1:0] u_in;
  reg  [6:0]     u_ctrl;
  always @(posedge clk_i) begin
    u_in   <= v_hi_q ? q_hi : q_lo[IEW-1:0];
    u_ctrl <= cur_ctrl;
  end
  wire [OEW-1:0] u_out;
  genvar gu;
  generate
  for (gu = 0; gu < U; gu = gu + 1) begin : g_unit
    wire [31:0] y;
    wire [4:0]  fl;
    mgpu_fma u_fma (
      .clk_i  (clk_i),
      .a_i    (u_in[gu*99 +: 32]),
      .b_i    (u_in[gu*99 + 32 +: 32]),
      .c_i    (u_in[gu*99 + 64 +: 32]),
      .rm_i   (u_in[gu*99 + 96 +: 3]),
      .ctrl_i (u_ctrl),
      .y_o    (y),
      .fl_o   (fl)
    );
    assign u_out[gu*37 +: 37] = {fl, y};
  end
  endgenerate

  // Which half leaves the units in each cycle.
  reg [Lat-1:0] pv_q, phi_q;

  // ---------------------------------------------------------------------------------------
  // Output queue: two RAMs and the {w, rd, we, act} fields in flip-flops, written at issue.
  // ---------------------------------------------------------------------------------------
  reg  [OW-1:0] out_wp_q, out_rp_q, om_wp_q;
  reg  [OW:0]   vis_q;       // entries whose high half was written at least 2 cycles ago
  reg           hw_q;        // a high half was written in the previous cycle
  reg  [MW-1:0] out_meta_m [0:OutDepth-1];
  wire          o_lo = pv_q[Lat-1] && !phi_q[Lat-1];
  wire          o_hi = pv_q[Lat-1] && phi_q[Lat-1];
  wire [OW-1:0] o_raddr = cack_i ? out_rp_q + {{(OW-1){1'b0}}, 1'b1} : out_rp_q;
  wire [OEW-1:0] r_lo, r_hi;
  ram_sdp #(.Width(OEW), .Depth(OutDepth)) u_out_lo (
    .clk_i (clk_i), .we_i (o_lo), .waddr_i (out_wp_q), .wdata_i (u_out),
    .raddr_i (o_raddr), .rdata_o (r_lo)
  );
  ram_sdp #(.Width(OEW), .Depth(OutDepth)) u_out_hi (
    .clk_i (clk_i), .we_i (o_hi), .waddr_i (out_wp_q), .wdata_i (u_out),
    .raddr_i (o_raddr), .rdata_o (r_hi)
  );

  assign cv_o   = vis_q != {(OW+1){1'b0}};
  assign {cw_o, crd_o, cwe_o, cact_o} = out_meta_m[out_rp_q];
  genvar go;
  generate
  for (go = 0; go < U; go = go + 1) begin : g_out
    assign cdata_o[go*32 +: 32]     = r_lo[go*37 +: 32];
    assign cfl_o[go*5 +: 5]         = r_lo[go*37 + 32 +: 5];
    assign cdata_o[(go+U)*32 +: 32] = r_hi[go*37 +: 32];
    assign cfl_o[(go+U)*5 +: 5]     = r_hi[go*37 + 32 +: 5];
  end
  endgenerate

  assign idle_o = in_cnt_q == {(DW+1){1'b0}} && occ_q == {(OW+1){1'b0}};

  wire fin = ph_q;           // the current entry leaves the input queue in this cycle

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      in_wp_q <= {DW{1'b0}}; in_rp_q <= {DW{1'b0}}; in_cnt_q <= {(DW+1){1'b0}};
      ph_q <= 1'b0; v_lo_q <= 1'b0; v_hi_q <= 1'b0; occ_q <= {(OW+1){1'b0}};
      pv_q <= {Lat{1'b0}}; phi_q <= {Lat{1'b0}};
      out_wp_q <= {OW{1'b0}}; out_rp_q <= {OW{1'b0}}; om_wp_q <= {OW{1'b0}};
      vis_q <= {(OW+1){1'b0}}; hw_q <= 1'b0;
    end else begin
      if (go_i) in_wp_q <= in_wp_q + {{(DW-1){1'b0}}, 1'b1};
      in_cnt_q <= in_cnt_q + {{DW{1'b0}}, go_i} - {{DW{1'b0}}, fin};

      if (v_lo_q) begin
        out_meta_m[om_wp_q] <= q_lo[IEW +: MW];
        om_wp_q <= om_wp_q + {{(OW-1){1'b0}}, 1'b1};
      end
      ph_q   <= start;
      v_lo_q <= start;
      v_hi_q <= fin;
      if (fin) in_rp_q <= in_rp_q + {{(DW-1){1'b0}}, 1'b1};
      occ_q  <= occ_q + {{OW{1'b0}}, start} - {{OW{1'b0}}, cack_i};

      pv_q  <= {pv_q[Lat-2:0], v_lo_q || v_hi_q};
      phi_q <= {phi_q[Lat-2:0], v_hi_q};

      if (o_hi) out_wp_q <= out_wp_q + {{(OW-1){1'b0}}, 1'b1};
      hw_q     <= o_hi;
      vis_q    <= vis_q + {{OW{1'b0}}, hw_q} - {{OW{1'b0}}, cack_i};
      if (cack_i) out_rp_q <= out_rp_q + {{(OW-1){1'b0}}, 1'b1};
    end
  end

`ifdef MGPU_PROBE
  // Simulation-only diagnostics: cycles without work (empty input queue), cycles held back by
  // the output credit, and busy cycles (printed by mgpu_core).
  integer pr_starve, pr_back, pr_busy;
  initial begin pr_starve = 0; pr_back = 0; pr_busy = 0; end
  always @(posedge clk_i) begin
    if (!ph_q && in_cnt_q == 0) pr_starve = pr_starve + 1;
    if (!ph_q && in_cnt_q != 0 && occ_q == OutDepth[OW:0]) pr_back = pr_back + 1;
    if (start || ph_q) pr_busy = pr_busy + 1;
  end
`endif

`ifdef FORMAL
  always @(*) begin
    if (rst_ni) begin
      assert (in_cnt_q <= Depth);
      assert (occ_q <= OutDepth);
      assert (vis_q <= occ_q);
      if (cack_i) assume (cv_o);
    end
  end
`endif
endmodule
`default_nettype wire
