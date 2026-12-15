// cx_i2c.sv: I2C master with the OpenCores I2C register map ("opencores,i2c-ocores"), APB slave.
// Map source: R. Herveille, "I2C-Master Core Specification" rev 0.9 (OpenCores i2c_specs.pdf),
// sec. 3, and Linux drivers/i2c/busses/i2c-ocores.c. Registers are 8 bits at a 4-byte stride:
// DT reg-shift = <2>, reg-io-width = <4> (byte accesses also work).
//   0x00 PRERlo  0x04 PRERhi  0x08 CTR (EN bit 7, IEN bit 6)
//   0x0C TXR (write) / RXR (read)
//   0x10 CR (write: STA 7, STO 6, RD 5, WR 4, ACK 3, IACK 0) / SR (read: RxACK 7, Busy 6,
//        AL 5, TIP 1, IF 0)
// Prescale = f_clk / (5 * f_SCL) - 1 (reset 0xFFFF). One CR write runs START?, then a WRITE
// byte with the slave's ACK sampled into RxACK or a READ byte answered with CR.ACK, then STOP?,
// and sets IF; IACK clears IF. AL aborts the command and sets IF. Busy follows START/STOP seen
// on the bus. Open-drain pins: scl_o/sda_o are tied 0 and *_oe = 1 pulls the line low.
`default_nettype none
module cx_i2c
  import cx_periph_pkg::*;
(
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
  input  logic               scl_i,
  output logic               scl_o,
  output logic               scl_oe,
  input  logic               sda_i,
  output logic               sda_o,
  output logic               sda_oe,
  output logic               irq
);
  localparam logic [PAGE_AW-1:0] A_PRERLO = 12'h00, A_PRERHI = 12'h04, A_CTR = 12'h08,
                                 A_TXR = 12'h0C, A_CR = 12'h10;
  localparam int CR_STA = 7, CR_STO = 6, CR_RD = 5, CR_WR = 4, CR_ACK = 3, CR_IACK = 0;
  localparam int CTR_EN = 7, CTR_IEN = 6;
  localparam logic [15:0] PRER_RST = 16'hFFFF;
  localparam int NBITS = 8;

  logic [15:0] prer;
  logic [7:0]  txr, rxr;
  logic        en, ien;
  logic        c_sto, c_rd, c_wr, c_ack;
  logic        rxack, busy_bus, al, tip, iflag;

  logic wr;
  assign wr      = psel && penable && pwrite && pstrb[0];
  assign pready  = 1'b1;
  assign pslverr = 1'b0;
  assign scl_o   = 1'b0;
  assign sda_o   = 1'b0;
  assign irq     = iflag && ien;
  logic unused_ok;                          // byte-wide registers
  assign unused_ok = ^{pwdata[RW-1:8], pstrb[RW/8-1:1]};

  always_comb begin
    case (paddr)
      A_PRERLO: prdata = RW'(prer[7:0]);
      A_PRERHI: prdata = RW'(prer[15:8]);
      A_CTR:    prdata = RW'({en, ien, 6'd0});
      A_TXR:    prdata = RW'(rxr);
      A_CR:     prdata = RW'({rxack, busy_bus, al, 3'd0, tip, iflag});
      default:  prdata = '0;
    endcase
  end

  // ---- line synchronisers and bus START/STOP detection
  logic [1:0] scl_s, sda_s;
  logic       scl_q, sda_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      scl_s <= '1; sda_s <= '1; scl_q <= 1'b1; sda_q <= 1'b1; busy_bus <= 1'b0;
    end else begin
      scl_s <= {scl_s[0], scl_i}; sda_s <= {sda_s[0], sda_i};
      scl_q <= scl_s[1]; sda_q <= sda_s[1];
      if (scl_s[1] && scl_q && sda_q && !sda_s[1]) busy_bus <= 1'b1;   // START
      if (scl_s[1] && scl_q && !sda_q && sda_s[1]) busy_bus <= 1'b0;   // STOP
    end
  end

  // ---- byte controller
  typedef enum logic [2:0] { IDLE, START, BITS, ACKB, STOP } st_e;
  st_e        st;
  logic       bc_valid, bc_done, bc_dout, bc_al;
  logic [1:0] bc_cmd;
  logic       bc_din;
  logic [3:0] nbit;
  logic [7:0] sh;
  logic       issued;                       // command handed to the bit controller

  cx_i2c_bit u_bit (
    .clk(clk), .rst_n(rst_n), .ena(en), .prescale(prer), .cmd_valid(bc_valid), .cmd(bc_cmd),
    .din(bc_din), .done(bc_done), .dout(bc_dout), .al(bc_al), .scl_i(scl_s[1]), .sda_i(sda_s[1]),
    .scl_oe(scl_oe), .sda_oe(sda_oe));

  always_comb begin
    bc_valid = (st != IDLE) && !issued;
    bc_din   = 1'b1;
    case (st)
      START:   bc_cmd = I2C_START;
      STOP:    bc_cmd = I2C_STOP;
      BITS:    begin bc_cmd = c_wr ? I2C_WRITE : I2C_READ; bc_din = sh[NBITS-1]; end
      ACKB:    begin bc_cmd = c_wr ? I2C_READ : I2C_WRITE; bc_din = c_ack; end
      default: bc_cmd = I2C_START;
    endcase
  end

  function automatic st_e after_start(logic w, logic r, logic s);
    return (w || r) ? BITS : (s ? STOP : IDLE);
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      prer <= PRER_RST; txr <= '0; rxr <= '0; en <= 1'b0; ien <= 1'b0;
      c_sto <= 1'b0; c_rd <= 1'b0; c_wr <= 1'b0; c_ack <= 1'b0;
      rxack <= 1'b0; al <= 1'b0; tip <= 1'b0; iflag <= 1'b0;
      st <= IDLE; nbit <= '0; sh <= '0; issued <= 1'b0;
    end else begin
      if (wr) begin
        case (paddr)
          A_PRERLO: prer[7:0]  <= pwdata[7:0];
          A_PRERHI: prer[15:8] <= pwdata[7:0];
          A_CTR:    begin en <= pwdata[CTR_EN]; ien <= pwdata[CTR_IEN]; end
          A_TXR:    txr <= pwdata[7:0];
          A_CR: begin
            if (pwdata[CR_IACK]) iflag <= 1'b0;
            if (en && st == IDLE && (pwdata[CR_STA] || pwdata[CR_STO] || pwdata[CR_RD] || pwdata[CR_WR])) begin
              c_sto <= pwdata[CR_STO]; c_rd <= pwdata[CR_RD];
              c_wr <= pwdata[CR_WR] && !pwdata[CR_RD]; c_ack <= pwdata[CR_ACK];
              tip <= 1'b1; al <= 1'b0; nbit <= '0; sh <= txr; issued <= 1'b0;
              st <= pwdata[CR_STA] ? START
                  : after_start(pwdata[CR_WR], pwdata[CR_RD], pwdata[CR_STO]);
            end
          end
          default: ;
        endcase
      end
      if (bc_valid) issued <= 1'b1;
      if (!en) begin
        st <= IDLE; tip <= 1'b0; issued <= 1'b0;
      end else if (bc_done) begin
        issued <= 1'b0;
        if (bc_al) begin
          al <= 1'b1; tip <= 1'b0; iflag <= 1'b1; st <= IDLE;
        end else begin
          case (st)
            START: st <= after_start(c_wr, c_rd, c_sto);
            BITS: begin
              sh <= {sh[NBITS-2:0], bc_dout};
              nbit <= nbit + 4'd1;
              if (nbit == 4'(NBITS - 1)) st <= ACKB;
            end
            ACKB: begin
              if (c_wr) rxack <= bc_dout;
              else rxr <= sh;
              st <= c_sto ? STOP : IDLE;
            end
            default: st <= IDLE;
          endcase
          if ((st == ACKB && !c_sto) || st == STOP || (st == START && !c_wr && !c_rd && !c_sto)) begin
            tip <= 1'b0; iflag <= 1'b1;
          end
        end
      end
    end
  end
endmodule
`default_nettype wire
