# 0007. CX-1 memory hierarchy: write-through L1s, a blocking write-back L2, closed-row SDRAM

- **Status:** Accepted
- **Date:** 2026-12-15

## Context

CX-1 (docs/computer/ARCHITECTURE.md) has two harts with different core contracts. Hart 0 (the
in-order core, Vortex-V "M2 interface") presents combinational requests and accepts a `stall`.
Hart 1 (`vortex_ooo_core`, two-wide) has no stall input. Both expect same-cycle data. The chip
runs at 25 MHz on sky130, and the SRAMs must be macros (OpenRAM now, Engram later), so every
array read is synchronous. Main memory is 32-bit SDR SDRAM (2x IS42S16320D). There is no
snoop protocol budget. Device registers have read side effects (a UART RX read pops a FIFO).
Single-cycle cores also compute the data address from the word fetched in the same cycle.

## Decision

1. **One adapter per hart (`cx_l1_port`).** It sequences one core cycle: I-cache lookup, then the
   data request, then one release cycle. Hart 0 gets `stall`. Hart 1 gets `core_clk_en = !stall`
   for `cf_clk_gate`, the same mechanism as ADR 0006, now with caches behind it.
   - The D-cache reads its arrays speculatively at whatever `dmem_addr` shows, which has no side
     effects.
   - Misses, stores, device accesses and `fence.i` wait until every fetch word is final. This is
     the "commit" point.
   - Results are held in registers until the core takes them, so each committed request reaches
     the bus exactly once.
2. **L1 I$ / D$ (`cx_l1i`, `cx_l1d`):** 8 KiB, 2-way, 32-byte lines, blocking, per-set LRU.
   - Tags and data are in `cx_sram_1rw` arrays with synchronous read. Valid bits are flops.
   - The D$ is write-through and no-write-allocate, with a 4-entry posted write buffer that
     drains in order. Refills and uncached accesses drain the buffer first.
   - Addresses below 0x8000_0000, except the boot ROM and on-chip SRAM, bypass both caches.
   - `fence.i` drains the write buffer, then clears the I$ valid bits.
3. **Coherence by invalidation, not snooping.**
   - The L2 serialises all requests. On every cacheable write from hart h it sends an invalidate
     to hart !h's L1 D$ in the same cycle.
   - The L1 D$ applies the invalidate at once against a flop copy of the low 4 tag bits of each
     line. This filter is a superset of an exact match: an extra invalidate only costs a miss.
   - Range and whole-cache maintenance invalidations also reach both L1 D$, whether or not the
     L2 still holds the line, because the L2 is not inclusive.
4. **L2 (`cx_l2`):** 64 KiB, 4-way, 32-byte lines, write-back, write-allocate.
   - Blocking (one request at a time). Round robin between hart 0, hart 1 and the maintenance
     engine. Victims are invalid-first, then a global round-robin pointer.
   - Line-wide `cx_sram_1rw` tag and data arrays per way. After reset the tags are cleared by
     walking the sets.
   - One AXI4 master: line refills and write-backs are 4-beat INCR bursts (64-bit). Uncached
     accesses pass through as single beats.
   - Cacheable writes to the boot ROM answer an error, so a posted store pulses `wb_err`.
   - Maintenance CSRs are generated from `regs/cx_l2_ctl.rdl` (ADR 0004).
5. **SDRAM (`cx_sdram_ctrl`):** closed-row, burst length 1, one column command per 32-bit word.
   - At 25 MHz, tRCD and tRP are one clock each, so open-row would save at most 2 of about 13
     clocks per line refill, at the cost of refresh and bank bookkeeping. The L2 already absorbs
     locality.
   - AXI INCR never crosses 4 KiB, which is one row, so one ACTIVE serves a burst.
   - Timings are parameters in ps, taken from the datasheet -7 column (Rev. B 05/12/2015) and
     converted to clocks. Refresh runs every 64 ms / 8192 between chunks.
6. **On-chip SRAM and boot ROM** share one AXI4 slave engine (`cx_axi_mem`). The ROM is
   `cx_rom_1r`, loaded from a hex file.

## Consequences

- Hit cost on hart 0 is 2 clocks per instruction, or 3 for a load whose address depends on the
  word fetched in the same cycle. The reason is the synchronous SRAM read plus one release
  cycle. Measured miss costs (in simulation, at 25 MHz) are in docs/computer/MEMORY.md.
  Removing the release cycle needs a stall-aware pipelined core and would supersede this ADR.
- A blocking L2 is simple to verify but serialises the harts. A hit-under-miss L2 is a later
  option, behind a parameter.
- Coherence does not cover DMA masters (GPU, NPU, display): software cleans and invalidates
  ranges, as Linux does for non-coherent DMA.
- Errors on posted stores are imprecise (`wb_err` pulse and L2 `STATUS.WB_ERR`).
- No bus atomics. This is the limitation already stated in ARCHITECTURE.md sec. 4.
- The SDRAM clock is the system clock. The pad ring must provide a delay-matched copy for CL2
  capture margin. This is board/pad work, not RTL.
- If the CX-1 crossbar decodes the 16 KiB ROM at 0x0000_1000, the ROM window is not naturally
  aligned. `cx_bootrom_axi` subtracts its BASE, so any covering mask works.
