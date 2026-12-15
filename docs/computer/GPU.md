# Prism: the CX-1 GPU (RTL)

Prism is CX-1's SIMT GPU: `rtl/gpu/cx_prism.sv` and its submodules, implementing the frozen
[Prism ISA v1](gpu/ISA.md) and the [CSR / command-ring contract](gpu/COMMANDS.md). Decisions and
the ambiguities resolved are in [ADR 0009](../adr/0009-prism-gpu-microarchitecture.md). Its structure
is tiny-gpu-extended's (the user's GPU: dispatcher, cores, warp scheduler, SIMT stack, LSU, caches),
rebuilt for the 32-bit ISA. Everything below is **RTL simulation (Verilator 5.054), not hardware**;
cycle counts use the testbench's AXI memory (6-cycle read latency, 4-cycle write response).

![24x16 demo frame rendered by the RTL](media/prism-frame-24x16-x8.png)

*The toolchain's demo scene (lit, textured, depth-tested cube, sphere and floor) at 24x16, rendered
by `cx_prism` through its command ring: 13 launches, bit-exact with the golden model
(`tb/gpu/test_prism_frame.py`; 8x enlargement of `media/prism-frame-24x16.png`).*

## 1. Block diagram

```
 s_axil_* --> cx_prism_regs (PeakRDL, regs/cx_prism_regs.rdl) <--> prism_cmdproc ----> irq
                                                                   | ring fetch / FENCE store
                                          start, block x/y/lin,    | first fault, halt, inv
                                          launch params            v
          +-----------------+-----------------+-----------------+
          | prism_core 0    | prism_core 1    | ...  NUM_CORES  |   each: WARPS x prism_simt,
          |  I$  D$  SMEM   |                 |                 |   decode, LANES x (alu, div),
          +--------+--------+--------+--------+--------+--------+   register file, LSU
                   |  one request port per core, + the command processor
                   v
              prism_mem_arb (round-robin, one AXI transaction in flight, ATOMADD lock) --> m_axi_*
```

| Module | Role |
|---|---|
| `cx_prism` | top: CSR block, command processor, cores, arbiter |
| `prism_cmdproc` | ring walk (LAUNCH / FENCE / NOP), launch checks, block dispatch to the lowest idle core, fault capture, CYCLES / INSTRET, IRQ, soft reset |
| `prism_core` | one block at a time; FSM select / fetch / decode / execute / divide-wait / lane-serial LSU |
| `prism_simt` | one warp's SIMT stack (ADR-011 + P-0002), pending SYNC, barrier flag, done |
| `prism_decode` | combinational ISA v1 decoder incl. every illegal-encoding check of `isa.py` |
| `prism_alu` | one lane: add/logic/shift/compare/min/max/SEL/LUI/S2R and a 33x33 multiplier (MUL, MULHS, MULHU, QMUL, MAD) |
| `prism_div` | one lane: iterative restoring divider for DIVU/REMU/DIVS/REMS (32 cycles) and QDIV (48) |
| `prism_cache` | direct-mapped 32-byte-line store, used as I$ and write-through D$ |
| `prism_mem_arb` | the AXI4 master |
| `prism_isa_pkg` | generated from the pinned `isa.py` (`scripts/gen_prism_isa_pkg.py`) |
| `prism_pkg` | ID, command encoding, AXI attributes, internal enums |

## 2. Interface (for the chip integrator)

```
module cx_prism #(NUM_CORES=4, THREADS_PER_CORE=8, WARPS_PER_CORE=2, NUM_REGS=32, SMEM_BYTES=1024,
                  STACK_DEPTH=16, ICACHE_LINES=64, DCACHE_LINES=64, PIPELINED=0, ATOMICS=1, AXI_ID_W=4)
 (input clk, rst_n,                                   // one clock, synchronous active-low reset
  // AXI4-Lite slave, 32-bit address (low 16 bits decoded), 32-bit data
  s_axil_aw{valid,ready,addr[31:0],prot[2:0]}, s_axil_w{valid,ready,data[31:0],strb[3:0]},
  s_axil_b{valid,ready,resp[1:0]}, s_axil_ar{valid,ready,addr[31:0],prot[2:0]},
  s_axil_r{valid,ready,data[31:0],resp[1:0]},
  // AXI4 master, 32-bit address, 64-bit data, ID width AXI_ID_W (always 0), INCR bursts
  m_axi_aw{id,addr[31:0],len[7:0],size[2:0],burst[1:0],lock,cache[3:0],prot[2:0],qos[3:0],valid,ready},
  m_axi_w{data[63:0],strb[7:0],last,valid,ready}, m_axi_b{id,resp[1:0],valid,ready},
  m_axi_ar{id,addr[31:0],len[7:0],size[2:0],burst[1:0],lock,cache[3:0],prot[2:0],qos[3:0],valid,ready},
  m_axi_r{id,data[63:0],resp[1:0],last,valid,ready},
  output irq);                                         // level, PLIC source 9
```

Master traffic: reads are 4-beat bursts (I$ / D$ line refills, ring fetch, 32-byte aligned) or one
beat (ATOMADD); writes are single beats with byte strobes (stores, ATOMADD, FENCE). AxSIZE = 3,
AxBURST = INCR, AxCACHE = 0010 (normal non-cacheable non-bufferable: a B response means the data is in
memory), AxPROT = 010, AxLOCK = 0, AxQOS = 0. One transaction is in flight at a time. The GPU is not
coherent with the CPU caches: software cleans / invalidates the L2 around a launch (COMMANDS.md).

## 3. Microarchitecture

- **Dispatch.** A LAUNCH is checked (block_dim 1..THREADS_PER_CORE, grids >= 1; else fault 7), every
  core's I$ and D$ are invalidated, then block `lin = y*grid_x + x` goes to the lowest-numbered idle
  core, one per cycle. The LAUNCH completes when every block has run and every core is idle (every
  store acknowledged); then the next command starts.
- **Core.** One warp instruction in flight. Warps are selected loose-round-robin among warps that are
  not done and not at a barrier (when every live warp is at the barrier they are all released), the
  model's order, so each block's issue trace is the model's. PCs are 16-bit word indices from
  `prog_base`. The SIMT stack's pop-while loop runs in the select cycle.
- **Registers / SMEM** are word arrays with a valid bit per word cleared at block start, so a new
  block reads zeros (the model's per-block zeroed state) without a clearing loop. r0 reads 0.
- **LSU.** Active lanes one by one in ascending thread order. Alignment (and the SMEM range) is
  checked for all lanes first, so a faulting instruction has no side effect. Loads: D$ hit 1 cycle per
  lane, miss = 4-beat refill. Stores: write-through, update-on-hit, no allocate, one AXI write per
  lane, wait for B. ATOMADD: locked read (bypassing the D$), add, write, D$ update; the arbiter holds
  the grant across both, so it is atomic against every other GPU requester.
- **Faults.** The first fault parks its core with cause / pc / addr / warp / block; the command
  processor records it (lowest core on a tie), raises IRQ_STATUS.fault, stops the other cores at their
  next instruction boundary, advances HEAD and stops processing until soft reset.

## 4. CPI (measured, `cpi_table` in tb/gpu/test_prism_isa.py)

One warp of 4 lanes, 64 copies of the op in straight-line code, (cycles(64) - cycles(0)) / 64.
Straight-line code misses the I$ once per 8 instructions (a 32-byte line, ~13 cycles), which adds
~1.6 cycles to every row; in a loop that fits the I$ subtract it (ALU op: 4 cycles, 3 pipelined).

| Op (4 active lanes) | CPI, PIPELINED=0 | CPI, PIPELINED=1 | Cycles from |
|---|---|---|---|
| NOP, ADD, MUL/MAD, QMUL, S2R, BZ not taken | 5.6 | 4.6 | select, fetch, decode, execute |
| DIVU / DIVS / REMx | 39.6 | 38.6 | + 32 divider iterations + 2 |
| QDIV | 55.6 | 54.6 | + 48 iterations + 2 |
| DIVU by zero | 6.6 | 5.6 | special case, 1 cycle |
| LDW, D$ hit | 10.6 | 9.6 | + 1 per lane + 1 |
| LDS / STS | 10.6 | 9.6 | + 1 per lane + 1 |
| STW | 38.6 | 37.6 | ~9 per lane: request, AW+W, B latency |
| ATOMADD (one address) | 74.6 | 73.6 | ~18 per lane: locked read, write |

## 5. The demo frame (24x16), cycles

`tb/gpu/test_prism_frame.py` runs the 13 launches back to back through the ring on the default
build (4 cores x 8 threads, 2 warps of 4). "Model estimate" is the toolchain thread's cost model
(`examples/perf.py`: warp instructions x CPI 6 / 4 cores, no memory stalls).

| Launch | Kernel | Grid | Warp instr | Cycles P=0 | Cycles P=1 | Model estimate |
|---|---|---|---|---|---|---|
| 00 | clear | 48 | 3,080 | 7,502 | 7,826 | 4,620 |
| 01 / 05 / 09 | vertex (cube, sphere, floor) | 3 / 24 / 1 | 25,296 | 90,133 | 84,412 | 37,944 |
| 02 / 06 / 10 | triangle setup | 2 / 40 / 1 | 27,520 | 67,279 | 61,459 | 41,280 |
| 03 / 07 / 11 | binning (one thread per tile) | 1 / 1 / 1 | 9,528 | 50,318 | 40,790 | 14,292 |
| 04 / 08 / 12 | raster + fragment shader | 48 each | 558,615 | 1,104,515 | 974,791 | 837,923 |
| **frame** | | | **624,039** | **1,319,747** | **1,169,278** | **936,059** |
| at 25 MHz | | | | 52.8 ms | 46.8 ms | 37.4 ms |

The RTL takes 1.41x (1.25x pipelined) the model's estimate: memory stalls (serial write-through stores,
line refills on one AXI port) and single-block launches (binning runs on one core while three idle)
are not in the estimate. The raster launches, which dominate any larger frame, run at an effective
7.9 cycles per warp instruction per core (7.0 pipelined) against the estimate's 6. Applying that to
the toolchain's ~1.5 s modelled 320x240 frame gives **about 2.0 s per 320x240 frame at 25 MHz (1.75 s
pipelined)**: an extrapolation, the 320x240 frame was not simulated (~50 M cycles).

## 6. Area-relevant parameters (default build)

| Item | Per core | Chip (4 cores) |
|---|---|---|
| Register file | 8 threads x 32 x 32 bit = 1 KiB (+256 valid bits); read 16 words per cycle as written | 4 KiB |
| Shared memory | SMEM_BYTES = 1 KiB (+256 valid bits) | 4 KiB |
| I$ / D$ | ICACHE_LINES / DCACHE_LINES = 64 x 32 B = 2 KiB data + 64 x 21-bit tags each | 16 KiB data |
| SIMT stacks | 2 warps x 17 entries x 36 bit | 4.9 Kbit |
| Multipliers | LANES = 4 x (33x33) | 16 |
| Dividers | 4 x (48-bit dividend, 48-bit quotient, 32-bit remainder) | 16 |
| Command ring | 8 x 32-bit command buffer | |

The register file is the largest structure and is modelled as flops with 16 read ports. A physical
build banks it per lane (WARPS x NUM_REGS words per lane, 4 read ports or two cycles); caches and SMEM
map to single-port SRAM macros (cx_sram_1rw / MacroMind), the valid bits stay flops.

## 7. Verification

| What | Command |
|---|---|
| Lint, every module as top, ISA package up to date | `make lint-gpu` |
| Directed: every op, loads/stores, SMEM+BAR, ATOMADD, divergence, every fault, CSRs, commands, ring wrap, soft reset, cache invalidation, CPI | `python3 tb/gpu/run.py --only isa` |
| All 15 toolchain vectors through the ring, final memory bit-exact (check_final), INSTRET, per-block issue trace | `python3 tb/gpu/run.py --only vectors` |
| Demo frame chained, SDRAM equals the golden chain after each launch, PNG equals the model's image | `python3 tb/gpu/run.py --only frame` |
| 100 random programs (divergence, loops, BAR, SMEM, atomics, every op) vs the model | `python3 tb/gpu/run.py --only random --seed N` |
| Everything incl. 1-core, PIPELINED and STACK_DEPTH=2 builds | `make test-gpu` |
| Mutants (lane order, D$ not invalidated) must be killed | `make mutate-gpu` |

CI: `.github/workflows/cx-gpu.yml`.

## 8. Limitations

- One AXI transaction in flight and serial write-through stores: memory-bound kernels are slow
  (section 4). Write coalescing, a store buffer and multiple outstanding IDs are follow-ups behind
  parameters (ADR 0009).
- `coreid` is the physical core; the model's `lin % NUM_CORES` agrees only for a launch's first
  NUM_CORES blocks. Fault reports differ from the model only in multi-fault corner cases (ADR 0009).
- No fp32 unit (opcode 0x1F is illegal, CAPS1.FP32 = 0); no fixed-function raster/ROP.
- Not synthesised yet: area figures are storage counts, not gates.
