"""Prism ISA v1: opcode table, encoder and decoder (docs/ISA.md is the prose; this file is the source)."""

MASK32 = 0xFFFFFFFF

# mnemonic: (opcode, form, operands)
#   form R: rd rs rt ru ; I: rd rs imm16 ; B: rs target16 ; N: no operands
OPS = {
    "NOP": (0x00, "N", ""),
    "ADD": (0x01, "R", "rd,rs,rt"), "SUB": (0x02, "R", "rd,rs,rt"), "MUL": (0x03, "R", "rd,rs,rt"),
    "MULHS": (0x04, "R", "rd,rs,rt"), "MULHU": (0x05, "R", "rd,rs,rt"),
    "DIVU": (0x06, "R", "rd,rs,rt"), "REMU": (0x07, "R", "rd,rs,rt"),
    "DIVS": (0x08, "R", "rd,rs,rt"), "REMS": (0x09, "R", "rd,rs,rt"),
    "AND": (0x0A, "R", "rd,rs,rt"), "OR": (0x0B, "R", "rd,rs,rt"), "XOR": (0x0C, "R", "rd,rs,rt"),
    "SHL": (0x0D, "R", "rd,rs,rt"), "SHR": (0x0E, "R", "rd,rs,rt"), "SRA": (0x0F, "R", "rd,rs,rt"),
    "MIN": (0x10, "R", "rd,rs,rt"), "MAX": (0x11, "R", "rd,rs,rt"),
    "MINU": (0x12, "R", "rd,rs,rt"), "MAXU": (0x13, "R", "rd,rs,rt"),
    "SLT": (0x14, "R", "rd,rs,rt"), "SLTU": (0x15, "R", "rd,rs,rt"),
    "SEQ": (0x16, "R", "rd,rs,rt"), "SNE": (0x17, "R", "rd,rs,rt"),
    "QMUL": (0x18, "R", "rd,rs,rt"), "QDIV": (0x19, "R", "rd,rs,rt"),
    "SEL": (0x1A, "R", "rd,rs,rt,ru"), "MAD": (0x1B, "R", "rd,rs,rt,ru"),
    "ATOMADD": (0x1C, "R", "rd,rs,rt"),
    "ADDI": (0x20, "I", "rd,rs,simm"), "ANDI": (0x21, "I", "rd,rs,uimm"), "ORI": (0x22, "I", "rd,rs,uimm"),
    "XORI": (0x23, "I", "rd,rs,uimm"),
    "SHLI": (0x24, "I", "rd,rs,sh"), "SHRI": (0x25, "I", "rd,rs,sh"), "SRAI": (0x26, "I", "rd,rs,sh"),
    "SLTI": (0x27, "I", "rd,rs,simm"), "SLTIU": (0x28, "I", "rd,rs,simm"),
    "LUI": (0x29, "I", "rd,uimm"), "S2R": (0x2A, "I", "rd,sr"),
    "LDW": (0x2C, "I", "rd,mem"), "LDH": (0x2D, "I", "rd,mem"), "LDHU": (0x2E, "I", "rd,mem"),
    "LDB": (0x2F, "I", "rd,mem"), "LDBU": (0x30, "I", "rd,mem"),
    "STW": (0x31, "I", "rd,mem"), "STH": (0x32, "I", "rd,mem"), "STB": (0x33, "I", "rd,mem"),
    "LDS": (0x34, "I", "rd,mem"), "STS": (0x35, "I", "rd,mem"),
    "BZ": (0x38, "B", "rs,target"), "BNZ": (0x39, "B", "rs,target"), "JMP": (0x3A, "B", "target"),
    "SYNC": (0x3B, "B", "target"), "BAR": (0x3C, "N", ""), "RET": (0x3D, "N", ""),
    "TRAP": (0x3F, "B", "target"),
}
BY_OP = {v[0]: k for k, v in OPS.items()}

SPECIAL = {"tid": 0, "ntid": 1, "ctaid.x": 2, "ctaid.y": 3, "nctaid.x": 4, "nctaid.y": 5,
           "argbase": 6, "coreid": 7, "warpid": 8, "laneid": 9}
SPECIAL_NAMES = {v: k for k, v in SPECIAL.items()}

LOADS = {"LDW": (4, True), "LDH": (2, True), "LDHU": (2, False), "LDB": (1, True), "LDBU": (1, False)}
STORES = {"STW": 4, "STH": 2, "STB": 1}

FAULT_MISALIGNED, FAULT_BUS, FAULT_ILLEGAL, FAULT_STACK, FAULT_NOSYNC, FAULT_TRAP, FAULT_LAUNCH = range(1, 8)


class IllegalInstruction(ValueError):
    pass


def operands(m):
    s = OPS[m][2]
    return s.split(",") if s else []


def encode(m, rd=0, rs=0, rt=0, ru=0, imm=0):
    op, form, _ = OPS[m]
    for name, v in (("rd", rd), ("rs", rs), ("rt", rt), ("ru", ru)):
        if not 0 <= v < 32:
            raise ValueError(f"{m}: {name}={v} out of range")
    if form == "R":
        return op << 26 | rd << 21 | rs << 16 | rt << 11 | ru << 6
    if form == "I":
        kinds = operands(m)
        if "simm" in kinds or "mem" in kinds:
            if not -0x8000 <= imm < 0x8000:
                raise ValueError(f"{m}: immediate {imm} not a signed 16-bit value")
        elif "sh" in kinds:
            if not 0 <= imm < 32:
                raise ValueError(f"{m}: shift {imm} out of range")
        elif not 0 <= imm < 0x10000:
            raise ValueError(f"{m}: immediate {imm} not an unsigned 16-bit value")
        return op << 26 | rd << 21 | rs << 16 | (imm & 0xFFFF)
    if form == "B":
        if not 0 <= imm < 0x10000:
            raise ValueError(f"{m}: target {imm} out of range")
        return op << 26 | rs << 16 | imm
    return op << 26


def decode(word):
    """-> (mnemonic, rd, rs, rt, ru, imm) with imm sign-extended where the op is signed. Raises IllegalInstruction."""
    word &= MASK32
    op = word >> 26
    m = BY_OP.get(op)
    if m is None:
        raise IllegalInstruction(f"undefined opcode 0x{op:02x}")
    _, form, _ = OPS[m]
    rd, rs, rt, ru, low = (word >> 21) & 31, (word >> 16) & 31, (word >> 11) & 31, (word >> 6) & 31, word & 0xFFFF
    kinds = operands(m)
    bad = False
    if form == "N":
        bad = word & 0x03FFFFFF != 0
    elif form == "R":
        bad = word & 0x3F != 0 or ("ru" not in kinds and ru != 0)
        low = 0
    elif form == "I":
        if "simm" in kinds or "mem" in kinds:
            low = low - 0x10000 if low & 0x8000 else low
        elif "sh" in kinds:
            bad = low >= 32
        if m in ("LUI", "S2R"):
            bad = bad or rs != 0
        if m == "S2R":
            bad = bad or low not in SPECIAL_NAMES
        rt = ru = 0
    else:
        bad = rd != 0 or ("rs" not in kinds and rs != 0)
        rt = ru = 0
    if bad:
        raise IllegalInstruction(f"{m}: non-zero reserved field in 0x{word:08x}")
    return m, rd, rs, rt, ru, low


def disasm(word):
    try:
        m, rd, rs, rt, ru, imm = decode(word)
    except IllegalInstruction:
        return f".word 0x{word:08x}"
    kinds = operands(m)
    parts = []
    for k in kinds:
        if k in ("rd", "rs", "rt", "ru"):
            parts.append(f"r{dict(rd=rd, rs=rs, rt=rt, ru=ru)[k]}")
        elif k == "mem":
            parts.append(f"{imm}(r{rs})")
        elif k == "sr":
            parts.append(f"%{SPECIAL_NAMES[imm]}")
        else:
            parts.append(str(imm))
    return f"{m} {', '.join(parts)}".strip()
