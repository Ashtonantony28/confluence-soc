// hart1: hart 0 releases hart 1 (the OoO Xmlacc compute core) through hart1_ctl and they
// exchange mailbox messages with doorbells; hart 1 also writes a result table that hart 0
// reads through the coherent L1s/L2 (write-through L1 D$ + L2 invalidates, MEMORY.md).
#include "cx1.h"

#define H1 CX1_HART1_BASE
#define ROUNDS 3
static volatile uint64_t table[16];

static uint64_t work(uint64_t x) { return x * x + 7 * x + 1; }

void hart1_main(void) {                       // crt0: a0 = 1 lands here on hart 1's stack
  for (int r = 0; r < ROUNDS; r++) {
    while (!(mmio_r32(H1 + HART1_DB_TO_H1) & HART1_DB_TO_H1_PENDING_MASK)) {}
    uint64_t x = mmio_r32(H1 + HART1_TO_H1(0)) | (uint64_t)mmio_r32(H1 + HART1_TO_H1(1)) << 32;
    mmio_w32(H1 + HART1_DB_TO_H1_ACK, 1);
    for (int i = 0; i < 16; i++) table[i] = work(x + (uint64_t)i);
    uint64_t y = work(x);
    mmio_w32(H1 + HART1_TO_H0(0), (uint32_t)y);
    mmio_w32(H1 + HART1_TO_H0(1), (uint32_t)(y >> 32));
    mmio_w32(H1 + HART1_DB_TO_H0, 1);
  }
  for (;;) {}
}

extern char _start[];

int main(void) {
  uart_init(CX1_UART0_BASE);
  mmio_w32(H1 + HART1_START_PC_LO, (uint32_t)(uintptr_t)_start);
  mmio_w32(H1 + HART1_START_PC_HI, (uint32_t)((uintptr_t)_start >> 32));
  mmio_w32(H1 + HART1_CTRL, HART1_CTRL_RUN_MASK);
  cx_printf("hart1: released at %p\n", _start);
  for (int r = 0; r < ROUNDS; r++) {
    uint64_t x = 0x100000000ull * (uint64_t)(r + 1) + 12345u * (uint64_t)r;
    mmio_w32(H1 + HART1_TO_H1(0), (uint32_t)x);
    mmio_w32(H1 + HART1_TO_H1(1), (uint32_t)(x >> 32));
    mmio_w32(H1 + HART1_DB_TO_H1, 1);
    uint64_t t = cx_mtime() + 2000000;
    while (!(mmio_r32(H1 + HART1_DB_TO_H0) & HART1_DB_TO_H0_PENDING_MASK)) CHECK(cx_mtime() < t, 2);
    uint64_t y = mmio_r32(H1 + HART1_TO_H0(0)) | (uint64_t)mmio_r32(H1 + HART1_TO_H0(1)) << 32;
    mmio_w32(H1 + HART1_DB_TO_H0_ACK, 1);
    cx_printf("hart1: round %d x=%lx -> %lx\n", r, x, y);
    CHECK(y == work(x), 3);
    for (int i = 0; i < 16; i++) CHECK(table[i] == work(x + (uint64_t)i), 4);
  }
  return 0;
}
