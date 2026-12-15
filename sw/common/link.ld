/* link.ld: CX-1 bare-metal tests, loaded at 0x8000_0000 in SDRAM (ADR 0010). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { DRAM (rwx) : ORIGIN = 0x80000000, LENGTH = 8M }
SECTIONS {
  .text : { *(.text.init) *(.text .text.*) } > DRAM
  .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } > DRAM
  .data : { *(.data .data.*) __global_pointer$ = . + 0x800; *(.sdata .sdata.*) } > DRAM
  .bss (NOLOAD) : { . = ALIGN(8); __bss_start = .; *(.sbss .sbss.* .bss .bss.* COMMON); . = ALIGN(8); __bss_end = .; } > DRAM
  . = ALIGN(16);
  . += 0x4000; _stack_top = .;
  . += 0x2000; _stack1_top = .;
  _end = .;
}
