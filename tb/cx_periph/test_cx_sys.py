"""cx_sys_ctrl (sifive_test finisher, ID, boot pins, scratch) and cx_hart1_ctl (release, start
PC, mailbox and doorbells) against regs/*.rdl and QEMU's sifive_test semantics."""
import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

from cxtb import Apb, start

TEST, CHIP_ID, VERSION, BOOT, SCRATCH = 0x0, 0x4, 0x8, 0xC, 0x10
CTRL, PC_LO, PC_HI, TO_H1, TO_H0 = 0x0, 0x8, 0xC, 0x10, 0x20
DB_H1, DB_H1_ACK, DB_H0, DB_H0_ACK, IE = 0x30, 0x34, 0x38, 0x3C, 0x40


async def setup(dut):
    dut.boot_pins.value = 0b10
    dut.dma_err.value = 0
    dut.hw_cfg.value = 0
    await start(dut)
    return Apb(dut, "sys_"), Apb(dut, "h1_")


async def write_and_watch(dut, apb, value):
    """Write TEST and record which finisher pulses fire in the next few cycles."""
    seen = {"pass": 0, "fail": 0, "reset": 0}

    async def watch():
        for _ in range(6):
            await RisingEdge(dut.clk)
            await ReadOnly()
            seen["pass"] += int(dut.test_pass.value)
            seen["fail"] += int(dut.test_fail.value)
            seen["reset"] += int(dut.test_reset.value)

    w = cocotb.start_soon(watch())
    await apb.write(TEST, value)
    await w
    await RisingEdge(dut.clk)
    return seen


@cocotb.test()
async def sys_ctrl(dut):
    sys, _ = await setup(dut)
    assert await sys.read(CHIP_ID) == 0x43580001
    assert await sys.read(VERSION) == 0x00010000
    assert await sys.read(BOOT) == 0b10
    dut.boot_pins.value = 0b01
    await ClockCycles(dut.clk, 3)
    assert await sys.read(BOOT) == 0b01
    for i in range(4):
        await sys.write(SCRATCH + 4 * i, 0x1111 * (i + 1))
    for i in range(4):
        assert await sys.read(SCRATCH + 4 * i) == 0x1111 * (i + 1)
    assert await write_and_watch(dut, sys, 0x5555) == {"pass": 1, "fail": 0, "reset": 0}
    assert await write_and_watch(dut, sys, 0x002A3333) == {"pass": 0, "fail": 1, "reset": 0}
    assert int(dut.test_code.value) == 0x2A
    assert await write_and_watch(dut, sys, 0x7777) == {"pass": 0, "fail": 0, "reset": 1}
    assert await write_and_watch(dut, sys, 0x1234) == {"pass": 0, "fail": 0, "reset": 0}
    assert await write_and_watch(dut, sys, 0x00015555) == {"pass": 0, "fail": 0, "reset": 0}
    assert await sys.read(TEST) == 0
    _, err = await sys.read_err(0x100)
    assert err, "unmapped word -> PSLVERR (regblock --err-if-bad-addr)"


@cocotb.test()
async def dma_err_and_hw_cfg(dut):
    """DMA_ERR (0x20): each master's error pulse sets its sticky bit and the PLIC 15 line;
    W1C clears it. HW_CFG (0x24) reads the tied value."""
    sys, _ = await setup(dut)
    dut.hw_cfg.value = 0x0209
    await ClockCycles(dut.clk, 1)
    assert await sys.read(0x24) == 0x0209
    assert await sys.read(0x20) == 0 and int(dut.dma_err_irq.value) == 0
    for bit in range(3):
        dut.dma_err.value = 1 << bit
        await ClockCycles(dut.clk, 1)
        dut.dma_err.value = 0
        await ClockCycles(dut.clk, 2)
        assert await sys.read(0x20) == 1 << bit
        assert int(dut.dma_err_irq.value) == 1
        await sys.write(0x20, 1 << bit)
        await ClockCycles(dut.clk, 1)
        assert await sys.read(0x20) == 0 and int(dut.dma_err_irq.value) == 0


@cocotb.test()
async def hart1_control_and_mailbox(dut):
    _, h1 = await setup(dut)
    assert int(dut.release_h1.value) == 0
    await h1.write(PC_LO, 0x80200000)
    await h1.write(PC_HI, 0x1)
    assert int(dut.start_pc.value) == 0x1_80200000
    await h1.write(CTRL, 1)
    assert int(dut.release_h1.value) == 1
    # messages: plain storage both ways
    for i in range(4):
        await h1.write(TO_H1 + 4 * i, 0xA0 + i)
        await h1.write(TO_H0 + 4 * i, 0xB0 + i)
    for i in range(4):
        assert await h1.read(TO_H1 + 4 * i) == 0xA0 + i
        assert await h1.read(TO_H0 + 4 * i) == 0xB0 + i
    # doorbell to hart 0 -> PLIC source 11 line, gated by IE.to_h0
    await h1.write(DB_H0, 1)
    assert await h1.read(DB_H0) == 1 and int(dut.mbox_irq.value) == 0
    await h1.write(IE, 0b01)
    assert int(dut.mbox_irq.value) == 1 and int(dut.h1_irq.value) == 0
    await h1.write(DB_H0, 0)                    # writing 0 does not clear (woset)
    assert int(dut.mbox_irq.value) == 1
    await h1.write(DB_H0_ACK, 1)
    await ClockCycles(dut.clk, 2)               # the ACK pulse clears the doorbell next clock
    assert int(dut.mbox_irq.value) == 0 and await h1.read(DB_H0) == 0
    # doorbell to hart 1
    await h1.write(IE, 0b11)
    await h1.write(DB_H1, 1)
    assert int(dut.h1_irq.value) == 1 and int(dut.mbox_irq.value) == 0
    await h1.write(DB_H1_ACK, 1)
    await ClockCycles(dut.clk, 2)
    assert int(dut.h1_irq.value) == 0
    assert await h1.read(DB_H1_ACK) == 0
