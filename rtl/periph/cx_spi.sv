// cx_spi.sv: SPI host with the SiFive SPI register map ("sifive,spi0"), APB slave.
// Map source: SiFive FU540-C000 Manual v1p4, ch. 19 "Serial Peripheral Interface" (table 87)
// and Linux drivers/spi/spi-sifive.c:
//   0x00 sckdiv  0x04 sckmode  0x10 csid  0x14 csdef  0x18 csmode  0x28 delay0  0x2C delay1
//   0x40 fmt     0x48 txdata   0x4C rxdata 0x50 txmark 0x54 rxmark 0x60 fctrl  0x64 ffmt
//   0x70 ie      0x74 ip
// f_sck = f_clk / (2 * (sckdiv + 1)). csmode AUTO (0) frames CS per character, HOLD (2) keeps it
// asserted after the first frame until csmode, csid or csdef changes, OFF (3) leaves the pins at
// csdef. Delays are in SCK periods. Only the single-lane protocol is implemented: fmt.proto
// reads 0 and ignores writes (dual/quad are optional, ADR 0007). fctrl stores its enable bit,
// there is no memory-mapped flash mode; ffmt reads 0. FIFOs are SPI_FIFO_DEPTH entries.
// csdef has NCS writable bits (spi-sifive counts chip selects by writing all ones to csdef).
// rxdata reads are side-effecting (pop). MISO is sampled on the SCK edge without a
// synchroniser: it is a source-synchronous input timed against SCK.
`default_nettype none
module cx_spi
  import cx_periph_pkg::*;
#(
  parameter int NCS   = 1,
  parameter int DEPTH = SPI_FIFO_DEPTH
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
  output logic               sck,
  output logic               mosi,
  input  logic               miso,
  output logic [NCS-1:0]     cs_n,
  output logic               irq
);
  localparam logic [PAGE_AW-1:0] A_SCKDIV = 12'h00, A_SCKMODE = 12'h04, A_CSID = 12'h10,
    A_CSDEF = 12'h14, A_CSMODE = 12'h18, A_DELAY0 = 12'h28, A_DELAY1 = 12'h2C, A_FMT = 12'h40,
    A_TXDATA = 12'h48, A_RXDATA = 12'h4C, A_TXMARK = 12'h50, A_RXMARK = 12'h54, A_FCTRL = 12'h60,
    A_FFMT = 12'h64, A_IE = 12'h70, A_IP = 12'h74;
  localparam logic [1:0] CSMODE_AUTO = 2'd0, CSMODE_HOLD = 2'd2, CSMODE_OFF = 2'd3;
  localparam int DIVW = 12, DLYW = 8, LENW = 4, MARKW = 3, FRAMEW = 8;
  localparam int CSIDW = (NCS > 1) ? $clog2(NCS) : 1;
  localparam int CW = $clog2(DEPTH + 1);
  localparam logic [DIVW-1:0] SCKDIV_RST = 12'd3;
  localparam logic [DLYW-1:0] DLY_ONE = 8'd1;
  localparam logic [LENW-1:0] LEN_RST = 4'd8;

  // ---- registers
  logic [DIVW-1:0]  sckdiv;
  logic             pha, pol, endian, dir, fctrl_en;
  logic [CSIDW-1:0] csid;
  logic [NCS-1:0]   csdef;
  logic [1:0]       csmode;
  logic [DLYW-1:0]  cssck, sckcs, intercs, interxfr;
  logic [LENW-1:0]  len;
  logic [MARKW-1:0] txmark, rxmark;
  logic [1:0]       ie, ip;

  logic wr, rd;
  assign wr = psel && penable && pwrite;
  assign rd = psel && penable && !pwrite;
  assign pready  = 1'b1;
  assign pslverr = 1'b0;

  // ---- FIFOs
  logic [CW-1:0]     tx_cnt, rx_cnt;
  logic              tx_push, tx_pop, tx_empty, tx_full, rx_push, rx_pop, rx_empty, rx_full;
  logic [FRAMEW-1:0] tx_head, rx_head, rx_sh;
  assign tx_push = wr && paddr == A_TXDATA && pstrb[0];
  assign rx_pop  = rd && paddr == A_RXDATA;
  cx_fifo #(.W(FRAMEW), .DEPTH(DEPTH)) u_txf (
    .clk(clk), .rst_n(rst_n), .flush(1'b0), .limit(CW'(DEPTH)), .push(tx_push),
    .din(pwdata[FRAMEW-1:0]), .pop(tx_pop), .head(tx_head), .count(tx_cnt), .empty(tx_empty),
    .full(tx_full));
  cx_fifo #(.W(FRAMEW), .DEPTH(DEPTH)) u_rxf (
    .clk(clk), .rst_n(rst_n), .flush(1'b0), .limit(CW'(DEPTH)), .push(rx_push), .din(rx_sh),
    .pop(rx_pop), .head(rx_head), .count(rx_cnt), .empty(rx_empty), .full(rx_full));

`ifdef MUTANT_SPI_RXWM_GE
  assign ip  = {rx_cnt >= CW'(rxmark), tx_cnt < CW'(txmark)};   // mutant: off-by-one watermark
`else
  assign ip  = {rx_cnt > CW'(rxmark), tx_cnt < CW'(txmark)};
`endif
  assign irq = |(ie & ip);

  // ---- read mux
  always_comb begin
    prdata = '0;
    case (paddr)
      A_SCKDIV:  prdata = RW'(sckdiv);
      A_SCKMODE: prdata = RW'({pol, pha});
      A_CSID:    prdata = RW'(csid);
      A_CSDEF:   prdata = RW'(csdef);
      A_CSMODE:  prdata = RW'(csmode);
      A_DELAY0:  prdata = {8'd0, sckcs, 8'd0, cssck};
      A_DELAY1:  prdata = {8'd0, interxfr, 8'd0, intercs};
      A_FMT:     prdata = {12'd0, len, 12'd0, dir, endian, 2'b00};
      A_TXDATA:  prdata = {tx_full, 31'd0};
      A_RXDATA:  prdata = {rx_empty, 23'd0, rx_empty ? 8'd0 : rx_head};
      A_TXMARK:  prdata = RW'(txmark);
      A_RXMARK:  prdata = RW'(rxmark);
      A_FCTRL:   prdata = RW'(fctrl_en);
      A_FFMT:    prdata = '0;
      A_IE:      prdata = RW'(ie);
      A_IP:      prdata = RW'(ip);
      default:   prdata = '0;
    endcase
  end

  // ---- frame engine
  typedef enum logic [2:0] { IDLE, CSSCK, XFER, SCKCS, INTERCS, INTERXFR } st_e;
  st_e st;
  logic [DIVW-1:0]   hcnt;
  logic              htick;
  logic [DLYW:0]     dcnt;                   // half periods waited in a delay state
  logic [LENW+1:0]   edge_n;                 // SCK edges done in this frame
  logic [FRAMEW-1:0] tx_sh;
  logic [LENW-1:0]   f_len;
  logic              f_dir, f_endian, sck_t, cs_active, cs_change;
  logic [LENW-1:0]   k;

  assign htick = (hcnt == sckdiv);
  assign k     = LENW'(edge_n >> 1);
  assign sck   = pol ^ sck_t;

  function automatic logic [2:0] bit_idx(logic [LENW-1:0] kk, logic [LENW-1:0] ln, logic e);
    return e ? 3'(kk) : 3'(ln - 4'd1 - kk);   // endian 1 = LSB first
  endfunction

  // A frame is loaded (TX FIFO popped) straight from IDLE when CS needs no setup delay, or at
  // the end of the CS-to-SCK / inter-frame delay.
  logic            can_start, fast_start, dly_done, load;
  logic [DLYW:0]   dly_target;
  always_comb begin
    case (st)
      CSSCK:    dly_target = {cssck, 1'b0};
      INTERXFR: dly_target = {interxfr, 1'b0};
      SCKCS:    dly_target = {sckcs, 1'b0};
      default:  dly_target = {intercs, 1'b0};
    endcase
  end
  assign can_start  = !tx_empty && !(rx_full && !dir);
  assign fast_start = (st == IDLE) && can_start &&
                      ((csmode == CSMODE_OFF) ||
                       (cs_active && !cs_change && csmode == CSMODE_HOLD && interxfr == '0));
  assign dly_done   = (dcnt >= dly_target);
  assign load       = fast_start || ((st == CSSCK || st == INTERXFR) && dly_done);
  assign tx_pop     = load;
  logic unused_ok;                          // unimplemented register bits
  assign unused_ok = ^{pwdata[31:24], pwdata[15:12], pstrb[3:1]};

  for (genvar c = 0; c < NCS; c++) begin : g_cs
    assign cs_n[c] = (cs_active && csmode != CSMODE_OFF && csid == CSIDW'(c)) ? !csdef[c] : csdef[c];
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sckdiv <= SCKDIV_RST; pha <= 1'b0; pol <= 1'b0; csid <= '0; csdef <= '1;
      csmode <= CSMODE_AUTO; cssck <= DLY_ONE; sckcs <= DLY_ONE; intercs <= DLY_ONE;
      interxfr <= '0; len <= LEN_RST; endian <= 1'b0; dir <= 1'b0; txmark <= '0; rxmark <= '0;
      fctrl_en <= 1'b0; ie <= '0;
    end else if (wr) begin
      case (paddr)
        A_SCKDIV:  sckdiv <= pwdata[DIVW-1:0];
        A_SCKMODE: {pol, pha} <= pwdata[1:0];
        A_CSID:    csid <= pwdata[CSIDW-1:0];
        A_CSDEF:   csdef <= pwdata[NCS-1:0];
        A_CSMODE:  csmode <= pwdata[1:0];
        A_DELAY0:  begin cssck <= pwdata[7:0]; sckcs <= pwdata[23:16]; end
        A_DELAY1:  begin intercs <= pwdata[7:0]; interxfr <= pwdata[23:16]; end
        A_FMT:     begin endian <= pwdata[2]; dir <= pwdata[3];
                         len <= (pwdata[19:16] > LEN_RST) ? LEN_RST : pwdata[19:16]; end
        A_TXMARK:  txmark <= pwdata[MARKW-1:0];
        A_RXMARK:  rxmark <= pwdata[MARKW-1:0];
        A_FCTRL:   fctrl_en <= pwdata[0];
        A_IE:      ie <= pwdata[1:0];
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= IDLE; hcnt <= '0; dcnt <= '0; edge_n <= '0; tx_sh <= '0; rx_sh <= '0;
      f_len <= LEN_RST; f_dir <= 1'b0; f_endian <= 1'b0; sck_t <= 1'b0; mosi <= 1'b0;
      cs_active <= 1'b0; cs_change <= 1'b0; rx_push <= 1'b0;
    end else begin
      rx_push <= 1'b0;
      hcnt <= (st == IDLE || htick) ? '0 : hcnt + DIVW'(1);
      if (wr && (paddr == A_CSID || paddr == A_CSDEF)) cs_change <= 1'b1;
      if (load) begin
        tx_sh <= tx_head; f_len <= len; f_dir <= dir; f_endian <= endian;
        edge_n <= '0; rx_sh <= '0; dcnt <= '0;
        if (!pha) mosi <= tx_head[bit_idx('0, len, endian)];   // CPHA 0: first bit before SCK
      end
      case (st)
        IDLE: begin
          dcnt <= '0;
          if (load) st <= XFER;
          else if (cs_active && (cs_change || csmode != CSMODE_HOLD)) st <= SCKCS;
          else if (can_start && csmode != CSMODE_OFF) begin
            if (!cs_active) begin cs_active <= 1'b1; cs_change <= 1'b0; st <= CSSCK; end
            else st <= INTERXFR;
          end
        end
        CSSCK, INTERXFR, SCKCS, INTERCS: begin
          if (!dly_done) begin
            if (htick) dcnt <= dcnt + (DLYW+1)'(1);
          end else begin
            dcnt <= '0;
            case (st)
              CSSCK, INTERXFR: st <= XFER;
              SCKCS:   begin cs_active <= 1'b0; cs_change <= 1'b0; st <= INTERCS; end
              default: st <= IDLE;
            endcase
          end
        end
        XFER: if (htick) begin
          sck_t  <= !sck_t;
          edge_n <= edge_n + (LENW+2)'(1);
          if (!edge_n[0]) begin                                   // leading edge
            if (pha) mosi <= tx_sh[bit_idx(k, f_len, f_endian)];
            else     rx_sh[bit_idx(k, f_len, f_endian)] <= miso;
          end else begin                                          // trailing edge
            if (pha) rx_sh[bit_idx(k, f_len, f_endian)] <= miso;
            else if (k + 4'd1 < f_len) mosi <= tx_sh[bit_idx(k + 4'd1, f_len, f_endian)];
            if (k + 4'd1 == f_len) begin
              rx_push <= !f_dir;
              st <= (csmode == CSMODE_AUTO && cs_active) ? SCKCS : IDLE;
            end
          end
        end
        default: st <= IDLE;
      endcase
    end
  end
endmodule
`default_nettype wire
