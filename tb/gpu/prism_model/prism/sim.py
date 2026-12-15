"""Prism GPU golden model: executes one LAUNCH on a Memory.

Two engines with one semantics (docs/ISA.md):

* `run_ref`  - the reference: block by block in linear order, warps of `lanes_per_warp` consecutive threads issued
               round-robin (ADR-012 LRR), the SIMT stack of ADR-011 + ADR P-0002, every instruction atomic across a
               warp. This is the model the RTL is compared with, instruction for instruction.
* `run_fast` - numpy engine for big grids (whole frames): every thread of the grid is a lane, the lanes with the
               lowest PC run next (min-PC scheduling), barriers hold a block until all its live threads arrive.
               For kernels without races (between blocks, or between warps of a block without a BAR) both engines
               leave identical memory; tests/test_engines.py checks this on every kernel the toolchain ships.
"""
from dataclasses import dataclass, field

import numpy as np

from . import alu as A
from .isa import (FAULT_ILLEGAL, FAULT_LAUNCH, FAULT_NOSYNC, FAULT_STACK, FAULT_TRAP, LOADS, STORES,
                  IllegalInstruction, decode)
from .memory import GpuFault


@dataclass
class Config:
    """CX-1 S defaults (SPEC sec. 7.1)."""
    num_cores: int = 4
    threads_per_core: int = 8
    warps_per_core: int = 2
    num_regs: int = 32
    smem_bytes: int = 1024
    stack_depth: int = 16
    atomics: bool = True

    @property
    def lanes_per_warp(self):
        return self.threads_per_core // self.warps_per_core


@dataclass
class Launch:
    prog_base: int
    entry_pc: int = 0
    grid_x: int = 1
    grid_y: int = 1
    block_dim: int = 1
    arg_base: int = 0


@dataclass
class Stats:
    warp_instructions: int = 0
    thread_instructions: int = 0
    blocks: int = 0
    steps: int = 0
    stores_conflict: list = field(default_factory=list)


class _Program:
    """Decoded-instruction cache over program memory."""

    def __init__(self, mem, base, cfg):
        self.mem, self.base, self.cfg, self.cache = mem, base, cfg, {}

    def get(self, pc):
        d = self.cache.get(pc)
        if d is None:
            w = self.mem.read(self.base + 4 * pc, 4, pc)
            try:
                d = decode(w)
            except IllegalInstruction as e:
                raise GpuFault(FAULT_ILLEGAL, pc, 0, msg=str(e)) from None
            m = d[0]
            regs = [d[1], d[2], d[3], d[4]]
            if any(r >= self.cfg.num_regs for r in regs) or (m == "ATOMADD" and not self.cfg.atomics):
                raise GpuFault(FAULT_ILLEGAL, pc, 0, msg=f"{m}: register or feature not present")
            self.cache[pc] = d
        return d


def _check_launch(L, cfg):
    if not (1 <= L.block_dim <= cfg.threads_per_core) or L.grid_x < 1 or L.grid_y < 1:
        raise GpuFault(FAULT_LAUNCH, msg=f"bad launch {L}")


IMM_EXT = {"ANDI", "ORI", "XORI"}  # zero-extended immediates (decode() sign-extends simm/mem only)


def _special(sr, t, L, bx, by, core, wid, lane):
    return [t, L.block_dim, bx, by, L.grid_x, L.grid_y, L.arg_base, core, wid, lane][sr] & A.M32


# ----------------------------------------------------------------------------------------------------------------
# reference engine
# ----------------------------------------------------------------------------------------------------------------

class _Warp:
    __slots__ = ("stack", "sync", "bar", "done")

    def __init__(self, pc, mask):
        self.stack = [[pc, None, mask]]
        self.sync = None
        self.bar = False
        self.done = mask == 0


def run_ref(mem, L, cfg=Config(), max_steps=50_000_000, trace=None):
    _check_launch(L, cfg)
    prog, st = _Program(mem, L.prog_base, cfg), Stats()
    lpw = cfg.lanes_per_warp
    nblocks = L.grid_x * L.grid_y
    for lin in range(nblocks):
        bx, by = lin % L.grid_x, lin // L.grid_x
        core = lin % cfg.num_cores
        n = L.block_dim
        regs = [[0] * cfg.num_regs for _ in range(n)]
        smem = bytearray(cfg.smem_bytes)
        nw = -(-n // lpw)
        warps = [_Warp(L.entry_pc, sum(1 << t for t in range(w * lpw, min((w + 1) * lpw, n)))) for w in range(nw)]
        cur = 0
        st.blocks += 1
        while True:
            live = [w for w in warps if not w.done]
            if not live:
                break
            if all(w.bar for w in live):
                for w in live:
                    w.bar = False
            for k in range(nw):
                i = (cur + k) % nw
                if not warps[i].done and not warps[i].bar:
                    wid = i
                    break
            cur = (wid + 1) % nw
            warp = warps[wid]
            st.steps += 1
            if st.steps > max_steps:
                raise RuntimeError(f"more than {max_steps} warp steps")
            top = warp.stack[-1]
            pc, mask = top[0], top[2]
            lanes = [t for t in range(n) if mask >> t & 1]
            try:
                _step_ref(prog, mem, L, cfg, st, warp, top, pc, mask, lanes, regs, smem, bx, by, core, wid, lpw, lin)
            except GpuFault as f:
                f.core, f.warp, f.block = core, wid, lin
                raise
            if trace is not None:
                trace.append((lin, wid, pc))
            st.warp_instructions += 1
            st.thread_instructions += len(lanes)
            stack = warp.stack
            while len(stack) > 1 and stack[-1][0] == stack[-1][1]:
                stack.pop()
    return st


def _step_ref(prog, mem, L, cfg, st, warp, top, pc, mask, lanes, regs, smem, bx, by, core, wid, lpw, lin):
    m, rd, rs, rt, ru, imm = prog.get(pc)
    top[0] = (pc + 1) & 0xFFFF
    form = None
    if m in ("NOP", "SYNC", "BAR", "RET", "JMP", "BZ", "BNZ", "TRAP"):
        form = m
    if form is None:
        if m in LOADS:
            size, signed = LOADS[m]
            vals = []
            for t in lanes:
                v = mem.read((regs[t][rs] + imm) & A.M32, size, pc)
                if signed and v >> (8 * size - 1):
                    v -= 1 << (8 * size)
                vals.append(v & A.M32)
        elif m in STORES:
            size = STORES[m]
            seen = {}
            ops = [((regs[t][rs] + imm) & A.M32, regs[t][rd]) for t in lanes]
            for a, v in ops:
                mem.check(a, size, pc)
            for a, v in ops:
                if a in seen and seen[a] != v & ((1 << 8 * size) - 1):
                    st.stores_conflict.append((lin, pc, a))
                seen[a] = v & ((1 << 8 * size) - 1)
                mem.write(a, size, v, pc)
            return
        elif m in ("LDS", "STS"):
            addrs = [(regs[t][rs] + imm) & A.M32 for t in lanes]
            for a in addrs:
                if a % 4:
                    raise GpuFault(1, pc, a)
                if a + 4 > len(smem):
                    raise GpuFault(2, pc, a)
            if m == "STS":
                for t, a in zip(lanes, addrs):
                    smem[a:a + 4] = regs[t][rd].to_bytes(4, "little")
                return
            vals = [int.from_bytes(smem[a:a + 4], "little") for a in addrs]
        elif m == "ATOMADD":
            vals = []
            for t in lanes:
                a = regs[t][rs]
                old = mem.read(a, 4, pc)
                mem.write(a, 4, old + regs[t][rt], pc)
                vals.append(old)
        elif m == "LUI":
            vals = [(imm << 16) & A.M32] * len(lanes)
        elif m == "S2R":
            vals = [_special(imm, t, L, bx, by, core, wid, t % lpw) for t in lanes]
        elif m in ("ADDI", "SLTI", "SLTIU", "ANDI", "ORI", "XORI", "SHLI", "SHRI", "SRAI"):
            vals = [A.alu(m, regs[t][rs], imm & A.M32) for t in lanes]
        else:
            vals = [A.alu(m, regs[t][rs], regs[t][rt], regs[t][ru]) for t in lanes]
        if rd:
            for t, v in zip(lanes, vals):
                regs[t][rd] = v
        return
    if form in ("NOP", "BAR"):
        if form == "BAR":
            warp.bar = True
        return
    if form == "SYNC":
        warp.sync = imm
        return
    if form == "TRAP":
        raise GpuFault(FAULT_TRAP, pc, imm)
    if form == "RET":
        stack = warp.stack
        for e in stack:
            e[2] &= ~mask
        stack[:] = [e for e in stack if e[2]]
        if not stack:
            warp.done, warp.bar = True, False
            warp.stack = [[0, None, 0]]
        return
    if form == "JMP":
        top[0] = imm
        return
    taken = 0
    for t in lanes:
        if (regs[t][rs] == 0) == (form == "BZ"):
            taken |= 1 << t
    if taken == mask:
        top[0] = imm
    elif taken:
        if warp.sync is None:
            raise GpuFault(FAULT_NOSYNC, pc)
        r, warp.sync = warp.sync, None
        stack = warp.stack
        if top[1] == r and len(stack) > 1:          # ADR P-0002: reuse the reconvergence entry below
            stack[-1] = [(pc + 1) & 0xFFFF, r, mask & ~taken]
        else:
            top[0] = r
            stack.append([(pc + 1) & 0xFFFF, r, mask & ~taken])
        stack.append([imm, r, taken])
        if len(stack) - 1 > prog.cfg.stack_depth:
            raise GpuFault(FAULT_STACK, pc)


# ----------------------------------------------------------------------------------------------------------------
# fast engine
# ----------------------------------------------------------------------------------------------------------------

def run_fast(mem, L, cfg=Config(), max_steps=50_000_000, blocks_per_batch=4096):
    _check_launch(L, cfg)
    prog, st = _Program(mem, L.prog_base, cfg), Stats()
    nblocks = L.grid_x * L.grid_y
    for b0 in range(0, nblocks, blocks_per_batch):
        _fast_batch(prog, mem, L, cfg, st, b0, min(nblocks, b0 + blocks_per_batch), max_steps)
    return st


def _fast_batch(prog, mem, L, cfg, st, b0, b1, max_steps):
    n = L.block_dim
    nb = b1 - b0
    T = nb * n
    lin = np.repeat(np.arange(b0, b1, dtype=np.int64), n)
    tid = np.tile(np.arange(n, dtype=np.int64), nb)
    lpw = cfg.lanes_per_warp
    sregs = [tid, np.full(T, n), lin % L.grid_x, lin // L.grid_x, np.full(T, L.grid_x), np.full(T, L.grid_y),
             np.full(T, L.arg_base & A.M32), lin % cfg.num_cores, tid // lpw, tid % lpw]
    regs = np.zeros((cfg.num_regs, T), dtype=np.int64)
    smem = np.zeros((nb, cfg.smem_bytes), dtype=np.uint8)
    blk = lin - b0
    pc = np.full(T, L.entry_pc, dtype=np.int64)
    done = np.zeros(T, dtype=bool)
    atbar = np.zeros(T, dtype=bool)
    st.blocks += nb
    while True:
        ready = ~done & ~atbar
        if not ready.any():
            if not atbar.any():
                break
            # release every block whose live threads are all at the barrier
            live_not_bar = np.bincount(blk[~done & ~atbar], minlength=nb)
            rel = (live_not_bar == 0)[blk] & atbar
            if not rel.any():
                raise RuntimeError("barrier deadlock")
            atbar[rel] = False
            continue
        p = int(pc[ready].min())
        sel = np.nonzero(ready & (pc == p))[0]
        st.steps += 1
        st.thread_instructions += len(sel)
        if st.steps > max_steps:
            raise RuntimeError(f"more than {max_steps} steps")
        m, rd, rs, rt, ru, imm = prog.get(p)
        pc[sel] = (p + 1) & 0xFFFF
        if m in ("NOP", "SYNC"):
            continue
        if m == "BAR":
            atbar[sel] = True
            continue
        if m == "RET":
            done[sel] = True
            continue
        if m == "TRAP":
            raise GpuFault(FAULT_TRAP, p, imm)
        if m == "JMP":
            pc[sel] = imm
            continue
        if m in ("BZ", "BNZ"):
            c = regs[rs, sel] == 0
            take = c if m == "BZ" else ~c
            pc[sel[take]] = imm
            continue
        a = regs[rs, sel]
        if m in LOADS or m in STORES or m == "ATOMADD":
            size = LOADS[m][0] if m in LOADS else STORES.get(m, 4)
            addr = (a + (imm if m != "ATOMADD" else 0)) & A.M32
            bad = addr % size != 0
            if bad.any():
                raise GpuFault(1, p, int(addr[bad][0]))
            ridx, off = mem.locate(addr, size)
            if (ridx < 0).any():
                raise GpuFault(2, p, int(addr[ridx < 0][0]))
            if m in LOADS:
                v = np.zeros(len(sel), dtype=np.int64)
                for i, (_, arr) in enumerate(mem.regions):
                    h = ridx == i
                    if h.any():
                        o = off[h]
                        acc = np.zeros(len(o), dtype=np.int64)
                        for k in range(size):
                            acc |= arr[o + k].astype(np.int64) << (8 * k)
                        v[h] = acc
                if LOADS[m][1]:
                    sb = 1 << (8 * size - 1)
                    v = np.where(v & sb, v - (sb << 1), v) & A.M32
                if rd:
                    regs[rd, sel] = v
            elif m in STORES:
                val = regs[rd, sel]
                for i, (_, arr) in enumerate(mem.regions):
                    h = np.nonzero(ridx == i)[0]
                    if len(h):
                        o, vv = off[h], val[h]
                        # highest thread wins: keep the last occurrence of every address
                        _, last = np.unique(o[::-1], return_index=True)
                        keep = len(o) - 1 - last
                        o, vv = o[keep], vv[keep]
                        for k in range(size):
                            arr[o + k] = ((vv >> (8 * k)) & 0xFF).astype(np.uint8)
            else:
                old = np.zeros(len(sel), dtype=np.int64)
                for j in range(len(sel)):
                    ad = int(addr[j])
                    o = mem.read(ad, 4, p)
                    mem.write(ad, 4, o + int(regs[rt, sel[j]]), p)
                    old[j] = o
                if rd:
                    regs[rd, sel] = old
            continue
        if m in ("LDS", "STS"):
            addr = (a + imm) & A.M32
            if (addr % 4).any():
                raise GpuFault(1, p, int(addr[addr % 4 != 0][0]))
            if (addr + 4 > cfg.smem_bytes).any():
                raise GpuFault(2, p, int(addr[addr + 4 > cfg.smem_bytes][0]))
            b = blk[sel]
            if m == "LDS":
                v = np.zeros(len(sel), dtype=np.int64)
                for k in range(4):
                    v |= smem[b, addr + k].astype(np.int64) << (8 * k)
                if rd:
                    regs[rd, sel] = v
            else:
                key = b * cfg.smem_bytes + addr
                _, last = np.unique(key[::-1], return_index=True)
                keep = len(key) - 1 - last
                vv = regs[rd, sel][keep]
                for k in range(4):
                    smem[b[keep], addr[keep] + k] = ((vv >> (8 * k)) & 0xFF).astype(np.uint8)
            continue
        if m == "LUI":
            v = np.full(len(sel), (imm << 16) & A.M32, dtype=np.int64)
        elif m == "S2R":
            v = sregs[imm][sel] & A.M32
        elif m in ("ADDI", "SLTI", "SLTIU", "ANDI", "ORI", "XORI", "SHLI", "SHRI", "SRAI"):
            v = A.valu(m, a, np.full(len(sel), imm & A.M32, dtype=np.int64))
        else:
            v = A.valu(m, a, regs[rt, sel], regs[ru, sel])
        if rd:
            regs[rd, sel] = v
