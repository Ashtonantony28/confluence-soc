"""Reference side of the CX-1 memory-hierarchy tests (ADR 0007).

A flat byte-addressed memory model of the whole CX-1 physical map as the cores see it, the
boot ROM image, and a seeded program generator for the "fake cores" in test_cx_mem.py.

Instruction words are op-table indices (OPBASE | index): the fake core decodes whatever word
the I-cache returns into a data request *combinationally*, exactly like a single-cycle core,
so a stale or not-yet-valid fetch word turns into a wrong (possibly side-effecting) request
that the L1 port must not act on before the fetch is final.
"""
from __future__ import annotations

import random
from dataclasses import dataclass, field

OPBASE = 0xA500_0000
OPMASK = 0xFFF0_0000

# ---- CX-1 map (docs/computer/ARCHITECTURE.md sec. 3) ----
ROM_BASE, ROM_SIZE = 0x0000_1000, 0x4000
SRAM_BASE, SRAM_SIZE = 0x0800_0000, 0x1_0000
DRAM_BASE = 0x8000_0000
DEV_BASE = 0x1000_0000               # cx_tb_dev in UART0's window
DEV_POP = (0x0, 0x4)                 # per hart
DEV_PUSH = (0x8, 0xC)
L2C_BASE = 0x1006_0000               # regs/cx_l2_ctl.rdl
L2C_START, L2C_LENGTH, L2C_CMD, L2C_STATUS = 0x0, 0x4, 0x8, 0xC
MOP_CLEAN, MOP_INV, MOP_CINV, MOP_FLUSH_ALL, MOP_CLEAN_ALL = 1, 2, 3, 4, 5
UNMAPPED = 0x2000_0000
SEQ_BASE = (0x1000_0000, 0x2000_0000)   # cx_tb_dev POP sequences
LINE = 32

# ---- test layout ----
CODE_BASE = (0x8000_0000, 0x8000_8000)
PRIV = (0x8010_0000, 0x8020_0000)       # 16 KiB each: twice the L1 D$
PRIV_SPAN = 0x4000
CONFLICT = (0x8030_0000, 0x8030_0100)   # 8 lines 64 KiB apart: one L2 set, > 4 ways
SRAM_PRIV = (SRAM_BASE, SRAM_BASE + 0x8000)
SHARED = 0x8040_0000                    # NSH 8-byte words, hart 1 writes, hart 0 reads
NSH = 16
FLAG = 0x8040_1000
DONE = 0x8040_2000
DMA_IN = 0x8050_0000                    # written by the "DMA" (backdoor), hart 0 reads
DMA_OUT = 0x8050_1000                   # written by hart 0, read back from SDRAM after clean
DMA_LEN = 128
ROM_BOOT_NOPS = 8                       # ROM: NOPs, then the jump to the hart's code


def rom_word32(i: int) -> int:
    """32-bit word i of the boot ROM (byte address ROM_BASE + 4*i)."""
    if i < ROM_BOOT_NOPS:
        return OPBASE | 0            # NOP
    if i == ROM_BOOT_NOPS:
        return OPBASE | 1            # BOOT: jump to this hart's code
    return (i * 0x9E37_79B1 + 0x1234_5677) & 0xFFFF_FFFF & ~OPMASK | 0x0500_0000


def rom_hex_lines() -> list[str]:
    words = [rom_word32(i) for i in range(ROM_SIZE // 4)]
    return [f"{words[2*k+1]:08x}{words[2*k]:08x}" for k in range(len(words) // 2)]


def sdram_word_addr(addr: int) -> int:
    """cx_sdram_ctrl address map -> model word address {bank,row,col}: offset[26:14] row,
    [13:12] bank, [11:2] column."""
    off = addr & 0x7FF_FFFF
    col, bank, row = (off >> 2) & 0x3FF, (off >> 12) & 0x3, (off >> 14) & 0x1FFF
    return (bank << 23) | (row << 10) | col


class FlatMem:
    """Byte-addressed reference memory (little endian). Unwritten bytes read 0 (SDRAM model,
    SRAM arrays and the ROM pad all start at 0 in simulation)."""

    def __init__(self):
        self.b: dict[int, int] = {}
        for i in range(ROM_SIZE // 4):
            self.write(ROM_BASE + 4 * i, 4, rom_word32(i))

    def read(self, addr: int, size: int) -> int:
        return sum(self.b.get(addr + k, 0) << (8 * k) for k in range(size))

    def write(self, addr: int, size: int, val: int):
        for k in range(size):
            self.b[addr + k] = (val >> (8 * k)) & 0xFF


@dataclass
class Op:
    kind: str
    addr: int = 0
    size: int = 0          # bytes
    data: int = 0
    target: int = 0        # jump / loop target pc, patch target
    count: int = 0         # loop trips
    arg: int = 0           # misc (word index, maintenance op, patch op index)


@dataclass
class Program:
    hart: int
    ops: list[Op] = field(default_factory=list)       # op table (index = word & ~OPMASK)
    code: dict[int, int] = field(default_factory=dict)  # pc -> instruction word

    def add(self, op: Op) -> int:
        self.ops.append(op)
        return OPBASE | (len(self.ops) - 1)


def gen_program(hart: int, seed: int, n_blocks: int) -> Program:
    """Blocks of random ops, each optionally looped. Hart 0: private, coherence reads,
    maintenance, DMA, device POP0/PUSH0, ROM store; hart 1: private, coherence writes,
    device POP1/PUSH1. Both: fence.i after self-modifying stores, error accesses."""
    rnd = random.Random(seed * 7919 + hart)
    p = Program(hart)
    p.add(Op("NOP"))
    p.add(Op("JUMP", target=CODE_BASE[hart]))
    pc = CODE_BASE[hart]

    def emit(op: Op):
        nonlocal pc
        p.code[pc] = p.add(op)
        pc += 4

    def priv_addr(size):
        r = rnd.random()
        if r < 0.15:
            base, span = CONFLICT[hart] + rnd.randrange(8) * 0x1_0000, 0x40
        elif r < 0.3:
            base, span = SRAM_PRIV[hart], 0x1000
        else:
            base, span = PRIV[hart], PRIV_SPAN
        return base + rnd.randrange(span // size) * size

    for blk in range(n_blocks):
        start = pc
        for _ in range(rnd.randrange(4, 14)):
            r = rnd.random()
            size = 1 << rnd.randrange(4)
            if r < 0.30:
                emit(Op("LD", addr=priv_addr(size), size=size))
            elif r < 0.55:
                emit(Op("ST", addr=priv_addr(size), size=size, data=rnd.getrandbits(64)))
            elif r < 0.62:
                emit(Op("LD", addr=ROM_BASE + rnd.randrange(ROM_SIZE // size) * size, size=size))
            elif r < 0.68:
                emit(Op("POP", addr=DEV_BASE + DEV_POP[hart], size=4))
            elif r < 0.71:
                emit(Op("PUSH", addr=DEV_BASE + DEV_PUSH[hart], size=4, data=rnd.getrandbits(32)))
            elif r < 0.80:
                if hart == 1:
                    emit(Op("SHST", addr=SHARED + 8 * (i := rnd.randrange(NSH)), size=8, arg=i))
                    if rnd.random() < 0.3:
                        emit(Op("FLAGST", addr=FLAG, size=8))
                else:
                    if rnd.random() < 0.3:
                        emit(Op("FLAGLD", addr=FLAG, size=8))
                    emit(Op("SHLD", addr=SHARED + 8 * (i := rnd.randrange(NSH)), size=8, arg=i))
            elif r < 0.83:
                emit(Op("ERR", addr=rnd.choice([UNMAPPED, UNMAPPED + 0x100, 1 << 33,
                                                 PRIV[hart] + 1]), size=rnd.choice([4, 8])))
            elif r < 0.86:
                # self-modifying code: patch a word 3 ahead, fence.i, then run it
                new = p.add(Op("ST", addr=PRIV[hart] + 8 * rnd.randrange(64), size=8,
                               data=rnd.getrandbits(64)))
                tgt = pc + 4 * 4
                emit(Op("PATCH", addr=tgt, size=4, data=new))
                emit(Op("FENCEI"))
                emit(Op("NOP"))
                emit(Op("NOP"))
                emit(Op("NOP"))            # replaced by `new` before it is fetched
            elif r < 0.90 and hart == 0:
                kind = rnd.choice(["CLEAN", "CINV", "FLUSH", "DMAIN", "DMAOUT"])
                if kind == "DMAIN":
                    emit(Op("DMA_WRITE", addr=DMA_IN, size=DMA_LEN))
                    maint(emit, MOP_INV, DMA_IN, DMA_LEN)
                    for k in range(4):
                        emit(Op("LD", addr=DMA_IN + 8 * rnd.randrange(DMA_LEN // 8), size=8))
                elif kind == "DMAOUT":
                    for k in range(4):
                        emit(Op("ST", addr=DMA_OUT + 8 * rnd.randrange(DMA_LEN // 8), size=8,
                                data=rnd.getrandbits(64)))
                    maint(emit, MOP_CLEAN, DMA_OUT, DMA_LEN)
                    emit(Op("CHECK_BD", addr=DMA_OUT, size=DMA_LEN))
                elif kind == "CLEAN":
                    a = PRIV[0] + rnd.randrange(PRIV_SPAN // LINE) * LINE
                    n = LINE * rnd.randrange(1, 9)
                    maint(emit, MOP_CLEAN, a, n)
                    emit(Op("CHECK_BD", addr=a, size=min(n, PRIV[0] + PRIV_SPAN - a)))
                elif kind == "CINV":
                    a = PRIV[0] + rnd.randrange(PRIV_SPAN // LINE) * LINE
                    maint(emit, MOP_CINV, a, LINE * rnd.randrange(1, 9))
                else:
                    maint(emit, rnd.choice([MOP_FLUSH_ALL, MOP_CLEAN_ALL]), 0, 0)
                    emit(Op("CHECK_BD", addr=PRIV[0], size=PRIV_SPAN))
            elif r < 0.92 and hart == 0 and blk % 4 == 0:
                emit(Op("ROMST", addr=ROM_BASE + 0x800, size=8, data=rnd.getrandbits(64)))
            else:
                emit(Op("NOP"))
        if rnd.random() < 0.5:
            emit(Op("LOOP", target=start, count=rnd.randrange(1, 4)))
    # epilogue
    if hart == 1:
        emit(Op("DONEST", addr=DONE, size=8, data=1))
    else:
        emit(Op("SPIN", addr=DONE, size=8))
        for i in range(NSH):
            emit(Op("FINAL", addr=SHARED + 8 * i, size=8, arg=i))
    emit(Op("HALT"))
    return p


def maint(emit, mop: int, addr: int, length: int):
    emit(Op("MMIO_W", addr=L2C_BASE + L2C_START, size=4, data=addr))
    emit(Op("MMIO_W", addr=L2C_BASE + L2C_LENGTH, size=4, data=length))
    emit(Op("MMIO_W", addr=L2C_BASE + L2C_CMD, size=4, data=mop | (1 << 3)))
    emit(Op("MWAIT", addr=L2C_BASE + L2C_STATUS, size=4))
