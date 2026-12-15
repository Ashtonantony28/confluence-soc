// fpu: F and D on hart 0 (SPEC 5.1 P3; vortex-v FPU=1, ADR 0019). Turns on mstatus.FS, runs
// FMA, divide, square root, conversions, compares and the rounding modes on values whose IEEE
// results are exact or well known, and checks the bits and the accrued fflags. The commit log
// of this test diffs against cx1-emu (Berkeley SoftFloat) instruction by instruction.
// Built with -march=rv64imafdc -mabi=lp64 (sw/Makefile): FP registers, integer ABI.
#include "cx1.h"

#define MSTATUS_FS_INITIAL (1ull << 13)
#define FFLAGS_NX 0x01u
#define FFLAGS_DZ 0x08u
#define FFLAGS_NV 0x10u

static uint64_t d2u(double d) { uint64_t u; __builtin_memcpy(&u, &d, 8); return u; }
static uint32_t f2u(float f) { uint32_t u; __builtin_memcpy(&u, &f, 4); return u; }

int main(void) {
  uart_init(CX1_UART0_BASE);
  CHECK(csr_read(misa) & ((1u << ('F' - 'A')) | (1u << ('D' - 'A'))), 2);
  csr_set(mstatus, MSTATUS_FS_INITIAL);
  csr_write(fcsr, 0);
  volatile double a = 1.5, b = 2.25, c = -0.75, three = 3.0, zero = 0.0, two = 2.0;
  volatile float fa = 1.25f, fb = 4.0f;
  double r;
  __asm__ volatile("fmadd.d %0, %1, %2, %3" : "=f"(r) : "f"(a), "f"(b), "f"(c));
  CHECK(d2u(r) == d2u(2.625), 3);                                   // 1.5 * 2.25 - 0.75
  __asm__ volatile("fsqrt.d %0, %1" : "=f"(r) : "f"(b));
  CHECK(d2u(r) == d2u(1.5), 4);
  CHECK((csr_read(fflags) & 0x1f) == 0, 5);                         // all exact so far
  r = 1.0 / three;
  CHECK(d2u(r) == 0x3FD5555555555555ull, 6);                        // RNE
  CHECK(csr_read(fflags) & FFLAGS_NX, 7);
  csr_write(frm, 3);                                                // RUP
  __asm__ volatile("fdiv.d %0, %1, %2" : "=f"(r) : "f"(1.0), "f"(three));
  CHECK(d2u(r) == 0x3FD5555555555556ull, 8);
  csr_write(frm, 0);
  __asm__ volatile("fsqrt.d %0, %1" : "=f"(r) : "f"(two));
  CHECK(d2u(r) == 0x3FF6A09E667F3BCDull, 9);
  csr_write(fflags, 0);
  r = 1.0 / zero;
  CHECK(d2u(r) == 0x7FF0000000000000ull && (csr_read(fflags) & FFLAGS_DZ), 10);
  csr_write(fflags, 0);
  __asm__ volatile("fsqrt.d %0, %1" : "=f"(r) : "f"(c));
  CHECK(d2u(r) == 0x7FF8000000000000ull && (csr_read(fflags) & FFLAGS_NV), 11);  // canonical NaN
  float fr = fa * fb + fa;
  CHECK(f2u(fr) == f2u(6.25f), 12);
  long i;
  __asm__ volatile("fcvt.l.d %0, %1, rtz" : "=r"(i) : "f"(-2.75));
  CHECK(i == -2, 13);
  CHECK((long)(a * 1000.0) == 1500 && (double)(long)-7 == -7.0, 14);
  CHECK(a < b && !(b < a) && c < zero, 15);
  double s = 0;
  for (int k = 1; k <= 16; k++) s += 1.0 / (double)(k * k);        // a few dozen dependent ops
  cx_printf("fpu: sum %lx fflags %lx\n", d2u(s), csr_read(fflags));
  CHECK(d2u(s) > d2u(1.58) && d2u(s) < d2u(1.59), 16);
  cx_puts("fpu: PASS\n");
  cx_pass();
}
