# 0011. CX-1 hart 0 as RV64GC, the RTL commit log, and OS boot on the RTL

- **Status:** Accepted
- **Date:** 2026-12-15

## Context

ADR 0010 built CX-1 with hart 0 as vortex-v 85dde46 PRIV=1 (RV64IMAC). SPEC 5.1 stage P3 (F/D,
i.e. RV64GC) is what OpenSBI `lp64d` builds, riscv64 Linux distributions and the cx1-emu Linux
payload assume, and vortex-v a5f235f now offers it (FPU=1, riscv-tests -p and -v in lockstep).

Milestone I2 (SPEC 11) asks for the same OS image to boot on cx1-emu and on the RTL with
matching UART logs, and SPEC v0.5 sets the Spike commit-log format ("core N: priv pc (insn) xN
val mem addr [data]") for diffing the two instruction by instruction. Hart 0's `dbg_*` retire
ports carry pc, destination and value only: no instruction bits, no privilege at execute time
(`dbg_priv` already shows the privilege after an `mret`), no data address or store data. Hart 1
(`vortex_ooo_core`) exposes pc/rd/value per commit slot and nothing else. The emulator is
functional (1 instruction = 1 mtime tick, devices answer at once) and the RTL is timed, so a
naive diff fails at the first UART poll.

An OS boot takes tens of millions of cycles (~25 min wall on the full chip model), too long
for CI and for `test-chip`.

## Decision

1. **Hart 0 is vortex-v PRIV=1 FPU=1 (RV64GC)**, pinned at a5f235f. `rtl/chip/files.f` lists
   vortex-v's `rtl/core/fpu_files.f` sources; `sys_ctrl.HW_CFG.fpu` reads 1; the generated DT
   says `riscv,isa = "rv64imafdc_zicsr_zifencei"`, extensions `i m a f d c zicsr zifencei`,
   `mmu-type = "riscv,sv39"`. `sw/tests/fpu.c` (built `rv64imafdc`/`lp64`) is a chip test.
2. **The commit log is built in the bench, not from new core ports.** `+commit_log=FILE`
   (`tb/chip/cx1_tb.sv`) samples the PRIV=1 core's execute-cycle signals hierarchically
   (`retire`, `trap`, `take_irq`, `priv`, `inst_raw`/`half0`, `mem_va`, `dmem_wdata`, `wb_data`,
   `f_wdata`, `trap_code`/`trap_tval`) and prints exactly cx1-emu's `--trace` lines: AMOs as a
   load plus a store, store data at access width, SC only when it succeeds, one `exception` or
   `interrupt` line per trap. Hart 1 lines carry privilege 3, pc, rd/value from both commit
   slots and the word hart 1 last fetched at that pc; memory fields are omitted (not exposed).
   The upstream core is unchanged; if vortex-v renames these signals the bench follows.
3. **Differences a timed and an untimed model must show are classified, not hidden.**
   `tb/chip/trace_diff.py` aligns the logs from a start pc, resynchronises where poll loops run
   a different number of times, and excuses values that come from time/counter CSRs, `mip`,
   `misa` (the RTL sets X for Xmlacc), M-mode MMIO loads and anything computed or stored from
   them (register and memory taint). Any other value or control divergence is reported with
   context and fails. The `fpu` chip test runs this diff against cx1-emu when the emulator is
   present.
4. **OS boot is a bounded, opt-in target.** `make boot-os` builds the chip model and boots the
   OS thread's `vortexos-cx1-{nommu,mmu}.bin` through the real boot ROM (sim fast boot), types a
   script at the `vortex:/# ` prompt and expects `poweroff`; each run is bounded by
   `BOOT_CYCLES` and `BOOT_WALL` (SIGINT, so the bench still prints its summary). It is skipped
   when the images are absent and is not part of `regress` or CI. Logs from reference runs are
   committed under `docs/computer/boot-logs/`.
5. **Misaligned loads and stores trap on hart 0** (vortex-v raises the misaligned exceptions;
   the privileged spec allows it). The chip does not hide this: software that relies on
   hardware misaligned access (cx1-emu performs it) must avoid it or emulate it in its M-mode
   trap handler, as OpenSBI does for Linux.

## Consequences

- Both VortexOS profiles boot to the shell on the RTL and power off; the commit log and the
  diff tool make an RTL-vs-emulator divergence a line number instead of a waveform hunt.
- The FPU adds ~2x to the chip model's Verilator build time and slows simulation somewhat
  (~30-50 k cycles/s on the shared host with NanoXL in the model).
- The bench depends on internal signal names of the pinned vortex-v; a re-pin may need the
  tracer updated (the build fails loudly if a name disappears).
- Follow-on (OS thread): VortexOS's `cx1_regs_os.h` offsets for sys_ctrl, display, L2 and hart-1
  control differ from the generated `cx1_regs.h`, so on the RTL the OS reads HW_CFG as 0, sees
  no display engine and no L2 control (its L2 maintenance writes land on the wrong registers),
  and user `readdir()` does a misaligned `ld` (DIR buffer at offset 12) that kills `ls`.
  `docs/computer/boot-logs/README.md` lists them. Follow-on (emulator thread): cx1-emu could
  optionally trap misaligned accesses like hart 0 so such code fails there first.
- Linux on the RTL (OpenSBI + Linux 6.12 + BusyBox, ~730 M instructions on cx1-emu) is
  estimated at billions of cycles (about a day of wall time on this model) and is not run to a
  shell; a bounded run is recorded instead.
