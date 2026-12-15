// start.S: CX-1 boot ROM entry (Ferrite SPEC v0.4 sec. 6.1, ADR 0010). Built for
// rv64im_zicsr_zifencei so that hart 1 (RV64IM, no C) can run its part.
//   0x1000  hart 0 reset vector: stack in on-chip SRAM, bootrom_main() picks and checks the
//           image and returns its entry; jump there in M-mode with a0 = 0, a1 = DTB ROM.
//   0x1040  hart 1 reset vector (cx_chip_pkg::H1_RESET_PC): hart 1 is held in reset until
//           hart1_ctl CTRL.run, then parks here until run reads 1 and jumps to START_PC with
//           a0 = 1, a1 = DTB ROM.
#include "cx1_map.h"
#include "cx1_regs.h"
    .section .text.init, "ax"
    .globl _start
_start:
    j       hart0

    .org    0x40
hart1:
    li      t0, CX1_HART1_BASE
1:  lw      t1, HART1_CTRL(t0)
    andi    t1, t1, 1
    beqz    t1, 1b
    lwu     t2, HART1_START_PC_LO(t0)
    lwu     t3, HART1_START_PC_HI(t0)
    slli    t3, t3, 32
    or      t2, t2, t3
    li      a0, 1
    li      a1, CX1_DTB_BASE
    jr      t2

hart0:
    csrr    t0, mhartid
    bnez    t0, park
    li      sp, CX1_SRAM_BASE + CX1_SRAM_SIZE
    la      t0, rom_trap
    csrw    mtvec, t0
    // .bss lives in SRAM
    la      t0, __bss_start
    la      t1, __bss_end
2:  bgeu    t0, t1, 3f
    sd      zero, 0(t0)
    addi    t0, t0, 8
    j       2b
3:  call    bootrom_main
    mv      t0, a0
    fence.i
    li      a0, 0
    li      a1, CX1_DTB_BASE
    jr      t0

park:
    wfi
    j       park

    .align  4
rom_trap:
    csrr    a0, mcause
    csrr    a1, mepc
    csrr    a2, mtval
    li      sp, CX1_SRAM_BASE + CX1_SRAM_SIZE
    call    bootrom_trap
4:  wfi
    j       4b
