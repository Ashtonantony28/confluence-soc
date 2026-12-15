# CX-1 memory hierarchy

Decisions are in ADR 0007, the address map in ARCHITECTURE.md sec. 3, and the RTL in `rtl/mem/`
(prefix `cx_`). All numbers come from simulation (Verilator, 25 MHz). Nothing has been measured
on silicon.

## Blocks and default parameters

| Block | Module | Default |
|---|---|---|
| Core adapter, one per hart | `cx_l1_port` | hart 0: `stall`; hart 1: `core_clk_en` (to `cf_clk_gate`), `FETCH_PORTS=2` |
| L1 I$ | `cx_l1i` | 8 KiB, 2-way, 32 B lines, LRU, `fence.i` clears all lines in 1 clock |
| L1 D$ | `cx_l1d` | 8 KiB, 2-way, 32 B lines, write-through, no-write-allocate, 4-entry write buffer, `INV_TAG_BITS=4` |
| L2 | `cx_l2` | 64 KiB, 4-way, 32 B lines, write-back, write-allocate, blocking, 2 harts + maintenance round robin |
| L2 CSRs | `cx_l2_ctl` (generated) | AXI4-Lite at 0x1006_0000 |
| Hierarchy wrapper | `cx_mem_subsys` | the two ports and the L2: one AXI4 master and one AXI4-Lite slave |
| SDRAM controller | `cx_sdram_ctrl` | 2x IS42S16320D-7: 32-bit, 128 MiB at 0x8000_0000, CL2, closed-row, BL1 |
| On-chip SRAM | `cx_sram_axi` | 64 KiB at 0x0800_0000 |
| Boot ROM | `cx_bootrom_axi` | 16 KiB at 0x0000_1000, contents from `INIT_FILE` |
| Arrays | `cx_sram_1rw`, `cx_rom_1r` | synchronous read; macro replacement points |

Cacheable addresses: SDRAM (0x8000_0000 and above), the boot ROM, and the on-chip SRAM. Every
other address is uncached device memory. A device access reaches the bus exactly once, and only
after the instruction that makes it has been fetched in full.

## SRAM macros needed (per instance)

| Array | Words x bits | Count |
|---|---|---|
| L1 I$ tag / data | 128 x 20 / 128 x 256 | 2 + 2 per hart |
| L1 D$ tag / data (byte mask) | 128 x 20 / 128 x 256 | 2 + 2 per hart |
| L2 tag {valid, dirty, tag} / data (byte mask) | 512 x 20 / 512 x 256 | 4 + 4 |
| On-chip SRAM (byte mask) | 8192 x 64 | 1 |

Each 256-bit data array can be built from 4 x 64-bit macros on one address.

## Latency, in 25 MHz clocks per instruction for hart 0

These come from `make mem-latency` (test `latency`). The fake core computes its data request
from the word it fetched in the same cycle, like a single-cycle core. Each figure is the median
over the measured instructions.

| Case | Clocks | Path |
|---|---|---|
| Non-memory instruction, I$ hit | 2 | array read, then release |
| Load, L1 D$ hit | 2 (address known before the fetch) to 3 (address from the fetched word) | |
| Store | 3 when the write buffer has room; median 4 over a burst of 16 stores | worst 39 when the buffer is full and the L2 is refilling |
| Load, L1 miss, L2 hit | 8 | L1 miss, port, L2 lookup, response |
| Load, L1 miss, L2 miss, clean victim | 24 | adds AXI AR, ACTIVE, tRCD, 8 READs, CL2, 4 R beats, fill |
| Load, L1 miss, L2 miss, dirty victim | about 40 (estimated, not in the table above) | adds a 4-beat write-back: gather, ACTIVE, 8 WRITEs, tDPL, PRECHARGE, B |

### CPI estimate (hart 0)

The estimate assumes these rates. None of them is a measurement:

- 30 % of instructions are loads or stores, at 3 clocks;
- other instructions take 2 clocks;
- the I$ misses 2 % of the time and the D$ 5 % of memory operations;
- 20 % of L1 misses also miss the L2.

CPI = 2 + 0.3 x 1 + (0.02 + 0.3 x 0.05) x (6 + 0.2 x 16) ≈ 2.6.

That is about 9.6 MIPS at 25 MHz. A pipelined core that keeps its address off the fetched word
would gain about 0.3 CPI. The release cycle is the remaining structural cost (ADR 0007).

## Coherence and ordering

- The L1 D$ is write-through, so the L2 always holds the newest data. On every cacheable write
  from one hart, the L2 invalidates the matching line in the other hart's L1 D$ in the same
  cycle.
- Each hart's stores leave in program order: one FIFO write buffer, and a blocking L2 that
  handles one request at a time.
- As a result, message passing works: data first, then a flag; the reader checks the flag, then
  reads the data. The stack test checks this.
- `fence.i` drains the write buffer, then invalidates the I$. Code written by the other hart
  also needs `fence.i` on the hart that runs it.
- DMA masters (GPU, NPU, display) are not coherent. Software cleans a buffer before a device
  reads it and invalidates it before the CPU reads what a device wrote. Invalidations also drop
  the lines from both L1 D$.
- No bus atomics (ARCHITECTURE.md sec. 4).

## L2 maintenance CSRs (0x1006_0000, `regs/cx_l2_ctl.rdl`, C header `regs/gen/c/cx_l2_ctl.h`)

| Offset | Register | Fields |
|---|---|---|
| 0x00 | START | addr[31:0]: first byte of the range |
| 0x04 | LENGTH | len[31:0]: bytes; every line that overlaps the range is processed |
| 0x08 | CMD | op[2:0], go[3] (single pulse), clr_stats[4] (single pulse) |
| 0x0C | STATUS | busy[0], wb_err[1] (write 1 to clear) |
| 0x10 | HITS | cacheable requests that hit |
| 0x14 | MISSES | cacheable requests that missed |
| 0x18 | WRITEBACKS | dirty lines written to memory |
| 0x1C | GEOMETRY | size_kib[15:0] = 64, ways[23:16] = 4, line_bytes[31:24] = 32 |

CMD.op values:

| op | Operation |
|---|---|
| 1 | clean range |
| 2 | invalidate range (dirty data is dropped) |
| 3 | clean and invalidate range |
| 4 | clean and invalidate the whole cache (flush) |
| 5 | clean the whole cache |
| 6 | invalidate the whole cache |

Usage: write START and LENGTH, write CMD with op and go=1, then poll STATUS.busy until it reads
0. The engine handles one line, or one way of one set, per arbitration turn, so both harts keep
running during a flush. A whole-cache flush walks 2048 set/way slots.

## SDRAM controller

- Timings are parameters in ps, from the IS42S16320D datasheet Rev. B, 05/12/2015, -7 column:
  - tRCD 15 ns, tRP 15 ns, tRC 60 ns (also the refresh period), tRAS 37 ns, tRRD 14 ns;
  - tDPL 14 ns (at least 2 clocks), tMRD 14 ns (at least 2 clocks);
  - 8192 refreshes per 64 ms, so one every 7.8 us (195 clocks at 25 MHz);
  - power-up: 100 us of NOP, PRECHARGE ALL, 2 AUTO REFRESH, then LOAD MODE REGISTER.
- At 25 MHz every timing rounds up to 1 to 2 clocks. The 133 MHz build (`sdram133`) runs the
  same controller where tRCD, tRP and tRC span 2 to 8 clocks.
- Address map: offset[26:14] row, [13:12] bank, [11:2] column.
- Pins: `sdram_dq_o/dq_oe/dq_i[31:0]`, `a[12:0]`, `ba[1:0]`, `dqm[3:0]`, `cs_n`, `ras_n`,
  `cas_n`, `we_n`, `cke`, `clk`.
- `tb/mem/cx_sdram_model.sv` is the behavioural model, written from the datasheet. It stores
  data and flags every illegal command, timing violation, missed refresh deadline (more than 8
  owed) and DQ contention.

## Verify

```
make lint            # Verilator -Wall on every cx_ module (lint-mem)
make test-mem        # lint-mem, SDRAM vs model at 25 and 133 MHz, 4 random two-hart stack runs, latency table
make mutate-mem      # 5 mutants; each must make its bench fail
python3 tb/mem/run_mem.py stack --seeds 1 2 3 --blocks 60 -j 2   # more random runs
```
