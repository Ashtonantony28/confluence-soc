// prism_div.sv: iterative (restoring, one quotient bit per cycle) divider for one lane:
// DIVU, REMU, DIVS, REMS and the Q16.16 QDIV of Prism ISA v1, bit-exact with prism/alu.py.
// Magnitudes are divided unsigned and the signs fixed afterwards (truncating division).
// Divide by zero and INT_MIN / -1 finish in one cycle with the ISA's defined results.
// 32-bit ops take 32 iterations, QDIV (dividend |a| << 16) takes 48: CPI in docs/computer/GPU.md.
`default_nettype none
module prism_div
  import prism_isa_pkg::*;
  import prism_pkg::*;
(
  input  logic              clk,
  input  logic              rst_n,
  input  logic              start,
  input  logic [OP_W-1:0]   op,
  input  logic [WORD_W-1:0] a,
  input  logic [WORD_W-1:0] b,
  output logic              done,     // level: result valid (until the next start)
  output logic [WORD_W-1:0] y
);
  localparam int QFRAC = 16;
  localparam int DW    = WORD_W + QFRAC;                 // dividend width (QDIV)
  localparam int CNT_W = $clog2(DW + 1);
  localparam logic [WORD_W-1:0] INT_MIN = {1'b1, {(WORD_W-1){1'b0}}};
  localparam logic [WORD_W-1:0] INT_MAX = {1'b0, {(WORD_W-1){1'b1}}};

  logic [CNT_W-1:0]  cnt;
  logic [DW-1:0]     dvd;          // dividend, shifted out MSB first
  logic [DW-1:0]     quo;
  logic [WORD_W-1:0] rem;          // partial remainder (< divisor)
  logic [WORD_W-1:0] dvs;
  logic [OP_W-1:0]   op_q;
  logic              neg_q, neg_r;  // quotient / remainder negative

  logic              sa, sb, signed_op, is_q;
  logic [WORD_W-1:0] ma, mb;
  assign is_q      = (op == OP_QDIV);
  assign signed_op = (op == OP_DIVS) || (op == OP_REMS) || is_q;
  assign sa        = signed_op && a[WORD_W-1];
  assign sb        = signed_op && b[WORD_W-1];
  assign ma        = sa ? -a : a;
  assign mb        = sb ? -b : b;

  logic [WORD_W:0] rem_sh;
  logic            ge;
  assign rem_sh = {rem[WORD_W-1:0], dvd[DW-1]};
  assign ge     = rem_sh >= {1'b0, dvs};

  // final result from quotient / remainder magnitudes
  logic [DW-1:0]     qmag;
  logic [WORD_W-1:0] rmag;
  logic [WORD_W-1:0] res;
  assign qmag = quo;
  assign rmag = rem;
  always_comb begin
    unique case (op_q)
      OP_DIVU: res = qmag[WORD_W-1:0];
      OP_REMU: res = rmag;
      OP_DIVS: res = neg_q ? -qmag[WORD_W-1:0] : qmag[WORD_W-1:0];
      OP_REMS: res = neg_r ? -rmag : rmag;
      OP_QDIV: begin
        if (neg_q) res = (qmag > DW'({1'b0, INT_MIN})) ? INT_MIN : -qmag[WORD_W-1:0];
        else       res = (qmag > DW'(INT_MAX)) ? INT_MAX : qmag[WORD_W-1:0];
      end
      default:   res = '0;
    endcase
  end

  typedef enum logic [1:0] {D_IDLE, D_RUN, D_FIX, D_DONE} dstate_e;
  dstate_e st;

  assign done = (st == D_DONE);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= D_IDLE; cnt <= '0; dvd <= '0; quo <= '0; rem <= '0; dvs <= '0; op_q <= '0;
      neg_q <= 1'b0; neg_r <= 1'b0; y <= '0;
    end else if (start) begin
      op_q <= op;
      if (b == '0) begin
        st <= D_DONE;
        unique case (op)
          OP_DIVU, OP_DIVS: y <= '0;
          OP_QDIV:          y <= a[WORD_W-1] ? INT_MIN : INT_MAX;
          default:          y <= a;                      // REMU / REMS by zero give rs
        endcase
      end else begin
        st    <= D_RUN;
        cnt   <= is_q ? CNT_W'(DW) : CNT_W'(WORD_W);
        dvd   <= {ma, {QFRAC{1'b0}}};   // 32-bit ops consume only the top 32 bits
        quo   <= '0;
        rem   <= '0;
        dvs   <= mb;
        neg_q <= sa ^ sb;
        neg_r <= sa;
      end
    end else begin
      unique case (st)
        D_RUN: begin
          dvd <= dvd << 1;
          quo <= {quo[DW-2:0], ge};
          rem <= ge ? WORD_W'(rem_sh - {1'b0, dvs}) : rem_sh[WORD_W-1:0];
          cnt <= cnt - 1'b1;
          if (cnt == CNT_W'(1)) st <= D_FIX;
        end
        D_FIX: begin
          y  <= res;
          st <= D_DONE;
        end
        default: ;
      endcase
    end
  end
endmodule
`default_nettype wire
