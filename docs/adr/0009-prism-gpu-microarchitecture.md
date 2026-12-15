# 0009. Prism GPU microarchitecture: in-order SIMT cores on one shared AXI master

- **Status:** Accepted
- **Date:** 2026-12-15

## Context

CX-1 needs its GPU ("Prism") as RTL that the chip integrator can wire now and that runs the shader
toolchain's kernels unchanged. The contract is frozen: Prism ISA v1 (`docs/computer/gpu/ISA.md`) and
the CSR / command-ring layout (`docs/computer/gpu/COMMANDS.md`); the toolchain's golden model
(`prism/sim.py` run_ref, pinned in `tb/gpu/prism_model/`) is the bit-exact authority (CLAUDE.md
rule 2). The model fixes more than results: warps are consecutive threads issued loose-round-robin,
one warp instruction is atomic across its lanes, lanes of a memory op go in ascending thread order
(the highest thread wins on a shared address, ADR-016 of tiny-gpu-extended), divergence uses the
ADR-011 SYNC/SIMT stack plus the P-0002 reuse rule, registers and SMEM start at zero in every block.

The starting point is tiny-gpu-extended (the user's own GPU: dispatcher, cores, warp scheduler, SIMT
stack, LSU, I-cache, L1-D), whose 16-bit ISA, 8-bit datapath build options, per-thread module
instances and multi-channel memory controllers do not fit a 32-bit ISA on a single AXI port.
Options considered for the memory side: (a) a full coalescing data controller with several
outstanding transactions, (b) one transaction in flight through a round-robin arbiter with per-core
caches in front; for the core: (c) a pipelined core overlapping warps, (d) the tiny-gpu multi-cycle
scheduler with one warp instruction in flight per core.

## Decision

We build Prism as `rtl/gpu/` (top `cx_prism`, ports and parameters in docs/computer/GPU.md):

1. **Cores (d).** Each `prism_core` runs one block at a time as `WARPS_PER_CORE` warps of
   `THREADS_PER_CORE / WARPS_PER_CORE` lanes and keeps one warp instruction in flight: select (LRR,
   barrier release when every live warp waits), fetch (I$), decode/operand read (merged with fetch
   when `PIPELINED=1`, default 0), execute. Warp order inside a core is therefore exactly the model's,
   and the tests compare every block's issue trace with the model's. The SIMT stack (`prism_simt`) is
   ADR-011 + P-0002; the pop loop runs in the select cycle so it costs no issue slot. DIV/REM/QDIV use
   one iterative restoring divider per lane (32 / 48 cycles); MUL/MULH/QMUL/MAD share one 33x33
   multiplier per lane.
2. **LSU.** Lane-serial in ascending thread order (this *is* the "highest thread wins" rule). Global
   loads hit a per-core direct-mapped D$ (32-byte lines, refilled by 4-beat INCR bursts); stores are
   write-through, no-allocate, update-on-hit, one single-beat AXI write per lane, and the core waits
   for its B response. Misalignment and SMEM range are checked for all active lanes before any lane
   executes, so a faulting instruction has no side effects (bus errors are only known per lane).
3. **Memory (b).** `prism_mem_arb` gives the cores and the command processor one AXI4 master
   (64-bit, ID 0, INCR, AxCACHE=0010 non-bufferable so a B response means "in memory"), round-robin,
   one transaction in flight. When every core is idle every store has been acknowledged, which is all
   LAUNCH-after-LAUNCH and FENCE ordering need. **ATOMADD is atomic at the GPU's memory port**: the
   read carries `lock`, and the arbiter keeps the grant on that core until its write completes; the
   read bypasses the D$ and the write updates it on a hit. Other AXI masters must not write the
   location during a launch (SPEC 5.3 buffer ownership).
4. **Caches** are invalidated (valid bits only, one cycle) at each LAUNCH and at soft reset, as
   COMMANDS.md requires. There is no coherence between cores' D$ inside a launch: kernels must not
   read what another block wrote in the same launch (already a requirement of the ISA: blocks are
   unordered).
5. **CSRs** are generated from `regs/cx_prism_regs.rdl` (PeakRDL regblock, AXI4-Lite, 16 decoded
   address bits, SLVERR on unmapped offsets); `prism_cmdproc` drives the hardware fields, walks the
   ring and dispatches blocks in linear order to the lowest-numbered idle core. Opcodes come from
   `rtl/pkg/prism_isa_pkg.sv`, generated from the pinned `isa.py` (`make lint-gpu` checks it).
6. **Ambiguities resolved** (the model is followed wherever it defines behaviour):
   - `coreid` (S2R 7) and `FAULT_CTX.core` report the physical core. The model uses `lin % NUM_CORES`;
     they agree for the first NUM_CORES blocks of a launch, not in general.
   - Ring processing runs whenever `CTRL.enable && HEAD != TAIL && !STATUS.fault` (the model only
     starts on a TAIL write); enabling the ring with commands pending starts them.
   - A misaligned FENCE address faults with cause 1, a FENCE store or ring fetch that gets an AXI
     error with cause 2 (the model raises from the memory model there); pc = 0, FAULT_CTX = 0.
   - Unmapped CSR offsets answer SLVERR (repo convention, ADR 0004); the model returns 0.
   - The ring address is `RING_BASE + HEAD mod RING_SIZE` with the low 5 bits ignored (commands are
     32-byte aligned); RING_SIZE must be a power of two (the RTL masks).
   - A lane-0 bus error together with a lane-1 misaligned address reports the misalignment (the RTL
     prechecks alignment); a store bus error leaves earlier lanes' stores in memory (the model checks
     all lanes first). Both only change what is visible after a fault, which ends the launch.
   - Soft reset during a launch stops the cores at their next instruction boundary, then clears
     HEAD, TAIL, STATUS.fault, FAULT_* and IRQ_STATUS; CYCLES / INSTRET / FENCE are kept.

## Consequences

- Bit-exact with the model on every toolchain vector, the chained demo frame, directed tests of every
  instruction and fault, and random programs (`make test-gpu`). The issue trace is comparable block by
  block because a core's warp order is the model's.
- Performance is modest: CPI 4 (3 with `PIPELINED`) for ALU ops, ~9 cycles per lane for a store, a
  single AXI transaction in flight. The 24x16 demo frame takes 1.32 M cycles (1.17 M pipelined); the
  modelled 320x240 frame is ~2 s at 25 MHz (docs/computer/GPU.md). Store-heavy raster kernels are
  bound by the serial write-through path. Follow-ups, each behind a parameter that defaults off:
  write coalescing of a warp's stores into one beat, a posted store buffer, more than one outstanding
  AXI transaction (IDs per core), and the fixed-function raster/ROP unit SPEC 7.1 lists.
- The register file is a flop array read for all lanes in one cycle (16 read ports per core); a
  physical implementation would bank it per lane (WARPS x NUM_REGS words, 4 read ports) or take two
  cycles. Data/tag arrays are plain memories with combinational read (distributed RAM / register file).
- FP32 (opcode 0x1F) stays illegal (CAPS1.FP32 = 0) until ISA v2.
