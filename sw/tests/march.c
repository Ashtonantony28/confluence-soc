// march: SDRAM through the whole hierarchy. March C- over 1 MiB (64-bit words) and an
// address-in-address pass over 4 MiB that touches every row/bank/column bit of the
// controller's map (MEMORY.md: row o[26:14], bank o[13:12], column o[11:2]).
#include "cx1.h"

#define BASE (CX1_DRAM_BASE + 0x200000)
#define MARCH_BYTES (1u << 20)
#define AIA_BYTES (4u << 20)

static volatile uint64_t *const M = (volatile uint64_t *)BASE;

int main(void) {
  uart_init(CX1_UART0_BASE);
  const uint64_t p0 = 0x5A5A5A5A0F0F0F0Full, p1 = ~p0;
  const unsigned n = MARCH_BYTES / 8;
  uint64_t t = cx_mtime();
  for (unsigned i = 0; i < n; i++) M[i] = p0;
  for (unsigned i = 0; i < n; i++) { CHECK(M[i] == p0, 2); M[i] = p1; }
  for (unsigned i = 0; i < n; i++) { CHECK(M[i] == p1, 3); M[i] = p0; }
  for (unsigned i = n; i--;) { CHECK(M[i] == p0, 4); M[i] = p1; }
  for (unsigned i = n; i--;) { CHECK(M[i] == p1, 5); M[i] = p0; }
  for (unsigned i = 0; i < n; i++) CHECK(M[i] == p0, 6);
  cx_printf("march: March C- over %u KiB ok (%lu cycles)\n", MARCH_BYTES >> 10, cx_mtime() - t);
  // address in address, one word per 32-byte line (every L2 refill hits a new line)
  t = cx_mtime();
  for (unsigned o = 0; o < AIA_BYTES; o += 32) M[o / 8] = (BASE + o) ^ 0xC0FFEE0000000000ull;
  for (unsigned o = 0; o < AIA_BYTES; o += 32)
    CHECK(M[o / 8] == ((BASE + o) ^ 0xC0FFEE0000000000ull), 7);
  cx_printf("march: address-in-address over %u MiB ok (%lu cycles)\n", AIA_BYTES >> 20,
            cx_mtime() - t);
  return 0;
}
