# CX-1 software (ADR 0010): boot ROM and chip-level C tests. Output in ../build/sw.
#   make -C sw            boot ROM + every test
# Toolchain: riscv64-unknown-elf-gcc. Everything is built for the P0 profile
# (rv64im_zicsr_zifencei): hart 1 (RV64IM) runs boot ROM and test code too.
CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
OUT     ?= ../build/sw
ARCH    := -march=rv64im_zicsr_zifencei -mabi=lp64 -mcmodel=medany
CFLAGS  := $(ARCH) -O2 -g -ffreestanding -fno-builtin -nostdlib -nostartfiles -fno-pic \
           -Wall -Wextra -Werror -Iinclude -Icommon -fno-tree-loop-distribute-patterns \
           -Wl,--no-warn-rwx-segments
GIT_SHA ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
TESTS   := $(basename $(notdir $(wildcard tests/*.c)))

.PHONY: all bootrom tests clean
.SECONDARY:
all: bootrom tests
bootrom: $(OUT)/bootrom.hex64
tests: $(foreach t,$(TESTS),$(OUT)/tests/$(t).bin)

$(OUT)/bootrom.elf: bootrom/start.S bootrom/bootrom.c common/cx1_lib.c common/cx1.h bootrom/link.ld include/cx1_map.h include/cx1_regs.h
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -Os -DCX1_ROM -DGIT_SHA='"$(GIT_SHA)"' -T bootrom/link.ld -o $@ \
	  bootrom/start.S bootrom/bootrom.c common/cx1_lib.c -lgcc
$(OUT)/bootrom.bin: $(OUT)/bootrom.elf
	$(OBJCOPY) -O binary -j .text -j .rodata $< $@
$(OUT)/bootrom.hex64: $(OUT)/bootrom.bin
	python3 ../scripts/bin2hex64.py $< $@ --pad 16384

$(OUT)/tests/%.elf: tests/%.c common/crt0.S common/cx1_lib.c common/cx1.h common/link.ld include/cx1_map.h include/cx1_regs.h
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -T common/link.ld -o $@ common/crt0.S common/cx1_lib.c $< -lgcc
# fpu.c exercises F/D on hart 0 (RV64GC): FP instructions, integer (lp64) ABI as the library.
$(OUT)/tests/fpu.elf: CFLAGS := $(subst rv64im_zicsr,rv64imafdc_zicsr,$(CFLAGS))
$(OUT)/tests/%.bin: $(OUT)/tests/%.elf
	$(OBJCOPY) -O binary $< $@

clean:
	rm -rf $(OUT)
