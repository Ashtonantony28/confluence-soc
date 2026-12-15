// timer: CLINT machine timer interrupts on hart 0 (mtimecmp, mie.MTIE, mstatus.MIE, wfi) and
// the `time` CSR, which must read the CLINT's mtime (SPEC 6.3: 25 MHz, no prescaler).
#include "cx1.h"

#define PERIOD 5000u
#define TICKS 4
static volatile int ticks;
static volatile uint64_t late_max;

static void on_irq(uint64_t mcause) {
  CHECK(mcause == (MCAUSE_INT | 7), 10);
  uint64_t now = cx_mtime();
  uint64_t cmp = mmio_r64(CX1_CLINT_BASE + CLINT_MTIMECMP(0));
  if (now - cmp > late_max) late_max = now - cmp;
  ticks++;
  mmio_w64(CX1_CLINT_BASE + CLINT_MTIMECMP(0), ticks < TICKS ? cmp + PERIOD : ~0ull);
}

int main(void) {
  uart_init(CX1_UART0_BASE);
  uint64_t t0 = cx_mtime(), tc = csr_read(time), t1 = cx_mtime();
  cx_printf("timer: mtime %lu time %lu mtime %lu\n", t0, tc, t1);
  CHECK(t0 <= tc && tc <= t1, 2);
  cx_irq_handler = on_irq;
  mmio_w64(CX1_CLINT_BASE + CLINT_MTIMECMP(0), cx_mtime() + PERIOD);
  csr_set(mie, MIE_MTIE);
  csr_set(mstatus, MSTATUS_MIE);
  uint64_t start = cx_mtime();
  while (ticks < TICKS) __asm__ volatile("wfi");
  uint64_t el = cx_mtime() - start;
  csr_clear(mstatus, MSTATUS_MIE);
  cx_printf("timer: %d interrupts in %lu cycles, worst latency %lu cycles\n", ticks, el, late_max);
  CHECK(el >= (TICKS - 1) * PERIOD && el < (TICKS + 2) * PERIOD, 3);
  CHECK(late_max < 500, 4);
  CHECK(mmio_r32(CX1_CLINT_BASE + CLINT_MSIP(0)) == 0, 5);
  return 0;
}
