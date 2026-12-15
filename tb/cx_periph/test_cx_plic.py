"""cx_plic against the SiFive PLIC layout and the RISC-V PLIC spec v1.0.0 claim/complete rules.

A Python reference model (PlicModel) predicts claim IDs and eip for random priorities, enables,
thresholds and source levels; the DUT must agree on every claim and every cycle's eip.
"""
import random

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

from cxtb import Apb, start

NSRC, NCTX = 31, 3
PRIO, PEND, EN, CTX = 0x0, 0x1000, 0x2000, 0x200000


def en_addr(c):
    return EN + 0x80 * c


def thr_addr(c):
    return CTX + 0x1000 * c


def claim_addr(c):
    return CTX + 0x1000 * c + 4


class PlicModel:
    def __init__(self):
        self.prio = [0] * (NSRC + 1)
        self.pending = [False] * (NSRC + 1)
        self.active = [False] * (NSRC + 1)
        self.enable = [[False] * (NSRC + 1) for _ in range(NCTX)]
        self.thr = [0] * NCTX

    def gateway(self, levels):
        for s in range(1, NSRC + 1):
            if levels[s] and not self.pending[s] and not self.active[s]:
                self.pending[s] = True

    def best(self, c):
        bid, bp = 0, 0
        for s in range(1, NSRC + 1):
            if self.pending[s] and self.enable[c][s] and self.prio[s] > bp:
                bid, bp = s, self.prio[s]
        return bid, bp

    def eip(self, c):
        bid, bp = self.best(c)
        return int(bid != 0 and bp > self.thr[c])

    def claim(self, c):
        bid, _ = self.best(c)
        if bid:
            self.pending[bid] = False
            self.active[bid] = True
        return bid

    def complete(self, c, s):
        if 1 <= s <= NSRC and self.enable[c][s]:
            self.active[s] = False


async def setup(dut):
    dut.src.value = 0
    await start(dut)
    return Apb(dut)


@cocotb.test()
async def layout_and_reset(dut):
    apb = await setup(dut)
    assert await apb.read(PRIO) == 0                      # source 0 does not exist
    for s in (1, 17, 31):
        await apb.write(PRIO + 4 * s, 0xFFFFFFFF)
        assert await apb.read(PRIO + 4 * s) == 7           # 3 priority bits
    for c in range(NCTX):
        await apb.write(en_addr(c), 0xFFFFFFFF)
        assert await apb.read(en_addr(c)) == 0xFFFFFFFE    # bit 0 hardwired 0
        await apb.write(thr_addr(c), 5)
        assert await apb.read(thr_addr(c)) == 5
        assert await apb.read(claim_addr(c)) == 0
    assert await apb.read(PEND) == 0
    assert int(dut.eip.value) == 0


@cocotb.test()
async def priority_threshold_and_ties(dut):
    """Directed: higher priority wins, ties go to the lower ID, threshold masks eip only."""
    apb = await setup(dut)
    for s, p in ((3, 2), (5, 6), (9, 6), (12, 1)):
        await apb.write(PRIO + 4 * s, p)
    await apb.write(en_addr(1), (1 << 3) | (1 << 5) | (1 << 9) | (1 << 12))
    dut.src.value = (1 << 3) | (1 << 5) | (1 << 9) | (1 << 12)
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
    assert await apb.read(PEND) == (1 << 3) | (1 << 5) | (1 << 9) | (1 << 12)
    assert (int(dut.eip.value) >> 1) & 1 == 1 and int(dut.eip.value) & 0b101 == 0
    await apb.write(thr_addr(1), 6)
    assert (int(dut.eip.value) >> 1) & 1 == 0, "threshold 6 masks priority-6 sources"
    await apb.write(thr_addr(1), 5)
    assert (int(dut.eip.value) >> 1) & 1 == 1
    dut.src.value = 0                                        # sources drop; pending stays
    assert await apb.read(claim_addr(1)) == 5, "tie on priority 6 goes to the lower ID"
    assert await apb.read(claim_addr(1)) == 9
    assert await apb.read(claim_addr(1)) == 3                # priority 2 > threshold? no, but claimable
    assert (int(dut.eip.value) >> 1) & 1 == 0
    # gateway: source 5 high again while in service does not re-pend until completion
    dut.src.value = 1 << 5
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
    assert (await apb.read(PEND) >> 5) & 1 == 0
    await apb.write(claim_addr(0), 5)                        # completion from a context where 5 is
    await RisingEdge(dut.clk)                                # not enabled is ignored
    assert (await apb.read(PEND) >> 5) & 1 == 0
    await apb.write(claim_addr(1), 5)                        # proper completion re-arms the gateway
    await RisingEdge(dut.clk)
    assert (await apb.read(PEND) >> 5) & 1 == 1
    assert await apb.read(claim_addr(1)) == 5


@cocotb.test()
async def random_vs_model(dut):
    """Random levels, priorities, enables and thresholds on all three contexts vs PlicModel."""
    seed = cocotb.RANDOM_SEED
    rng = random.Random(seed)
    apb = await setup(dut)
    m = PlicModel()
    levels = [0] * (NSRC + 1)
    checks = 0

    async def check_eip():
        # the gateway re-pends a completed, still-high source one clock after the completion
        await RisingEdge(dut.clk)
        await ReadOnly()
        for c in range(NCTX):
            assert (int(dut.eip.value) >> c) & 1 == m.eip(c), f"eip[{c}] model {m.eip(c)}"
        await RisingEdge(dut.clk)

    for s in range(1, NSRC + 1):
        m.prio[s] = rng.randrange(8)
        await apb.write(PRIO + 4 * s, m.prio[s])
    for c in range(NCTX):
        mask = rng.getrandbits(32) & ~1
        m.enable[c] = [bool((mask >> s) & 1) for s in range(NSRC + 1)]
        await apb.write(en_addr(c), mask)
    in_service = {c: [] for c in range(NCTX)}
    for step in range(400):
        # sources change level; the gateway samples once per clock (the model at the same edge)
        if rng.random() < 0.3:
            s = rng.randrange(1, NSRC + 1)
            levels[s] ^= 1
            dut.src.value = sum(levels[i] << i for i in range(1, NSRC + 1))  # bit s = source s
            await RisingEdge(dut.clk)
            m.gateway(levels)
        op = rng.random()
        c = rng.randrange(NCTX)
        if op < 0.45:
            got = await apb.read(claim_addr(c))
            want = m.claim(c)
            assert got == want, f"step {step} ctx {c}: claim {got} model {want}"
            if got:
                in_service[c].append(got)
            checks += 1
        elif op < 0.8 and in_service[c]:
            s = in_service[c].pop(rng.randrange(len(in_service[c])))
            await apb.write(claim_addr(c), s)
            m.complete(c, s)
        elif op < 0.9:
            m.thr[c] = rng.randrange(8)
            await apb.write(thr_addr(c), m.thr[c])
        else:
            s = rng.randrange(1, NSRC + 1)
            m.prio[s] = rng.randrange(8)
            await apb.write(PRIO + 4 * s, m.prio[s])
        m.gateway(levels)                   # gateways run every clock of the APB access too
        await check_eip()
        m.gateway(levels)
        pend = await apb.read(PEND)
        m.gateway(levels)
        assert pend == sum(int(m.pending[s]) << s for s in range(1, NSRC + 1)), f"step {step} pending"
    assert checks > 100
