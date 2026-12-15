"""cx_i2c against the OpenCores I2C master register map (i2c_specs.pdf rev 0.9) driven the way
Linux i2c-ocores does (reg-shift 2): prescale, EEPROM write and sequential read with repeated
START, NACK on a missing address, clock stretching, interrupts, Busy and arbitration loss."""
import random

import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

from cxtb import Apb, start
from i2c_model import Eeprom24, I2cBus

PRERLO, PRERHI, CTR, TXR, RXR, CR, SR = 0x00, 0x04, 0x08, 0x0C, 0x0C, 0x10, 0x10
STA, STO, RD, WR, ACK, IACK = 0x80, 0x40, 0x20, 0x10, 0x08, 0x01
EN, IEN = 0x80, 0x40
S_RXACK, S_BUSY, S_AL, S_TIP, S_IF = 0x80, 0x40, 0x20, 0x02, 0x01
F_CLK = 25_000_000


async def setup(dut, scl_hz=400_000, stretch=0):
    dut.scl_i.value = 1
    dut.sda_i.value = 1
    await start(dut)
    apb = Apb(dut)
    bus = I2cBus(dut)
    ee = Eeprom24(bus, 0x50, stretch=stretch)
    assert await apb.read(PRERLO) == 0xFF and await apb.read(PRERHI) == 0xFF
    prescale = F_CLK // (5 * scl_hz) - 1               # ocores_init()
    await apb.write(PRERLO, prescale & 0xFF)
    await apb.write(PRERHI, prescale >> 8)
    await apb.write(CTR, EN)
    return apb, bus, ee, prescale


async def cmd(apb, txr, cr):
    if txr is not None:
        await apb.write(TXR, txr)
    await apb.write(CR, cr)
    while (sr := await apb.read(SR)) & S_TIP:
        pass
    assert sr & S_IF
    await apb.write(CR, IACK)
    return sr


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def eeprom_write_read(dut):
    rng = random.Random(cocotb.RANDOM_SEED)
    apb, bus, ee, prescale = await setup(dut)
    data = [rng.getrandbits(8) for _ in range(6)]
    # write: START+addr, word address, data..., last with STOP
    assert not (await cmd(apb, 0xA0, STA | WR)) & S_RXACK
    assert await apb.read(SR) & S_BUSY, "Busy after START"
    assert not (await cmd(apb, 0x20, WR)) & S_RXACK
    for i, d in enumerate(data):
        sr = await cmd(apb, d, WR | (STO if i == len(data) - 1 else 0))
        assert not sr & S_RXACK
    assert bytes(ee.mem[0x20:0x26]) == bytes(data)
    await ClockCycles(dut.clk, 10)
    assert not (await apb.read(SR)) & S_BUSY, "Busy clears after STOP"
    # read: START+addr W, word address, repeated START + addr R, read with ACK, last NACK+STOP
    await cmd(apb, 0xA0, STA | WR)
    await cmd(apb, 0x20, WR)
    assert not (await cmd(apb, 0xA1, STA | WR)) & S_RXACK
    got = []
    for i in range(len(data)):
        last = i == len(data) - 1
        await cmd(apb, None, RD | ((ACK | STO) if last else 0))
        got.append(await apb.read(RXR))
    assert got == data
    assert ee.log[-1] == "P" and ee.log.count("S") == 3


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def scl_frequency(dut):
    """SCL period = 5 (prescale + 1) clocks plus the 2-clock command hand-off (cx_i2c_bit)."""
    apb, bus, ee, prescale = await setup(dut, scl_hz=100_000)
    await apb.write(TXR, 0xA0)
    await apb.write(CR, STA | WR)
    rises = []
    t = 0
    prev = 1
    while len(rises) < 5:
        await RisingEdge(dut.clk)
        await ReadOnly()
        t += 1
        s = int(dut.scl_i.value)
        if s and not prev:
            rises.append(t)
        prev = s
    periods = {b - a for a, b in zip(rises, rises[1:])}
    assert periods == {5 * (prescale + 1) + 2}, periods
    await RisingEdge(dut.clk)
    while (await apb.read(SR)) & S_TIP:
        pass


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def nack_irq_and_stretch(dut):
    apb, bus, ee, _ = await setup(dut, stretch=300)
    await apb.write(CTR, EN | IEN)
    await apb.write(TXR, 0xA2)                           # address 0x51: nobody answers
    await apb.write(CR, STA | WR)
    while not int(dut.irq.value):
        await RisingEdge(dut.clk)
    sr = await apb.read(SR)
    assert sr & S_RXACK and sr & S_IF and not sr & S_TIP
    await apb.write(CR, IACK)
    assert int(dut.irq.value) == 0
    await cmd(apb, None, STO)
    # the EEPROM stretches SCL after every ACK: the transfer still completes, just later
    await cmd(apb, 0xA0, STA | WR)
    await cmd(apb, 0x00, WR)
    await cmd(apb, 0x5A, WR | STO)
    assert ee.mem[0] == 0x5A


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def arbitration_lost(dut):
    """Another master holds SDA low while we send a 1: AL and IF, the command aborts."""
    apb, bus, ee, _ = await setup(dut)
    await cmd(apb, None, STA)                            # START alone
    bus.drive("other", sda_low=True)
    await apb.write(TXR, 0xFF)
    await apb.write(CR, WR)
    while (sr := await apb.read(SR)) & S_TIP:
        pass
    assert sr & S_AL and sr & S_IF
    assert int(dut.sda_oe.value) == 0, "SDA released after losing arbitration"
    bus.drive("other", sda_low=False)
