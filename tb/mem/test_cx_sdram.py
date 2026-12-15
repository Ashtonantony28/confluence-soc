"""cx_sdram_ctrl against cx_sdram_model (ADR 0007): random AXI4 bursts (INCR/FIXED, lengths
1..24 so long bursts are split into chunks, narrow sizes, random strobes, random W gaps and
RREADY back-pressure) checked against a Python byte memory, with a second agent reading
concurrently so reads and writes interleave, for long enough that refresh runs under load.
Passes only if every read matches, the model reports zero command/timing/refresh violations,
the power-up wait was honoured and the refresh count matches 64 ms / 8192.

Environment: CXMEM_SEED, CXMEM_BLOCKS (number of bursts / 10), CXMEM_CLK_PS (must match the
build's CLK_PS).
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Lock, ReadOnly, RisingEdge

BASE = 0x8000_0000
T_INIT_PS, T_REFI_PS = 100_000_000, 64_000_000_000 // 8192


class Master:
    def __init__(self, dut, rnd):
        self.d, self.rnd = dut, rnd
        self.busy_w = self.busy_r = False

    async def edge(self):
        await RisingEdge(self.d.clk)

    async def write(self, addr, size, length, burst, beats):
        d = self.d
        await FallingEdge(d.clk)
        d.s_awid.value, d.s_awaddr.value, d.s_awlen.value = 1, addr, length - 1
        d.s_awsize.value, d.s_awburst.value, d.s_awvalid.value = size, burst, 1
        while True:
            await ReadOnly()
            ok = int(d.s_awready.value)
            await FallingEdge(d.clk)
            if ok:
                break
        d.s_awvalid.value = 0
        for i, (data, strb) in enumerate(beats):
            while self.rnd.random() < 0.2:
                await FallingEdge(d.clk)
            d.s_wdata.value, d.s_wstrb.value = data, strb
            d.s_wlast.value, d.s_wvalid.value = int(i == len(beats) - 1), 1
            while True:
                await ReadOnly()
                ok = int(d.s_wready.value)
                await FallingEdge(d.clk)
                if ok:
                    break
            d.s_wvalid.value = 0
        d.s_bready.value = 1
        while True:
            await ReadOnly()
            ok = int(d.s_bvalid.value)
            await FallingEdge(d.clk)
            if ok:
                break
        d.s_bready.value = 0

    async def read(self, addr, size, length, burst):
        d = self.d
        await FallingEdge(d.clk)
        d.s_arid.value, d.s_araddr.value, d.s_arlen.value = 2, addr, length - 1
        d.s_arsize.value, d.s_arburst.value, d.s_arvalid.value = size, burst, 1
        while True:
            await ReadOnly()
            ok = int(d.s_arready.value)
            await FallingEdge(d.clk)
            if ok:
                break
        d.s_arvalid.value = 0
        out = []
        while len(out) < length:
            d.s_rready.value = int(self.rnd.random() < 0.7)
            await ReadOnly()
            if int(d.s_rready.value) and int(d.s_rvalid.value):
                out.append(int(d.s_rdata.value))
                assert int(d.s_rlast.value) == (len(out) == length), "RLAST"
                assert int(d.s_rid.value) == 2, "RID"
            await FallingEdge(d.clk)
        d.s_rready.value = 0
        return out


def beat_addrs(addr, size, length, burst):
    nb = 1 << size
    a = addr
    for _ in range(length):
        yield a
        if burst == 1:
            a = (a & ~(nb - 1)) + nb


RD_LOCK = None    # the two agents share one AR/R channel; reads overlap the writer's bursts


async def check_read(m, mem, addr, size, length, burst):
    async with RD_LOCK:
        got = await m.read(addr, size, length, burst)
    for k, a in enumerate(beat_addrs(addr, size, length, burst)):
        nb, lane = 1 << size, a & 7
        for b in range(lane & ~(nb - 1), (lane & ~(nb - 1)) + nb):
            exp = mem.get((a & ~7) + b, 0)
            g = (got[k] >> (8 * b)) & 0xFF
            assert g == exp, f"read {addr:#x} beat {k} byte {b}: got {g:#x}, want {exp:#x}"


def random_burst(rnd, region, span):
    size = rnd.choice([3, 3, 3, 2, 1, 0])
    length = rnd.choice([1, 1, 4, 4, 8, rnd.randrange(1, 25)])
    burst = 0 if rnd.random() < 0.1 else 1
    nb = 1 << size
    # stay inside one 4 KiB page (AXI rule)
    a = region + rnd.randrange(span // nb) * nb
    page_end = (a | 0xFFF) + 1
    while burst == 1 and a + length * nb > page_end:
        length = max(1, length // 2)
        if a + length * nb > page_end:
            a = page_end - length * nb
    return a, size, length, burst


@cocotb.test()
async def sdram_random(dut):
    seed = int(os.environ.get("CXMEM_SEED", "1"))
    n = 10 * int(os.environ.get("CXMEM_BLOCKS", "60"))
    clk_ps = int(os.environ.get("CXMEM_CLK_PS", "40000"))
    rnd = random.Random(seed)
    global RD_LOCK
    RD_LOCK = Lock()
    for s in ("awvalid", "wvalid", "bready", "arvalid", "rready", "wlast"):
        getattr(dut, f"s_{s}").value = 0
    dut.rst_n.value = 0
    cocotb.start_soon(Clock(dut.clk, clk_ps, "ps").start())
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    cyc0 = 0
    while not int(dut.init_done.value):
        await RisingEdge(dut.clk)
        cyc0 += 1
    assert cyc0 * clk_ps >= T_INIT_PS, f"init done after {cyc0} clocks: shorter than 100 us"
    mem = {}
    m1, m2 = Master(dut, rnd), Master(dut, random.Random(seed + 99))
    # region B: written first, then read concurrently by agent 2 while agent 1 works on A
    regB = BASE + 0x40_0000
    for k in range(0, 0x400, 64):
        beats = [(rnd.getrandbits(64), 0xFF) for _ in range(8)]
        await m1.write(regB + k, 3, 8, 1, beats)
        for i, (data, _) in enumerate(beats):
            for b in range(8):
                mem[regB + k + 8 * i + b] = (data >> (8 * b)) & 0xFF
    stop = False

    async def reader():
        while not stop:
            a, s, l, b = random_burst(m2.rnd, regB, 0x400)
            await check_read(m2, mem, a, s, l, b)
    bg = cocotb.start_soon(reader())
    t0 = cocotb.utils.get_sim_time("ps")
    for i in range(n):
        # A spans all four banks and several rows: 0x8000_0000 + [0, 64 KiB) and a far row
        region = BASE + (0x7F0_0000 if rnd.random() < 0.2 else 0)
        a, size, length, burst = random_burst(rnd, region, 0x1_0000)
        if os.environ.get("CXMEM_DEBUG"):
            dut._log.info(f"burst {i}: {a:#x} size {size} len {length} burst {burst}")
        if rnd.random() < 0.55:
            beats = []
            for k, ba in enumerate(beat_addrs(a, size, length, burst)):
                nb, lane = 1 << size, ba & 7
                lanes = ((1 << nb) - 1) << (lane & ~(nb - 1))
                strb = lanes if rnd.random() < 0.8 else lanes & rnd.getrandbits(8)
                data = rnd.getrandbits(64)
                beats.append((data, strb))
                for b in range(8):
                    if strb >> b & 1:
                        mem[(ba & ~7) + b] = (data >> (8 * b)) & 0xFF
            await m1.write(a, size, length, burst, beats)
        else:
            await check_read(m1, mem, a, size, length, burst)
    stop = True
    await bg
    elapsed = cocotb.utils.get_sim_time("ps") - t0
    for _ in range(10):
        await RisingEdge(dut.clk)
    viol, refs = int(dut.viol.value), int(dut.refs.value)
    dut._log.info(f"seed {seed} clk {clk_ps} ps: {n} bursts, {int(dut.rds.value)} READ / "
                  f"{int(dut.wrs.value)} WRITE commands, {refs} refreshes in "
                  f"{elapsed / 1e6:.1f} us, {viol} violations")
    assert viol == 0, f"SDRAM model: {viol} violations"
    assert refs >= elapsed // T_REFI_PS - 1, f"only {refs} refreshes in {elapsed} ps"
