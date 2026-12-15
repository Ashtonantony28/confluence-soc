"""CX-1 memory hierarchy, stack test (ADR 0007): L1 ports + L2 + crossbar + SDRAM controller and
model + on-chip SRAM + boot ROM, driven by two Python "fake cores" that honour the core contract
(hart 0: stall; hart 1: clock enable through cf_clk_gate, two fetch ports) and are checked
against a flat reference memory (cx_mem_model.FlatMem).

Checks: every fetch word and load value; uncached device reads issued exactly once (POP
sequence) and writes exactly once (PUSH count/sum); coherence (hart 1 writes, hart 0 reads:
per-word monotonic, message passing through FLAG, exact final values); fence.i after
self-modifying stores; L2 maintenance (clean range -> SDRAM matches, DMA-in + invalidate range
-> new data, flush/clean all); bus errors -> dmem_err; posted store to ROM -> wb_err; the SDRAM
model's legality/timing/refresh checker stays at zero violations.

Environment: CXMEM_SEED (default 1), CXMEM_BLOCKS (default 60), CXMEM_MAX_CYCLES.
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, ReadWrite, RisingEdge, Timer

import cx_mem_model as M

CLK_NS = 40      # 25 MHz


class Shared:
    """Cross-hart coherence bookkeeping (what hart 1 has executed, what hart 0 has seen)."""

    def __init__(self):
        self.ver = [0] * M.NSH          # stores hart 1 has executed (value = version)
        self.flag_seq = 0
        self.snap = {0: [0] * M.NSH}
        self.last = [0] * M.NSH         # hart 0: highest version observed per word
        self.floor = [0] * M.NSH        # hart 0: lower bound from the last FLAG observed
        self.last_flag = 0
        self.done = 0


class Backdoor:
    """SDRAM model backdoor; used between two clock edges only (bd_rdata is combinational, a
    write happens on each rising edge of bd_we)."""

    def __init__(self, dut):
        self.dut = dut

    async def write32(self, addr, val):
        d = self.dut
        d.bd_addr.value = M.sdram_word_addr(addr)
        d.bd_wdata.value = val
        d.bd_we.value = 1
        await Timer(1, "ps")
        d.bd_we.value = 0
        await Timer(1, "ps")

    async def read32(self, addr):
        self.dut.bd_addr.value = M.sdram_word_addr(addr)
        await Timer(1, "ps")
        return int(self.dut.bd_rdata.value)


class FakeCore:
    def __init__(self, dut, hart, prog, mem, sh, bd, log):
        self.dut, self.h, self.p, self.mem, self.sh, self.bd, self.log = dut, hart, prog, mem, sh, bd, log
        self.pc = M.ROM_BASE
        self.loops = {}
        self.halted = False
        self.steps = 0
        self.pops = 0
        self.push_cnt = 0
        self.push_sum = 0
        self.romst = 0
        self.dma_rnd = random.Random(hart + 1000)
        self.stats = {}
        self.trace = None                 # list of (op, clocks since the previous step)
        self.sig = lambda n: getattr(dut, f"h{hart}_{n}")

    def decode(self, word):
        if (word & M.OPMASK) == M.OPBASE and (word & ~M.OPMASK) < len(self.p.ops):
            return self.p.ops[word & ~M.OPMASK]
        return M.Op("NOP")

    def store_data(self, op):
        if op.kind == "SHST":
            return self.sh.ver[op.arg] + 1
        if op.kind == "FLAGST":
            return self.sh.flag_seq + 1
        return op.data

    READS = {"LD", "ERR", "SHLD", "FLAGLD", "FINAL", "SPIN", "POP", "MWAIT"}
    WRITES = {"ST", "PUSH", "PATCH", "ROMST", "MMIO_W", "DONEST", "SHST", "FLAGST"}
    SIMPLE = {"NOP", "LD", "ST", "POP", "PUSH"}       # may issue in slot 1 (hart 1)

    def drive(self, op):
        s = self.sig
        req = op.kind in self.READS or op.kind in self.WRITES
        s("dmem_req").value = int(req)
        s("dmem_we").value = int(op.kind in self.WRITES)
        s("dmem_addr").value = op.addr if req else 0
        s("dmem_size").value = {1: 0, 2: 1, 4: 2, 8: 3}.get(op.size, 0) if req else 0
        s("dmem_wdata").value = (self.store_data(op) & ((1 << 64) - 1)) if req else 0
        s("fencei").value = int(op.kind == "FENCEI")

    def fail(self, msg):
        raise AssertionError(f"hart {self.h} pc {self.pc:#x} step {self.steps}: {msg}")

    async def commit(self, op, rdata, err):
        """The core edge: check the result, update the reference model, return the next pc."""
        sh, mem = self.sh, self.mem
        mask = (1 << (8 * op.size)) - 1 if op.size else 0
        nxt = self.pc + 4
        k = op.kind
        if k in ("LD",):
            exp = mem.read(op.addr, op.size)
            if err or (rdata & mask) != exp:
                self.fail(f"LD {op.addr:#x}/{op.size}: got {rdata & mask:#x} err={err}, want {exp:#x}")
        elif k == "ERR":
            if not err:
                self.fail(f"access {op.addr:#x}/{op.size} should fault")
        elif err and (k in self.READS or k in self.WRITES):
            self.fail(f"{k} {op.addr:#x}: unexpected dmem_err")
        if k in ("ST", "PATCH"):
            mem.write(op.addr, op.size, op.data)
        elif k == "POP":
            exp = M.SEQ_BASE[self.h] + self.pops
            if (rdata & mask) != exp:
                self.fail(f"POP read {rdata & mask:#x}, want {exp:#x} (device read not exactly once)")
            self.pops += 1
        elif k == "PUSH":
            self.push_cnt += 1
            self.push_sum = (self.push_sum + op.data) & 0xFFFF_FFFF
        elif k == "ROMST":
            self.romst += 1
        elif k == "SHST":
            sh.ver[op.arg] += 1
            mem.write(op.addr, 8, sh.ver[op.arg])
        elif k == "FLAGST":
            sh.flag_seq += 1
            sh.snap[sh.flag_seq] = list(sh.ver)
            mem.write(op.addr, 8, sh.flag_seq)
        elif k == "DONEST":
            sh.done = 1
            mem.write(op.addr, 8, 1)
        elif k == "SHLD":
            i, v = op.arg, rdata
            lo = max(sh.last[i], sh.floor[i])
            if not lo <= v <= sh.ver[i]:
                self.fail(f"coherence: SHARED[{i}] read {v}, allowed [{lo}, {sh.ver[i]}]")
            sh.last[i] = v
        elif k == "FLAGLD":
            v = rdata
            if not sh.last_flag <= v <= sh.flag_seq:
                self.fail(f"coherence: FLAG read {v}, allowed [{sh.last_flag}, {sh.flag_seq}]")
            sh.last_flag = v
            sh.floor = [max(a, b) for a, b in zip(sh.floor, sh.snap[v])]
        elif k == "SPIN":
            if rdata not in (0, 1):
                self.fail(f"DONE read {rdata}")
            if rdata == 0:
                nxt = self.pc
        elif k == "FINAL":
            if rdata != sh.ver[op.arg]:
                self.fail(f"coherence: final SHARED[{op.arg}] = {rdata}, want {sh.ver[op.arg]}")
        elif k == "MWAIT":
            if (rdata & 1) or self.dma_busy:
                nxt = self.pc
        elif k == "DMA_WRITE":
            self.dma_busy = True
            for a in range(op.addr, op.addr + op.size, 4):
                v = self.dma_rnd.getrandbits(32)
                mem.write(a, 4, v)
                await self.bd.write32(a, v)
            self.dma_busy = False
        elif k == "CHECK_BD":
            for a in range(op.addr, op.addr + op.size, 4):
                got, exp = await self.bd.read32(a), mem.read(a, 4)
                if got != exp:
                    self.fail(f"SDRAM after clean: [{a:#x}] = {got:#x}, want {exp:#x}")
        elif k == "JUMP":
            nxt = op.target
        elif k == "LOOP":
            left = self.loops.get(self.pc, op.count)
            if left > 0:
                self.loops[self.pc] = left - 1
                nxt = op.target
            else:
                self.loops.pop(self.pc, None)
        elif k == "HALT":
            self.halted = True
            nxt = self.pc
        self.stats[k] = self.stats.get(k, 0) + 1
        return nxt

    dma_busy = False

    async def run(self, max_cycles):
        d, s = self.dut, self.sig
        two = self.h == 1
        pending_bd = None
        since = 0
        for _ in range(max_cycles):
            await FallingEdge(d.clk)
            since += 1
            if pending_bd is not None:          # backdoor work between two clock edges
                op, rdata, err = pending_bd
                self.pc = await self.commit(op, rdata, err)
                pending_bd = None
            if self.halted and self.h == 0 and self.sh_other_halted():
                return
            s("imem_addr").value = self.pc
            if two:
                s("imem_addr1").value = self.pc + 4
            await ReadWrite()
            w0 = int(s("imem_rdata").value)
            op0 = self.decode(w0)
            op, dual = op0, False
            if two and op0.kind == "NOP":
                op1 = self.decode(int(s("imem_rdata1").value))
                if op1.kind in self.SIMPLE and op1.kind != "NOP":
                    op, dual = op1, True
            self.drive(op)
            await ReadOnly()
            go = int(s("core_clk_en").value) if two else (not int(s("stall").value))
            if not go:
                continue
            # ---- the core takes this cycle's values at the next edge ----
            self.steps += 1
            if self.trace is not None:
                self.trace.append((op, since))
            since = 0
            if w0 != self.mem.read(self.pc, 4) or int(s("imem_err").value):
                self.fail(f"fetch {w0:#010x} err={int(s('imem_err').value)}, want {self.mem.read(self.pc, 4):#010x}")
            if dual:
                w1 = int(s("imem_rdata1").value)
                if w1 != self.mem.read(self.pc + 4, 4) or int(s("imem_err1").value):
                    self.fail(f"fetch1 {w1:#010x}, want {self.mem.read(self.pc + 4, 4):#010x}")
            rdata, err = int(s("dmem_rdata").value), int(s("dmem_err").value)
            if op.kind in ("DMA_WRITE", "CHECK_BD"):
                pending_bd = (op, rdata, err)   # needs writes: do it after the falling edge
                continue
            nxt = await self.commit(op, rdata, err)
            self.pc = nxt + (4 if dual else 0)
        self.fail(f"timeout after {max_cycles} cycles (stats {self.stats})")

    def sh_other_halted(self):
        return self.other.halted


async def count_pulses(clk, sig, box, key):
    while True:
        await RisingEdge(clk)
        if int(sig.value):
            box[key] += 1


async def count_edges(sig, box, key):
    while True:
        await RisingEdge(sig)
        box[key] += 1


async def reset(dut):
    for h in (0, 1):
        for n in ("imem_addr", "dmem_req", "dmem_we", "dmem_addr", "dmem_size", "dmem_wdata", "fencei"):
            getattr(dut, f"h{h}_{n}").value = 0
    dut.h1_imem_addr1.value = 0
    dut.bd_we.value = 0
    dut.bd_addr.value = 0
    dut.bd_wdata.value = 0
    dut.rst_n.value = 0
    cocotb.start_soon(Clock(dut.clk, CLK_NS, "ns").start())
    for _ in range(5):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)


async def load_code(dut, bd, prog):
    for pc, w in prog.code.items():
        await bd.write32(pc, w)


@cocotb.test()
async def stack_random(dut):
    seed = int(os.environ.get("CXMEM_SEED", "1"))
    blocks = int(os.environ.get("CXMEM_BLOCKS", "60"))
    max_cycles = int(os.environ.get("CXMEM_MAX_CYCLES", "400000"))
    mem, sh = M.FlatMem(), Shared()
    progs = [M.gen_program(h, seed, blocks) for h in (0, 1)]
    for p in progs:
        for pc, w in p.code.items():
            mem.write(pc, 4, w)
    bd = Backdoor(dut)
    await reset(dut)                      # still in reset: load the code through the backdoor
    for p in progs:
        await load_code(dut, bd, p)
    await RisingEdge(dut.clk)
    dut.rst_n.value = 1                   # the fake cores start at the next falling edge
    cores = [FakeCore(dut, h, progs[h], mem, sh, bd, dut._log) for h in (0, 1)]
    cores[0].other, cores[1].other = cores[1], cores[0]
    box = {"wb0": 0, "wb1": 0, "gclk": 0}
    cocotb.start_soon(count_pulses(dut.clk, dut.h0_wb_err, box, "wb0"))
    cocotb.start_soon(count_pulses(dut.clk, dut.h1_wb_err, box, "wb1"))
    cocotb.start_soon(count_edges(dut.h1_gclk, box, "gclk"))
    t1 = cocotb.start_soon(cores[1].run(max_cycles))
    await cores[0].run(max_cycles)
    t1.cancel()
    # both cores stopped at this falling edge: every step so far has had its clock edge
    gclk_edges = box["gclk"]
    await FallingEdge(dut.clk)
    # ---- end-of-run checks ----
    for h, c in enumerate(cores):
        assert int(getattr(dut, f"pop_cnt{h}").value) == c.pops, f"hart {h}: device saw {int(getattr(dut, f'pop_cnt{h}').value)} POP reads, core executed {c.pops}"
        assert int(getattr(dut, f"push_cnt{h}").value) == c.push_cnt, f"hart {h}: PUSH count"
        assert int(getattr(dut, f"push_sum{h}").value) == c.push_sum, f"hart {h}: PUSH data"
    assert box["wb0"] == cores[0].romst, f"hart 0: {box['wb0']} wb_err pulses for {cores[0].romst} ROM stores"
    assert box["wb1"] == cores[1].romst, "hart 1: unexpected wb_err"
    assert gclk_edges == cores[1].steps, f"hart 1 gated clock: {gclk_edges} edges for {cores[1].steps} steps"
    viol = int(dut.sd_viol.value)
    assert viol == 0, f"SDRAM model reported {viol} violations"
    l2 = dut.u_mem.u_l2
    dut._log.info(f"seed {seed}: hart0 {cores[0].steps} steps {cores[0].stats}")
    dut._log.info(f"seed {seed}: hart1 {cores[1].steps} steps {cores[1].stats}")
    dut._log.info(f"L2 hits {int(l2.cnt_hit.value)} misses {int(l2.cnt_miss.value)} "
                  f"write-backs {int(l2.cnt_wb.value)}; SDRAM refreshes {int(dut.sd_refs.value)}, "
                  f"violations {viol}")


def latency_programs():
    """Directed programs for the latency table in docs/computer/MEMORY.md."""
    progs = [M.Program(0), M.Program(1)]
    for p in progs:
        p.add(M.Op("NOP"))
        p.add(M.Op("JUMP", target=M.CODE_BASE[p.hart]))
    sections = []
    pc = M.CODE_BASE[0]
    p = progs[0]

    def emit(op, tag):
        nonlocal pc
        p.code[pc] = p.add(op)
        op.arg = tag
        pc += 4

    start = pc
    for _ in range(32):
        emit(M.Op("NOP"), "nop")                       # I$ hits after the first pass
    emit(M.Op("LOOP", target=start, count=3), "loop")
    x = M.PRIV[0]
    for _ in range(16):
        emit(M.Op("LD", addr=x, size=8), "ld_same")    # D$ hits after the first
    for k in range(16):
        emit(M.Op("ST", addr=x + 8 * k, size=8, data=k), "st_seq")
    region = M.PRIV[0] + 0x8000
    for rep in ("l2miss", "l2hit"):                    # 16 KiB at a line stride: 2x the L1 D$
        for k in range(512):
            emit(M.Op("LD", addr=region + 32 * k, size=8), rep)
    emit(M.Op("HALT"), "halt")
    q = progs[1]
    q.code[M.CODE_BASE[1]] = q.add(M.Op("DONEST", addr=M.DONE, size=8, data=1))
    q.code[M.CODE_BASE[1] + 4] = q.add(M.Op("HALT"))
    return progs


@cocotb.test()
async def latency(dut):
    """Clocks per instruction for hits and misses at each level (modelled, 25 MHz)."""
    mem, sh = M.FlatMem(), Shared()
    progs = latency_programs()
    for p in progs:
        for pc, w in p.code.items():
            mem.write(pc, 4, w)
    bd = Backdoor(dut)
    await reset(dut)
    for p in progs:
        await load_code(dut, bd, p)
    await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    cores = [FakeCore(dut, h, progs[h], mem, sh, bd, dut._log) for h in (0, 1)]
    cores[0].other, cores[1].other = cores[1], cores[0]
    cores[0].trace = []
    t1 = cocotb.start_soon(cores[1].run(200000))
    await cores[0].run(200000)
    t1.cancel()
    groups = {}
    for op, n in cores[0].trace:
        if isinstance(op.arg, str):
            groups.setdefault(op.arg, []).append(n)
    rows = []
    for tag, ns in groups.items():
        tail = ns[len(ns) // 2:] if tag in ("nop", "ld_same") else ns
        med = sorted(tail)[len(tail) // 2]
        rows.append(f"{tag:8s} n={len(ns):4d} median={med:3d} mean={sum(tail) / len(tail):6.2f} "
                    f"clocks (min {min(tail)}, max {max(tail)}; includes I-fetch misses)")
    for r in rows:
        dut._log.info("LATENCY " + r)
    assert int(dut.sd_viol.value) == 0
