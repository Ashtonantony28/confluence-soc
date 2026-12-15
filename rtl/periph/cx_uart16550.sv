// cx_uart16550.sv: NS16550A-compatible UART (APB slave).
// Register source: Texas Instruments (National Semiconductor) PC16550D datasheet, SNLS378C,
// table 2 "Summary of Registers"; Linux include/uapi/linux/serial_reg.h. Registers are 8 bits
// wide at a 4-byte stride (DT reg-shift = <2>, reg-io-width = <4>); byte or word accesses
// both work, data in bits [7:0].
//   0 RBR (read, DLAB=0) / THR (write, DLAB=0) / DLL (DLAB=1)
//   1 IER (DLAB=0) / DLM (DLAB=1)      2 IIR (read) / FCR (write)    3 LCR
//   4 MCR    5 LSR    6 MSR    7 SCR
// Reads are side-effecting: RBR pops the RX FIFO, IIR acknowledges a THRE interrupt, LSR clears
// OE/PE/FE/BI and MSR clears the delta bits. 16-byte RX and TX FIFOs (FCR[0]); with FIFOs off
// both are one deep (16450 mode). Baud = clk / (16 * divisor); divisor 0 stops the baud clock.
// Interrupt priority (IIR): RLS 0x06 > RDA 0x04 = char timeout 0x0C > THRE 0x02 > modem 0x00.
// The irq output is not gated by MCR.OUT2 (Linux sets OUT2 anyway). There are no modem pins:
// outside loopback CTS, DSR and DCD read 1 and RI reads 0. PE/FE/BI are reported when the
// character is received (not when it reaches the FIFO head); LSR[7] counts error characters in
// the FIFO exactly.
`default_nettype none
module cx_uart16550
  import cx_periph_pkg::*;
#(
  parameter int DEPTH = UART_FIFO_DEPTH
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               psel,
  input  logic               penable,
  input  logic               pwrite,
  input  logic [PAGE_AW-1:0] paddr,
  input  logic [RW-1:0]      pwdata,
  input  logic [RW/8-1:0]    pstrb,
  output logic               pready,
  output logic [RW-1:0]      prdata,
  output logic               pslverr,
  input  logic               rx,
  output logic               tx,
  output logic               irq
);
  localparam int REG_SHIFT = 2;
  localparam logic [2:0] A_RBR = 3'd0, A_IER = 3'd1, A_IIR = 3'd2, A_LCR = 3'd3, A_MCR = 3'd4,
                         A_LSR = 3'd5, A_MSR = 3'd6, A_SCR = 3'd7;
  localparam logic [3:0] IIR_RLS = 4'h6, IIR_RDA = 4'h4, IIR_CTI = 4'hC, IIR_THRE = 4'h2,
                         IIR_MS = 4'h0, IIR_NONE = 4'h1;
  localparam int CW = $clog2(DEPTH + 1);
  localparam int ERRW = 3;                         // {bi, fe, pe} per RX character
  localparam int TO_CHARS = 4;                     // character timeout, in character times
  localparam int TICKS_PER_BIT = 16;
  localparam int TOW = 12;                         // timeout counter width (4 * 12 bits * 16)

  // ---- registers
  logic [3:0]  ier;
  logic [4:0]  mcr;
  logic [7:0]  lcr, scr, dll, dlm;
  logic        fifo_en;
  logic [1:0]  rx_trig;
  logic        dlab;
  assign dlab = lcr[7];

  // ---- bus decode
  logic       wr, rd, sel_ok;
  logic [2:0] ra;
  assign sel_ok = (paddr[PAGE_AW-1:REG_SHIFT+3] == '0) && (paddr[REG_SHIFT-1:0] == '0);
  assign ra     = paddr[REG_SHIFT +: 3];
  assign wr     = psel && penable && pwrite && pstrb[0] && sel_ok;
  assign rd     = psel && penable && !pwrite && sel_ok;
  assign pready  = 1'b1;
  assign pslverr = 1'b0;

  // ---- baud generator: one x16 tick every divisor clocks
  logic [15:0] divisor, bcnt;
  logic        tick16;
  assign divisor = {dlm, dll};
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      bcnt <= '0; tick16 <= 1'b0;
    end else begin
      tick16 <= 1'b0;
      if (divisor == '0 || (wr && dlab && (ra == A_RBR || ra == A_IER))) begin
        bcnt <= '0;
      end else if (bcnt >= divisor - 16'd1) begin
        bcnt <= '0; tick16 <= 1'b1;
      end else begin
        bcnt <= bcnt + 16'd1;
      end
    end
  end

  // ---- FIFOs
  logic [CW-1:0] limit, tx_cnt, rx_cnt;
  logic          tx_push, tx_pop, tx_empty, tx_full, tx_flush;
  logic          rx_push, rx_pop, rx_empty, rx_full, rx_flush;
  logic [7:0]    tx_head;
  logic [8+ERRW-1:0] rx_head, rx_din;
  assign limit = fifo_en ? CW'(DEPTH) : CW'(1);

  cx_fifo #(.W(8), .DEPTH(DEPTH)) u_txf (
    .clk(clk), .rst_n(rst_n), .flush(tx_flush), .limit(limit), .push(tx_push), .din(pwdata[7:0]),
    .pop(tx_pop), .head(tx_head), .count(tx_cnt), .empty(tx_empty), .full(tx_full));
  cx_fifo #(.W(8 + ERRW), .DEPTH(DEPTH)) u_rxf (
    .clk(clk), .rst_n(rst_n), .flush(rx_flush), .limit(limit), .push(rx_push), .din(rx_din),
    .pop(rx_pop), .head(rx_head), .count(rx_cnt), .empty(rx_empty), .full(rx_full));

  // ---- serial engines and loopback
  logic tx_busy, txd_raw, rxd_meta, rxd_sync, rxd_in, loop;
  logic rx_valid, rx_pe, rx_fe, rx_bi;
  logic [7:0] rx_data;
  assign loop    = mcr[4];
  assign tx_pop  = !tx_busy && !tx_empty;
  always_ff @(posedge clk) begin
    if (!rst_n) begin rxd_meta <= 1'b1; rxd_sync <= 1'b1; end
    else begin rxd_meta <= rx; rxd_sync <= rxd_meta; end
  end
  assign rxd_in = loop ? txd_raw : rxd_sync;
  // LCR[6] break forces the line to space; in loopback the pin idles at mark (datasheet MCR[4])
  assign tx = loop ? 1'b1 : (txd_raw && !lcr[6]);

  cx_uart_tx u_tx (
    .clk(clk), .rst_n(rst_n), .tick16(tick16), .wls(lcr[1:0]), .stb(lcr[2]), .pen(lcr[3]),
    .eps(lcr[4]), .stick(lcr[5]), .start(tx_pop), .data(tx_head), .busy(tx_busy), .txd(txd_raw));
  cx_uart_rx u_rx (
    .clk(clk), .rst_n(rst_n), .tick16(tick16), .rxd(rxd_in), .wls(lcr[1:0]), .pen(lcr[3]),
    .eps(lcr[4]), .stick(lcr[5]), .valid(rx_valid), .data(rx_data), .pe(rx_pe), .fe(rx_fe),
    .bi(rx_bi));

  // ---- line status
  logic       oe, pe_s, fe_s, bi_s;            // sticky, cleared by an LSR read
  logic [CW-1:0] err_cnt;                       // error characters in the RX FIFO
  logic [7:0] lsr;
  logic       rx_has_err, head_has_err;
  assign rx_din  = {rx_bi, rx_fe, rx_pe, rx_data};
  assign rx_push = rx_valid && !rx_full;
  assign rx_has_err   = rx_pe || rx_fe || rx_bi;
  assign head_has_err = |rx_head[8 +: ERRW];
  assign lsr = {err_cnt != '0, tx_empty && !tx_busy, tx_empty, bi_s, fe_s, pe_s, oe, !rx_empty};

  // ---- modem status (loopback maps MCR[3:0] = OUT2,OUT1,RTS,DTR onto DCD,RI,DSR,CTS)
  logic [3:0] ms_now, ms_prev, ms_delta;       // {dcd, ri, dsr, cts}
  localparam logic [3:0] MS_NO_MODEM = 4'b1011;
  assign ms_now = loop ? {mcr[3], mcr[2], mcr[0], mcr[1]} : MS_NO_MODEM;

  // ---- character timeout: 4 character times without RX FIFO activity
  logic [TOW-1:0] to_cnt, to_limit;
  logic           timeout;
  assign to_limit = TOW'(TO_CHARS * TICKS_PER_BIT) *
                    TOW'(1 + 5 + int'(lcr[1:0]) + int'(lcr[3]) + 1 + int'(lcr[2]));

  // ---- interrupts
  logic       thre_ip, tx_empty_q;
  logic [3:0] iid;
  logic       rls_c, rda_c, cti_c, thre_c, ms_c;
  assign rls_c  = ier[2] && (oe || pe_s || fe_s || bi_s);
  assign rda_c  = ier[0] && (fifo_en ? (rx_cnt >= trig_level(rx_trig)) : !rx_empty);
  assign cti_c  = ier[0] && timeout;
  assign thre_c = ier[1] && thre_ip;
  assign ms_c   = ier[3] && (ms_delta != '0);
  always_comb begin
    if (rls_c)       iid = IIR_RLS;
    else if (rda_c)  iid = IIR_RDA;
    else if (cti_c)  iid = IIR_CTI;
    else if (thre_c) iid = IIR_THRE;
    else if (ms_c)   iid = IIR_MS;
    else             iid = IIR_NONE;
  end
  assign irq = (iid != IIR_NONE);

  function automatic logic [CW-1:0] trig_level(logic [1:0] t);
    case (t)
      2'd0: return CW'(1);
      2'd1: return CW'(4);
      2'd2: return CW'(8);
      default: return CW'(14);
    endcase
  endfunction

  // byte-wide registers: the upper lanes and the TX FIFO count/full are not needed
  logic unused_ok;
  assign unused_ok = ^{pwdata[RW-1:8], pstrb[RW/8-1:1], tx_cnt, tx_full};

  // ---- read mux
  always_comb begin
    prdata = '0;
    if (sel_ok) begin
      case (ra)
        A_RBR: prdata[7:0] = dlab ? dll : rx_head[7:0];
        A_IER: prdata[7:0] = dlab ? dlm : {4'd0, ier};
        A_IIR: prdata[7:0] = {fifo_en, fifo_en, 2'b00, iid};
        A_LCR: prdata[7:0] = lcr;
        A_MCR: prdata[7:0] = {3'd0, mcr};
        A_LSR: prdata[7:0] = lsr;
        A_MSR: prdata[7:0] = {ms_now, ms_delta};
        default: prdata[7:0] = scr;
      endcase
    end
  end

  logic rbr_rd, thr_wr, fcr_wr;
  assign rbr_rd   = rd && !dlab && ra == A_RBR;
  assign thr_wr   = wr && !dlab && ra == A_RBR;
  assign fcr_wr   = wr && ra == A_IIR;
  assign rx_pop   = rbr_rd;
  assign tx_push  = thr_wr;
  // FCR[1]/[2] reset the FIFOs; changing FCR[0] resets both (datasheet FCR description)
  assign rx_flush = fcr_wr && (pwdata[1] || (pwdata[0] != fifo_en));
  assign tx_flush = fcr_wr && (pwdata[2] || (pwdata[0] != fifo_en));

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ier <= '0; lcr <= '0; mcr <= '0; scr <= '0; dll <= '0; dlm <= '0;
      fifo_en <= 1'b0; rx_trig <= '0;
      oe <= 1'b0; pe_s <= 1'b0; fe_s <= 1'b0; bi_s <= 1'b0; err_cnt <= '0;
      ms_prev <= MS_NO_MODEM; ms_delta <= '0;
      to_cnt <= '0; timeout <= 1'b0;
      thre_ip <= 1'b0; tx_empty_q <= 1'b1;
    end else begin
      // register writes
      if (wr) begin
        case (ra)
          A_RBR: if (dlab) dll <= pwdata[7:0];
          A_IER: if (dlab) dlm <= pwdata[7:0]; else ier <= pwdata[3:0];
          A_IIR: begin fifo_en <= pwdata[0]; rx_trig <= pwdata[7:6]; end
          A_LCR: lcr <= pwdata[7:0];
          A_MCR: mcr <= pwdata[4:0];
          A_SCR: scr <= pwdata[7:0];
          default: ;
        endcase
      end
      // line status: set by the receiver, cleared by an LSR read (set wins)
      if (rd && ra == A_LSR) begin oe <= 1'b0; pe_s <= 1'b0; fe_s <= 1'b0; bi_s <= 1'b0; end
      if (rx_valid) begin
        if (rx_full) oe <= 1'b1;
        if (rx_pe) pe_s <= 1'b1;
        if (rx_fe) fe_s <= 1'b1;
        if (rx_bi) bi_s <= 1'b1;
      end
      if (rx_flush) err_cnt <= '0;
      else err_cnt <= err_cnt + CW'(rx_push && rx_has_err) - CW'(rx_pop && !rx_empty && head_has_err);
      // modem status deltas (TERI: trailing edge of RI)
      ms_prev <= ms_now;
      if (rd && ra == A_MSR) ms_delta <= '0;
      else ms_delta <= ms_delta | {ms_now[3] ^ ms_prev[3], ms_prev[2] && !ms_now[2],
                                   ms_now[1] ^ ms_prev[1], ms_now[0] ^ ms_prev[0]};
      // character timeout (FIFO mode only)
      if (rx_empty || rx_push || rbr_rd || !fifo_en) begin
        to_cnt <= '0; timeout <= 1'b0;
      end else if (tick16 && !timeout) begin
        to_cnt <= to_cnt + TOW'(1);
`ifndef MUTANT_UART_NO_TIMEOUT
        if (to_cnt + TOW'(1) >= to_limit) timeout <= 1'b1;
`endif
      end
      // THRE interrupt: set when the transmitter holding register / FIFO becomes empty or when
      // ETBEI is enabled while it is empty; cleared by a THR write or an IIR read that shows it
      tx_empty_q <= tx_empty;
      if (thr_wr || (rd && ra == A_IIR && iid == IIR_THRE)) thre_ip <= 1'b0;
      else if ((tx_empty && !tx_empty_q) ||
               (wr && !dlab && ra == A_IER && pwdata[1] && !ier[1] && tx_empty))
        thre_ip <= 1'b1;
    end
  end
endmodule
`default_nettype wire
