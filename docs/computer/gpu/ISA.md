# Prism ISA v1 (CX-1 GPU)

Status: **proposed** by the shader-toolchain thread, 2026-12-15, for the chip thread to accept or amend
(ADR P-0001). `prism/isa.py` is the single source of opcodes and fields; `prism/sim.py` is the bit-exact
reference model. Everything here is modelled; nothing is measured.

## Why a new encoding

tiny-gpu-extended's 16-bit ISA uses all 16 opcodes, has 8-bit immediates and an 8-bit PC (256
instructions), and no AND/OR/XOR/logical shifts or signed compare. A lit, textured, depth-tested
shader pipeline does not fit in 256 instructions, and fixed-point maths needs a high multiply.
Prism v1 keeps tiny-gpu-extended's machine model (SIMT cores, warps, the ADR-011 SYNC/SIMT stack,
BAR, shared memory, RET, `WORD_BITS=32`, every original op with the same semantics) and widens the
instruction to 32 bits so the RTL changes are mostly in the decoder and the ALU.

## Machine model

- `NUM_CORES` cores; each runs one block at a time of up to `THREADS_PER_CORE` threads, split into
  `WARPS_PER_CORE` warps of consecutive threads. CX-1 S: 4 cores x 8 threads (2 warps of 4).
- 32 registers per thread, 32 bits. **`r0` reads 0; writes to it are dropped.** (A 16-register
  build is allowed; `CAPS0` reports it and `fsc --regs 16` targets it.)
- Memory: 32-bit byte addresses, little-endian, uncached w.r.t. the CPU L2 (SPEC sec. 3).
  Word/half accesses must be naturally aligned (else fault 1).
- Shared memory (SMEM): per core, `SMEM_BYTES` (CAPS1), word-addressed by byte address (bits [1:0]
  must be 0), zeroed at the start of every block.
- Programs live in memory at `prog_base` (launch descriptor); the PC is a **word index** from
  `prog_base`, 16 bits (64 Ki instructions).
- Arithmetic wraps modulo 2^32 unless stated.

## Encoding

```
 31    26 25   21 20   16 15   11 10    6 5      0
+--------+-------+-------+-------+-------+--------+
|   op   |  rd   |  rs   |  rt   |  ru   |   0    |   R  (ALU, SEL, MAD, ATOM)
+--------+-------+-------+-------+-------+--------+
|   op   |  rd   |  rs   |        imm16           |   I  (ALU-imm, LUI, S2R, loads; stores put the data reg in rd)
+--------+-------+-------+------------------------+
|   op   |   0   |  rs   |       target16         |   B  (BZ, BNZ, JMP, SYNC; TRAP uses imm16 as a code)
+--------+-------+-------+------------------------+
```

Unused fields must be zero; a non-zero unused field or an undefined opcode faults (cause 3).

## Instructions

`s()` = signed 32-bit view, `u()` = unsigned. `sx16`/`zx16` = sign/zero-extended imm16.

| op | Mnemonic | Form | Semantics |
|---|---|---|---|
| 0x00 | NOP | - | nothing |
| 0x01 | ADD | R | rd = rs + rt |
| 0x02 | SUB | R | rd = rs - rt |
| 0x03 | MUL | R | rd = low32(rs * rt) |
| 0x04 | MULHS | R | rd = high32(s(rs) * s(rt)) |
| 0x05 | MULHU | R | rd = high32(u(rs) * u(rt)) |
| 0x06 | DIVU | R | rd = u(rs) / u(rt); rt = 0 gives 0 (tiny-gpu DIV) |
| 0x07 | REMU | R | rd = u(rs) % u(rt); rt = 0 gives rs |
| 0x08 | DIVS | R | rd = trunc(s(rs) / s(rt)); rt = 0 gives 0; INT_MIN / -1 = INT_MIN |
| 0x09 | REMS | R | sign of dividend; rt = 0 gives rs; INT_MIN % -1 = 0 |
| 0x0A | AND | R | rd = rs & rt |
| 0x0B | OR | R | rd = rs \| rt |
| 0x0C | XOR | R | rd = rs ^ rt |
| 0x0D | SHL | R | rd = rs << u(rt); u(rt) >= 32 gives 0 |
| 0x0E | SHR | R | rd = u(rs) >> u(rt); u(rt) >= 32 gives 0 |
| 0x0F | SRA | R | rd = s(rs) >> u(rt); u(rt) >= 32 gives 0 or -1 (tiny-gpu SRA) |
| 0x10 | MIN | R | signed minimum |
| 0x11 | MAX | R | signed maximum (tiny-gpu MAX) |
| 0x12 | MINU | R | unsigned minimum |
| 0x13 | MAXU | R | unsigned maximum |
| 0x14 | SLT | R | rd = s(rs) < s(rt) ? 1 : 0 |
| 0x15 | SLTU | R | rd = u(rs) < u(rt) ? 1 : 0 |
| 0x16 | SEQ | R | rd = rs == rt ? 1 : 0 |
| 0x17 | SNE | R | rd = rs != rt ? 1 : 0 |
| 0x18 | QMUL | R | rd = low32(floor(s(rs) * s(rt) / 2^16)) (Q16.16 multiply) |
| 0x19 | QDIV | R | rd = trunc(s(rs) * 2^16 / s(rt)) saturated to [INT_MIN, INT_MAX]; rt = 0 gives INT_MAX if s(rs) >= 0 else INT_MIN |
| 0x1A | SEL | R | rd = ru != 0 ? rs : rt |
| 0x1B | MAD | R | rd = low32(rs * rt + ru) |
| 0x1C | ATOMADD | R | rd = MEM32[rs]; MEM32[rs] += rt (optional, CAPS1.ATOM; lanes in ascending thread order) |
| 0x1F | FP | R | reserved for the fp32 unit (v2) |
| 0x20 | ADDI | I | rd = rs + sx16 |
| 0x21 | ANDI | I | rd = rs & zx16 |
| 0x22 | ORI | I | rd = rs \| zx16 |
| 0x23 | XORI | I | rd = rs ^ zx16 |
| 0x24 | SHLI | I | rd = rs << imm[4:0] (imm[15:5] must be 0) |
| 0x25 | SHRI | I | logical |
| 0x26 | SRAI | I | arithmetic |
| 0x27 | SLTI | I | rd = s(rs) < s(sx16) |
| 0x28 | SLTIU | I | rd = u(rs) < u(sx16) |
| 0x29 | LUI | I | rd = imm16 << 16 (rs must be 0) |
| 0x2A | S2R | I | rd = special register imm16 (table below; rs must be 0) |
| 0x2C | LDW | I | rd = MEM32[rs + sx16] |
| 0x2D | LDH | I | rd = sext(MEM16[rs + sx16]) |
| 0x2E | LDHU | I | rd = zext(MEM16[..]) |
| 0x2F | LDB | I | rd = sext(MEM8[..]) |
| 0x30 | LDBU | I | rd = zext(MEM8[..]) |
| 0x31 | STW | I | MEM32[rs + sx16] = rd |
| 0x32 | STH | I | MEM16[..] = rd[15:0] |
| 0x33 | STB | I | MEM8[..] = rd[7:0] |
| 0x34 | LDS | I | rd = SMEM32[rs + sx16] |
| 0x35 | STS | I | SMEM32[rs + sx16] = rd |
| 0x38 | BZ | B | per lane: taken if rs == 0; PC = target |
| 0x39 | BNZ | B | per lane: taken if rs != 0 |
| 0x3A | JMP | B | PC = target for all active lanes (rs must be 0) |
| 0x3B | SYNC | B | set the warp's pending reconvergence PC to target (ADR-011) |
| 0x3C | BAR | - | block barrier (ADR-012) |
| 0x3D | RET | - | active lanes finish (ADR-011) |
| 0x3F | TRAP | B | fault with cause 6 and code = target16 (assertions) |

Stores with several lanes on one address: the highest thread wins (ADR-016). SMEM likewise.
Cross-warp stores to one word without a BAR between them race (unspecified, ADR-016).

### Special registers (S2R)

| imm | Name | Value |
|---|---|---|
| 0 | `tid` | thread index in the block, 0..block_dim-1 |
| 1 | `ntid` | block_dim |
| 2 | `ctaid.x` | block x |
| 3 | `ctaid.y` | block y |
| 4 | `nctaid.x` | grid x |
| 5 | `nctaid.y` | grid y |
| 6 | `argbase` | argument-buffer address of the launch |
| 7 | `coreid` | core running the block |
| 8 | `warpid` | warp index in the block |
| 9 | `laneid` | lane index in the warp |

Any other index faults (cause 3).

## Divergence (ADR-011 with one change, ADR P-0002)

Each warp has a SIMT stack of `{pc, rpc, mask}` (depth `STACK_DEPTH`, CX-1 S: 16).
`BZ`/`BNZ` compute the taken mask over the active lanes. All or none taken: uniform, move the PC.
Divergent: needs a pending SYNC target `R` (else fault 5), which it consumes. Then:
- if `top.rpc == R` (**new in Prism**): replace `top` by `{pc+1, R, not-taken}`, then push `{target, R, taken}`.
  The lanes already reconverge at R through the entry below, so loops that shed lanes every iteration
  no longer grow the stack.
- otherwise (ADR-011): `top.pc = R`, push `{pc+1, R, not-taken}`, push `{target, R, taken}`.
After every instruction, pop while a non-bottom `top.pc == top.rpc`. More than `STACK_DEPTH` entries:
fault 4. `RET` removes the active lanes from every entry and drops empty entries.

## Faults

The first fault stops the launch, sets `STATUS.FAULT`, `FAULT_ADDR` (memory address, or 0) and
`FAULT_INFO` = `{pc[15:0], 0[7:0], cause[7:0]}`, and raises IRQ `fault`. Causes: 1 misaligned,
2 bus error (address outside RAM), 3 illegal instruction, 4 SIMT stack overflow, 5 divergent branch
without SYNC, 6 TRAP, 7 bad launch (block_dim = 0 or > THREADS_PER_CORE, grid 0).
