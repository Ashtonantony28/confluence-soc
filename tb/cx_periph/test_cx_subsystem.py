"""cx_periph_subsystem through its AXI4 slave port: the ARCHITECTURE.md memory map, 64-bit
CLINT accesses, SLVERR for holes, and every PLIC source number end to end (block -> PLIC ->
hart interrupt line -> claim returns the documented ID)."""
import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

from cxtb import Axi4Master, AxiReadMemory, start

CLINT, PLIC = 0x0200_0000, 0x0C00_0000
UART0, UART1, SPI0, SPI1, SPI2 = 0x1000_0000, 0x1000_1000, 0x1001_0000, 0x1001_1000, 0x1001_2000
I2C0, GPIO, SYSCTL, DISP, HART1 = 0x1002_0000, 0x1003_0000, 0x1004_0000, 0x1005_0000, 0x1007_0000
I2S = 0x1008_0000
OKAY, SLVERR = 0, 2
CTX_S = 1                                    # hart 0 S-mode context (Linux)


async def setup(dut):
    for n in ("irq_gpu", "irq_npu", "dma_err", "hw_cfg", "spi0_miso", "spi1_miso", "spi2_miso", "gpio_i", "boot_pins"):
        getattr(dut, n).value = 0
    for n in ("usb_int_n", "eth_int_n", "i2c_scl_i", "i2c_sda_i"):
        getattr(dut, n).value = 1
    dut.uart_rx.value = 0b11
    await start(dut)
    AxiReadMemory(dut, bytearray(640 * 480 * 2), 0x8780_0000, prefix="m_disp_", dw=64)
    return Axi4Master(dut, "s_", dw=64)


async def rd(axi, a, size=2):
    d, resp = await axi.read(a, size)
    assert resp == OKAY, f"read {a:#x} resp {resp}"
    return d


async def wr(axi, a, v, size=2):
    resp = await axi.write(a, v, size)
    assert resp == OKAY, f"write {a:#x} resp {resp}"


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def memory_map(dut):
    axi = await setup(dut)
    assert await rd(axi, SYSCTL + 0x4) == 0x43580001          # chip ID
    assert await rd(axi, UART0 + 0x14) == 0x60                # LSR
    assert await rd(axi, UART1 + 0x14) == 0x60
    for spi in (SPI0, SPI1, SPI2):
        assert await rd(axi, spi + 0x00) == 3                  # sckdiv reset
    await wr(axi, SPI2 + 0x14, 0xFFFFFFFF)
    assert await rd(axi, SPI2 + 0x14) == 0b11, "SPI2 has two chip selects"
    await wr(axi, SPI0 + 0x14, 0xFFFFFFFF)
    assert await rd(axi, SPI0 + 0x14) == 0b1
    assert await rd(axi, I2C0 + 0x00) == 0xFF                 # PRERlo reset
    assert await rd(axi, DISP + 0x8) == 1280                  # stride reset
    await wr(axi, HART1 + 0x8, 0x8000_0000)
    assert int(dut.hart1_start_pc.value) == 0x8000_0000
    await wr(axi, HART1 + 0x0, 1)
    assert int(dut.hart1_run.value) == 1
    # byte access to the 16550 scratch register (reg-shift 2)
    await wr(axi, UART0 + 0x1C, 0xA5, size=0)
    assert await rd(axi, UART0 + 0x1C, size=0) == 0xA5
    assert await rd(axi, I2S + 0x4) == 3                      # I2S CLK_DIV reset (48.83 kHz)
    # holes: L2 control and GPU windows are not in this block -> SLVERR (access fault)
    for hole in (0x1006_0000, 0x1100_0000, 0x1009_0000, 0x0300_0000):
        _, resp = await axi.read(hole)
        assert resp == SLVERR, f"{hole:#x} resp {resp}"
        assert await axi.write(hole, 0) == SLVERR


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def clint_64bit(dut):
    """RV64 OpenSBI does 64-bit loads/stores to mtime and mtimecmp."""
    axi = await setup(dut)
    t = await rd(axi, CLINT + 0xBFF8, size=3)
    assert 0 < t < 1000
    await wr(axi, CLINT + 0x4000, t + 400, size=3)
    assert await rd(axi, CLINT + 0x4000, size=3) == t + 400
    assert int(dut.mtip.value) == 0
    await ClockCycles(dut.clk, 400)
    assert int(dut.mtip.value) & 1
    await wr(axi, CLINT + 0x4008, 0xFFFF_FFFF_FFFF_FFFF, size=3)
    assert int(dut.mtip.value) == 1, "only hart 0 fires"
    await wr(axi, CLINT + 0x4, 1)
    assert int(dut.msip.value) == 0b10
    t2 = await rd(axi, CLINT + 0xBFF8, size=3)
    assert int(dut.mtime.value) - t2 < 20


async def expect_source(dut, axi, src, ctx=CTX_S):
    """Enable only `src`, priority 1: the context's line goes up and a claim returns `src`."""
    await wr(axi, PLIC + 4 * src, 1)
    await wr(axi, PLIC + 0x2000 + 0x80 * ctx, 1 << src)
    for _ in range(10):
        if int(dut.hart0_seip.value):
            break
        await RisingEdge(dut.clk)
    assert int(dut.hart0_seip.value) == 1, f"source {src} did not raise seip"
    assert int(dut.irq_src.value) >> src & 1
    assert await rd(axi, PLIC + 0x200004 + 0x1000 * ctx) == src
    await wr(axi, PLIC + 0x2000 + 0x80 * ctx, 0)
    await wr(axi, PLIC + 0x200004 + 0x1000 * ctx, src)      # disabled for ctx: ignored
    await wr(axi, PLIC + 0x2000 + 0x80 * ctx, 1 << src)
    await wr(axi, PLIC + 0x200004 + 0x1000 * ctx, src)      # real completion
    await wr(axi, PLIC + 0x2000 + 0x80 * ctx, 0)


@cocotb.test(timeout_time=60, timeout_unit="ms")
async def plic_source_numbers(dut):
    axi = await setup(dut)
    # 1, 2: UART THRE
    for src, base in ((1, UART0), (2, UART1)):
        await wr(axi, base + 0x4, 0x02)
        await expect_source(dut, axi, src)
        await wr(axi, base + 0x4, 0)
    # 3..5: SPI txwm (TX FIFO empty < txmark 1)
    for src, base in ((3, SPI0), (4, SPI1), (5, SPI2)):
        await wr(axi, base + 0x50, 1)
        await wr(axi, base + 0x70, 1)
        await expect_source(dut, axi, src)
        await wr(axi, base + 0x70, 0)
    # 6: I2C, a NACKed address with IEN
    await wr(axi, I2C0 + 0x0, 4)
    await wr(axi, I2C0 + 0x4, 0)
    await wr(axi, I2C0 + 0x8, 0xC0)
    await wr(axi, I2C0 + 0xC, 0xA0)
    await wr(axi, I2C0 + 0x10, 0x90)
    while await rd(axi, I2C0 + 0x10) & 0x02:
        pass
    await expect_source(dut, axi, 6)
    await wr(axi, I2C0 + 0x10, 0x01)
    # 14: I2S FIFO below half (empty FIFO, irq_en)
    await wr(axi, I2S + 0x0, 0b10)
    await expect_source(dut, axi, 14)
    await wr(axi, I2S + 0x0, 0)
    # 15: DMA master bus error (GPU pulse; sticky in sys_ctrl DMA_ERR until W1C)
    dut.dma_err.value = 1
    await RisingEdge(dut.clk)
    dut.dma_err.value = 0
    await ClockCycles(dut.clk, 2)
    await expect_source(dut, axi, 15)
    await wr(axi, SYSCTL + 0x20, 0x7)
    # 7 and 16..30: GPIO pin 0 and pins 1..15, rise interrupts (Ferrite SPEC v0.4)
    await wr(axi, GPIO + 0x04, 0xFFFF)
    await wr(axi, GPIO + 0x18, 0xFFFF)
    for pin in range(16):
        dut.gpio_i.value = 1 << pin
        await ClockCycles(dut.clk, 4)
        await expect_source(dut, axi, 7 if pin == 0 else 15 + pin)
        await wr(axi, GPIO + 0x1C, 0xFFFF)
        dut.gpio_i.value = 0
        await ClockCycles(dut.clk, 4)
        await wr(axi, GPIO + 0x1C, 0xFFFF)
    # 9, 10: GPU and NPU done lines
    for src, sig in ((9, dut.irq_gpu), (10, dut.irq_npu)):
        sig.value = 1
        await expect_source(dut, axi, src)
        sig.value = 0
    # 11: hart 1 rings hart 0
    await wr(axi, HART1 + 0x40, 0b01)
    await wr(axi, HART1 + 0x38, 1)
    await expect_source(dut, axi, 11)
    await wr(axi, HART1 + 0x3C, 1)
    # hart 0 rings hart 1: a direct line, not a PLIC source
    await wr(axi, HART1 + 0x40, 0b10)
    await wr(axi, HART1 + 0x30, 1)
    assert int(dut.hart1_mbox_irq.value) == 1
    # 12, 13: USB and Ethernet INT# pins (active low, synchronised)
    for src, sig in ((12, dut.usb_int_n), (13, dut.eth_int_n)):
        sig.value = 0
        await ClockCycles(dut.clk, 3)
        await expect_source(dut, axi, src)
        sig.value = 1
    # hart 0 M and hart 1 M contexts see the same source when enabled there
    dut.irq_gpu.value = 1
    await wr(axi, PLIC + 4 * 9, 3)
    await wr(axi, PLIC + 0x2000 + 0x80 * 0, 1 << 9)
    await wr(axi, PLIC + 0x2000 + 0x80 * 2, 1 << 9)
    await ClockCycles(dut.clk, 2)
    assert int(dut.hart0_meip.value) == 1 and int(dut.hart1_meip.value) == 1
    assert int(dut.hart0_seip.value) == 0
    await wr(axi, PLIC + 0x200000, 3)                       # hart 0 M (context 0) threshold 3
    assert int(dut.hart0_meip.value) == 0 and int(dut.hart1_meip.value) == 1


@cocotb.test(timeout_time=60, timeout_unit="ms")
async def display_vsync_source_and_test_finisher(dut):
    axi = await setup(dut)
    await wr(axi, DISP + 0x0, 0b100)                        # vsync_ie only
    await FallingEdge(dut.vid_vsync)
    await expect_source(dut, axi, 8)
    passed = []

    async def watch():
        while True:
            await RisingEdge(dut.clk)
            if int(dut.test_pass.value):
                passed.append(1)
    w = cocotb.start_soon(watch())
    await wr(axi, SYSCTL, 0x5555)
    await ClockCycles(dut.clk, 4)
    assert passed == [1], "sifive_test PASS pulse"
    w.cancel()
