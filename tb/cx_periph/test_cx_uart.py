"""cx_uart16550 against the PC16550D register definition (TI SNLS378C) and a pin-level serial
line model: reset values, DLAB, loopback, every LCR format both ways, FIFO trigger levels, the
character timeout, THRE / RLS / modem-status interrupts, overrun and break."""
import random

import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

from cxtb import Apb, start
from uart_model import SerialLine

RBR = THR = DLL = 0x0
IER = DLM = 0x4
IIR = FCR = 0x8
LCR, MCR, LSR, MSR, SCR = 0xC, 0x10, 0x14, 0x18, 0x1C
DIV = 2                                     # fast baud for simulation: 25 MHz / 32 = 781 kBd
IIR_NONE, IIR_RLS, IIR_RDA, IIR_CTI, IIR_THRE, IIR_MS = 0x1, 0x6, 0x4, 0xC, 0x2, 0x0


async def setup(dut, lcr=0x03, fcr=0x07, div=DIV):
    dut.rx.value = 1
    await start(dut)
    apb = Apb(dut)
    await apb.write(LCR, 0x80 | lcr)
    await apb.write(DLL, div & 0xFF)
    await apb.write(DLM, div >> 8)
    await apb.write(LCR, lcr)
    await apb.write(FCR, fcr)
    return apb, SerialLine(dut, dut.clk, dut.rx, dut.tx, div)


@cocotb.test()
async def reset_values_and_dlab(dut):
    dut.rx.value = 1
    await start(dut)
    apb = Apb(dut)
    assert await apb.read(IER) == 0x00
    assert await apb.read(IIR) == 0x01            # no interrupt, FIFOs off
    assert await apb.read(LCR) == 0x00
    assert await apb.read(MCR) == 0x00
    assert await apb.read(LSR) == 0x60            # THRE and TEMT
    assert int(dut.tx.value) == 1 and int(dut.irq.value) == 0
    await apb.write(SCR, 0xA5)
    assert await apb.read(SCR) == 0xA5
    await apb.write(LCR, 0x83)
    await apb.write(DLL, 0x34)
    await apb.write(DLM, 0x12)
    assert await apb.read(DLL) == 0x34 and await apb.read(DLM) == 0x12
    await apb.write(LCR, 0x03)
    assert await apb.read(IER) == 0x00, "DLM must not alias IER when DLAB=0"
    await apb.write(FCR, 0x01)
    assert await apb.read(IIR) == 0xC1, "IIR[7:6] = 11 with FIFOs enabled"
    # byte-wide access at the shifted offsets works too (reg-io-width 1 drivers)
    await apb.write(SCR, 0x5A, strb=0x1)
    assert await apb.read(SCR) & 0xFF == 0x5A


@cocotb.test()
async def loopback(dut):
    """MCR[4]: TX looped to RX internally, the TX pin idles at mark, MCR[3:0] -> MSR[7:4]."""
    apb, _ = await setup(dut)
    await apb.write(MCR, 0x10)
    msg = bytes(range(0x40, 0x50))               # 16 bytes: fills the RX FIFO exactly
    for b in msg:
        await apb.write(THR, b)
    tx_low = 0
    for _ in range(16 * 16 * DIV * 11):
        await RisingEdge(dut.clk)
        tx_low |= int(dut.tx.value) == 0
    assert not tx_low, "TX pin must stay at mark in loopback"
    got = bytearray()
    while await apb.read(LSR) & 1:
        got.append(await apb.read(RBR))
    assert bytes(got) == msg
    assert await apb.read(LSR) == 0x60
    await apb.write(MCR, 0x10 | 0x0F)            # DTR RTS OUT1 OUT2 -> DSR CTS RI DCD
    msr = await apb.read(MSR)
    assert msr >> 4 == 0xF and msr & 0xB == 0xB, f"MSR {msr:#x}"
    assert await apb.read(MSR) >> 4 == 0xF and (await apb.read(MSR)) & 0xF == 0, "deltas clear on read"
    await apb.write(MCR, 0x10)
    assert await apb.read(MSR) & 0x4 == 0x4, "TERI on RI trailing edge"


@cocotb.test()
async def formats_tx_rx_pins(dut):
    """Every word length, parity mode and stop-bit count, transmitted and received at the pins."""
    rng = random.Random(cocotb.RANDOM_SEED)
    apb, line = await setup(dut)
    formats = [0x03, 0x02, 0x01, 0x00, 0x0B, 0x1B, 0x3B, 0x2B, 0x07, 0x04, 0x1F, 0x1A]
    for lcr in formats:
        await apb.write(LCR, lcr)
        bits = 5 + (lcr & 3)
        for _ in range(3):
            d = rng.getrandbits(bits)
            # TX: the DUT drives, the model decodes
            rx_task = cocotb.start_soon(line.recv(lcr))
            await apb.write(THR, d)
            got, par_ok, stop_ok = await rx_task
            assert (got, par_ok, stop_ok) == (d, True, True), f"TX lcr={lcr:#x} {d:#x}->{got:#x}"
            # RX: the model drives, the DUT decodes
            await line.send(d, lcr)
            lsr = await apb.read(LSR)
            assert lsr & 0x1F == 0x01, f"RX lcr={lcr:#x} LSR={lsr:#x}"
            assert await apb.read(RBR) == d
        await ClockCycles(dut.clk, 4 * line.bit_clocks)


@cocotb.test()
async def standard_baud_divisor(dut):
    """115200 Bd: divisor round(25e6 / 16 / 115200) = 14 (-3.1 % error, within 8N1 tolerance)."""
    apb, line = await setup(dut, div=14)
    rx_task = cocotb.start_soon(line.recv(0x03))
    await apb.write(THR, 0x55)
    assert (await rx_task)[0] == 0x55
    await line.send(0xC3, 0x03)
    assert await apb.read(RBR) == 0xC3


@cocotb.test()
async def rx_trigger_and_timeout(dut):
    """RDA fires at the FCR trigger level; fewer characters raise the character timeout."""
    for trig, level in ((0x00, 1), (0x40, 4), (0x80, 8), (0xC0, 14)):
        apb, line = await setup(dut, fcr=0x07 | trig)
        await apb.write(IER, 0x01)
        for i in range(level - 1):
            await line.send(i, 0x03)
        if level > 1:
            assert await apb.read(IIR) & 0xF == IIR_NONE, f"trigger {level}: early RDA"
        await line.send(0x99, 0x03)
        assert await apb.read(IIR) & 0xF == IIR_RDA
        assert int(dut.irq.value) == 1
        for _ in range(level):
            await apb.read(RBR)
        assert await apb.read(IIR) & 0xF == IIR_NONE
    # character timeout: 2 characters at trigger 8, then 4 character times of silence
    apb, line = await setup(dut, fcr=0x87)
    await apb.write(IER, 0x01)
    await line.send(0x11, 0x03)
    await line.send(0x22, 0x03)
    assert await apb.read(IIR) & 0xF == IIR_NONE
    await ClockCycles(dut.clk, 4 * 10 * line.bit_clocks)
    assert await apb.read(IIR) & 0xF == IIR_CTI
    assert await apb.read(RBR) == 0x11
    assert await apb.read(IIR) & 0xF == IIR_NONE, "RBR read restarts the timeout"
    assert await apb.read(RBR) == 0x22


@cocotb.test()
async def thre_interrupt(dut):
    apb, line = await setup(dut)
    await apb.write(IER, 0x02)                   # enabling ETBEI with THR empty raises THRE
    assert await apb.read(IIR) & 0xF == IIR_THRE
    assert await apb.read(IIR) & 0xF == IIR_NONE, "IIR read acknowledges THRE"
    rx_task = cocotb.start_soon(line.recv(0x03))
    await apb.write(THR, 0x5A)
    await rx_task
    for _ in range(40):
        await RisingEdge(dut.clk)
    assert await apb.read(IIR) & 0xF == IIR_THRE, "THRE again once the FIFO has drained"
    await apb.write(THR, 0x01)
    assert await apb.read(IIR) & 0xF == IIR_NONE, "a THR write clears THRE"


@cocotb.test()
async def line_errors_overrun_break(dut):
    apb, line = await setup(dut, lcr=0x1B)       # 8E1
    await apb.write(IER, 0x04)
    await line.send(0x37, 0x1B, bad_parity=True)
    assert await apb.read(IIR) & 0xF == IIR_RLS
    lsr = await apb.read(LSR)
    assert lsr & 0x84 == 0x84, f"PE and FIFO-error, LSR={lsr:#x}"
    assert await apb.read(LSR) & 0x1E == 0, "LSR read clears PE"
    assert await apb.read(RBR) == 0x37
    assert await apb.read(LSR) & 0x80 == 0
    await line.send(0x00, 0x1B, bad_stop=True)
    assert await apb.read(LSR) & 0x08, "framing error"
    await apb.read(RBR)
    await line.send(0, 0x1B, brk=True, idle_bits=2)
    lsr = await apb.read(LSR)
    assert lsr & 0x10, f"break indication, LSR={lsr:#x}"
    assert await apb.read(RBR) == 0
    # overrun: 17 characters into a 16-byte FIFO
    for i in range(17):
        await line.send(i, 0x1B)
    lsr = await apb.read(LSR)
    assert lsr & 0x02, "overrun"
    got = [await apb.read(RBR) for _ in range(16)]
    assert got == list(range(16)), "the FIFO keeps the first 16 characters"
    assert await apb.read(LSR) & 0x01 == 0


@cocotb.test()
async def break_on_tx_pin(dut):
    apb, _ = await setup(dut)
    await apb.write(LCR, 0x43)
    await ReadOnly()
    assert int(dut.tx.value) == 0
    await RisingEdge(dut.clk)
    await apb.write(LCR, 0x03)
    assert int(dut.tx.value) == 1
