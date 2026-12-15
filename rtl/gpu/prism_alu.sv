// prism_alu.sv: one lane of the Prism integer ALU, single cycle (prism/alu.py alu() of the pinned
// golden model is the definition, bit for bit). Everything except the divide family (prism_div):
// add/sub, the 33x33 multiplier shared by MUL / MULHS / MULHU / QMUL / MAD, logic, shifts (counts >= 32
// give 0, or the sign for SRA), signed/unsigned min/max/compare, SEL, LUI and S2R (pass-through of
// the special-register value the core puts on `a`). Grown from tiny-gpu-extended's alu.sv (ADR 0009).
`default_nettype none
module prism_alu
  import prism_isa_pkg::*;
  import prism_pkg::*;
(
  input  logic [OP_W-1:0]   op,
  input  logic [WORD_W-1:0] a,     // rs (or the special register for S2R)
  input  logic [WORD_W-1:0] b,     // rt or the extended immediate
  input  logic [WORD_W-1:0] c,     // ru (SEL, MAD)
  output logic [WORD_W-1:0] y
);
  localparam int MW = WORD_W + 1;                 // 33-bit signed operands cover both signednesses
  localparam int PW = 2 * MW;                     // 66-bit product
  localparam int SH_W = $clog2(WORD_W);
  localparam int QFRAC = 16;                      // Q16.16

  logic signed [MW-1:0] ma, mb;
  logic signed [PW-1:0] prod;
  logic                 sh_big;
  logic [SH_W-1:0]      sh;
  logic                 lt_s, lt_u;

  always_comb begin
    if (op == OP_MULHU) begin
      ma = {1'b0, a};
      mb = {1'b0, b};
    end else begin
      ma = {a[WORD_W-1], a};
      mb = {b[WORD_W-1], b};
    end
  end
  assign prod   = ma * mb;
  assign sh_big = |b[WORD_W-1:SH_W];
  assign sh     = b[SH_W-1:0];
  assign lt_s   = $signed(a) < $signed(b);
  assign lt_u   = a < b;

  always_comb begin
    unique case (op)
      OP_ADD, OP_ADDI:   y = a + b;
      OP_SUB:            y = a - b;
      OP_MUL:            y = prod[WORD_W-1:0];
      OP_MULHS, OP_MULHU: y = prod[2*WORD_W-1:WORD_W];
      OP_QMUL:           y = prod[QFRAC +: WORD_W];          // floor((a*b) / 2^16): arithmetic shift
      OP_MAD:            y = prod[WORD_W-1:0] + c;
      OP_AND, OP_ANDI:   y = a & b;
      OP_OR,  OP_ORI:    y = a | b;
      OP_XOR, OP_XORI:   y = a ^ b;
      OP_SHL, OP_SHLI:   y = sh_big ? '0 : a << sh;
      OP_SHR, OP_SHRI:   y = sh_big ? '0 : a >> sh;
      OP_SRA, OP_SRAI:   y = sh_big ? {WORD_W{a[WORD_W-1]}} : WORD_W'($signed(a) >>> sh);
      OP_MIN:            y = lt_s ? a : b;
      OP_MAX:            y = lt_s ? b : a;
      OP_MINU:           y = lt_u ? a : b;
      OP_MAXU:           y = lt_u ? b : a;
      OP_SLT, OP_SLTI:   y = WORD_W'(lt_s);
      OP_SLTU, OP_SLTIU: y = WORD_W'(lt_u);
      OP_SEQ:            y = WORD_W'(a == b);
      OP_SNE:            y = WORD_W'(a != b);
      OP_SEL:            y = (c != '0) ? a : b;
      OP_LUI:            y = {b[IMM_W-1:0], {(WORD_W-IMM_W){1'b0}}};
      OP_S2R:            y = a;
      default:           y = '0;
    endcase
  end

  logic unused_prod;
  assign unused_prod = ^{prod[PW-1:2*WORD_W]};
endmodule
`default_nettype wire
