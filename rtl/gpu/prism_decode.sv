// prism_decode.sv: combinational decoder of one Prism ISA v1 instruction (docs/computer/gpu/ISA.md).
// Mirrors prism/isa.py decode() of the pinned golden model field for field: undefined opcodes,
// non-zero unused fields, bad shift amounts / special registers, registers >= NUM_REGS and ATOMADD
// without ATOMICS all decode to K_ILLEGAL (fault cause 3). Successor of tiny-gpu-extended's
// decoder.sv (16-bit ISA, credited in ADR 0009); the 6-bit opcode table is generated (prism_isa_pkg).
`default_nettype none
module prism_decode
  import prism_isa_pkg::*;
  import prism_pkg::*;
#(
  parameter int NUM_REGS = 32,
  parameter bit ATOMICS  = 1'b1
) (
  input  logic [WORD_W-1:0]    instr,
  output kind_e                kind,
  output logic [OP_W-1:0]      op,
  output logic [REG_IDX_W-1:0] rd,
  output logic [REG_IDX_W-1:0] rs,
  output logic [REG_IDX_W-1:0] rt,
  output logic [REG_IDX_W-1:0] ru,
  output logic [WORD_W-1:0]    imm,       // extended as the op defines (sx16 / zx16 / target)
  output logic                 b_imm,     // ALU operand b is imm (I form), else rt
  output logic [1:0]           msize,     // log2 bytes of a global load/store
  output logic                 msigned,   // sign-extending load
  output logic                 wr_rd      // writes rd (when rd != 0)
);
  localparam int OP_LSB = WORD_W - OP_W;            // 26
  localparam int RD_LSB = OP_LSB - REG_IDX_W;       // 21
  localparam int RS_LSB = RD_LSB - REG_IDX_W;       // 16
  localparam int RT_LSB = RS_LSB - REG_IDX_W;       // 11
  localparam int RU_LSB = RT_LSB - REG_IDX_W;       // 6

  logic [IMM_W-1:0] lo;
  logic             bad, uses_ru, form_r, form_i_simm, form_i_uimm, form_i_sh, form_b_rs, form_b_nors, form_n;
  logic [REG_IDX_W-1:0] f_rd, f_rs, f_rt, f_ru;

  assign op   = instr[WORD_W-1:OP_LSB];
  assign f_rd = instr[RD_LSB +: REG_IDX_W];
  assign f_rs = instr[RS_LSB +: REG_IDX_W];
  assign f_rt = instr[RT_LSB +: REG_IDX_W];
  assign f_ru = instr[RU_LSB +: REG_IDX_W];
  assign lo   = instr[IMM_W-1:0];

  kind_e kind_d;

  always_comb begin
    kind_d = K_ILLEGAL;
    form_r = 1'b0; form_i_simm = 1'b0; form_i_uimm = 1'b0; form_i_sh = 1'b0;
    form_b_rs = 1'b0; form_b_nors = 1'b0; form_n = 1'b0;
    uses_ru = 1'b0;
    msize = 2'd2; msigned = 1'b0; wr_rd = 1'b0;
    unique case (op)
      OP_NOP:  begin kind_d = K_NOP;  form_n = 1'b1; end
      OP_BAR:  begin kind_d = K_BAR;  form_n = 1'b1; end
      OP_RET:  begin kind_d = K_RET;  form_n = 1'b1; end
      OP_ADD, OP_SUB, OP_MUL, OP_MULHS, OP_MULHU, OP_AND, OP_OR, OP_XOR, OP_SHL, OP_SHR, OP_SRA,
      OP_MIN, OP_MAX, OP_MINU, OP_MAXU, OP_SLT, OP_SLTU, OP_SEQ, OP_SNE, OP_QMUL:
               begin kind_d = K_ALU; form_r = 1'b1; wr_rd = 1'b1; end
      OP_SEL, OP_MAD:
               begin kind_d = K_ALU; form_r = 1'b1; uses_ru = 1'b1; wr_rd = 1'b1; end
      OP_DIVU, OP_REMU, OP_DIVS, OP_REMS, OP_QDIV:
               begin kind_d = K_DIV; form_r = 1'b1; wr_rd = 1'b1; end
      OP_ATOMADD:
               begin kind_d = ATOMICS ? K_ATOM : K_ILLEGAL; form_r = 1'b1; wr_rd = 1'b1; end
      OP_ADDI, OP_SLTI, OP_SLTIU:
               begin kind_d = K_ALU; form_i_simm = 1'b1; wr_rd = 1'b1; end
      OP_ANDI, OP_ORI, OP_XORI, OP_LUI, OP_S2R:
               begin kind_d = K_ALU; form_i_uimm = 1'b1; wr_rd = 1'b1; end
      OP_SHLI, OP_SHRI, OP_SRAI:
               begin kind_d = K_ALU; form_i_sh = 1'b1; wr_rd = 1'b1; end
      OP_LDW:  begin kind_d = K_LD; form_i_simm = 1'b1; wr_rd = 1'b1; msize = 2'd2; msigned = 1'b1; end
      OP_LDH:  begin kind_d = K_LD; form_i_simm = 1'b1; wr_rd = 1'b1; msize = 2'd1; msigned = 1'b1; end
      OP_LDHU: begin kind_d = K_LD; form_i_simm = 1'b1; wr_rd = 1'b1; msize = 2'd1; end
      OP_LDB:  begin kind_d = K_LD; form_i_simm = 1'b1; wr_rd = 1'b1; msize = 2'd0; msigned = 1'b1; end
      OP_LDBU: begin kind_d = K_LD; form_i_simm = 1'b1; wr_rd = 1'b1; msize = 2'd0; end
      OP_STW:  begin kind_d = K_ST; form_i_simm = 1'b1; msize = 2'd2; end
      OP_STH:  begin kind_d = K_ST; form_i_simm = 1'b1; msize = 2'd1; end
      OP_STB:  begin kind_d = K_ST; form_i_simm = 1'b1; msize = 2'd0; end
      OP_LDS:  begin kind_d = K_LDS; form_i_simm = 1'b1; wr_rd = 1'b1; end
      OP_STS:  begin kind_d = K_STS; form_i_simm = 1'b1; end
      OP_BZ, OP_BNZ:
               begin kind_d = K_BR;   form_b_rs = 1'b1; end
      OP_JMP:  begin kind_d = K_JMP;  form_b_nors = 1'b1; end
      OP_SYNC: begin kind_d = K_SYNC; form_b_nors = 1'b1; end
      OP_TRAP: begin kind_d = K_TRAP; form_b_nors = 1'b1; end
      default: kind_d = K_ILLEGAL;
    endcase
  end

  // operand fields as the model's decode() returns them (unused ones zeroed)
  always_comb begin
    rd = f_rd; rs = f_rs; rt = '0; ru = '0;
    imm = {{(WORD_W-IMM_W){1'b0}}, lo};
    b_imm = 1'b0;
    if (form_r) begin
      rt = f_rt; ru = f_ru; imm = '0;
    end else if (form_i_simm) begin
      imm = {{(WORD_W-IMM_W){lo[IMM_W-1]}}, lo};
      b_imm = 1'b1;
    end else if (form_i_uimm || form_i_sh) begin
      b_imm = 1'b1;
    end
  end

  // reserved-field and range checks
  always_comb begin
    bad = 1'b0;
    if (form_n) bad = |instr[OP_LSB-1:0];
    if (form_r) bad = (|instr[RU_LSB-1:0]) || (!uses_ru && f_ru != '0);
    if (form_i_sh) bad = (lo >= IMM_W'(WORD_W));
    if (op == OP_LUI || op == OP_S2R) bad = bad || (f_rs != '0);
    if (op == OP_S2R) bad = bad || (lo >= IMM_W'(SR_COUNT));
    if (form_b_rs || form_b_nors) bad = (f_rd != '0) || (form_b_nors && f_rs != '0);
    // a register beyond NUM_REGS (16-register builds); checked on the fields decode() keeps
    if (int'(rd) >= NUM_REGS || int'(rs) >= NUM_REGS || int'(rt) >= NUM_REGS || int'(ru) >= NUM_REGS)
      bad = 1'b1;
  end

  assign kind = bad ? K_ILLEGAL : kind_d;
endmodule
`default_nettype wire
