// l2: L2 maintenance CSRs (MEMORY.md): GEOMETRY, hit/miss counters, clean range, invalidate
// range (drops dirty data), flush all. Memory contents are observed through the cache itself:
// clean X, overwrite with Y, invalidate -> X comes back from SDRAM.
#include "cx1.h"

#define BUF ((volatile uint64_t *)(CX1_DRAM_BASE + 0x100000))
#define N 256                                   /* 2 KiB = 64 lines */

static uint32_t l2r(unsigned off) { return mmio_r32(CX1_L2CTL_BASE + off); }

int main(void) {
  uart_init(CX1_UART0_BASE);
  uint32_t geo = l2r(L2_GEOMETRY);
  cx_printf("l2: geometry %08x\n", geo);
  CHECK(geo == (64u | 4u << 16 | 32u << 24), 2);
  mmio_w32(CX1_L2CTL_BASE + L2_CMD, L2_CMD_CLR_STATS_MASK);
  // the counters restart from 0; the few fetches/loads between the clear and the reads that
  // miss the L1 (this code, the stack) are counted too
  uint32_t h0 = l2r(L2_HITS), m0 = l2r(L2_MISSES);
  cx_printf("l2: after clear hits %u misses %u\n", h0, m0);
  CHECK(h0 < 16 && m0 < 16, 3);

  for (int i = 0; i < N; i++) BUF[i] = 0x1111000000000000ull + i;          // X
  l2_op(L2_OP_CLEAN, (uintptr_t)BUF, N * 8);
  for (int i = 0; i < N; i++) BUF[i] = 0x2222000000000000ull + i;          // Y, dirty in L2
  l2_op(L2_OP_INVAL, (uintptr_t)BUF, N * 8);                               // drop Y
  for (int i = 0; i < N; i++) CHECK(BUF[i] == 0x1111000000000000ull + (uint64_t)i, 4);
  cx_printf("l2: clean + invalidate range ok\n");

  for (int i = 0; i < N; i++) BUF[i] = 0x3333000000000000ull + i;
  l2_op(L2_OP_FLUSH_ALL, 0, 0);
  l2_op(L2_OP_INVAL, (uintptr_t)BUF, N * 8);   // nothing dirty left: SDRAM has the 0x3333 data
  for (int i = 0; i < N; i++) CHECK(BUF[i] == 0x3333000000000000ull + (uint64_t)i, 5);
  uint32_t h = l2r(L2_HITS), m = l2r(L2_MISSES), wb = l2r(L2_WRITEBACKS);
  cx_printf("l2: flush all ok; hits %u misses %u writebacks %u status %x\n", h, m, wb,
            l2r(L2_STATUS));
  CHECK(m >= 2 * N / 4 && wb >= N / 4 && h > 0, 6);
  CHECK((l2r(L2_STATUS) & (L2_STATUS_BUSY_MASK | L2_STATUS_WB_ERR_MASK)) == 0, 7);
  return 0;
}
