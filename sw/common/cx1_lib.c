// cx1_lib.c: console, finisher and trap helpers for CX-1 bare-metal code (ADR 0010).
#include <stdarg.h>
#include "cx1.h"

#ifdef CX1_ROM
#define con ((uintptr_t)CX1_UART0_BASE)   /* the boot ROM has no initialised data */
#else
static uintptr_t con = CX1_UART0_BASE;
volatile cx_irq_fn cx_irq_handler;
#endif

void uart_init(uintptr_t base) {
#ifndef CX1_ROM
  con = base;
#endif
  mmio_w32(base + UART_LCR, UART_LCR_DLAB);
  mmio_w32(base + UART_DLL, CX1_UART_DIV_115200 & 0xFF);
  mmio_w32(base + UART_DLM, CX1_UART_DIV_115200 >> 8);
  mmio_w32(base + UART_LCR, UART_LCR_8N1);
  mmio_w32(base + UART_FCR, UART_FCR_EN);
  mmio_w32(base + UART_IER, 0);
}

void uart_putc(char c) {
  if (c == '\n') uart_putc('\r');
  while (!(mmio_r32(con + UART_LSR) & UART_LSR_THRE)) {}
  mmio_w32(con + UART_THR, (uint8_t)c);
}

int uart_getc(void) {
  if (!(mmio_r32(con + UART_LSR) & UART_LSR_DR)) return -1;
  return (int)(mmio_r32(con + UART_RBR) & 0xFF);
}

void cx_puts(const char *s) { while (*s) uart_putc(*s++); }

static void put_num(uint64_t v, unsigned base, int width, char pad, int neg) {
  char buf[24];
  int n = 0;
  do { unsigned d = (unsigned)(v % base); buf[n++] = (char)(d < 10 ? '0' + d : 'a' + d - 10); v /= base; } while (v);
  if (neg) buf[n++] = '-';
  while (n < width) buf[n++] = pad;
  while (n) uart_putc(buf[--n]);
}

void cx_printf(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  for (; *fmt; fmt++) {
    if (*fmt != '%') { uart_putc(*fmt); continue; }
    fmt++;
    char pad = ' ';
    int width = 0, lng = 0;
    if (*fmt == '0') { pad = '0'; fmt++; }
    while (*fmt >= '0' && *fmt <= '9') width = width * 10 + (*fmt++ - '0');
    while (*fmt == 'l') { lng = 1; fmt++; }
    switch (*fmt) {
      case 'd': { int64_t v = lng ? va_arg(ap, int64_t) : va_arg(ap, int);
                  put_num(v < 0 ? (uint64_t)-v : (uint64_t)v, 10, width, pad, v < 0); break; }
      case 'u': put_num(lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned), 10, width, pad, 0); break;
      case 'x': put_num(lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned), 16, width, pad, 0); break;
      case 'p': cx_puts("0x"); put_num((uint64_t)va_arg(ap, void *), 16, 0, ' ', 0); break;
      case 's': { const char *s = va_arg(ap, const char *); cx_puts(s ? s : "(null)"); break; }
      case 'c': uart_putc((char)va_arg(ap, int)); break;
      case '%': uart_putc('%'); break;
      default: uart_putc('?'); break;
    }
  }
  va_end(ap);
}

uint64_t cx_mtime(void) { return mmio_r64(CX1_CLINT_BASE + CLINT_MTIME); }

void cx_delay_cycles(uint64_t n) {
  uint64_t t = cx_mtime() + n;
  while (cx_mtime() < t) {}
}

static void drain(void) {
  while (!(mmio_r32(con + UART_LSR) & UART_LSR_TEMT)) {}
}

void cx_pass(void) {
  drain();
  mmio_w32(CX1_SYSCTRL_BASE + SYSCTRL_TEST, SYSCTRL_TEST_PASS);
  for (;;) {}
}

void cx_fail(unsigned code) {
  drain();
  mmio_w32(CX1_SYSCTRL_BASE + SYSCTRL_TEST, SYSCTRL_TEST_FAIL(code ? code : 1));
  for (;;) {}
}

void l2_op(unsigned op, uintptr_t start, size_t len) {
  mmio_w32(CX1_L2CTL_BASE + L2_START, (uint32_t)start);
  mmio_w32(CX1_L2CTL_BASE + L2_LENGTH, (uint32_t)len);
  mmio_w32(CX1_L2CTL_BASE + L2_CMD, (op << L2_CMD_OP_SHIFT) | L2_CMD_GO_MASK);
  while (mmio_r32(CX1_L2CTL_BASE + L2_STATUS) & L2_STATUS_BUSY_MASK) {}
}

#ifndef CX1_ROM
// called from crt0.S with the saved register frame
void cx_trap(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
  if ((mcause & MCAUSE_INT) && cx_irq_handler) { cx_irq_handler(mcause); return; }
  cx_printf("\nUNEXPECTED TRAP mcause=%lx mepc=%lx mtval=%lx\n", mcause, mepc, mtval);
  cx_fail(0x7F);
}
#endif

// freestanding builds: the compiler may emit calls to these for struct copies and zeroing
void *memcpy(void *d, const void *s, size_t n) {
  uint8_t *dp = d;
  const uint8_t *sp = s;
  while (n--) *dp++ = *sp++;
  return d;
}

void *memset(void *d, int c, size_t n) {
  uint8_t *dp = d;
  while (n--) *dp++ = (uint8_t)c;
  return d;
}
