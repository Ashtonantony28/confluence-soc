// cx_gpio.sv: GPIO with the SiFive GPIO register map (APB slave), N <= 32 pins.
// Map source: SiFive FU540-C000 Manual v1p4, ch. 17 "General Purpose Input/Output Controller"
// (table 72) and Linux drivers/gpio/gpio-sifive.c:
//   0x00 input_val  0x04 input_en  0x08 output_en 0x0C output_val 0x10 pue   0x14 ds
//   0x18 rise_ie    0x1C rise_ip   0x20 fall_ie   0x24 fall_ip    0x28 high_ie 0x2C high_ip
//   0x30 low_ie     0x34 low_ip    0x38 iof_en    0x3C iof_sel    0x40 out_xor
// *_ip bits latch the event whatever *_ie says and are cleared by writing 1. Interrupt line p is
// (rise|fall|high|low)_ip[p] & _ie[p]. gpio-sifive takes one interrupt per pin, so each pin has
// its own line (ADR 0007 gives pins 1..15 PLIC sources 14..28). There are no IOFs: iof_en and
// iof_sel read 0. pue and ds are stored and exported for the pad ring. Inputs pass a two-flop
// synchroniser; input_val reads 0 for pins whose input_en is 0.
`default_nettype none
module cx_gpio
  import cx_periph_pkg::*;
#(
  parameter int N = GPIO_N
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
  input  logic [N-1:0]       gpio_i,
  output logic [N-1:0]       gpio_o,
  output logic [N-1:0]       gpio_oe,
  output logic [N-1:0]       gpio_pue,
  output logic [N-1:0]       gpio_ds,
  output logic [N-1:0]       irq
);
  localparam logic [PAGE_AW-1:0] A_IN_VAL = 12'h00, A_IN_EN = 12'h04, A_OUT_EN = 12'h08,
    A_OUT_VAL = 12'h0C, A_PUE = 12'h10, A_DS = 12'h14, A_RISE_IE = 12'h18, A_RISE_IP = 12'h1C,
    A_FALL_IE = 12'h20, A_FALL_IP = 12'h24, A_HIGH_IE = 12'h28, A_HIGH_IP = 12'h2C,
    A_LOW_IE = 12'h30, A_LOW_IP = 12'h34, A_IOF_EN = 12'h38, A_IOF_SEL = 12'h3C, A_OUT_XOR = 12'h40;

  logic [N-1:0] in_en, out_en, out_val, pue, ds, out_xor;
  logic [N-1:0] rise_ie, rise_ip, fall_ie, fall_ip, high_ie, high_ip, low_ie, low_ip;
  logic [N-1:0] meta, sync, prev, in_val;
  logic [N-1:0] wmask;
  logic         wr;

  assign pready  = 1'b1;
  assign pslverr = 1'b0;
  assign wr      = psel && penable && pwrite;
  for (genvar b = 0; b < N; b++) begin : g_mask
    assign wmask[b] = pstrb[b / 8];
  end

  assign in_val   = sync & in_en;
  assign gpio_o   = out_val ^ out_xor;
  assign gpio_oe  = out_en;
  assign gpio_pue = pue;
  assign gpio_ds  = ds;
  assign irq      = (rise_ip & rise_ie) | (fall_ip & fall_ie) | (high_ip & high_ie) | (low_ip & low_ie);

  always_comb begin
    prdata = '0;
    case (paddr)
      A_IN_VAL:  prdata = RW'(in_val);
      A_IN_EN:   prdata = RW'(in_en);
      A_OUT_EN:  prdata = RW'(out_en);
      A_OUT_VAL: prdata = RW'(out_val);
      A_PUE:     prdata = RW'(pue);
      A_DS:      prdata = RW'(ds);
      A_RISE_IE: prdata = RW'(rise_ie);
      A_RISE_IP: prdata = RW'(rise_ip);
      A_FALL_IE: prdata = RW'(fall_ie);
      A_FALL_IP: prdata = RW'(fall_ip);
      A_HIGH_IE: prdata = RW'(high_ie);
      A_HIGH_IP: prdata = RW'(high_ip);
      A_LOW_IE:  prdata = RW'(low_ie);
      A_LOW_IP:  prdata = RW'(low_ip);
      A_IOF_EN, A_IOF_SEL: prdata = '0;
      A_OUT_XOR: prdata = RW'(out_xor);
      default:   prdata = '0;
    endcase
  end

  function automatic logic [N-1:0] upd(logic [N-1:0] old, logic [N-1:0] nw, logic [N-1:0] m);
    return (old & ~m) | (nw & m);
  endfunction

  logic [N-1:0] wd;
  assign wd = pwdata[N-1:0];
  logic unused_ok;                       // lanes above pin N-1 are not implemented
  assign unused_ok = ^{pwdata, pstrb};

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      in_en <= '0; out_en <= '0; out_val <= '0; pue <= '0; ds <= '0; out_xor <= '0;
      rise_ie <= '0; rise_ip <= '0; fall_ie <= '0; fall_ip <= '0;
      high_ie <= '0; high_ip <= '0; low_ie <= '0; low_ip <= '0;
      meta <= '0; sync <= '0; prev <= '0;
    end else begin
      meta <= gpio_i; sync <= meta; prev <= in_val;
      // events set the pending bits; a W1C in the same cycle loses to a new event
      rise_ip <= (rise_ip & ~((wr && paddr == A_RISE_IP) ? (wd & wmask) : '0)) | (in_val & ~prev);
      fall_ip <= (fall_ip & ~((wr && paddr == A_FALL_IP) ? (wd & wmask) : '0)) | (~in_val & prev);
      high_ip <= (high_ip & ~((wr && paddr == A_HIGH_IP) ? (wd & wmask) : '0)) | in_val;
      low_ip  <= (low_ip  & ~((wr && paddr == A_LOW_IP)  ? (wd & wmask) : '0)) | (~in_val & in_en);
      if (wr) begin
        case (paddr)
          A_IN_EN:   in_en   <= upd(in_en, wd, wmask);
          A_OUT_EN:  out_en  <= upd(out_en, wd, wmask);
          A_OUT_VAL: out_val <= upd(out_val, wd, wmask);
          A_PUE:     pue     <= upd(pue, wd, wmask);
          A_DS:      ds      <= upd(ds, wd, wmask);
          A_RISE_IE: rise_ie <= upd(rise_ie, wd, wmask);
          A_FALL_IE: fall_ie <= upd(fall_ie, wd, wmask);
          A_HIGH_IE: high_ie <= upd(high_ie, wd, wmask);
          A_LOW_IE:  low_ie  <= upd(low_ie, wd, wmask);
          A_OUT_XOR: out_xor <= upd(out_xor, wd, wmask);
          default: ;
        endcase
      end
    end
  end
endmodule
`default_nettype wire
