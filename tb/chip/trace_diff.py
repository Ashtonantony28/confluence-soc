#!/usr/bin/env python3
"""Diff an RTL commit log (Vcx1_tb +commit_log=FILE) against a cx1-emu --trace log (ADR 0011).

    python3 tb/chip/trace_diff.py RTL.trace EMU.trace [--hart 0] [--start-pc 0x80000000]
                                  [--window 50000] [--sync 8] [--max-resync N]

Both logs use the Spike commit format (ferrite/emu/README.md "Commit trace"). The emulator is
functional (1 instruction = 1 mtime tick, devices answer at once) and the RTL is timed, so some
differences are expected and are *not* bugs:

  * polling loops (UART LSR, L2 busy, display, timers) run a different number of iterations;
  * reads of time: `time`/`cycle`/`instret` CSRs and CLINT mtime, device status registers;
  * interrupts arrive at different instructions.

The tool walks both logs in lock step from the first commit at --start-pc. Where the pc/insn
streams split it looks ahead (--window lines) for the nearest point where --sync consecutive
commits agree again and records a *resync* (with both skipped spans summarised). A value mismatch
on the same pc/insn is reported unless it reads a register tainted by such a value, or the instruction is a time/counter CSR (or mip/sip) read
or an M-mode load from below 0x8000_0000 (MMIO; in S/U mode addresses are virtual, so those loads
are compared). The first divergence that is not one of the expected kinds
is printed with context, and the exit status is 1. Exit 0: no unexplained divergence.
"""
from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass

LINE = re.compile(
    r"core\s+(\d+): (\d) 0x([0-9a-f]+) \(0x([0-9a-f]+)\)"
    r"(?: ([xf])(\d+)\s+0x([0-9a-f]+))?(.*)$")
TRAP = re.compile(r"core\s+(\d+): (exception|interrupt) cause 0x([0-9a-f]+)(?: tval 0x([0-9a-f]+))? epc 0x([0-9a-f]+)")
MEM = re.compile(r" mem 0x([0-9a-f]+)(?: 0x([0-9a-f]+))?")
# cycle/time/instret, mip/sip, and misa (the RTL sets X for Xmlacc, the emulator does not)
VOLATILE_CSRS = {0xC00, 0xC01, 0xC02, 0xB00, 0xB02, 0x344, 0x144, 0x301}
MMIO_TOP = 0x8000_0000


@dataclass
class Rec:
    n: int            # line number in its file
    text: str
    kind: str         # "commit" | "exception" | "interrupt"
    priv: int = 3
    pc: int = 0
    insn: int = 0
    rd: str | None = None
    val: int | None = None
    mem: list | None = None
    cause: int = 0

    def key(self):
        return (self.kind, self.pc, self.insn) if self.kind == "commit" else (self.kind, self.cause, self.pc)


def parse(path: str, hart: int):
    out = []
    with open(path, errors="replace") as f:
        for n, line in enumerate(f, 1):
            line = line.rstrip("\n")
            m = LINE.match(line)
            if m:
                if int(m.group(1)) != hart:
                    continue
                r = Rec(n, line, "commit", int(m.group(2)), int(m.group(3), 16), int(m.group(4), 16))
                if m.group(5):
                    r.rd, r.val = f"{m.group(5)}{m.group(6)}", int(m.group(7), 16)
                r.mem = [(int(a, 16), int(v, 16) if v else None) for a, v in MEM.findall(m.group(8))]
                out.append(r)
                continue
            m = TRAP.match(line)
            if m and int(m.group(1)) == hart:
                out.append(Rec(n, line, m.group(2), pc=int(m.group(5), 16), cause=int(m.group(3), 16)))
    return out


def volatile(r: Rec) -> bool:
    """A commit whose result legitimately differs between a timed and an untimed model."""
    if r.kind != "commit":
        return False
    op = r.insn & 0x7F
    if op == 0x73 and (r.insn >> 12) & 3:                    # csrr*
        return (r.insn >> 20) in VOLATILE_CSRS
    if r.mem and all(v is None for _, v in r.mem):           # a load
        return r.mem[0][0] < MMIO_TOP and r.priv == 3        # M-mode: address is physical
    return False


def sources(insn: int) -> set:
    """Conservative set of integer source registers (both rs fields, every compressed form)."""
    if insn & 3 == 3:
        return {(insn >> 15) & 31, (insn >> 20) & 31}
    return {(insn >> 7) & 31, (insn >> 2) & 31, 8 + ((insn >> 7) & 7), 8 + ((insn >> 2) & 7), 2}


def resync(a, b, i, j, window, sync):
    """Smallest (di + dj) such that a[i+di : +sync] and b[j+dj : +sync] agree on pc/insn."""
    best = None
    ka = [x.key() for x in a[i:i + window + sync]]
    kb = [x.key() for x in b[j:j + window + sync]]
    index = {}
    for dj in range(min(window, len(kb))):
        index.setdefault(kb[dj], []).append(dj)
    for di in range(min(window, len(ka))):
        if best is not None and di >= best[0] + best[1]:
            break
        for dj in index.get(ka[di], []):
            if best is not None and di + dj >= best[0] + best[1]:
                break
            if ka[di:di + sync] == kb[dj:dj + sync] and len(ka[di:di + sync]) == sync:
                best = (di, dj)
                break
    return best


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("rtl")
    ap.add_argument("emu")
    ap.add_argument("--hart", type=int, default=0)
    ap.add_argument("--start-pc", default="0x80000000")
    ap.add_argument("--window", type=int, default=50000)
    ap.add_argument("--sync", type=int, default=8)
    ap.add_argument("--max-resync", type=int, default=100000)
    ap.add_argument("--context", type=int, default=6)
    a_ = ap.parse_args()
    a, b = parse(a_.rtl, a_.hart), parse(a_.emu, a_.hart)
    sp = int(a_.start_pc, 0)
    ia = next((k for k, r in enumerate(a) if r.kind == "commit" and r.pc == sp), None)
    ib = next((k for k, r in enumerate(b) if r.kind == "commit" and r.pc == sp), None)
    if ia is None or ib is None:
        print(f"trace_diff: start pc {sp:#x} not in {'RTL' if ia is None else 'emulator'} log")
        return 2
    i, j, resyncs, matched, vol = ia, ib, 0, 0, 0
    first_resync = None
    tmem: set = set()                                        # addresses holding such values
    tainted: set = set()                                     # registers holding timing-dependent values

    def show(tag, recs, k):
        lo = max(0, k - a_.context)
        for r in recs[lo:k + 2]:
            print(f"  {tag}{'>' if r is recs[k] else ' '} {r.n:>9}: {r.text}")

    while i < len(a) and j < len(b):
        ra, rb = a[i], b[j]
        if ra.key() == rb.key():
            src_tainted = ra.kind == "commit" and (
                bool({f"x{r}" for r in sources(ra.insn) if r} & tainted)
                or any(v is None and m in tmem for m, v in ra.mem))
            if ra.kind == "commit":                          # memory taint follows stores
                for m, v in ra.mem:
                    if v is not None:
                        (tmem.add if src_tainted else tmem.discard)(m)
            if ra.kind == "commit" and (volatile(ra) or src_tainted):
                vol += 1
                if ra.rd:
                    tainted.add(ra.rd)                       # timing-dependent from here on
            elif ra.kind == "commit":
                same = (ra.rd == rb.rd and ra.val == rb.val and ra.priv == rb.priv
                        and [m[0] for m in ra.mem] == [m[0] for m in rb.mem]
                        and [m[1] for m in ra.mem] == [m[1] for m in rb.mem])
                if not same:
                    print(f"trace_diff: VALUE divergence after {matched} matching commits "
                          f"({resyncs} timing resyncs)")
                    print(f"  pc {ra.pc:#x} insn {ra.insn:#x} priv RTL {ra.priv} emu {rb.priv}")
                    print(f"  RTL: {ra.rd} = {ra.val if ra.val is None else hex(ra.val)} mem {ra.mem}")
                    print(f"  emu: {rb.rd} = {rb.val if rb.val is None else hex(rb.val)} mem {rb.mem}")
                    show("RTL", a, i)
                    show("emu", b, j)
                    return 1
                tainted.discard(ra.rd)
            matched += 1
            i += 1
            j += 1
            continue
        s = resync(a, b, i, j, a_.window, a_.sync)
        if s is None and (len(a) - i <= a_.window or len(b) - j <= a_.window) and \
                len({r.pc for r in a[i:i + a_.window]}) <= 64 and len({r.pc for r in b[j:j + a_.window]}) <= 64:
            print(f"trace_diff: logs end inside a timing divergence (a polling loop) after {matched} "
                  f"matching commits, {resyncs} timing resyncs, {vol} volatile values skipped")
            return 0
        if s is None or resyncs >= a_.max_resync:
            print(f"trace_diff: CONTROL divergence after {matched} matching commits "
                  f"({resyncs} timing resyncs, {vol} volatile values skipped)")
            show("RTL", a, i)
            show("emu", b, j)
            return 1
        if first_resync is None:
            first_resync = (a[i].n, b[j].n, s)
        resyncs += 1
        for r in a[i:i + s[0]] + b[j:j + s[1]]:          # what the skipped spans wrote is suspect
            if r.kind == "commit":
                if r.rd:
                    tainted.add(r.rd)
                tmem.update(m for m, v in r.mem if v is not None)
        i += s[0]
        j += s[1]
    print(f"trace_diff: no unexplained divergence: {matched} commits matched, {resyncs} timing "
          f"resyncs, {vol} volatile values skipped; RTL {len(a) - i} / emu {len(b) - j} lines left")
    if first_resync:
        print(f"  first resync at RTL line {first_resync[0]}, emu line {first_resync[1]} "
              f"(skipped {first_resync[2][0]} / {first_resync[2][1]})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
