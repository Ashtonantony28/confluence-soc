"""cx_display: a test framebuffer is rendered from an AXI memory model, the pixel stream is
captured at the RGB565/HSYNC/VSYNC/DE pins, saved as a PNG under docs/computer/media/, and must
equal the source image pixel for pixel. Also: VESA 640x480 timing, the 320x240 pixel-doubled
mode, the vsync interrupt and the underflow counter."""
from pathlib import Path

import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge
from cocotb.utils import get_sim_time
from PIL import Image, ImageDraw

from cxtb import CLK_NS, Apb, AxiReadMemory, start

CTRL, FB_BASE, STRIDE, STATUS, UNDERFLOW, RESOLUTION, FRAME = 0x0, 0x4, 0x8, 0xC, 0x10, 0x14, 0x18
EN, MODE_HALF, VSYNC_IE = 1, 2, 4
FB = 0x8780_0000                       # top of SDRAM, as the device tree reserves it
MEDIA = Path(__file__).resolve().parents[2] / "docs/computer/media"
H_TOTAL, H_ACTIVE, H_SYNC, H_FP = 800, 640, 96, 16
V_TOTAL, V_ACTIVE, V_SYNC, V_FP = 525, 480, 2, 10


def test_card(w, h):
    """Deterministic test card: colour bars, ramps, a grid, circles and a label (RGB888)."""
    im = Image.new("RGB", (w, h), (16, 16, 24))
    d = ImageDraw.Draw(im)
    bars = [(255, 255, 255), (255, 255, 0), (0, 255, 255), (0, 255, 0),
            (255, 0, 255), (255, 0, 0), (0, 0, 255), (0, 0, 0)]
    bw = w // len(bars)
    for i, c in enumerate(bars):
        d.rectangle([i * bw, 0, (i + 1) * bw - 1, h // 3], fill=c)
    for x in range(w):
        v = x * 255 // (w - 1)
        d.line([x, h // 3 + 1, x, h // 2], fill=(v, 0, 255 - v))
        d.line([x, h // 2 + 1, x, 2 * h // 3], fill=(v, v, v))
    for x in range(0, w, w // 16):
        d.line([x, 2 * h // 3, x, h - 1], fill=(64, 64, 96))
    for y in range(2 * h // 3, h, h // 12):
        d.line([0, y, w - 1, y], fill=(64, 64, 96))
    d.ellipse([w // 2 - h // 7, 5 * h // 6 - h // 7, w // 2 + h // 7, 5 * h // 6 + h // 7],
              outline=(255, 200, 0), width=max(1, w // 160))
    d.text((w // 20, 3 * h // 4), "CX-1 display engine", fill=(255, 255, 255))
    d.text((w // 20, 3 * h // 4 + h // 24), "RGB565 scan-out", fill=(0, 255, 128))
    return np.asarray(im)


def to565(rgb):
    r, g, b = (rgb[..., 0].astype(np.uint16) >> 3, rgb[..., 1].astype(np.uint16) >> 2,
               rgb[..., 2].astype(np.uint16) >> 3)
    return (r << 11) | (g << 5) | b


def from565(p):
    r, g, b = (p >> 11) & 31, (p >> 5) & 63, p & 31
    return np.stack([(r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)], -1).astype(np.uint8)


async def capture_frame(dut):
    """Wait for a frame start (VSYNC pulse), then record 480 lines x 640 DE pixels."""
    await FallingEdge(dut.vid_vsync)
    img = np.zeros((V_ACTIVE, H_ACTIVE), np.uint16)
    for y in range(V_ACTIVE):
        await RisingEdge(dut.vid_de)
        await ReadOnly()
        for x in range(H_ACTIVE):
            if x:
                await RisingEdge(dut.clk)
                await ReadOnly()
            assert int(dut.vid_de.value) == 1, f"DE dropped at ({x},{y})"
            img[y, x] = (int(dut.vid_r.value) << 11) | (int(dut.vid_g.value) << 5) | int(dut.vid_b.value)
        await RisingEdge(dut.clk)
        await ReadOnly()
        assert int(dut.vid_de.value) == 0, "DE longer than 640"
    await RisingEdge(dut.clk)                # leave the ReadOnly phase
    return img


async def setup(dut, w, h, mode, latency=4, stall_every=0):
    src = test_card(w, h)
    fb565 = to565(src)
    mem = bytearray(fb565.astype("<u2").tobytes())
    await start(dut)
    apb = Apb(dut)
    mem_model = AxiReadMemory(dut, mem, FB, prefix="m_", dw=64, latency=latency, stall_every=stall_every)
    await apb.write(FB_BASE, FB)
    await apb.write(STRIDE, w * 2)
    await apb.write(CTRL, EN | mode)
    await FallingEdge(dut.vid_vsync)         # the frame after this one is the first fetched one
    return apb, fb565, mem_model


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def frame_640x480_png(dut):
    apb, fb565, mem = await setup(dut, 640, 480, 0, latency=12, stall_every=5)
    assert await apb.read(RESOLUTION) == (480 << 16) | 640
    got = await capture_frame(dut)
    MEDIA.mkdir(parents=True, exist_ok=True)
    out = MEDIA / "cx1-display-640x480.png"
    Image.fromarray(from565(got)).save(out, optimize=True)
    assert np.array_equal(got, fb565), f"{int((got != fb565).sum())} pixels differ"
    back = np.asarray(Image.open(out).convert("RGB"))
    assert np.array_equal(back, from565(fb565)), "saved PNG differs from the source image"
    assert await apb.read(UNDERFLOW) == 0 and not (await apb.read(STATUS)) & 2
    assert mem.bursts >= 2 * 480 * 20 // 2


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def frame_320x240_doubled(dut):
    apb, fb565, _ = await setup(dut, 320, 240, MODE_HALF)
    assert await apb.read(RESOLUTION) == (240 << 16) | 320
    got = await capture_frame(dut)
    out = MEDIA / "cx1-display-320x240-doubled.png"
    Image.fromarray(from565(got)).save(out, optimize=True)
    assert np.array_equal(got, np.repeat(np.repeat(fb565, 2, 0), 2, 1)), "not a 2x2 pixel double"


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def timing_vsync_irq_underflow(dut):
    """VESA 640x480 sync timing, vsync interrupt and frame counter, then a starved memory."""
    apb, _, mem = await setup(dut, 640, 480, VSYNC_IE, latency=3000)
    # timing: HSYNC period and width, VSYNC period and width (in clocks)
    await FallingEdge(dut.vid_hsync)
    t0 = get_sim_time("ns")
    await RisingEdge(dut.vid_hsync)
    t1 = get_sim_time("ns")
    await FallingEdge(dut.vid_hsync)
    t2 = get_sim_time("ns")
    assert (t1 - t0) / CLK_NS == H_SYNC and (t2 - t0) / CLK_NS == H_TOTAL
    await FallingEdge(dut.vid_vsync)
    v0 = get_sim_time("ns")
    await RisingEdge(dut.vid_vsync)
    v1 = get_sim_time("ns")
    assert (v1 - v0) / CLK_NS == V_SYNC * H_TOTAL
    st = await apb.read(STATUS)
    assert st & 1 and st & 4, "vsync pending, in vertical blank"
    assert int(dut.irq.value) == 1
    await apb.write(STATUS, 1)
    assert int(dut.irq.value) == 0
    f0 = await apb.read(FRAME)
    await FallingEdge(dut.vid_vsync)
    v2 = get_sim_time("ns")
    assert (v2 - v0) / CLK_NS == V_TOTAL * H_TOTAL, "frame = 525 lines of 800 clocks (59.52 Hz)"
    assert await apb.read(FRAME) == f0 + 1
    # a 3000-cycle memory cannot feed 1 word / 4 clocks: active pixels go black and are counted
    assert await apb.read(UNDERFLOW) > 0
    assert (await apb.read(STATUS)) & 2
    await apb.write(UNDERFLOW, 0)
    assert await apb.read(UNDERFLOW) < 100
