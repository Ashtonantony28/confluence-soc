# Confluence top-level targets (docs/PLAN.md milestones). Toolchain: scripts/setup-toolchain.sh.
VERILATOR ?= $(shell command -v verilator || echo /opt/verilator-5.054/bin/verilator)
J ?= 4
RTL_LIB := rtl/lib/cf_fifo.sv rtl/lib/cf_rr_arb.sv

.PHONY: lint smoke-build vip-test test-xbar test-bridge formal-xbar formal-xbar-bmc \
        regs regs-check regs-html test-ral nanoxl-traces test-nanoxl spikemesh-traces test-spikemesh mutate-router \
        cpu-traces test-cpu-axi lint-mem test-mem test-mem-stack test-mem-sdram mem-latency mutate-mem \
        test-xbar-50 regress clean
GEN_BLOCKS := cf_sys_ctrl cf_irq_ctrl cf_timer cf_dma_csr cf_spikemesh_ctl cf_mailbox

# Verilator -Wall on every new RTL block (upstream IPs are linted in their own repos).
lint:
	$(VERILATOR) --lint-only -Wall -f rtl/xbar/files.f --top-module confluence_xbar
	$(VERILATOR) --lint-only -Wall $(RTL_LIB) rtl/bridge/axi2axil.sv --top-module axi2axil
	$(VERILATOR) --lint-only -Wall $(RTL_LIB) rtl/bridge/axil2apb.sv --top-module axil2apb
	$(VERILATOR) --lint-only -Wall rtl/bridge/vortex_axi_bridge.sv --top-module vortex_axi_bridge
	$(VERILATOR) --lint-only -Wall rtl/lib/cf_clk_gate.sv --top-module cf_clk_gate
	for b in $(GEN_BLOCKS); do $(VERILATOR) --lint-only -Wall sim/lint/peakrdl.vlt \
	  regs/gen/rtl/$${b}_pkg.sv regs/gen/rtl/$$b.sv --top-module $$b || exit 1; done
	$(MAKE) --no-print-directory lint-mem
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

regress: lint regs-check vip-test test-xbar test-bridge test-ral test-nanoxl test-spikemesh test-cpu-axi test-mem

clean:
	rm -rf build reports formal/xbar/xbar_bmc formal/xbar/xbar_prove formal/xbar/xbar_pdr
