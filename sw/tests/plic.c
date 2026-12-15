// plic: external interrupts through the PLIC to hart 0 M-mode (context 0):
//  1. GPIO pin 5 rising edge (source CX1_IRQ_GPIO_PIN(5) = 21): the bench drives the pin when the
//     console prints "@@GPIO 0020@@";
//  2. UART0 received data (source 1) using the 16550's internal loopback (MCR bit 4).
#include "cx1.h"

static volatile uint32_t claimed[4];
static volatile int nclaim;

static void on_irq(uint64_t mcause) {
  CHECK(mcause == (MCAUSE_INT | 11), 10);
  uint32_t s = mmio_r32(CX1_PLIC_BASE + PLIC_CLAIM(CX1_PLIC_CTX_H0_M));
  if (s == (uint32_t)CX1_IRQ_GPIO_PIN(5)) mmio_w32(CX1_GPIO_BASE + GPIO_RISE_IP, 1u << 5);
  if (s == CX1_IRQ_UART0) (void)mmio_r32(CX1_UART0_BASE + UART_RBR);   // pop: clears RDA
  if (nclaim < 4) claimed[nclaim] = s;
  nclaim++;
  mmio_w32(CX1_PLIC_BASE + PLIC_CLAIM(CX1_PLIC_CTX_H0_M), s);
}

static void wait_claims(int n) {
  for (uint64_t t = cx_mtime() + 400000; nclaim < n && cx_mtime() < t;) __asm__ volatile("wfi");
}

int main(void) {
  uart_init(CX1_UART0_BASE);
  const unsigned gsrc = CX1_IRQ_GPIO_PIN(5);
  cx_irq_handler = on_irq;
  mmio_w32(CX1_PLIC_BASE + PLIC_PRIORITY(gsrc), 2);
  mmio_w32(CX1_PLIC_BASE + PLIC_PRIORITY(CX1_IRQ_UART0), 1);
  mmio_w32(CX1_PLIC_BASE + PLIC_THRESHOLD(CX1_PLIC_CTX_H0_M), 0);
  mmio_w32(CX1_PLIC_BASE + PLIC_ENABLE(CX1_PLIC_CTX_H0_M), (1u << gsrc) | (1u << CX1_IRQ_UART0));
  mmio_w32(CX1_GPIO_BASE + GPIO_INPUT_EN, 1u << 5);
  mmio_w32(CX1_GPIO_BASE + GPIO_RISE_IP, 0xFFFF);
  mmio_w32(CX1_GPIO_BASE + GPIO_RISE_IE, 1u << 5);
  csr_set(mie, MIE_MEIE);
  csr_set(mstatus, MSTATUS_MIE);

  cx_puts("@@GPIO 0020@@\n");            // the bench raises GPIO5
  wait_claims(1);
  cx_printf("plic: gpio claim %u (expect %u)\n", claimed[0], gsrc);
  CHECK(nclaim == 1 && claimed[0] == gsrc, 2);

  // UART0 loopback: TX feeds RX internally, the pin stays idle
  mmio_w32(CX1_UART0_BASE + UART_MCR, 0x10);
  mmio_w32(CX1_UART0_BASE + UART_IER, UART_IER_RDA);
  mmio_w32(CX1_UART0_BASE + UART_THR, 'Z');
  wait_claims(2);
  mmio_w32(CX1_UART0_BASE + UART_IER, 0);
  mmio_w32(CX1_UART0_BASE + UART_MCR, 0);
  cx_printf("plic: uart claim %u (expect %u)\n", claimed[1], (unsigned)CX1_IRQ_UART0);
  CHECK(nclaim == 2 && claimed[1] == CX1_IRQ_UART0, 3);
  CHECK(mmio_r32(CX1_PLIC_BASE + PLIC_CLAIM(CX1_PLIC_CTX_H0_M)) == 0, 4);   // nothing pending
  return 0;
}
