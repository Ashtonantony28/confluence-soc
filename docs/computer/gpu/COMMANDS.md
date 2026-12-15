# Prism CSRs and command ring (FROZEN v1, 2026-12-15)

Frozen by the chip thread on 2026-12-15 as the RTL contract, unchanged from the shader-toolchain
thread's proposal. Copied from /mnt/project-files/ferrite/gpu-toolchain/; changes go through both threads.

Proposed by the shader-toolchain thread (2026-12-15). The chip thread owns the final layout
(`gpu/COMMANDS.md` + RDL); `prism/device.py` models exactly this proposal and is updated to the frozen
version. Base `0x1100_0000` (SPEC sec. 4), AXI-Lite, 32-bit registers. PLIC source 9.

| Off | Name | Access | Fields |
|---|---|---|---|
| 0x000 | ID | RO | `0x5052_534D` ("PRSM") |
| 0x004 | VERSION | RO | `0x0001_0000` = ISA v1.0 |
| 0x008 | CAPS0 | RO | [7:0] cores, [15:8] threads per core, [23:16] warps per core, [31:24] regs per thread |
| 0x00C | CAPS1 | RO | [15:0] SMEM bytes per core, [16] ATOMADD, [17] FP32, [27:24] log2 STACK_DEPTH |
| 0x010 | CTRL | RW | [0] enable (ring processing), [1] soft reset (self-clearing: drops the ring, clears STATUS/FAULT) |
| 0x014 | STATUS | RO | [0] busy, [1] fault (sticky until soft reset), [2] ring empty (HEAD == TAIL) |
| 0x018 | IRQ_EN | RW | [0] fence, [1] fault |
| 0x01C | IRQ_STATUS | W1C | [0] fence, [1] fault; IRQ line = OR(IRQ_STATUS & IRQ_EN) |
| 0x020 | RING_BASE | RW | byte address, 32-byte aligned |
| 0x024 | RING_SIZE | RW | bytes, power of two, >= 64 |
| 0x028 | RING_HEAD | RO | consumer byte offset (GPU) |
| 0x02C | RING_TAIL | RW | producer byte offset (driver); a write starts processing when CTRL.enable |
| 0x030 | FENCE | RO | value of the last completed FENCE command |
| 0x034 | FAULT_ADDR | RO | |
| 0x038 | FAULT_INFO | RO | [7:0] cause (ISA.md), [31:16] pc |
| 0x03C | FAULT_CTX | RO | [7:0] core, [15:8] warp, [31:16] block linear index |
| 0x040 | CYCLES | RO | free-running busy-cycle counter |
| 0x044 | INSTRET | RO | warp instructions issued |

## Commands (32 bytes, 8 little-endian words, in ring order)

| w0[7:0] | Command | w1 | w2 | w3 | w4 | w5 | w6 | w7 |
|---|---|---|---|---|---|---|---|---|
| 0x01 | LAUNCH | prog_base | entry_pc | grid_x | grid_y | block_dim | arg_base | 0 |
| 0x02 | FENCE | value | write_addr (0 = none) | 0 ... | | | | |
| 0x00 | NOP | | | | | | | |

- w0[8] on FENCE = raise the fence IRQ. Unknown commands fault (cause 7).
- Commands run strictly in order; a LAUNCH starts after the previous LAUNCH has fully completed
  and its stores are visible in memory. FENCE waits for all earlier work, then (if write_addr != 0)
  stores `value` to MEM32[write_addr], then updates the FENCE register, then raises the IRQ.
- GPU I$ and D$ are invalidated at the start of every LAUNCH; the D$ is write-through.
  The CPU side must clean the L2 over every buffer the GPU reads and invalidate it over every buffer
  the GPU wrote, after the FENCE (SPEC sec. 5.3).
- Blocks are dispatched in linear order `y * grid_x + x` to free cores; kernels must not depend on
  the order between blocks.
