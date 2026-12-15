// display: draw a test pattern into the framebuffer, clean it out of the L2 (the display
// engine is a non-coherent DMA master), scan it out at 640x480 and ask the bench to dump a
// frame ("@@FB display@@" -> build/chip/tests/display/display.png). run_tests.py compares the
// PNG with the same pattern computed in Python, pixel for pixel.
#include "cx1.h"

static uint16_t pattern(unsigned x, unsigned y) {
  // eight vertical colour bars on top, a gradient below, a 1-pixel white border
  if (x == 0 || y == 0 || x == CX1_FB_WIDTH - 1 || y == CX1_FB_HEIGHT - 1) return 0xFFFF;
  if (y < 240) {
    static const uint16_t bars[8] = {0xFFFF, 0xFFE0, 0x07FF, 0x07E0, 0xF81F, 0xF800, 0x001F, 0x0000};
    return bars[x / 80];
  }
  unsigned r = (x * 31) / 639, g = ((y - 240) * 63) / 239, b = 31 - r;
  return (uint16_t)(r << 11 | g << 5 | b);
}

static uint32_t frame(void) { return mmio_r32(CX1_DISPLAY_BASE + DISP_FRAME); }

int main(void) {
  uart_init(CX1_UART0_BASE);
  // Built 4 pixels (one 64-bit store) at a time from per-row tables: per-pixel divides would
  // take tens of millions of simulated cycles. Rows 1..239 are all the same; in rows 240..478
  // only the green field changes with y.
  volatile uint64_t *fb = (volatile uint64_t *)CX1_FB_DEFAULT_BASE;
  enum { W4 = CX1_FB_WIDTH / 4 };
  static uint64_t white[W4], bars[W4], grad[W4], gmask[W4];
  for (unsigned i = 0; i < W4; i++) {
    uint64_t w = 0, b = 0, g = 0, m = 0;
    for (unsigned k = 0; k < 4; k++) {
      unsigned x = 4 * i + k;
      w |= (uint64_t)0xFFFF << 16 * k;
      b |= (uint64_t)pattern(x, 1) << 16 * k;
      g |= (uint64_t)pattern(x, 240) << 16 * k;           // g field 0 at y = 240
      if (x != 0 && x != CX1_FB_WIDTH - 1) m |= (uint64_t)1 << (16 * k + 5);
    }
    white[i] = w; bars[i] = b; grad[i] = g; gmask[i] = m;
  }
  for (unsigned y = 0; y < CX1_FB_HEIGHT; y++) {
    volatile uint64_t *row = fb + y * W4;
    if (y == 0 || y == CX1_FB_HEIGHT - 1) for (unsigned i = 0; i < W4; i++) row[i] = white[i];
    else if (y < 240) for (unsigned i = 0; i < W4; i++) row[i] = bars[i];
    else {
      uint64_t g = ((y - 240) * 63) / 239;
      for (unsigned i = 0; i < W4; i++) row[i] = grad[i] | gmask[i] * g;
    }
  }
  l2_op(L2_OP_CLEAN, CX1_FB_DEFAULT_BASE, CX1_FB_WIDTH * CX1_FB_HEIGHT * 2);
  mmio_w32(CX1_DISPLAY_BASE + DISP_FB_BASE, (uint32_t)CX1_FB_DEFAULT_BASE);
  mmio_w32(CX1_DISPLAY_BASE + DISP_STRIDE, CX1_FB_WIDTH * 2);
  mmio_w32(CX1_DISPLAY_BASE + DISP_CTRL, DISP_CTRL_ENABLE_MASK);
  uint32_t res = mmio_r32(CX1_DISPLAY_BASE + DISP_RESOLUTION);
  cx_printf("display: %ux%u, pattern drawn and cleaned\n", res & 0xFFFF, res >> 16);
  CHECK(res == (CX1_FB_WIDTH | (uint32_t)CX1_FB_HEIGHT << 16), 2);
  uint32_t f0 = frame();
  while (frame() < f0 + 1) {}            // the new base is latched at the next vblank
  mmio_w32(CX1_DISPLAY_BASE + DISP_STATUS, DISP_STATUS_UNDERFLOW_MASK | DISP_STATUS_VSYNC_MASK);
  mmio_w32(CX1_DISPLAY_BASE + DISP_UNDERFLOW, 0);
  cx_puts("@@FB display@@\n");
  f0 = frame();
  while (frame() < f0 + 2) {}            // the dump is the next complete frame
  uint32_t uf = mmio_r32(CX1_DISPLAY_BASE + DISP_UNDERFLOW);
  cx_printf("display: frame %u, underflow pixels %u\n", frame(), uf);
  CHECK(uf == 0, 3);
  return 0;
}
