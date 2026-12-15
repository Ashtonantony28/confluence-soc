"""ALU semantics of Prism ISA v1, twice: scalar Python ints (the definition, used by the reference model)
and numpy vectors (used by the fast model). tests/test_alu.py checks they agree bit for bit."""
import numpy as np

M32 = 0xFFFFFFFF
INT_MIN, INT_MAX = -(1 << 31), (1 << 31) - 1


def s32(x):
    x &= M32
    return x - (1 << 32) if x & 0x80000000 else x


def _tdiv(a, b):
    q = abs(a) // abs(b)
    return q if (a < 0) == (b < 0) else -q


def alu(m, a, b, c=0):
    """Scalar: a = rs, b = rt (or the immediate, already extended), c = ru. Returns an unsigned 32-bit value."""
    a &= M32
    b &= M32
    sa, sb = s32(a), s32(b)
    if m in ("ADD", "ADDI"):
        r = a + b
    elif m == "SUB":
        r = a - b
    elif m == "MUL":
        r = a * b
    elif m == "MULHS":
        r = (sa * sb) >> 32
    elif m == "MULHU":
        r = (a * b) >> 32
    elif m == "DIVU":
        r = a // b if b else 0
    elif m == "REMU":
        r = a % b if b else a
    elif m == "DIVS":
        r = 0 if b == 0 else (INT_MIN if (sa == INT_MIN and sb == -1) else _tdiv(sa, sb))
    elif m == "REMS":
        r = a if b == 0 else (0 if (sa == INT_MIN and sb == -1) else sa - _tdiv(sa, sb) * sb)
    elif m in ("AND", "ANDI"):
        r = a & b
    elif m in ("OR", "ORI"):
        r = a | b
    elif m in ("XOR", "XORI"):
        r = a ^ b
    elif m in ("SHL", "SHLI"):
        r = a << b if b < 32 else 0
    elif m in ("SHR", "SHRI"):
        r = a >> b if b < 32 else 0
    elif m in ("SRA", "SRAI"):
        r = sa >> min(b, 31)
    elif m == "MIN":
        r = min(sa, sb)
    elif m == "MAX":
        r = max(sa, sb)
    elif m == "MINU":
        r = min(a, b)
    elif m == "MAXU":
        r = max(a, b)
    elif m in ("SLT", "SLTI"):
        r = int(sa < sb)
    elif m in ("SLTU", "SLTIU"):
        r = int(a < b)
    elif m == "SEQ":
        r = int(a == b)
    elif m == "SNE":
        r = int(a != b)
    elif m == "QMUL":
        r = (sa * sb) >> 16
    elif m == "QDIV":
        if b == 0:
            r = INT_MAX if sa >= 0 else INT_MIN
        else:
            r = max(INT_MIN, min(INT_MAX, _tdiv(sa << 16, sb)))
    elif m == "SEL":
        r = a if c & M32 else b
    elif m == "MAD":
        r = a * b + c
    else:
        raise KeyError(m)
    return r & M32


# ---- numpy, operands are int64 arrays holding unsigned 32-bit values ----

def _s(x):
    return np.where(x & 0x80000000, x - (1 << 32), x)


def _vtdiv(a, b):
    bb = np.where(b == 0, 1, b)
    q = np.abs(a) // np.abs(bb)
    return np.where((a < 0) == (bb < 0), q, -q)


def valu(m, a, b, c=None):
    a = a & M32
    b = b & M32
    if m in ("ADD", "ADDI"):
        r = a + b
    elif m == "SUB":
        r = a - b
    elif m == "MUL":
        r = (a.astype(np.uint64) * b.astype(np.uint64)).astype(np.int64)  # low 64 bits suffice, masked below
        r = r & M32
    elif m == "MULHS":
        r = (_s(a) * _s(b)) >> 32
    elif m == "MULHU":
        r = ((a.astype(np.uint64) * b.astype(np.uint64)) >> np.uint64(32)).astype(np.int64)
    elif m == "DIVU":
        r = np.where(b == 0, 0, a // np.where(b == 0, 1, b))
    elif m == "REMU":
        r = np.where(b == 0, a, a % np.where(b == 0, 1, b))
    elif m in ("DIVS", "REMS"):
        sa, sb = _s(a), _s(b)
        ovf = (sa == INT_MIN) & (sb == -1)
        q = _vtdiv(sa, sb)
        if m == "DIVS":
            r = np.where(b == 0, 0, np.where(ovf, INT_MIN, q))
        else:
            r = np.where(b == 0, a, np.where(ovf, 0, sa - q * sb))
    elif m in ("AND", "ANDI"):
        r = a & b
    elif m in ("OR", "ORI"):
        r = a | b
    elif m in ("XOR", "XORI"):
        r = a ^ b
    elif m in ("SHL", "SHLI"):
        r = np.where(b < 32, (a << np.minimum(b, 31)) & M32, 0)
    elif m in ("SHR", "SHRI"):
        r = np.where(b < 32, a >> np.minimum(b, 31), 0)
    elif m in ("SRA", "SRAI"):
        r = _s(a) >> np.minimum(b, 31)
    elif m == "MIN":
        r = np.minimum(_s(a), _s(b))
    elif m == "MAX":
        r = np.maximum(_s(a), _s(b))
    elif m == "MINU":
        r = np.minimum(a, b)
    elif m == "MAXU":
        r = np.maximum(a, b)
    elif m in ("SLT", "SLTI"):
        r = (_s(a) < _s(b)).astype(np.int64)
    elif m in ("SLTU", "SLTIU"):
        r = (a < b).astype(np.int64)
    elif m == "SEQ":
        r = (a == b).astype(np.int64)
    elif m == "SNE":
        r = (a != b).astype(np.int64)
    elif m == "QMUL":
        r = (_s(a) * _s(b)) >> 16
    elif m == "QDIV":
        sa, sb = _s(a), _s(b)
        q = np.clip(_vtdiv(sa << 16, sb), INT_MIN, INT_MAX)
        r = np.where(b == 0, np.where(sa >= 0, INT_MAX, INT_MIN), q)
    elif m == "SEL":
        r = np.where((c & M32) != 0, a, b)
    elif m == "MAD":
        r = (a.astype(np.uint64) * b.astype(np.uint64) + (c & M32).astype(np.uint64)).astype(np.int64) & M32
    else:
        raise KeyError(m)
    return r & M32
