// hello: the I1 milestone (Ferrite SPEC sec. 11): hart 0 runs from SDRAM and prints over UART0.
#include "cx1.h"

int main(unsigned long hartid, unsigned long dtb) {
  uart_init(CX1_UART0_BASE);
  cx_printf("Hello from CX-1 hart %lu (dtb at 0x%lx)\n", hartid, dtb);
  uint32_t id = mmio_r32(CX1_SYSCTRL_BASE + SYSCTRL_CHIP_ID);
  uint32_t cfg = mmio_r32(CX1_SYSCTRL_BASE + SYSCTRL_HW_CFG);
  cx_printf("chip id %08x hw_cfg %08x misa %lx\n", id, cfg, csr_read(misa));
  CHECK(id == CX1_CHIP_ID_VALUE, 2);
  CHECK(*(volatile uint32_t *)dtb == 0xedfe0dd0u, 3);    // FDT magic (big-endian d00dfeed)
  return 0;
}
