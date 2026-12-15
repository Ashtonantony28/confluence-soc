"""cx_spi against the SiFive SPI map (FU540-C000 manual ch. 19) as Linux spi-sifive drives it:
csdef probing, HOLD/AUTO chip-select, watermark interrupts, all four SPI modes, LSB-first,
short frames, TX-only frames, SCK divisor, and a 25-series flash model on the pins."""
import random

import cocotb
from cocotb.triggers import ClockCycles, Edge, ReadOnly, RisingEdge

from cxtb import Apb, start
from spi_model import SpiDevice, SpiFlash

SCKDIV, SCKMODE, CSID, CSDEF, CSMODE, DELAY0, DELAY1 = 0x00, 0x04, 0x10, 0x14, 0x18, 0x28, 0x2C
FMT, TXDATA, RXDATA, TXMARK, RXMARK, FCTRL, IE, IP = 0x40, 0x48, 0x4C, 0x50, 0x54, 0x60, 0x70, 0x74
AUTO, HOLD, OFF = 0, 2, 3
FIFO = 8
NCS = 2


async def setup(dut):
    dut.miso.value = 0
    await start(dut)
    apb = Apb(dut)
    # sifive_spi_init()
    await apb.write(IE, 0)
    await apb.write(TXMARK, 1)
    await apb.write(RXMARK, 0)
    await apb.write(DELAY0, 1 | (1 << 16))
    await apb.write(DELAY1, 1)
    await apb.write(FCTRL, 0)
    return apb


async def transfer(apb, tx, rx=True, use_irq=False, dut=None):
    """sifive_spi_transfer_one(): fifo-depth chunks, rxmark = n-1 or txmark-based wait."""
    out = []
    i = 0
    while i < len(tx):
        chunk = tx[i:i + FIFO]
        for b in chunk:
            assert not (await apb.read(TXDATA)) >> 31, "TX FIFO full"
            await apb.write(TXDATA, b)
        bit = 2 if rx else 1
        if rx:
            await apb.write(RXMARK, len(chunk) - 1)
        if use_irq:
            await apb.write(IE, bit)
            while not int(dut.irq.value):
                await RisingEdge(dut.clk)
            await apb.write(IE, 0)
        else:
            while not (await apb.read(IP)) & bit:
                pass
        if rx:
            for _ in chunk:
                d = await apb.read(RXDATA)
                assert not d >> 31, "RX FIFO empty"
                out.append(d & 0xFF)
        i += FIFO
    return out


async def message(apb, dev_cs, mode, tx, rx=True, lsb=False, bits=8, use_irq=False, dut=None):
    """prepare_message + set_cs(active) + transfer + set_cs(inactive), like the SPI core does."""
    await apb.write(CSDEF, (1 << NCS) - 1)
    await apb.write(CSID, dev_cs)
    await apb.write(SCKMODE, mode)
    await apb.write(CSMODE, HOLD)
    await apb.write(FMT, (bits << 16) | (int(lsb) << 2) | (int(not rx) << 3))
    out = await transfer(apb, tx, rx, use_irq, dut)
    await apb.write(CSMODE, AUTO)
    return out


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def reset_and_probe(dut):
    apb = await setup(dut)
    assert await apb.read(SCKDIV) == 3
    assert await apb.read(FMT) == 0x00080000
    assert await apb.read(CSMODE) == AUTO
    assert await apb.read(DELAY0) == 0x00010001
    # spi-sifive probe: count chip selects through csdef
    await apb.write(CSDEF, 0xFFFFFFFF)
    assert await apb.read(CSDEF) == (1 << NCS) - 1
    await apb.write(FMT, 0x00080002)                  # quad requested: proto stays single
    assert await apb.read(FMT) & 3 == 0
    assert await apb.read(RXDATA) == 0x80000000       # empty
    assert await apb.read(IP) == 0b01                 # txwm: 0 entries < txmark 1


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def jedec_and_read_all_modes(dut):
    """JEDEC ID and a 20-byte READ from the flash model in every mode and three divisors."""
    rng = random.Random(cocotb.RANDOM_SEED)
    mem = bytes(rng.getrandbits(8) for _ in range(256))
    apb = await setup(dut)
    for mode in range(4):
        dev = SpiDevice(dut, cs_index=0, mode=mode, responder=SpiFlash(mem))
        for div in (0, 1, 3):
            await apb.write(SCKDIV, div)
            got = await message(apb, 0, mode, [0x9F, 0, 0, 0])
            assert got[1:] == SpiFlash.JEDEC, f"mode {mode} div {div}: {got}"
            addr = rng.randrange(200)
            got = await message(apb, 0, mode, [0x03, 0, 0, addr] + [0] * 20)
            assert bytes(got[4:]) == mem[addr:addr + 20], f"mode {mode} div {div} read"
            assert dev.frames[-1][:4] == [0x03, 0, 0, addr]
        await ClockCycles(dut.clk, 20)               # sckcs + intercs after HOLD -> AUTO
        assert int(dut.cs_n.value) == 0b11
        dev_task_frames = len(dev.frames)
        assert dev.cs_falls == dev_task_frames == 6, "HOLD: one CS assertion per message"
        dut.miso.value = 0
        await ClockCycles(dut.clk, 4)
        dev.stop()                                   # a new model is made per mode


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def sck_divisor_and_polarity(dut):
    """f_sck = f_clk / (2 (sckdiv + 1)); CPOL sets the idle level."""
    apb = await setup(dut)
    for div, pol in ((0, 0), (2, 1), (5, 0)):
        await apb.write(SCKDIV, div)
        await apb.write(SCKMODE, pol << 1)
        await ClockCycles(dut.clk, 2)
        assert int(dut.sck.value) == pol
        await apb.write(TXDATA, 0xA5)
        edges = []
        t = 0
        while len(edges) < 16:
            await RisingEdge(dut.clk)
            t += 1
            await ReadOnly()
            if not edges or int(dut.sck.value) != edges[-1][1]:
                edges.append((t, int(dut.sck.value)))
        gaps = {b[0] - a[0] for a, b in zip(edges[1:], edges[2:])}
        assert gaps == {div + 1}, f"div {div}: half periods {gaps}"
        await RisingEdge(dut.clk)
        while (await apb.read(RXDATA)) >> 31:
            pass


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def auto_cs_frames_and_delays(dut):
    """AUTO: CS is asserted per frame; HOLD: once; OFF: pins follow csdef; csid selects CS1."""
    apb = await setup(dut)
    dev1 = SpiDevice(dut, cs_index=1, mode=0, responder=lambda rx: len(rx))
    await apb.write(SCKDIV, 1)
    await apb.write(CSID, 1)
    await apb.write(CSMODE, AUTO)
    for b in (1, 2, 3):
        await apb.write(TXDATA, b)
    await apb.write(RXMARK, 2)
    while not (await apb.read(IP)) & 2:
        pass
    assert [await apb.read(RXDATA) & 0xFF for _ in range(3)] == [0, 0, 0]
    assert dev1.cs_falls == 3 and [f for f in dev1.frames] == [[1], [2], [3]]
    assert int(dut.cs_n.value) == 0b11
    await apb.write(CSMODE, OFF)
    await apb.write(CSDEF, 0b01)
    await ClockCycles(dut.clk, 2)
    assert int(dut.cs_n.value) == 0b01, "OFF: pins = csdef"
    await apb.write(TXDATA, 0x77)
    await ClockCycles(dut.clk, 60)
    assert int(dut.cs_n.value) == 0b01, "OFF: hardware does not touch CS"
    assert dev1.frames[-1] == [0x77], "CS1 held low by csdef[1]=0 sees the frame"


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def loopback_lsb_short_and_txonly(dut):
    """miso tied to mosi: LSB-first, 5..8-bit frames round-trip; dir=1 fills no RX FIFO."""
    rng = random.Random(cocotb.RANDOM_SEED + 1)
    apb = await setup(dut)

    async def wire():
        while True:
            await dut.mosi.value_change
            dut.miso.value = int(dut.mosi.value)
    task = cocotb.start_soon(wire())
    await apb.write(SCKDIV, 0)
    for bits in (8, 7, 5):
        for lsb in (False, True):
            for mode in (0, 1):
                tx = [rng.getrandbits(bits) for _ in range(11)]
                got = await message(apb, 0, mode, tx, lsb=lsb, bits=bits)
                assert got == tx, f"bits {bits} lsb {lsb} mode {mode}: {got} != {tx}"
    got = await message(apb, 0, 0, [1, 2, 3, 4, 5, 6, 7, 8, 9], rx=False, use_irq=True, dut=dut)
    assert got == []
    await ClockCycles(dut.clk, 100)
    assert (await apb.read(RXDATA)) >> 31, "dir=1: nothing received"
    task.cancel()
