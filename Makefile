# Confluence top-level targets (docs/PLAN.md milestones). Toolchain: scripts/setup-toolchain.sh.
VERILATOR ?= $(shell command -v verilator || echo /opt/verilator-5.054/bin/verilator)
J ?= 4
RTL_LIB := rtl/lib/cf_fifo.sv rtl/lib/cf_rr_arb.sv

.PHONY: lint smoke-build vip-test test-xbar test-bridge formal-xbar formal-xbar-bmc \
        regs regs-check regs-html test-ral nanoxl-traces test-nanoxl spikemesh-traces test-spikemesh mutate-router \
        cpu-traces test-cpu-axi lint-mem test-mem test-mem-stack test-mem-sdram mem-latency mutate-mem \
        test-xbar-50 test-periph mutate-periph lint-gpu test-gpu mutate-gpu sw-gen sw-gen-check lint-chip \
        chip-build test-chip boot-os regress clean
# CX-1 peripherals (ADR 0008): every module is linted as its own top, then the subsystem.
CX_LINT_TOPS := cx_fifo cx_apb_decoder cx_clint cx_plic cx_uart_tx cx_uart_rx cx_uart16550 cx_i2s \
                cx_spi cx_i2c_bit cx_i2c cx_gpio cx_sys_ctrl cx_hart1_ctl cx_vga_timing cx_display \
                cx_periph_subsystem
GEN_BLOCKS := cf_sys_ctrl cf_irq_ctrl cf_timer cf_dma_csr cf_spikemesh_ctl cf_mailbox

# Verilator -Wall on every new RTL block (upstream IPs are linted in their own repos).
lint:
	$(VERILATOR) --lint-only -Wall -f rtl/xbar/files.f --top-module confluence_xbar
	$(VERILATOR) --lint-only -Wall $(RTL_LIB) rtl/bridge/axi2axil.sv --top-module axi2axil
	$(VERILATOR) --lint-only -Wall $(RTL_LIB) rtl/bridge/axil2apb.sv --top-module axil2apb
	$(VERILATOR) --lint-only -Wall rtl/bridge/vortex_axi_bridge.sv --top-module vortex_axi_bridge
	$(VERILATOR) --lint-only -Wall rtl/lib/cf_clk_gate.sv --top-module cf_clk_gate
	for t in $(CX_LINT_TOPS); do $(VERILATOR) --lint-only -Wall sim/lint/cx_periph.vlt \
	  sim/lint/peakrdl.vlt -f rtl/periph/files.f --top-module $$t || exit 1; done
	for b in $(GEN_BLOCKS); do $(VERILATOR) --lint-only -Wall sim/lint/peakrdl.vlt \
	  regs/gen/rtl/$${b}_pkg.sv regs/gen/rtl/$$b.sv --top-module $$b || exit 1; done
	$(MAKE) --no-print-directory lint-mem
	$(MAKE) --no-print-directory lint-gpu
	$(MAKE) --no-print-directory lint-chip
	@echo "lint clean"

# M0: Vortex-V SoC + MLACC + NanoXL + SpikeMesh in one Verilator model.
smoke-build:
	sim/smoke_build.sh

# M1: VIP self-tests (AXI4, AXI-Lite, APB, AXI-Stream; loopback + violation injection).
vip-test:
	python3 sim/regress.py sim/tests_vip.yaml sim/tests_vip_lite.yaml -j $(J)

# M2: crossbar and bridges.
test-xbar:
	python3 sim/regress.py sim/tests_xbar.yaml -j $(J)
test-xbar-50:
	python3 sim/regress.py sim/tests_xbar_50.yaml -j $(J)
test-bridge:
	python3 sim/regress.py sim/tests_bridge.yaml -j $(J)
formal-xbar:
	formal/run_formal.sh xbar pdr
formal-xbar-bmc:
	formal/run_formal.sh xbar bmc

# M3: register flow (ADR 0004). regs regenerates; regs-check fails if regs/gen is stale.
regs:
	scripts/gen_regs.sh
regs-check:
	scripts/gen_regs.sh build/regs-check
	diff -r regs/gen build/regs-check && echo "regs/gen up to date"
regs-html:
	HTML=1 scripts/gen_regs.sh
test-ral:
	python3 sim/regress.py sim/tests_regs.yaml -j $(J)

# M4: NanoXL block env against golden traces recorded from NanoXL's driver + funcsim.
nanoxl-traces:
	sim/gen_nanoxl_traces.sh
test-nanoxl: nanoxl-traces
	python3 sim/regress.py sim/tests_nanoxl.yaml -j $(J)

# M5: SpikeMesh chip env against golden traces recorded from SpikeMesh's host API + golden chip.
spikemesh-traces:
	sim/gen_spikemesh_traces.sh
test-spikemesh: spikemesh-traces
	python3 sim/regress.py sim/tests_spikemesh.yaml -j $(J)
# router env vs mutated copies of SpikeMesh's router (submodule untouched); every mutant must die
mutate-router:
	python3 scripts/mutate_router.py

# M6: Vortex-V on AXI through vortex_axi_bridge, lockstep with Vortex-V's ISS (ADR 0006).
cpu-traces:
	sim/gen_cpu_traces.sh
test-cpu-axi: cpu-traces
	python3 sim/regress.py sim/tests_cpu_axi.yaml -j $(J)

# CX-1 memory hierarchy (ADR 0007, docs/computer/MEMORY.md): L1 ports, L2, SDRAM controller,
# on-chip SRAM / boot ROM. cocotb 2.1 on Verilator; MEM_SEEDS / MEM_BLOCKS bound the random runs,
# MEM_J the parallel sims (the container's CPUs are shared: at most 2).
MEM_TOPS   := cx_sram_1rw cx_rom_1r cx_l1i cx_l1d cx_l1_port cx_l2 cx_mem_subsys cx_sdram_ctrl \
              cx_axi_mem cx_sram_axi cx_bootrom_axi
MEM_SEEDS  ?= 1 2 3 4
MEM_BLOCKS ?= 40
MEM_J      ?= 2
lint-mem:
	for t in $(MEM_TOPS); do $(VERILATOR) --lint-only -Wall sim/lint/peakrdl.vlt -f rtl/mem/files.f \
	  --top-module $$t || exit 1; done
	$(VERILATOR) --lint-only -Wall tb/mem/cx_sdram_model.sv --top-module cx_sdram_model
	@echo "lint-mem clean"
test-mem-stack:
	python3 tb/mem/run_mem.py stack --seeds $(MEM_SEEDS) --blocks $(MEM_BLOCKS) -j $(MEM_J)
test-mem-sdram:
	python3 tb/mem/run_mem.py sdram --seeds $(MEM_SEEDS) --blocks $(MEM_BLOCKS) -j $(MEM_J)
	python3 tb/mem/run_mem.py sdram133 --seeds 1 2 --blocks $(MEM_BLOCKS) -j $(MEM_J)
mem-latency:
	python3 tb/mem/run_mem.py stack --test latency
	@grep -h LATENCY build/mem/stack/latency-seed1/sim.log | sed 's/.*LATENCY/LATENCY/'
test-mem: lint-mem test-mem-sdram test-mem-stack mem-latency
# every mutant must make its bench fail (run_mem.py exits non-zero if one survives)
mutate-mem:
	python3 tb/mem/run_mem.py stack --seeds 1 --blocks 30 --define MUTANT_CX_NO_INV --expect-fail
	python3 tb/mem/run_mem.py stack --seeds 1 --blocks 30 --define MUTANT_CX_EARLY_COMMIT --expect-fail
	python3 tb/mem/run_mem.py stack --seeds 1 --blocks 30 --define MUTANT_CX_SDRAM_TDPL --expect-fail
	python3 tb/mem/run_mem.py sdram133 --seeds 1 --blocks 20 --define MUTANT_CX_SDRAM_TRCD --expect-fail
	python3 tb/mem/run_mem.py sdram --seeds 1 --blocks 20 --define MUTANT_CX_SDRAM_NOREF --expect-fail

# CX-1 peripherals: cocotb block tests + the subsystem test (docs/computer/PERIPHERALS.md).
# PJ jobs in parallel (the container is shared; each Verilator build also uses 2 jobs).
PJ ?= 2
test-periph:
	python3 tb/cx_periph/check_dts.py
	python3 tb/cx_periph/run.py -j $(PJ)
# every mutant must be killed by its bench (run.py --expect-fail passes iff the bench fails)
mutate-periph:
	python3 tb/cx_periph/run.py --expect-fail --only plic --define MUTANT_PLIC_COMPLETE_ANY
	python3 tb/cx_periph/run.py --expect-fail --only uart --define MUTANT_UART_NO_TIMEOUT
	python3 tb/cx_periph/run.py --expect-fail --only spi  --define MUTANT_SPI_RXWM_GE

# Prism GPU (ADR 0009, docs/computer/GPU.md): every module linted as its own top, the ISA package
# checked against the pinned golden model, then cocotb on Verilator: directed ISA tests, the
# toolchain's golden vectors, the full demo frame (PNG), random programs; plus a single-core, a
# PIPELINED and a STACK_DEPTH=2 build. GPU_J parallel sims (shared container: at most 2).
GPU_TOPS := prism_decode prism_alu prism_div prism_cache prism_simt prism_core prism_mem_arb \
            prism_cmdproc cx_prism
GPU_J ?= 2
lint-gpu:
	python3 scripts/gen_prism_isa_pkg.py --check
	for t in $(GPU_TOPS); do $(VERILATOR) --lint-only -Wall sim/lint/prism.vlt sim/lint/peakrdl.vlt \
	  -f rtl/gpu/files.f --top-module $$t || exit 1; done
	@echo "lint-gpu clean"
test-gpu: lint-gpu
	python3 tb/gpu/run.py -j $(GPU_J) --only isa,random,vectors,frame
	python3 tb/gpu/run.py -j $(GPU_J) --cores 1 --only isa,vectors --env PRISM_VECTORS=matmul_i8_00,conv3x3_00
	python3 tb/gpu/run.py -j $(GPU_J) --pipelined --only isa,vectors
	python3 tb/gpu/run.py --stack 2 --only isa --env COCOTB_TEST_FILTER=stack_overflow
# every mutant must make the directed ISA bench fail
mutate-gpu:
	python3 tb/gpu/run.py --only isa --define MUTANT_PRISM_LANE_ORDER --expect-fail
	python3 tb/gpu/run.py --only isa --define MUTANT_PRISM_NO_DINV --expect-fail

# CX-1 chip top (ADR 0010, docs/computer/INTEGRATION.md). Upstream IP warnings are waived in
# sim/lint/cx_chip.vlt; every CX-1 block, the chip top and both GPU/NPU configurations are -Wall clean.
CHIP_LINT := $(VERILATOR) --lint-only -Wall sim/lint/cx_chip.vlt sim/lint/prism.vlt sim/lint/peakrdl.vlt sim/lint/cx_periph.vlt \
             -Ithird_party/nanoxl-accelerator/rtl -f rtl/chip/nanoxl.f -f rtl/chip/files.f --top-module
lint-chip:
	$(CHIP_LINT) cx1_chip
	$(CHIP_LINT) cx1_chip -GGPU=0 -GNPU=0
	$(CHIP_LINT) cx_axi_dnsize
	@echo "lint-chip clean"
# Software contract: cx1_map.h, cx1_regs.h, cx1_rdl.h, cx1.dts/.dtb from the RTL packages + RDL.
sw-gen:
	python3 scripts/gen_cx1_sw.py
sw-gen-check:
	python3 scripts/gen_cx1_sw.py --check
# Chip model (Verilator) and the chip-level C tests (sw/tests). CHIP_ARGS e.g. -GNPU=0.
CHIP_DIR ?= build/chip
chip-build:
	tb/chip/build.sh $(CHIP_DIR) $(CHIP_ARGS)
test-chip: chip-build
	python3 tb/chip/run_tests.py --model $(CHIP_DIR)/Vcx1_tb -j $(PJ)

# VortexOS images from the OS thread on the chip model (ADR 0011): bounded (BOOT_WALL s per image,
# BOOT_CYCLES cycles), console logs in build/chip/boot-os/. Skipped when the images are absent (CI).
OS_IMAGES   ?= /mnt/project-files/computer/os-images
BOOT_CYCLES ?= 120000000
BOOT_WALL   ?= 1800
BOOT_ONLY   ?= nommu,mmu
boot-os:
	@if ls $(OS_IMAGES)/vortexos-cx1-*.bin >/dev/null 2>&1; then \
	  $(MAKE) chip-build && python3 tb/chip/boot_os.py --model $(CHIP_DIR)/Vcx1_tb --images $(OS_IMAGES) \
	    --only $(BOOT_ONLY) --max-cycles $(BOOT_CYCLES) --wall $(BOOT_WALL) -j $(PJ); \
	else echo "boot-os: SKIP (no VortexOS images in $(OS_IMAGES))"; fi

regress: lint regs-check sw-gen-check vip-test test-xbar test-bridge test-ral test-nanoxl test-spikemesh test-cpu-axi test-mem test-periph test-gpu test-chip

clean:
	rm -rf build reports formal/xbar/xbar_bmc formal/xbar/xbar_prove formal/xbar/xbar_pdr
