/* link.ld: CX-1 boot ROM (16 KiB at 0x1000); zero-initialised data in on-chip SRAM. */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY {
  ROM  (rx)  : ORIGIN = 0x00001000, LENGTH = 16K
  SRAM (rw)  : ORIGIN = 0x08000000, LENGTH = 32K
}
SECTIONS {
  .text : { *(.text.init) *(.text .text.*) } > ROM
  .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } > ROM
  .data : { __data_start = .; *(.data .data.* .sdata .sdata.*) __data_end = .; } > SRAM AT > ROM
  .bss (NOLOAD) : { . = ALIGN(8); __bss_start = .; *(.sbss .sbss.* .bss .bss.* COMMON); . = ALIGN(8); __bss_end = .; } > SRAM
  ASSERT(__data_end == __data_start, "boot ROM must not have initialised data")
}
