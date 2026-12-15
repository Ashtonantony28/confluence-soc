"""Seeded random Prism programs for the RTL-vs-model test (test_prism_random.py, ADR 0009).

Programs always terminate and are race-free, so the golden model's result is the only right answer
whatever the core/block timing: forward if/else regions with SYNC on lane-dependent predicates
(nested), counted loops whose trip count depends on the lane (lanes leave one by one: ADR P-0002
reuse), every ALU / divide / Q16.16 / SEL / MAD op on random registers, LUI/S2R, loads of every size
from a read-only table, stores of every size to the thread's own output slot, SMEM in the thread's own
slot, BAR (also inside divergent code), and ATOMADD on the block's own counter. The epilogue stores
r1..r15 of every thread.

    python3 tb/gpu/prism_randgen.py SEED     # print one program
"""
from __future__ import annotations

import random
import sys

R_OPS = ["ADD", "SUB", "MUL", "MULHS", "MULHU", "DIVU", "REMU", "DIVS", "REMS", "AND", "OR", "XOR", "SHL", "SHR",
         "SRA", "MIN", "MAX", "MINU", "MAXU", "SLT", "SLTU", "SEQ", "SNE", "QMUL", "QDIV"]
I_SIMM = ["ADDI", "SLTI", "SLTIU"]
I_UIMM = ["ANDI", "ORI", "XORI"]
I_SH = ["SHLI", "SHRI", "SRAI"]
LOADS = [("LDW", 0xFC), ("LDH", 0xFE), ("LDHU", 0xFE), ("LDB", 0xFF), ("LDBU", 0xFF)]
STORES = [("STW", 4), ("STH", 2), ("STB", 1)]
SREGS = ["tid", "ntid", "ctaid.x", "ctaid.y", "nctaid.x", "nctaid.y", "argbase", "coreid", "warpid", "laneid"]
NV = 15                       # value registers r1..r15
SLOT_BYTES = 128              # per-thread output slot (and SMEM slot)
TABLE_BYTES = 256

# fixed registers
R_OUT, R_TAB, R_SM, R_LOOP, R_CNT, R_T = 20, 21, 22, 23, 24, 25


class Gen:
    def __init__(self, seed, coreid_ok=True, atomics=True):
        self.r = random.Random(seed)
        self.lines = []
        self.lab = 0
        self.coreid_ok = coreid_ok
        self.atomics = atomics

    def v(self):
        return f"r{self.r.randint(1, NV)}"

    def label(self):
        self.lab += 1
        return f"L{self.lab}"

    def emit(self, s):
        self.lines.append("    " + s)

    def straight(self, n):
        r = self.r
        for _ in range(n):
            k = r.random()
            if k < 0.40:
                op = r.choice(R_OPS)
                self.emit(f"{op} {self.v()}, {self.v()}, {self.v()}")
            elif k < 0.48:
                self.emit(f"{r.choice(['SEL', 'MAD'])} {self.v()}, {self.v()}, {self.v()}, {self.v()}")
            elif k < 0.58:
                op = r.choice(I_SIMM + I_UIMM + I_SH)
                imm = r.randint(0, 31) if op in I_SH else (r.randint(-0x8000, 0x7FFF) if op in I_SIMM
                                                           else r.randint(0, 0xFFFF))
                self.emit(f"{op} {self.v()}, {self.v()}, {imm}")
            elif k < 0.62:
                self.emit(f"LUI {self.v()}, {r.randint(0, 0xFFFF)}")
            elif k < 0.66:
                sr = r.choice([s for s in SREGS if self.coreid_ok or s != "coreid"])
                self.emit(f"S2R {self.v()}, %{sr}")
            elif k < 0.74:
                op, msk = r.choice(LOADS)
                self.emit(f"ANDI r{R_T}, {self.v()}, {msk}")
                self.emit(f"ADD r{R_T}, r{R_T}, r{R_TAB}")
                self.emit(f"{op} {self.v()}, 0(r{R_T})")
            elif k < 0.82:
                op, sz = r.choice(STORES)
                self.emit(f"{op} {self.v()}, {r.randrange(0, SLOT_BYTES - 4, sz) // sz * sz}(r{R_OUT})")
            elif k < 0.88:
                off = r.randrange(0, SLOT_BYTES, 4)
                if r.random() < 0.5:
                    self.emit(f"STS {self.v()}, {off}(r{R_SM})")
                else:
                    self.emit(f"LDS {self.v()}, {off}(r{R_SM})")
            elif k < 0.91:
                self.emit("BAR")
            elif k < 0.94 and self.atomics:
                self.emit(f"ATOMADD {self.v()}, r{R_CNT}, {self.v()}")
            else:
                self.emit("NOP")

    def region(self, depth, n):
        r = self.r
        k = r.random()
        if depth >= 2 or k < 0.35:
            self.straight(n)
            return
        if k < 0.75:
            # if/else on a lane-dependent predicate (or a uniform one)
            p, end, els = self.v(), self.label(), self.label()
            if r.random() < 0.8:
                self.emit(f"S2R r{R_T}, %tid")
                self.emit(f"ADD r{R_T}, r{R_T}, {p}")
            else:
                self.emit(f"ADD r{R_T}, r0, {p}")
            self.emit(f"ANDI r{R_T}, r{R_T}, {r.choice([1, 2, 3, 4])}")
            self.emit(f"SYNC {end}")
            self.emit(f"{r.choice(['BZ', 'BNZ'])} r{R_T}, {els}")
            self.region(depth + 1, n // 2 + 1)
            if r.random() < 0.7:
                self.emit(f"JMP {end}")
                self.lines.append(f"{els}:")
                self.region(depth + 1, n // 2 + 1)
            else:
                self.lines.append(f"{els}:")
            self.lines.append(f"{end}:")
        else:
            # lane-dependent trip count 1..4 (counter saved across the body)
            top, ex = self.label(), self.label()
            self.emit(f"S2R r{R_LOOP}, %tid")
            self.emit(f"ADD r{R_LOOP}, r{R_LOOP}, {self.v()}")
            self.emit(f"ANDI r{R_LOOP}, r{R_LOOP}, 3")
            self.emit(f"ADDI r{R_LOOP}, r{R_LOOP}, 1")
            self.lines.append(f"{top}:")
            self.straight(r.randint(2, 6))
            self.emit(f"ADDI r{R_LOOP}, r{R_LOOP}, -1")
            self.emit(f"SYNC {ex}")
            self.emit(f"BNZ r{R_LOOP}, {top}")
            self.lines.append(f"{ex}:")

    def program(self, nregions=6):
        r = self.r
        # arguments: [out, table, counters]
        self.emit("S2R r1, %argbase")
        self.emit(f"LDW r{R_OUT}, 0(r1)")
        self.emit(f"LDW r{R_TAB}, 4(r1)")
        self.emit(f"LDW r{R_CNT}, 8(r1)")
        self.emit("S2R r2, %ctaid.y")
        self.emit("S2R r3, %nctaid.x")
        self.emit("MUL r2, r2, r3")
        self.emit("S2R r3, %ctaid.x")
        self.emit("ADD r2, r2, r3")             # linear block
        self.emit("SHLI r4, r2, 2")
        self.emit(f"ADD r{R_CNT}, r{R_CNT}, r4")  # this block's counter
        self.emit("S2R r3, %ntid")
        self.emit("MUL r2, r2, r3")
        self.emit("S2R r3, %tid")
        self.emit("ADD r2, r2, r3")             # global thread id
        self.emit(f"LI r4, {SLOT_BYTES}")
        self.emit("MUL r2, r2, r4")
        self.emit(f"ADD r{R_OUT}, r{R_OUT}, r2")
        self.emit(f"MUL r{R_SM}, r3, r4")
        for i in range(1, NV + 1):
            v = r.choice([0, 1, -1, 0x7FFFFFFF, 0x80000000, 0x10000, r.getrandbits(32), r.getrandbits(32),
                          r.randint(-100, 100)])
            self.emit(f"LI r{i}, {v & 0xFFFFFFFF:#x}")
            if r.random() < 0.3:
                self.emit(f"S2R r{R_T}, %tid")
                self.emit(f"ADD r{i}, r{i}, r{R_T}")
        for _ in range(nregions):
            self.region(0, r.randint(3, 10))
        for i in range(1, NV + 1):
            self.emit(f"STW r{i}, {SLOT_BYTES - 4 * NV - 4 + 4 * i}(r{R_OUT})")
        self.emit("RET")
        return "\n".join(self.lines) + "\n"


if __name__ == "__main__":
    print(Gen(int(sys.argv[1]) if len(sys.argv) > 1 else 1).program())
