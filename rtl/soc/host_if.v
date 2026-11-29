`default_nettype none
// host_if - Host byte-stream protocol to a 32-bit bus master.
//
// Purpose:     Decodes WRITE/READ commands from the host (docs/SPEC.md section 6) and makes
//              one bus access per 32-bit word. The address increments by 4 after each word.
//              WRITE: 'W' addr[4] count[2] data[4]*count  -> reply 0x06
//              READ:  'R' addr[4] count[2]                -> reply data[4]*count
//              All multi-byte fields are little-endian. Unknown command bytes are dropped.
// Ports:       rx_*: bytes from the host (valid/ready). tx_*: bytes to the host (valid/ready).
//              bus_*: bus_req_o stays high until bus_ack_i; bus_rdata_i is valid with the ack.
// Latency:     One bus access per word, plus 4 byte transfers per word.
// Assumptions: The transport (JTAG UART on the board, cocotb in simulation) gives flow control.
module host_if (
  input  wire        clk_i,
  input  wire        rst_ni,
  input  wire        rx_valid_i,
  input  wire [7:0]  rx_data_i,
  output wire        rx_ready_o,
  output reg         tx_valid_o,
  output reg  [7:0]  tx_data_o,
  input  wire        tx_ready_i,
  output reg         bus_req_o,
  output reg         bus_we_o,
  output reg  [31:0] bus_addr_o,
  output reg  [31:0] bus_wdata_o,
  input  wire        bus_ack_i,
  input  wire [31:0] bus_rdata_i
);
  localparam [7:0] CMD_WRITE = 8'h57, CMD_READ = 8'h52, REPLY_ACK = 8'h06;

  localparam [2:0] H_CMD = 3'd0, H_HDR = 3'd1, H_WDATA = 3'd2, H_BUS = 3'd3, H_TX = 3'd4;

  reg [2:0]  state_q;
  reg [2:0]  nbyte_q;     // byte index inside a field
  reg [39:0] hdr_q;       // addr[31:0], count[7:0]
  reg [15:0] count_q;
  reg [31:0] shift_q;     // data word being received or sent
  reg [2:0]  ntx_q;       // bytes left to send

  assign rx_ready_o = (state_q == H_CMD) || (state_q == H_HDR) || (state_q == H_WDATA);
  wire rx_fire = rx_valid_i && rx_ready_o;

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q    <= H_CMD;
      bus_req_o  <= 1'b0;
      tx_valid_o <= 1'b0;
      nbyte_q    <= 3'd0;
      ntx_q      <= 3'd0;
    end else begin
      case (state_q)
        H_CMD: if (rx_fire && (rx_data_i == CMD_WRITE || rx_data_i == CMD_READ)) begin
          bus_we_o <= (rx_data_i == CMD_WRITE);
          nbyte_q  <= 3'd0;
          state_q  <= H_HDR;
        end
        H_HDR: if (rx_fire) begin
          hdr_q   <= {rx_data_i, hdr_q[39:8]};
          nbyte_q <= nbyte_q + 3'd1;
          if (nbyte_q == 3'd5) begin
            // Bytes arrive LSB first: hdr_q holds addr in [31:0]; this byte is count[15:8].
            count_q    <= {rx_data_i, hdr_q[39:32]};
            bus_addr_o <= hdr_q[31:0];
            nbyte_q    <= 3'd0;
            if ({rx_data_i, hdr_q[39:32]} == 16'd0) begin
              state_q <= bus_we_o ? H_TX : H_CMD;
              tx_data_o  <= REPLY_ACK;
              tx_valid_o <= bus_we_o;
              ntx_q      <= 3'd1;
            end else begin
              state_q <= bus_we_o ? H_WDATA : H_BUS;
              bus_req_o <= !bus_we_o;
            end
          end
        end
        H_WDATA: if (rx_fire) begin
          shift_q <= {rx_data_i, shift_q[31:8]};
          nbyte_q <= nbyte_q + 3'd1;
          if (nbyte_q == 3'd3) begin
            bus_wdata_o <= {rx_data_i, shift_q[31:8]};
            bus_req_o   <= 1'b1;
            state_q     <= H_BUS;
          end
        end
        H_BUS: if (bus_ack_i) begin
          bus_req_o  <= 1'b0;
          bus_addr_o <= bus_addr_o + 32'd4;
          count_q    <= count_q - 16'd1;
          nbyte_q    <= 3'd0;
          if (bus_we_o) begin
            if (count_q == 16'd1) begin
              tx_data_o  <= REPLY_ACK;
              tx_valid_o <= 1'b1;
              ntx_q      <= 3'd1;
              state_q    <= H_TX;
            end else begin
              state_q <= H_WDATA;
            end
          end else begin
            shift_q    <= bus_rdata_i >> 8;
            tx_data_o  <= bus_rdata_i[7:0];
            tx_valid_o <= 1'b1;
            ntx_q      <= 3'd4;
            state_q    <= H_TX;
          end
        end
        H_TX: if (tx_ready_i) begin
          ntx_q <= ntx_q - 3'd1;
          if (ntx_q == 3'd1) begin
            tx_valid_o <= 1'b0;
            if (bus_we_o || count_q == 16'd0) begin
              state_q <= H_CMD;
            end else begin
              bus_req_o <= 1'b1;
              state_q   <= H_BUS;
            end
          end else begin
            tx_data_o <= shift_q[7:0];
            shift_q   <= shift_q >> 8;
          end
        end
        default: state_q <= H_CMD;
      endcase
    end
  end
endmodule
`default_nettype wire
