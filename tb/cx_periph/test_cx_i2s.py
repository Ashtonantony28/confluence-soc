"""cx_i2s (Ferrite SPEC v0.4 sec. 6.4): register map, FIFO level/flags, the I2S frame decoded at
the pins (Philips format: LRCLK low = left, MSB one BCLK after the LRCLK edge, 16 bits in a
32-bit slot), BCLK = clk / (2 (DIV + 1)), underrun playing zeros, FIFO-low interrupt, flush."""
import random

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

from cxtb import Apb, start

CTRL, CLK_DIV, FIFO, STATUS = 0x0, 0x4, 0x8, 0xC
DEPTH = 256


async def setup(dut):
    dut.pprot.value = 0
    await start(dut)
    return Apb(dut)


async def capture_frames(dut, n):
    """Sample SD on BCLK rising edges; return n (left, right) pairs and the BCLK period in clocks."""
    bits, lr, t = [], [], []
    clk_count = [0]

    async def count():
        while True:
            await RisingEdge(dut.clk)
            clk_count[0] += 1
    c = cocotb.start_soon(count())
    # align to a left slot: LRCLK falls (right -> left)
    await FallingEdge(dut.i2s_lrclk)
    while len(bits) < 64 * n:
        await RisingEdge(dut.i2s_bclk)
        bits.append(int(dut.i2s_sd.value))
        lr.append(int(dut.i2s_lrclk.value))
        t.append(clk_count[0])
    c.cancel()
    frames = []
    for f in range(n):
        fb, fl = bits[64 * f:64 * f + 64], lr[64 * f:64 * f + 64]
        assert fl == [0] * 32 + [1] * 32, "LRCLK: 32 BCLKs left (low), 32 right (high)"
        assert fb[0] == 0 and fb[17:32] == [0] * 15 and fb[32] == 0 and fb[49:] == [0] * 15
        left = int("".join(map(str, fb[1:17])), 2)
        right = int("".join(map(str, fb[33:49])), 2)
        frames.append((left, right))
    return frames, t[1] - t[0]


@cocotb.test()
async def registers_and_fifo(dut):
    apb = await setup(dut)
    assert await apb.read(CTRL) == 0
    assert await apb.read(CLK_DIV) == 3
    st = await apb.read(STATUS)
    assert st & 0b111 == 0b110 and st >> 16 == 0, f"empty, below half: {st:#x}"
    for i in range(DEPTH):
        await apb.write(FIFO, i)
    st = await apb.read(STATUS)
    assert st & 0b111 == 0b001 and st >> 16 == DEPTH, f"full: {st:#x}"
    await apb.write(FIFO, 0xDEAD)                      # dropped
    assert (await apb.read(STATUS)) >> 16 == DEPTH
    assert int(dut.irq.value) == 0
    await apb.write(CTRL, 0b100)                       # flush
    st = await apb.read(STATUS)
    assert st >> 16 == 0 and st & 0b100
    await apb.write(CTRL, 0b010)                       # irq_en, FIFO empty -> irq
    await ClockCycles(dut.clk, 1)
    assert int(dut.irq.value) == 1
    for i in range(DEPTH // 2):
        await apb.write(FIFO, i)
    await ClockCycles(dut.clk, 2)                      # the push lands one clock after the write
    assert int(dut.irq.value) == 0, "half full: no irq"


@cocotb.test()
async def i2s_frames(dut):
    rnd = random.Random(cocotb.RANDOM_SEED)
    apb = await setup(dut)
    for div in (3, 0, 5):
        await apb.write(CTRL, 0b100)
        samples = [(rnd.getrandbits(16), rnd.getrandbits(16)) for _ in range(6)]
        for l, r in samples:
            await apb.write(FIFO, r << 16 | l)
        await apb.write(CLK_DIV, div)
        await apb.write(CTRL, 0b001)
        frames, period = await capture_frames(dut, 5)
        assert period == 2 * (div + 1), f"BCLK period {period} at DIV={div}"
        # the first captured frame is whichever sample was playing at the LRCLK edge we found
        k = samples.index(frames[0])
        assert frames == samples[k:k + 5], f"DIV={div}: {frames} vs {samples}"
        await apb.write(CTRL, 0)


@cocotb.test()
async def underrun_plays_zeros(dut):
    apb = await setup(dut)
    await apb.write(CLK_DIV, 0)
    await apb.write(FIFO, 0x8001_7FFF)
    await apb.write(CTRL, 0b001)
    frames, _ = await capture_frames(dut, 2)
    assert frames[-1] == (0, 0)
    st = await apb.read(STATUS)
    assert st & 0b1000, "underrun flag"
    await apb.write(STATUS, 0b1000)
    await apb.write(CTRL, 0)
    assert not (await apb.read(STATUS)) & 0b1000
