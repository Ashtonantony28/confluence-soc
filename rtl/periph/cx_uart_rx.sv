// cx_uart_rx.sv: 16550 receive deserialiser. Start bit is validated at its middle (8 ticks of
// the x16 enable after the falling edge); data, parity and the first stop bit are sampled 16
// ticks apart. A frame with an all-zero character, parity and stop bit is a break (BI); after a
// framing error the receiver waits for the line to return to mark before looking for a start.
`default_nettype none
module cx_uart_rx (
  input  logic       clk,
  input  logic       rst_n,
  input  logic       tick16,
  input  logic       rxd,        // synchronised serial input
  input  logic [1:0] wls,
  input  logic       pen,
  input  logic       eps,
  input  logic       stick,
  output logic       valid,      // one-cycle pulse: a character is complete
  output logic [7:0] data,
  output logic       pe,
  output logic       fe,
  output logic       bi
);
  localparam int TPB = 16;
  localparam int TPB_HALF = TPB / 2;
  typedef enum logic [2:0] { IDLE, START, DATA, PARITY, STOP } st_e;
  st_e        st;
  logic [3:0] tcnt;
  logic [2:0] bitn;
  logic [7:0] sh;
  logic       par_bit, wait_mark;
  logic [2:0] last_bit;
  logic       exp_par;

  assign last_bit = 3'(4 + wls);

  always_comb begin
    logic x;
    x = 1'b0;
    for (int i = 0; i < 8; i++) if (i < 5 + int'(wls)) x ^= sh[i];
    exp_par = stick ? !eps : (eps ? x : !x);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= IDLE; tcnt <= '0; bitn <= '0; sh <= '0; par_bit <= 1'b0; wait_mark <= 1'b0;
      valid <= 1'b0; data <= '0; pe <= 1'b0; fe <= 1'b0; bi <= 1'b0;
    end else begin
      valid <= 1'b0;
      if (rxd) wait_mark <= 1'b0;
      case (st)
        IDLE: if (tick16 && !rxd && !wait_mark) begin tcnt <= 4'd1; st <= START; end
        START: if (tick16) begin
          tcnt <= tcnt + 4'd1;
          if (tcnt == 4'(TPB_HALF - 1)) begin
            tcnt <= '0; bitn <= '0; sh <= '0;
            st <= rxd ? IDLE : DATA;               // glitch: not a start bit
          end
        end
        DATA: if (tick16) begin
          tcnt <= tcnt + 4'd1;
          if (tcnt == 4'(TPB - 1)) begin
            sh[bitn] <= rxd;
            bitn <= bitn + 3'd1;
            if (bitn == last_bit) st <= pen ? PARITY : STOP;
          end
        end
        PARITY: if (tick16) begin
          tcnt <= tcnt + 4'd1;
          if (tcnt == 4'(TPB - 1)) begin par_bit <= rxd; st <= STOP; end
        end
        STOP: if (tick16) begin
          tcnt <= tcnt + 4'd1;
          if (tcnt == 4'(TPB - 1)) begin
            valid <= 1'b1;
            data  <= sh;
            pe    <= pen && (par_bit != exp_par);
            fe    <= !rxd;
            bi    <= !rxd && (sh == '0) && (!pen || !par_bit);
            wait_mark <= !rxd;
            st    <= IDLE;
          end
        end
        default: st <= IDLE;
      endcase
    end
  end
endmodule
`default_nettype wire
