"""cx_clint against the SiFive CLINT layout (FU540-C000 manual ch. 9): msip, mtimecmp, mtime."""
import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

from cxtb import Apb, start

MSIP, MTIMECMP, MTIME = 0x0000, 0x4000, 0xBFF8
NHART = 2


@cocotb.test()
async def reset_and_layout(dut):
    await start(dut)
    apb = Apb(dut)
    for h in range(NHART):
        assert await apb.read(MSIP + 4 * h) == 0
        assert await apb.read(MTIMECMP + 8 * h) == 0xFFFFFFFF
        assert await apb.read(MTIMECMP + 8 * h + 4) == 0xFFFFFFFF
    assert int(dut.mtip.value) == 0 and int(dut.msip.value) == 0
    t0 = await apb.read(MTIME)
    t1 = await apb.read(MTIME)
    assert t1 - t0 == 2, "mtime advances once per clock (2-cycle APB access)"
    assert int(dut.mtime.value) > 0


@cocotb.test()
async def msip_per_hart(dut):
    await start(dut)
    apb = Apb(dut)
    for h in range(NHART):
        await apb.write(MSIP + 4 * h, 1)
        assert int(dut.msip.value) == 1 << h
        assert await apb.read(MSIP + 4 * h) == 1
        await apb.write(MSIP + 4 * h, 0xFFFFFFFE)       # only bit 0 is implemented
        assert int(dut.msip.value) == 0


@cocotb.test()
async def timer_interrupt(dut):
    """mtip[h] rises exactly when mtime reaches mtimecmp[h]; rewriting mtimecmp clears it."""
    await start(dut)
    apb = Apb(dut)
    for h in range(NHART):
        now = int(dut.mtime.value)
        cmp_ = now + 200
        await apb.write(MTIMECMP + 8 * h + 4, cmp_ >> 32)
        await apb.write(MTIMECMP + 8 * h, cmp_ & 0xFFFFFFFF)
        assert (int(dut.mtip.value) >> h) & 1 == 0
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            t = int(dut.mtime.value)
            tip = (int(dut.mtip.value) >> h) & 1
            assert tip == int(t >= cmp_), f"mtime={t} cmp={cmp_} mtip={tip}"
            if tip:
                break
        await RisingEdge(dut.clk)
        await apb.write(MTIMECMP + 8 * h, 0xFFFFFFFF)
        await apb.write(MTIMECMP + 8 * h + 4, 0xFFFFFFFF)
        assert (int(dut.mtip.value) >> h) & 1 == 0


@cocotb.test()
async def mtime_write_and_untorn_read(dut):
    """mtime is writable; a lo-then-hi read across a 32-bit carry returns a consistent value."""
    await start(dut)
    apb = Apb(dut)
    await apb.write(MTIME + 4, 0x12)
    await apb.write(MTIME, 0xFFFFFFF0)               # carry into the high word in ~16 cycles
    for _ in range(8):
        lo = await apb.read(MTIME)
        hi = await apb.read(MTIME + 4)
        v = (hi << 32) | lo
        now = int(dut.mtime.value)
        assert 0 <= now - v < 16, f"torn read {v:#x} vs {now:#x}"
    assert int(dut.mtime.value) >> 32 == 0x13
    # a lone high-word read is live, not a stale snapshot
    await apb.read(MTIME)
    await apb.read(MSIP)
    await apb.write(MTIME + 4, 0x55)
    assert await apb.read(MTIME + 4) == 0x55
    await ClockCycles(dut.clk, 2)
