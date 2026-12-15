// bootrom.c: CX-1 boot ROM, hart 0 (Ferrite SPEC v0.4 sec. 6.1, ADR 0010).
// Banner on UART0, then the boot source from sys_ctrl BOOT_MODE (BOOT1:BOOT0):
//   00 SPI NOR on SPI1, image header at flash offset 0
//   01 microSD on SPI0 (SPI mode): raw image at LBA 0, or the first MBR partition of type 0xFE
//   10 UART0 download: the image (header + payload) is sent over the console
//   11 simulation fast boot: the testbench preloaded SDRAM. If 0x8000_0000 holds an image
//      header it is processed like any other source; otherwise the ROM jumps to 0x8000_0000.
// Image header (32 bytes, little endian): magic 'FRRT' (0x54525246), version 1, load_addr u64,
// entry u64, size u32, crc32 u32 (IEEE 802.3, over the payload). The payload is copied to
// load_addr, checked, and entered in M-mode with a0 = hartid, a1 = DTB ROM (start.S).
#include "cx1.h"

#ifndef GIT_SHA
#define GIT_SHA "unknown"
#endif

#define FRRT_MAGIC 0x54525246u
#define FRRT_VERSION 1u
#define SD_BLOCK 512u
#define BOOT_NOR 0u
#define BOOT_SD 1u
#define BOOT_UART 2u
#define BOOT_SIM 3u

typedef struct {
  uint32_t magic, version;
  uint64_t load_addr, entry;
  uint32_t size, crc32;
} frrt_hdr_t;

static uint32_t crc_tab[256];   // .bss in on-chip SRAM

static void crc_init(void) {
  for (uint32_t n = 0; n < 256; n++) {
    uint32_t c = n;
    for (int k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
    crc_tab[n] = c;
  }
}

static uint32_t crc32(const uint8_t *p, uint32_t n) {
  uint32_t c = 0xFFFFFFFFu;
  while (n--) c = crc_tab[(c ^ *p++) & 0xFF] ^ (c >> 8);
  return c ^ 0xFFFFFFFFu;
}

__attribute__((noreturn)) static void die(const char *why) {
  cx_printf("bootrom: %s\n", why);
  for (;;) __asm__ volatile("wfi");
}

void bootrom_trap(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
  cx_printf("bootrom: trap mcause=%lx mepc=%lx mtval=%lx\n", mcause, mepc, mtval);
}

static int hdr_ok(const frrt_hdr_t *h) {
  if (h->magic != FRRT_MAGIC) return 0;
  if (h->version != FRRT_VERSION) die("unsupported image version");
  if (h->load_addr < CX1_DRAM_BASE || h->load_addr + h->size > CX1_DRAM_BASE + CX1_DRAM_SIZE)
    die("image load address outside SDRAM");
  return 1;
}

static uint64_t finish(const frrt_hdr_t *h) {
  uint32_t c = crc32((const uint8_t *)(uintptr_t)h->load_addr, h->size);
  if (c != h->crc32) {
    cx_printf("bootrom: crc %08x, header says %08x\n", c, h->crc32);
    die("bad image crc");
  }
  cx_printf("bootrom: image ok, %u bytes at %lx, entry %lx\n", h->size, h->load_addr, h->entry);
  return h->entry;
}

// ---------------------------------------------------------------- SPI (sifive,spi0) helpers
static void spi_setup(uintptr_t b, unsigned div) {
  mmio_w32(b + SPI_SCKDIV, div);
  mmio_w32(b + SPI_SCKMODE, 0);
  mmio_w32(b + SPI_CSID, 0);
  mmio_w32(b + SPI_FMT, 8u << 16);        // 8-bit frames, MSB first, single lane
  mmio_w32(b + SPI_CSMODE, SPI_CSMODE_HOLD);
}

static uint8_t spi_xfer(uintptr_t b, uint8_t v) {
  while (mmio_r32(b + SPI_TXDATA) & SPI_TXDATA_FULL) {}
  mmio_w32(b + SPI_TXDATA, v);
  uint32_t r;
  while ((r = mmio_r32(b + SPI_RXDATA)) & SPI_RXDATA_EMPTY) {}
  return (uint8_t)r;
}

static void spi_cs_off(uintptr_t b) { mmio_w32(b + SPI_CSMODE, SPI_CSMODE_AUTO); }

// ---------------------------------------------------------------- 00: SPI NOR (READ 0x03)
static void nor_read(uint32_t addr, uint8_t *dst, uint32_t n) {
  const uintptr_t b = CX1_SPI1_BASE;
  spi_setup(b, 0);
  spi_xfer(b, 0x03);
  spi_xfer(b, (uint8_t)(addr >> 16));
  spi_xfer(b, (uint8_t)(addr >> 8));
  spi_xfer(b, (uint8_t)addr);
  while (n--) *dst++ = spi_xfer(b, 0xFF);
  spi_cs_off(b);
}

static uint64_t boot_nor(void) {
  frrt_hdr_t h;
  nor_read(0, (uint8_t *)&h, sizeof h);
  if (!hdr_ok(&h)) die("no FRRT image in SPI NOR");
  nor_read(sizeof h, (uint8_t *)(uintptr_t)h.load_addr, h.size);
  return finish(&h);
}

// ---------------------------------------------------------------- 01: microSD in SPI mode
static uint8_t sd_cmd(uint8_t cmd, uint32_t arg, uint8_t crc) {
  const uintptr_t b = CX1_SPI0_BASE;
  spi_xfer(b, 0xFF);
  spi_xfer(b, 0x40 | cmd);
  spi_xfer(b, (uint8_t)(arg >> 24)); spi_xfer(b, (uint8_t)(arg >> 16));
  spi_xfer(b, (uint8_t)(arg >> 8));  spi_xfer(b, (uint8_t)arg);
  spi_xfer(b, crc);
  for (int i = 0; i < 16; i++) {
    uint8_t r = spi_xfer(b, 0xFF);
    if (!(r & 0x80)) return r;
  }
  return 0xFF;
}

static int sd_hc;

static int sd_init(void) {
  const uintptr_t b = CX1_SPI0_BASE;
  spi_setup(b, 31);                             // 25 MHz / 64 = 390 kHz for identification
  mmio_w32(b + SPI_CSMODE, SPI_CSMODE_OFF);
  for (int i = 0; i < 10; i++) spi_xfer(b, 0xFF);   // >= 74 clocks with CS high
  mmio_w32(b + SPI_CSMODE, SPI_CSMODE_HOLD);
  if (sd_cmd(0, 0, 0x95) != 0x01) return 0;
  int v2 = sd_cmd(8, 0x1AA, 0x87) == 0x01;
  if (v2) for (int i = 0; i < 4; i++) spi_xfer(b, 0xFF);
  for (int tries = 0; tries < 10000; tries++) {
    sd_cmd(55, 0, 0x01);
    if (sd_cmd(41, v2 ? 0x40000000u : 0, 0x01) == 0) {
      sd_hc = 0;
      if (v2 && sd_cmd(58, 0, 0x01) == 0) {
        uint8_t ocr0 = spi_xfer(b, 0xFF);
        for (int i = 0; i < 3; i++) spi_xfer(b, 0xFF);
        sd_hc = (ocr0 & 0x40) != 0;
      }
      mmio_w32(b + SPI_SCKDIV, 0);                  // 12.5 MHz
      return 1;
    }
  }
  return 0;
}

static void sd_read(uint32_t lba, uint8_t *dst) {
  const uintptr_t b = CX1_SPI0_BASE;
  if (sd_cmd(17, sd_hc ? lba : lba * SD_BLOCK, 0x01) != 0) die("SD read command failed");
  while (spi_xfer(b, 0xFF) != 0xFE) {}
  for (unsigned i = 0; i < SD_BLOCK; i++) dst[i] = spi_xfer(b, 0xFF);
  spi_xfer(b, 0xFF); spi_xfer(b, 0xFF);           // CRC16
}

static uint64_t boot_sd(void) {
  static uint8_t blk[SD_BLOCK];
  if (!sd_init()) die("no microSD card");
  sd_read(0, blk);
  uint32_t start = 0;
  frrt_hdr_t h;
  for (unsigned i = 0; i < sizeof h; i++) ((uint8_t *)&h)[i] = blk[i];
  if (h.magic != FRRT_MAGIC) {                     // MBR: first partition of type 0xFE
    for (int p = 0; p < 4 && !start; p++) {
      const uint8_t *e = blk + 446 + 16 * p;
      if (e[4] == 0xFE) start = e[8] | e[9] << 8 | e[10] << 16 | (uint32_t)e[11] << 24;
    }
    if (!start) die("no FRRT image or 0xFE partition on microSD");
    sd_read(start, blk);
    for (unsigned i = 0; i < sizeof h; i++) ((uint8_t *)&h)[i] = blk[i];
  }
  if (!hdr_ok(&h)) die("bad FRRT header on microSD");
  uint8_t *dst = (uint8_t *)(uintptr_t)h.load_addr;
  uint32_t got = 0, off = sizeof h;                // payload follows the header in the stream
  for (uint32_t lba = start; got < h.size; lba++) {
    sd_read(lba, blk);
    for (uint32_t i = off; i < SD_BLOCK && got < h.size; i++) dst[got++] = blk[i];
    off = 0;
  }
  spi_cs_off(CX1_SPI0_BASE);
  return finish(&h);
}

// ---------------------------------------------------------------- 10: UART0 download
static uint8_t uart_rx_byte(void) {
  int c;
  while ((c = uart_getc()) < 0) {}
  return (uint8_t)c;
}

static uint64_t boot_uart(void) {
  frrt_hdr_t h;
  cx_puts("bootrom: send FRRT image on UART0\n");
  for (unsigned i = 0; i < sizeof h; i++) ((uint8_t *)&h)[i] = uart_rx_byte();
  if (!hdr_ok(&h)) die("no FRRT header on UART0");
  uint8_t *dst = (uint8_t *)(uintptr_t)h.load_addr;
  for (uint32_t i = 0; i < h.size; i++) dst[i] = uart_rx_byte();
  return finish(&h);
}

// ---------------------------------------------------------------- 11: simulation fast boot
static uint64_t boot_sim(void) {
  const frrt_hdr_t *h = (const frrt_hdr_t *)(uintptr_t)CX1_DRAM_BASE;
  if (!hdr_ok(h)) return CX1_DRAM_BASE;            // raw image preloaded at 0x8000_0000
  frrt_hdr_t c = *h;
  // the payload follows the header; move it to load_addr (forward copy is safe when
  // load_addr <= the payload, which is where it starts)
  const uint8_t *src = (const uint8_t *)(uintptr_t)(CX1_DRAM_BASE + sizeof c);
  uint8_t *dst = (uint8_t *)(uintptr_t)c.load_addr;
  if (dst > src) for (uint32_t i = c.size; i--;) dst[i] = src[i];
  else for (uint32_t i = 0; i < c.size; i++) dst[i] = src[i];
  return finish(&c);
}

uint64_t bootrom_main(void) {
  uart_init(CX1_UART0_BASE);
  cx_puts("CX-1 bootrom " GIT_SHA "\n");
  crc_init();
  const unsigned mode = mmio_r32(CX1_SYSCTRL_BASE + SYSCTRL_BOOT_MODE) & SYSCTRL_BOOT_MODE_PINS_MASK;
  static const char *const names[4] = {"SPI NOR", "microSD", "UART", "sim"};
  cx_printf("bootrom: boot mode %u (%s)\n", mode, names[mode]);
  uint64_t entry;
  switch (mode) {
    case BOOT_NOR: entry = boot_nor(); break;
    case BOOT_SD: entry = boot_sd(); break;
    case BOOT_UART: entry = boot_uart(); break;
    default: entry = boot_sim(); break;
  }
  cx_printf("bootrom: jump to %lx\n", entry);
  // drain the console so the next stage can reprogram the UART
  while (!(mmio_r32(CX1_UART0_BASE + UART_LSR) & UART_LSR_TEMT)) {}
  return entry;
}
