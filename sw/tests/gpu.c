// gpu: the Prism CSR window (docs/computer/gpu/COMMANDS.md): ID reads "PRSM". With the stub
// (CAPS0 = 0, no cores) that is all; with the real cx_prism the test reports its caps.
#include "cx1.h"

int main(void) {
  uart_init(CX1_UART0_BASE);
  uint32_t id = mmio_r32(CX1_GPU_BASE + GPU_ID), caps = mmio_r32(CX1_GPU_BASE + GPU_CAPS0);
  cx_printf("gpu: id %08x version %08x caps0 %08x hw_cfg.gpu %u\n", id,
            mmio_r32(CX1_GPU_BASE + GPU_VERSION), caps,
            mmio_r32(CX1_SYSCTRL_BASE + SYSCTRL_HW_CFG) & SYSCTRL_HW_CFG_GPU_MASK);
  CHECK(id == GPU_ID_VALUE, 2);
  if ((caps & 0xFF) == 0) cx_puts("gpu: stub cx_prism (no cores): no kernel run\n");
  return 0;
}
