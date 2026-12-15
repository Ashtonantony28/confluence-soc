// npu: NanoXL is present at CX1_NPU_BASE with the frozen ID/VERSION, and its command ring
// works end to end through the chip: the ring sits in DRAM (cleaned out of the L2, NanoXL is a
// non-coherent master on the crossbar), a single END word is rung in, the NPU fetches it over
// its 128-bit mf master and the 128->64 downsizer, END_COUNT increments and the END interrupt
// reaches PLIC source CX1_IRQ_NPU. Command encoding: nanoxl/isa.py (END = opcode 0x01, no fields).
#include "cx1.h"

#define RING_ADDR  (CX1_DRAM_BASE + 0x00100000UL)
#define RING_WORDS 4U

static uint32_t npu(unsigned off) { return mmio_r32(CX1_NPU_BASE + off); }

int main(void) {
  uart_init(CX1_UART0_BASE);
  uint32_t hw = mmio_r32(CX1_SYSCTRL_BASE + SYSCTRL_HW_CFG);
  if (!(hw & SYSCTRL_HW_CFG_NPU_MASK)) { cx_puts("npu: not fitted (HW_CFG.npu = 0), skipped\n"); return 0; }
  uint32_t id = npu(NPU_ID), ver = npu(NPU_VERSION);
  cx_printf("npu: id %x version %x\n", id, ver);
  CHECK(id == NPU_ID_VALUE, 2);
  CHECK(ver == 0x00010000U, 3);

  volatile uint64_t *ring = (volatile uint64_t *)RING_ADDR;
  for (unsigned i = 0; i < 2 * RING_WORDS; i++) ring[i] = 0;
  ring[0] = 0x01;                        // word 0: END (128-bit, upper bits zero)
  l2_op(L2_OP_CLEAN, RING_ADDR, RING_WORDS * 16);

  mmio_w32(CX1_NPU_BASE + NPU_RING_BASE, (uint32_t)RING_ADDR);
  mmio_w32(CX1_NPU_BASE + NPU_RING_SIZE, RING_WORDS);
  mmio_w32(CX1_NPU_BASE + NPU_IRQ_EN, 1);
  uint32_t ends0 = npu(NPU_END_COUNT);
  mmio_w32(CX1_NPU_BASE + NPU_DOORBELL, 1);    // tail = 1: one word queued
  unsigned spin = 0;
  while (npu(NPU_END_COUNT) == ends0 && ++spin < 100000) {}
  uint32_t st = npu(NPU_STATUS), err = npu(NPU_ERR_CODE);
  cx_printf("npu: END_COUNT %u status %x err %u head %u\n", npu(NPU_END_COUNT), st, err, npu(NPU_RING_HEAD));
  CHECK(npu(NPU_END_COUNT) == ends0 + 1, 4);
  CHECK(err == 0, 5);
  CHECK(npu(NPU_IRQ_STATUS) & 1, 6);
  // the interrupt is visible as pending at the PLIC
  CHECK(mmio_r32(CX1_PLIC_BASE + PLIC_PENDING + 4 * (CX1_IRQ_NPU / 32)) & (1U << (CX1_IRQ_NPU % 32)), 7);
  mmio_w32(CX1_NPU_BASE + NPU_IRQ_STATUS, 1);
  CHECK((npu(NPU_IRQ_STATUS) & 1) == 0, 8);
  return 0;
}
