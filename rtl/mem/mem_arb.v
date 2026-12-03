`default_nettype none
// mem_arb - Shares the SDRAM controller between N line clients.
//
// Purpose:     Round-robin grant of client line requests to sdram_ctrl. Routes each response
//              back to the client that sent the request.
// Ports:       c_*: one request port per client, flattened (client i at bit/field i).
//              c_gnt_o pulses when the request is accepted. c_rvalid_o pulses with the
//              response; c_rdata_o is shared by all clients.
//              m_*: the controller request/response ports.
//              ev_rd_o/ev_wr_o pulse once per accepted read/write burst (counters).
// Latency:     One request register (v6): a client's request is granted when it enters the
//              register; the controller takes it from there (1 cycle added). The response is
//              registered too (v6: 1 cycle added).
// Assumptions: The controller answers in order and has at most 4 requests in flight. A queue
//              of owners routes each response to the client that sent the request (v3).
module mem_arb #(
  parameter integer N = 2
) (
  input  wire           clk_i,
  input  wire           rst_ni,
  input  wire [N-1:0]   c_req_i,
  input  wire [N-1:0]   c_we_i,
  input  wire [N*22-1:0]  c_line_i,
  input  wire [N*128-1:0] c_wdata_i,
  input  wire [N*16-1:0]  c_wmask_i,
  output wire [N-1:0]   c_gnt_o,
  output reg  [N-1:0]   c_rvalid_o,
  output reg  [127:0]   c_rdata_o,
  output reg            m_valid_o,
  input  wire           m_ready_i,
  output reg            m_we_o,
  output reg  [21:0]    m_line_o,
  output reg  [127:0]   m_wdata_o,
  output reg  [15:0]    m_wmask_o,
  input  wire           m_rvalid_i,
  input  wire [127:0]   m_rdata_i,
  output wire           ev_rd_o,
  output wire           ev_wr_o
);
  // The register takes a request when it is empty or the controller takes its request.
  wire         take = !m_valid_o || m_ready_i;
  wire [N-1:0] gnt;
  rr_arb #(.N(N)) u_rr (
    .clk_i  (clk_i),
    .rst_ni (rst_ni),
    .req_i  (c_req_i),
    .en_i   (take),
    .gnt_o  (gnt)
  );
  reg [N-1:0] own_in;   // client of the registered request
  integer i;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      m_valid_o <= 1'b0;
    end else if (take) begin
      m_valid_o <= |c_req_i;
      own_in    <= gnt;
      for (i = 0; i < N; i = i + 1) begin
        if (gnt[i]) begin
          m_we_o    <= c_we_i[i];
          m_line_o  <= c_line_i[i*22 +: 22];
          m_wdata_o <= c_wdata_i[i*128 +: 128];
          m_wmask_o <= c_wmask_i[i*16 +: 16];
        end
      end
    end
  end
  assign c_gnt_o = take ? gnt : {N{1'b0}};
  assign ev_rd_o = m_valid_o && m_ready_i && !m_we_o;
  assign ev_wr_o = m_valid_o && m_ready_i && m_we_o;

  // Owners of the requests in flight, in request order. The controller answers in order and
  // has at most 2 requests in flight; 4 entries leave margin.
  reg [N-1:0] own_q [0:3];
  reg [1:0]   own_wp, own_rp;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      own_wp <= 2'd0;
      own_rp <= 2'd0;
    end else begin
      if (m_valid_o && m_ready_i) begin
        own_q[own_wp] <= own_in;
        own_wp        <= own_wp + 2'd1;
      end
      if (m_rvalid_i) own_rp <= own_rp + 2'd1;
    end
  end

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) c_rvalid_o <= {N{1'b0}};
    else         c_rvalid_o <= m_rvalid_i ? own_q[own_rp] : {N{1'b0}};
  end
  always @(posedge clk_i) c_rdata_o <= m_rdata_i;
endmodule
`default_nettype wire
