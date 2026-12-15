// cx_i2s.sv: CX-1 I2S audio out at 0x1008_0000 (APB), Ferrite SPEC v0.4 sec. 6.4, ADR 0010.
// Registers from regs/cx_i2s_regs.rdl. A 256-entry FIFO of {right[15:0], left[15:0]} feeds a
// Philips-format I2S master: 64 BCLKs per frame (two 32-bit slots), LRCLK low = left, the
// sample MSB one BCLK after each LRCLK edge, data changing on the BCLK falling edge (the DAC
// samples on the rising edge). BCLK = clk / (2 (DIV + 1)). A frame that starts with an empty
// FIFO plays zeros and sets STATUS.underrun. irq = CTRL.irq_en && FIFO below half full.
`default_nettype none
module cx_i2s
  import cx_periph_pkg::*;
(
  input  logic               clk,
  input  logic               rst_n,
  input  logic               psel,
  input  logic               penable,
  input  logic               pwrite,
  input  logic [2:0]         pprot,
  input  logic [PAGE_AW-1:0] paddr,
  input  logic [RW-1:0]      pwdata,
  input  logic [RW/8-1:0]    pstrb,
  output logic               pready,
  output logic [RW-1:0]      prdata,
  output logic               pslverr,
  output logic               i2s_bclk,
  output logic               i2s_lrclk,
  output logic               i2s_sd,
  output logic               irq
);
  localparam int FW      = 2 * I2S_SAMPLE_BITS;               // FIFO word
  localparam int CW      = $clog2(I2S_FIFO_DEPTH + 1);
  localparam int FRAME   = 2 * I2S_SLOT_BITS;                 // BCLKs per frame
  localparam int BW      = $clog2(FRAME);
  localparam int SW      = $clog2(I2S_SLOT_BITS);

  cx_i2s_regs_pkg::cx_i2s_regs__in_t  hwif_in;
  cx_i2s_regs_pkg::cx_i2s_regs__out_t hwif_out;

  cx_i2s_regs u_regs (
    .clk(clk), .rst_n(rst_n),
    .s_apb_psel(psel), .s_apb_penable(penable), .s_apb_pwrite(pwrite), .s_apb_pprot(pprot),
    .s_apb_paddr(paddr), .s_apb_pwdata(pwdata), .s_apb_pstrb(pstrb), .s_apb_pready(pready),
    .s_apb_prdata(prdata), .s_apb_pslverr(pslverr),
    .hwif_in(hwif_in), .hwif_out(hwif_out));

  // ---- FIFO: swmod pulses in the write cycle, the stored value is valid one cycle later
  logic          push_q, pop, empty, full;
  logic [FW-1:0] head;
  logic [CW-1:0] count;
  logic          enable;
  assign enable = hwif_out.CTRL.enable.value;

  always_ff @(posedge clk) begin
    if (!rst_n) push_q <= 1'b0;
    else        push_q <= hwif_out.FIFO.sample.swmod;
  end

  cx_fifo #(.W(FW), .DEPTH(I2S_FIFO_DEPTH)) u_fifo (
    .clk(clk), .rst_n(rst_n), .flush(hwif_out.CTRL.flush.value), .limit(CW'(I2S_FIFO_DEPTH)),
    .push(push_q), .din(hwif_out.FIFO.sample.value), .pop(pop), .head(head), .count(count),
    .empty(empty), .full(full));

  assign hwif_in.STATUS.full.next       = full;
  assign hwif_in.STATUS.below_half.next = (count < CW'(I2S_FIFO_DEPTH / 2));
  assign hwif_in.STATUS.empty.next      = empty;
  assign hwif_in.STATUS.fill.next       = 9'(count);
  assign irq = hwif_out.CTRL.irq_en.value && (count < CW'(I2S_FIFO_DEPTH / 2));

  // ---- serialiser
  logic [I2S_DIV_W-1:0] divcnt;
  logic [BW-1:0]        bitn;          // bit position in the frame, advances on BCLK fall
  logic [FW-1:0]        frame;         // {right, left} being played
  logic                 bclk_fall, underrun;
  assign bclk_fall = enable && i2s_bclk && (divcnt == hwif_out.CLK_DIV.div.value);
  // pop at the BCLK fall that starts a new frame (bitn wraps to 0)
  assign pop      = bclk_fall && (bitn == BW'(FRAME - 1)) && !empty;
  assign underrun = bclk_fall && (bitn == BW'(FRAME - 1)) && empty;
  assign hwif_in.STATUS.underrun.hwset = underrun;

  // slot bit b (0..31) of channel c: b = 1..16 carry sample bit 16 - b, MSB first
  logic [SW-1:0] nb_slot;
  logic          nb_ch;
  logic [BW-1:0] nbit;
  logic [FW-1:0] nframe;
  always_comb begin
    nbit    = bitn + 1'b1;
    nframe  = (bitn == BW'(FRAME - 1)) ? (pop ? head : '0) : frame;
    nb_slot = nbit[SW-1:0];
    nb_ch   = nbit[BW-1];
  end

  function automatic logic slot_bit(input logic [FW-1:0] f, input logic ch, input logic [SW-1:0] b);
    logic [I2S_SAMPLE_BITS-1:0] s;
    s = ch ? f[FW-1:I2S_SAMPLE_BITS] : f[I2S_SAMPLE_BITS-1:0];
    if (b >= SW'(1) && b <= SW'(I2S_SAMPLE_BITS))
      return s[I2S_SAMPLE_BITS - 32'(b)];
    return 1'b0;
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n || !enable) begin
      divcnt <= '0; i2s_bclk <= 1'b0; i2s_lrclk <= 1'b0; i2s_sd <= 1'b0;
      bitn <= BW'(FRAME - 1); frame <= '0;
    end else if (divcnt == hwif_out.CLK_DIV.div.value) begin
      divcnt   <= '0;
      i2s_bclk <= !i2s_bclk;
      if (i2s_bclk) begin            // falling edge: next bit
        bitn      <= nbit;
        frame     <= nframe;
        i2s_lrclk <= nb_ch;
        i2s_sd    <= slot_bit(nframe, nb_ch, nb_slot);
      end
    end else begin
      divcnt <= divcnt + 1'b1;
    end
  end
endmodule
`default_nettype wire
