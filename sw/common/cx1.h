// cx1.h: bare-metal helpers for CX-1 firmware and chip tests (ADR 0010). Addresses and offsets
// come only from the generated cx1_map.h / cx1_regs.h (Ferrite SPEC sec. 9).
#ifndef CX1_H
#define CX1_H
#include <stdint.h>
#include <stddef.h>
#include "cx1_map.h"
#include "cx1_regs.h"

static inline void mmio_w32(uintptr_t a, uint32_t v) { *(volatile uint32_t *)a = v; }
static inline uint32_t mmio_r32(uintptr_t a) { return *(volatile uint32_t *)a; }
static inline void mmio_w64(uintptr_t a, uint64_t v) { *(volatile uint64_t *)a = v; }
static inline uint64_t mmio_r64(uintptr_t a) { return *(volatile uint64_t *)a; }
static inline void mmio_w8(uintptr_t a, uint8_t v) { *(volatile uint8_t *)a = v; }
static inline uint8_t mmio_r8(uintptr_t a) { return *(volatile uint8_t *)a; }

#define csr_read(csr) ({ uint64_t __v; __asm__ volatile("csrr %0, " #csr : "=r"(__v)); __v; })
#define csr_write(csr, v) __asm__ volatile("csrw " #csr ", %0" :: "rK"((uint64_t)(v)))
#define csr_set(csr, v) __asm__ volatile("csrs " #csr ", %0" :: "rK"((uint64_t)(v)))
#define csr_clear(csr, v) __asm__ volatile("csrc " #csr ", %0" :: "rK"((uint64_t)(v)))

#define MSTATUS_MIE (1u << 3)
#define MIE_MSIE (1u << 3)
#define MIE_MTIE (1u << 7)
#define MIE_MEIE (1u << 11)
#define MCAUSE_INT (1ull << 63)

void uart_init(uintptr_t base);
void uart_putc(char c);
int uart_getc(void);                 // -1 if no character
void cx_puts(const char *s);
void cx_printf(const char *fmt, ...);
uint64_t cx_mtime(void);
void cx_delay_cycles(uint64_t n);
__attribute__((noreturn)) void cx_pass(void);
__attribute__((noreturn)) void cx_fail(unsigned code);
#define CHECK(cond, code) do { if (!(cond)) { \
    cx_printf("CHECK FAILED %s:%d: %s\n", __FILE__, __LINE__, #cond); cx_fail(code); } } while (0)

// trap handling (crt0.S saves registers, calls cx_trap, restores, mret)
typedef void (*cx_irq_fn)(uint64_t mcause);
extern volatile cx_irq_fn cx_irq_handler;
void l2_op(unsigned op, uintptr_t start, size_t len);
#endif
