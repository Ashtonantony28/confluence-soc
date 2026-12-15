// cx_uart_tx.sv: 16550 transmit shift register. One bit lasts 16 ticks of the x16 baud enable.
// Frame: start, 5..8 data bits LSB first, optional parity (even/odd/stick), 1, 1.5 (5-bit
// characters) or 2 stop bits, as LCR selects (PC16550D datasheet, LCR description).
`default_nettype none
module cx_uart_tx (
  input  logic       clk,
  input  logic       rst_n,
  input  logic       tick16,     // x16 baud enable
  input  logic [1:0] wls,        // LCR[1:0]: word length - 5
  input  logic       stb,        // LCR[2]: extra stop bit(s)
  input  logic       pen,        // LCR[3]
  input  logic       eps,        // LCR[4]: even parity
  input  logic       stick,      // LCR[5]
  input  logic       start,      // load data and start a frame (only when !busy)
  input  logic [7:0] data,
  output logic       busy,
  output logic       txd
);
  localparam int TPB = 16;                         // ticks per bit
  localparam int TPB_HALF = TPB / 2;
  typedef enum logic [2:0] { IDLE, START, DATA, PARITY, STOP } st_e;
  st_e        st;
  logic [7:0] sh;
  logic [2:0] bitn;
  logic [5:0] tcnt;                                // up to 2 stop bits = 32 ticks
  logic       par;
  logic [5:0] stop_ticks;
  logic [2:0] last_bit;

  assign busy = (st != IDLE);
  assign last_bit = 3'(4 + wls);                   // index of the last data bit
  assign stop_ticks = !stb ? 6'(TPB) : (wls == 2'd0) ? 6'(TPB + TPB_HALF) : 6'(2 * TPB);

  function automatic logic parity_of(logic [7:0] d, logic [1:0] w, logic e, logic s);
    logic x;
    x = 1'b0;
    for (int i = 0; i < 8; i++) if (i < 5 + int'(w)) x ^= d[i];
    if (s) return !e;                              // stick parity: EPS=1 -> 0, EPS=0 -> 1
    return e ? x : !x;                             // even: total ones even
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= IDLE; sh <= '0; bitn <= '0; tcnt <= '0; par <= 1'b0; txd <= 1'b1;
    end else begin
      case (st)
        IDLE: begin
          txd <= 1'b1;
          if (start) begin
            sh <= data; par <= parity_of(data, wls, eps, stick); tcnt <= '0; bitn <= '0;
            txd <= 1'b0; st <= START;
          end
        end
        START, DATA, PARITY: if (tick16) begin
          tcnt <= tcnt + 6'd1;
          if (tcnt == 6'(TPB - 1)) begin
            tcnt <= '0;
            if (st == START || (st == DATA && bitn != last_bit)) begin
              if (st == DATA) begin sh <= sh >> 1; bitn <= bitn + 3'd1; end
              txd <= (st == START) ? sh[0] : sh[1];
              st  <= DATA;
            end else if (st == DATA && pen) begin
              txd <= par; st <= PARITY;
            end else begin
              txd <= 1'b1; st <= STOP;
            end
          end
        end
        STOP: if (tick16) begin
          tcnt <= tcnt + 6'd1;
          if (tcnt == stop_ticks - 6'd1) begin tcnt <= '0; st <= IDLE; end
        end
        default: st <= IDLE;
      endcase
    end
  end
endmodule
`default_nettype wire
