"""Prism assembler.  python -m prism.asm file.s -o file.bin

Syntax: one instruction per line, `;` or `#` comments, `label:`, registers r0..r31, memory operands
`imm(rN)`, special registers `%tid` etc, branch targets are labels or absolute word indices.
Pseudo-ops: `LI rd, imm32` (ADDI, or LUI+ORI: always 2 words unless the value fits 16 signed bits),
`MOV rd, rs` (ADD rd, rs, r0), `.word value`.
"""
import re
import sys

from .isa import OPS, SPECIAL, encode, operands

_MEM = re.compile(r"^(-?(?:0x[0-9a-fA-F]+|\d+))?\((r\d+)\)$")


class AsmError(ValueError):
    pass


def _int(tok, labels=None):
    tok = tok.strip()
    if labels is not None and tok in labels:
        return labels[tok]
    try:
        return int(tok, 0)
    except ValueError:
        raise AsmError(f"bad number or unknown label {tok!r}") from None


def _reg(tok):
    tok = tok.strip()
    if not re.fullmatch(r"r\d+", tok) or int(tok[1:]) > 31:
        raise AsmError(f"bad register {tok!r}")
    return int(tok[1:])


def _split(line):
    line = re.split(r"[;#]", line, maxsplit=1)[0].strip()
    if not line:
        return None, []
    head, _, rest = line.partition(" ")
    args = [a.strip() for a in rest.split(",")] if rest.strip() else []
    return head.upper() if not head.startswith(".") else head, args


def _li_words(v):
    v &= 0xFFFFFFFF
    sv = v - (1 << 32) if v & 0x80000000 else v
    return 1 if -0x8000 <= sv < 0x8000 else 2


def assemble(src):
    """Two passes; returns a list of 32-bit words."""
    lines = src.splitlines()
    labels, pc, items = {}, 0, []
    for n, raw in enumerate(lines, 1):
        text = raw
        while True:
            m = re.match(r"^\s*([A-Za-z_.$][\w.$]*):", text)
            if not m:
                break
            if m.group(1) in labels:
                raise AsmError(f"line {n}: duplicate label {m.group(1)}")
            labels[m.group(1)] = pc
            text = text[m.end():]
        head, args = _split(text)
        if head is None:
            continue
        size = 1
        if head == "LI":
            if len(args) != 2:
                raise AsmError(f"line {n}: LI rd, imm")
            try:
                size = _li_words(int(args[1], 0))
            except ValueError:
                size = 2  # label value: always the long form
        items.append((n, pc, head, args))
        pc += size
    words = []
    for n, pc, head, args in items:
        try:
            words += _one(head, args, labels)
        except (AsmError, ValueError) as e:
            raise AsmError(f"line {n}: {e}") from None
    return words


def _one(head, args, labels):
    if head == ".word":
        return [_int(args[0], labels) & 0xFFFFFFFF]
    if head == "MOV":
        return [encode("ADD", rd=_reg(args[0]), rs=_reg(args[1]))]
    if head == "LI":
        rd, v = _reg(args[0]), _int(args[1], labels) & 0xFFFFFFFF
        long_form = not re.fullmatch(r"-?(0x[0-9a-fA-F]+|\d+)", args[1].strip())
        sv = v - (1 << 32) if v & 0x80000000 else v
        if not long_form and -0x8000 <= sv < 0x8000:
            return [encode("ADDI", rd=rd, imm=sv)]
        return [encode("LUI", rd=rd, imm=v >> 16), encode("ORI", rd=rd, rs=rd, imm=v & 0xFFFF)]
    if head not in OPS:
        raise AsmError(f"unknown mnemonic {head}")
    kinds = operands(head)
    if len(args) != len(kinds):
        raise AsmError(f"{head} takes {len(kinds)} operands ({', '.join(kinds)}), got {len(args)}")
    f = {}
    for k, a in zip(kinds, args):
        if k in ("rd", "rs", "rt", "ru"):
            f[k] = _reg(a)
        elif k == "mem":
            m = _MEM.match(a.replace(" ", ""))
            if not m:
                raise AsmError(f"bad memory operand {a!r}")
            f["imm"], f["rs"] = int(m.group(1) or "0", 0), _reg(m.group(2))
        elif k == "sr":
            name = a.lstrip("%")
            if name not in SPECIAL:
                raise AsmError(f"unknown special register {a}")
            f["imm"] = SPECIAL[name]
        elif k == "target":
            f["imm"] = _int(a, labels)
        else:
            f["imm"] = _int(a, labels)
    return [encode(head, **f)]


def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser(prog="prism-asm")
    ap.add_argument("src")
    ap.add_argument("-o", "--out")
    a = ap.parse_args(argv)
    words = assemble(open(a.src).read())
    data = b"".join(w.to_bytes(4, "little") for w in words)
    if a.out:
        open(a.out, "wb").write(data)
    else:
        for i, w in enumerate(words):
            print(f"{i:5d}: {w:08x}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
