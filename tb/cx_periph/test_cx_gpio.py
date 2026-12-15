"""cx_gpio against the SiFive GPIO map (FU540-C000 manual ch. 17, Linux gpio-sifive.c): outputs,
out_xor, input enable and synchroniser, rise/fall/high/low pending bits with W1C, per-pin irq."""
import cocotb
from cocotb.triggers import ClockCycles

from cxtb import Apb, start

IN_VAL, IN_EN, OUT_EN, OUT_VAL, PUE, DS = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x14
RISE_IE, RISE_IP, FALL_IE, FALL_IP = 0x18, 0x1C, 0x20, 0x24
HIGH_IE, HIGH_IP, LOW_IE, LOW_IP = 0x28, 0x2C, 0x30, 0x34
IOF_EN, IOF_SEL, OUT_XOR = 0x38, 0x3C, 0x40
N = 16
M = (1 << N) - 1


async def setup(dut):
    dut.gpio_i.value = 0
    await start(dut)
    return Apb(dut)


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def outputs(dut):
    apb = await setup(dut)
    for a in (IN_EN, OUT_EN, OUT_VAL, RISE_IE, FALL_IE, HIGH_IE, LOW_IE, OUT_XOR, IOF_EN, IOF_SEL):
        assert await apb.read(a) == 0
    await apb.write(OUT_VAL, 0xA5C3)
    await apb.write(OUT_EN, 0x00FF)
    assert int(dut.gpio_o.value) == 0xA5C3 and int(dut.gpio_oe.value) == 0x00FF
    await apb.write(OUT_XOR, 0x0F0F)
    assert int(dut.gpio_o.value) == 0xA5C3 ^ 0x0F0F
    assert await apb.read(OUT_VAL) == 0xA5C3, "out_xor does not change output_val"
    await apb.write(OUT_VAL, 0xFFFF_FFFF, strb=0b0010)  # byte lane 1 only
    assert await apb.read(OUT_VAL) == 0xFFC3
    await apb.write(IOF_EN, M)
    assert await apb.read(IOF_EN) == 0, "no IOFs"
    await apb.write(PUE, 0x1234)
    await apb.write(DS, 0x4321)
    assert int(dut.gpio_pue.value) == 0x1234 and int(dut.gpio_ds.value) == 0x4321


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def inputs_and_interrupts(dut):
    apb = await setup(dut)
    dut.gpio_i.value = 0x00F0
    await ClockCycles(dut.clk, 3)
    assert await apb.read(IN_VAL) == 0, "input_en gates input_val"
    await apb.write(IN_EN, M)
    await ClockCycles(dut.clk, 3)
    assert await apb.read(IN_VAL) == 0x00F0
    for a in (RISE_IP, FALL_IP, HIGH_IP, LOW_IP):
        await apb.write(a, M)
    assert await apb.read(RISE_IP) == 0 and await apb.read(FALL_IP) == 0
    assert await apb.read(HIGH_IP) == 0x00F0, "level pending re-sets while the level holds"
    assert await apb.read(LOW_IP) == 0xFF0F
    # edges
    dut.gpio_i.value = 0x0F00
    await ClockCycles(dut.clk, 4)
    assert await apb.read(RISE_IP) == 0x0F00
    assert await apb.read(FALL_IP) == 0x00F0
    assert int(dut.irq.value) == 0, "pending without enable raises nothing"
    await apb.write(RISE_IE, 0x0100)
    assert int(dut.irq.value) == 0x0100
    await apb.write(RISE_IP, 0x0100)
    assert int(dut.irq.value) == 0 and await apb.read(RISE_IP) == 0x0E00
    await apb.write(FALL_IE, 0x0010)
    assert int(dut.irq.value) == 0x0010
    await apb.write(FALL_IE, 0)
    # level interrupts stay asserted while the level holds
    await apb.write(HIGH_IE, 0x0200)
    await apb.write(HIGH_IP, 0x0200)
    assert int(dut.irq.value) == 0x0200
    dut.gpio_i.value = 0
    await ClockCycles(dut.clk, 4)
    await apb.write(HIGH_IP, 0x0200)
    assert int(dut.irq.value) == 0
    await apb.write(LOW_IE, 0x8000)
    assert int(dut.irq.value) == 0x8000
