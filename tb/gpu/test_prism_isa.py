"""(a) Directed tests of cx_prism against the golden model (prism/sim.py run_ref), one launch per case
through the CSR/ring path: every ALU / divide / Q16.16 op over corner-case operand pairs, every
I-form op over several immediates, LUI and every S2R, byte/half/word loads and stores (signs,
offsets, several lanes on one address), SMEM + BAR across warps, ATOMADD, divergence (nested, loops
that shed lanes = ADR P-0002 reuse, RET inside a divergent region), every fault cause, the CSRs,
FENCE / NOP / unknown commands, ring wrap-around, soft reset and the per-LAUNCH cache invalidation.
SDRAM after each launch and the fault registers must equal the model's."""
import random
import struct

import cocotb

from prismtb import (ARGS, CAPS0, CAPS1, CTRL, DATA, FENCE, ID, IRQ_EN, IRQ_STATUS, PROG, RING,
                     RING_HEAD, RING_SIZE_R, RING_TAIL, SLVERR, STATUS, VERSION, Bench, cfg_from_env, pack_fence, start)
from prism.isa import OPS
from prism.sim import Launch

M32 = 0xFFFFFFFF
CORNER = [0, 1, 2, 3, 5, 7, 31, 32, 33, 0x8000, 0xFFFF, 0x10000, 0x7FFFFFFF, 0x80000000, 0x80000001,
          0xFFFFFFFF, 0xFFFFFFFE, 0xFFFFFFFB, 0xFFFF0000, 0x00018000, 0x12345678, 0xDEADBEEF]

GID = """
    S2R r1, %ctaid.x
    S2R r2, %ntid
    MUL r3, r1, r2
    S2R r4, %tid
    ADD r3, r3, r4
    SHLI r3, r3, 2
    S2R r5, %argbase
    LDW r6, 0(r5)
    LDW r7, 4(r5)
    LDW r8, 8(r5)
    LDW r9, 12(r5)
    ADD r6, r6, r3
    ADD r7, r7, r3
    ADD r8, r8, r3
    ADD r9, r9, r3
"""
A, B, C, OUT = DATA, DATA + 0x1000, DATA + 0x2000, DATA + 0x3000


def operand_setup(a, b, c):
    def f(m):
        m.write_words(ARGS, [A, B, C, OUT])
        m.write_words(A, a)
        m.write_words(B, b)
        m.write_words(C, c)
    return f


def pairs(rng, n):
    ps = [(x, y) for x in CORNER for y in CORNER]
    rng.shuffle(ps)
    ps = ps[:n - 32] + [(rng.getrandbits(32), rng.getrandbits(32)) for _ in range(32)]
    return [p[0] for p in ps], [p[1] for p in ps], [rng.choice(CORNER + [rng.getrandbits(32)]) for _ in ps]


async def bench(dut):
    await start(dut)
    b = Bench(dut)
    await b.init()
    return b


@cocotb.test()
async def csrs_and_commands(dut):
    """identity/caps, SLVERR outside the map, IRQ W1C, NOP, FENCE with and without a store, misaligned
    FENCE address (fault 1), unknown command and bad launches (fault 7), soft reset, ring wrap"""
    b = await bench(dut)
    csr, gpu = b.gpu.csr, b.gpu
    assert await csr.read(ID) == 0x5052534D
    assert await csr.read(VERSION) == 0x00010000
    cfg = b.cfg
    assert await csr.read(CAPS0) == cfg.num_cores | cfg.threads_per_core << 8 | cfg.warps_per_core << 16 | 32 << 24
    assert await csr.read(CAPS1) == cfg.smem_bytes | 1 << 16 | 4 << 24
    assert await csr.read(STATUS) == 4                                   # idle, no fault, empty
    await csr.read(0x100, expect=SLVERR)
    await csr.write(0x48, 1, expect=SLVERR)
    # NOPs and a fence without a store, fence IRQ, W1C
    await gpu.submit(bytes(32), bytes(32), pack_fence(0x1234, 0, irq=True))
    assert (await gpu.wait_irq(1000)) & 1
    assert await csr.read(FENCE) == 0x1234
    assert await csr.read(IRQ_STATUS) == 0 and int(dut.irq.value) == 0
    # fence without IRQ: no interrupt, FENCE register still updated
    await gpu.submit(pack_fence(0x55, 0, irq=False), pack_fence(0x56, 0, irq=True))
    await gpu.wait_irq(1000)
    assert await csr.read(FENCE) == 0x56
    # IRQ masked: status set, line low
    await csr.write(IRQ_EN, 2)
    await gpu.submit(pack_fence(0x57, 0, irq=True))
    for _ in range(200):
        if await csr.read(STATUS) & 4:
            break
    assert await csr.read(IRQ_STATUS) == 1 and int(dut.irq.value) == 0
    await csr.write(IRQ_STATUS, 1)
    await csr.write(IRQ_EN, 3)
    # misaligned fence store -> fault 1 at that address
    await gpu.submit(pack_fence(1, 0x8000_0002, irq=True))
    st = await gpu.wait_irq(1000)
    assert st == 2 and await csr.read(STATUS) & 2
    assert await csr.read(0x34) == 0x8000_0002 and await csr.read(0x38) == 1
    # fault is sticky: further commands are not processed
    await gpu.submit(pack_fence(0x99, 0, irq=True))
    for _ in range(50):
        await csr.read(STATUS)
    assert await csr.read(FENCE) == 0x57
    # soft reset clears HEAD/TAIL/fault; works again
    await gpu.init()
    assert await csr.read(STATUS) == 4 and await csr.read(RING_HEAD) == 0 and await csr.read(RING_TAIL) == 0
    # fence store to memory outside RAM -> bus error (2)
    await gpu.submit(pack_fence(1, 0x2000_0000, irq=True))
    assert await gpu.wait_irq(1000) == 2 and await csr.read(0x38) == 2 and await csr.read(0x34) == 0x2000_0000
    await gpu.init()
    # unknown command and bad launches -> fault 7
    for cmd in (struct.pack("<8I", 0x55, 0, 0, 0, 0, 0, 0, 0),
                struct.pack("<8I", 1, PROG, 0, 1, 1, 0, ARGS, 0),          # block_dim 0
                struct.pack("<8I", 1, PROG, 0, 1, 1, cfg.threads_per_core + 1, ARGS, 0),
                struct.pack("<8I", 1, PROG, 0, 0, 1, 4, ARGS, 0),          # grid_x 0
                struct.pack("<8I", 1, PROG, 0, 1, 0, 4, ARGS, 0)):         # grid_y 0
        await gpu.submit(cmd)
        assert await gpu.wait_irq(1000) == 2
        assert await csr.read(0x38) == 7 and await csr.read(0x34) == 0 and await csr.read(0x3C) == 0
        await gpu.init()
    # ring wrap: a 64-byte ring holds two commands; run 7 fences through it
    await csr.write(CTRL, 0)
    await csr.write(RING_SIZE_R, 64)
    await csr.write(CTRL, 1)
    for i in range(7):
        b.mem.write_bytes(RING + (i % 2) * 32, pack_fence(0x100 + i, 0, irq=True))
        await csr.write(RING_TAIL, ((i + 1) % 2) * 32)
        await gpu.wait_irq(1000)
        assert await csr.read(FENCE) == 0x100 + i and await csr.read(RING_HEAD) == ((i + 1) % 2) * 32
    await csr.write(RING_SIZE_R, 4096)
    await gpu.init()
    # a disabled ring is not processed
    await csr.write(CTRL, 0)
    await gpu.submit(pack_fence(0x77, 0, irq=True))
    for _ in range(30):
        await csr.read(STATUS)
    assert await csr.read(FENCE) != 0x77 and await csr.read(STATUS) == 0
    await csr.write(CTRL, 1)
    await gpu.wait_irq(1000)
    assert await csr.read(FENCE) == 0x77


@cocotb.test()
async def alu_register_ops(dut):
    """every R-form ALU, multiply, divide and Q16.16 op over 256 operand triples each"""
    b = await bench(dut)
    rng = random.Random(11)
    ops = [m for m, (_, f, _) in OPS.items() if f == "R" and m != "ATOMADD"]
    for m in ops:
        a, bb, c = pairs(rng, 256)
        src = GID + """
    LDW r10, 0(r6)
    LDW r11, 0(r7)
    LDW r12, 0(r8)
    {op}
    STW r13, 0(r9)
    RET""".format(op=f"{m} r13, r10, r11, r12" if m in ("SEL", "MAD") else f"{m} r13, r10, r11")
        await b.check(src, Launch(PROG, 0, 32, 1, 8, ARGS), operand_setup(a, bb, c), name=m)
    dut._log.info(f"{len(ops)} R-form ops x 256 operand sets equal to the model")


@cocotb.test()
async def alu_immediate_ops(dut):
    """every I-form ALU op with sign-relevant immediates, plus LUI"""
    b = await bench(dut)
    rng = random.Random(12)
    n = 0
    for m in ("ADDI", "ANDI", "ORI", "XORI", "SHLI", "SHRI", "SRAI", "SLTI", "SLTIU", "LUI"):
        kinds = OPS[m][2]
        if "sh" in kinds:
            imms = [0, 1, 15, 31]
        elif "simm" in kinds:
            imms = [0, 1, -1, 0x7FFF, -0x8000, 1234]
        else:
            imms = [0, 1, 0x8000, 0xFFFF, 0x1234]
        for imm in imms:
            a, bb, c = pairs(rng, 64)
            op = f"LUI r13, {imm}" if m == "LUI" else f"{m} r13, r10, {imm}"
            src = GID + f"""
    LDW r10, 0(r6)
    {op}
    STW r13, 0(r9)
    RET"""
            await b.check(src, Launch(PROG, 0, 8, 1, 8, ARGS), operand_setup(a, bb, c), name=f"{m} {imm}")
            n += 1
    dut._log.info(f"{n} I-form op/immediate combinations equal to the model")


@cocotb.test()
async def special_registers(dut):
    """every S2R in a 2D grid with partial warps (block_dim 6), and coreid with one block per core"""
    b = await bench(dut)
    for L, regs in ((Launch(PROG, 0, 3, 2, 6, ARGS), range(10)), (Launch(PROG, 0, 4, 1, 8, ARGS), range(10))):
        if L.grid_x * L.grid_y > b.cfg.num_cores:
            regs = [r for r in regs if r != 7]       # coreid: RTL = physical core, model = lin % NUM_CORES
        body = "".join(f"""
    S2R r20, %{name}
    STW r20, {4 * k}(r9)""" for k, name in enumerate(
            ["tid", "ntid", "ctaid.x", "ctaid.y", "nctaid.x", "nctaid.y", "argbase", "coreid", "warpid", "laneid"])
            if k in regs)
        src = f"""
    S2R r1, %ctaid.y
    S2R r2, %nctaid.x
    MUL r1, r1, r2
    S2R r2, %ctaid.x
    ADD r1, r1, r2
    S2R r2, %ntid
    MUL r1, r1, r2
    S2R r2, %tid
    ADD r1, r1, r2
    LI r3, 40
    MUL r1, r1, r3
    LI r9, {OUT}
    ADD r9, r9, r1{body}
    RET"""
        await b.check(src, L, operand_setup([], [], []), name=f"S2R grid {L.grid_x}x{L.grid_y}")


@cocotb.test()
async def loads_and_stores(dut):
    """LDB/LDBU/LDH/LDHU/LDW at every legal alignment incl. negative offsets, STB/STH/STW, eight
    lanes storing to one address (highest thread wins), store then load through the D$"""
    b = await bench(dut)
    rng = random.Random(13)
    data = [rng.getrandbits(32) for _ in range(64)]
    for ld, step in (("LDB", 1), ("LDBU", 1), ("LDH", 2), ("LDHU", 2), ("LDW", 4)):
        for off in (0, -4, 8, 100):
            src = f"""
    S2R r1, %tid
    LI r2, {step}
    MUL r2, r1, r2
    LI r3, {A + 64}
    ADD r3, r3, r2
    {ld} r4, {off}(r3)
    SHLI r1, r1, 2
    LI r5, {OUT}
    ADD r5, r5, r1
    STW r4, 0(r5)
    RET"""
            await b.check(src, Launch(PROG, 0, 1, 1, 8, ARGS), operand_setup(data, [], []), name=f"{ld} {off}")
    for st, step in (("STB", 1), ("STH", 2), ("STW", 4), ("STB", 0), ("STH", 0), ("STW", 0)):
        src = f"""
    S2R r1, %tid
    LI r2, {step}
    MUL r2, r1, r2
    LI r3, {OUT + 8}
    ADD r3, r3, r2
    LI r4, 0x01020304
    MUL r4, r4, r1
    ADDI r4, r4, 0x7071
    {st} r4, -3(r3)
    LDW r6, -4(r3)
    LI r5, {C}
    SHLI r1, r1, 2
    ADD r5, r5, r1
    STW r6, 0(r5)
    RET"""
        await b.check(src, Launch(PROG, 0, 1, 1, 8, ARGS), name=f"{st} step {step}")


@cocotb.test()
async def shared_memory_and_barrier(dut):
    """SMEM reads zero in a new block, STS / BAR / LDS of another warp's word, several blocks per core"""
    b = await bench(dut)
    src = f"""
    S2R r1, %tid
    SHLI r2, r1, 2
    LDS r3, 0(r2)          ; zero in every new block
    S2R r4, %ctaid.x
    LI r5, 1000
    MUL r5, r4, r5
    ADD r5, r5, r1
    STS r5, 0(r2)
    BAR
    LI r6, 7
    SUB r6, r6, r1         ; mirror thread: the other warp
    SHLI r6, r6, 2
    LDS r7, 0(r6)
    LDS r8, 1020(r0)       ; last SMEM word, never written: 0
    ADD r7, r7, r8
    ADD r7, r7, r3
    S2R r9, %ntid
    MUL r9, r9, r4
    ADD r9, r9, r1
    SHLI r9, r9, 2
    LI r10, {OUT}
    ADD r10, r10, r9
    STW r7, 0(r10)
    BAR
    STS r0, 0(r2)
    RET"""
    await b.check(src, Launch(PROG, 0, 12, 1, 8, ARGS), name="smem+bar")


@cocotb.test()
async def atomics(dut):
    """ATOMADD: one block, every lane on one counter (returned values in thread order) and on two
    counters; many blocks on one counter (only the total is order independent)"""
    b = await bench(dut)
    src = f"""
    S2R r1, %tid
    ANDI r2, r1, {{mask}}
    SHLI r2, r2, 2
    LI r3, {B}
    ADD r3, r3, r2
    ADDI r4, r1, 3
    ATOMADD r5, r3, r4
    SHLI r6, r1, 2
    LI r7, {OUT}
    ADD r7, r7, r6
    S2R r8, %ctaid.x
    BNZ r8, skip
    STW r5, 0(r7)
skip:
    RET"""
    init = operand_setup([], [100, 0xFFFFFFF0], [])
    await b.check(src.format(mask=0), Launch(PROG, 0, 1, 1, 8, ARGS), init, name="atom one counter")
    await b.check(src.format(mask=1), Launch(PROG, 0, 1, 1, 8, ARGS), init, name="atom two counters")
    # 16 blocks on one counter: block 0's lanes store old values, which depend on block order across
    # cores, so compare everything except OUT
    await b.check(src.format(mask=0).replace("BNZ r8, skip", "JMP skip"), Launch(PROG, 0, 16, 1, 8, ARGS), init,
                  name="atom 16 blocks")


DIVERGE = f"""
    S2R r1, %tid
    LI r20, 0
    ANDI r2, r1, 1
    SYNC join1
    BZ r2, even
    ; odd lanes: nested split on bit 1
    ANDI r3, r1, 2
    SYNC join2
    BNZ r3, odd_hi
    ADDI r20, r20, 10
    JMP join2
odd_hi:
    ADDI r20, r20, 20
join2:
    ADDI r20, r20, 1
    JMP join1
even:
    ADDI r20, r20, 100
join1:
    ; loop: lane t runs t+1 iterations (lanes leave one by one: P-0002 reuse keeps the stack flat)
    LI r4, 0
loop:
    ADDI r20, r20, 3
    ADDI r4, r4, 1
    SLTU r5, r1, r4
    SYNC done
    BZ r5, loop
done:
    ; RET inside a divergent region: lanes 5..7 finish early
    SLTIU r6, r1, 5
    SYNC tail
    BNZ r6, keep
    SHLI r7, r1, 2
    LI r8, {OUT}
    ADD r8, r8, r7
    STW r20, 0(r8)
    RET
keep:
    ADDI r20, r20, 1000
tail:
    SHLI r7, r1, 2
    LI r8, {OUT}
    ADD r8, r8, r7
    STW r20, 0(r8)
    RET"""


@cocotb.test()
async def divergence(dut):
    """nested if/else with SYNC, a loop that sheds a lane per iteration (P-0002), RET in a divergent
    region, uniform branches, partial last warp"""
    b = await bench(dut)
    for bd in (8, 7, 5, 1):
        await b.check(DIVERGE, Launch(PROG, 0, 3, 1, bd, ARGS), name=f"diverge bd={bd}")


FAULTS = [
    ("misaligned LDW", "LI r1, 0x80020002\n LDW r2, 0(r1)\n RET", 1),
    ("misaligned STH lane 5", f"S2R r1, %tid\n LI r2, {OUT}\n ADD r2, r2, r1\n SLTIU r3, r1, 5\n SHLI r3, r3, 1\n"
                              f" ADD r2, r2, r3\n STH r1, 0(r2)\n RET", 1),
    ("bus error load", "LI r1, 0x20000000\n S2R r2, %tid\n SHLI r2, r2, 2\n ADD r1, r1, r2\n LDW r3, 0(r1)\n RET", 2),
    ("bus error store", "LI r1, 0x40000000\n STW r1, 0(r1)\n RET", 2),
    ("bus error atomic", "LI r1, 0x40000000\n ATOMADD r2, r1, r1\n RET", 2),
    ("smem out of range", "S2R r1, %tid\n SHLI r1, r1, 8\n LDS r2, 0(r1)\n RET", 2),
    ("smem misaligned", "LI r1, 6\n STS r1, 0(r1)\n RET", 1),
    ("illegal opcode", ".word 0x74000000\n RET", 3),
    ("reserved R field", ".word 0x04210841\n RET", 3),
    ("bad shift imm", ".word 0x90210020\n RET", 3),
    ("bad special register", ".word 0xA820000A\n RET", 3),
    ("fp reserved", ".word 0x7C000000\n RET", 3),
    ("divergent without SYNC", "S2R r1, %tid\n ANDI r1, r1, 1\n BZ r1, x\n NOP\nx:\n RET", 5),
    ("TRAP", "NOP\n TRAP 0x1234\n RET", 6),
    ("fault in block 5 warp 1", "S2R r1, %ctaid.x\n SLTIU r1, r1, 5\n S2R r2, %warpid\n SEQ r2, r2, r0\n"
                                " OR r1, r1, r2\n SYNC ok\n BNZ r1, ok\n TRAP 7\nok:\n RET", 6),
]


@cocotb.test()
async def faults(dut):
    """every fault cause: FAULT_INFO/ADDR/CTX equal to the model's, IRQ, sticky fault, recovery"""
    b = await bench(dut)
    for name, src, cause in FAULTS:
        grid = 6 if "block 5" in name else 1
        fields = ("cause", "pc", "addr", "warp", "block") + (() if grid > b.cfg.num_cores else ("core",))
        await b.check(src, Launch(PROG, 0, grid, 1, 8, ARGS), name=name, fault_fields=fields, expect_cause=cause)
    await b.check("RET", Launch(PROG, 0, 1, 1, 8, ARGS), name="ok after faults")
    # fetch beyond the end of SDRAM: bus error at the fetch address
    top = PROG + (8 << 20) - 64
    await b.check("JMP 64", Launch(top, 0, 1, 1, 8, ARGS), name="fetch bus error", expect_cause=2)
    # a misaligned program base faults on the first fetch (cause 1 at prog_base)
    await b.check("RET", Launch(PROG + 2, 0, 1, 1, 8, ARGS), name="misaligned prog_base", expect_cause=1)


@cocotb.test()
async def stack_overflow(dut):
    """fault 4: nested if/else splits on the taken side need 5 entries in a 4-lane warp (the third split
    is uniform). A 4-lane warp has at most 3 nested splits (7 entries), so a 16-deep stack cannot
    overflow: the fault is checked on a STACK_DEPTH=2 build (run.py --stack 2); on the default build
    the same program must run clean"""
    b = await bench(dut)
    def nest(k):
        if k == 3:
            return " ADDI r3, r3, 1\n"
        return (f" SHRI r2, r1, {k}\n ANDI r2, r2, 1\n SYNC j{k}\n BNZ r2, t{k}\n ADDI r3, r3, 7\n JMP j{k}\n"
                f"t{k}:\n" + nest(k + 1) + f"j{k}:\n NOP\n")
    src = f"S2R r1, %tid\n{nest(0)} LI r4, {OUT}\n SHLI r1, r1, 2\n ADD r4, r4, r1\n STW r3, 0(r4)\n RET"
    await b.check(src,
                  Launch(PROG, 0, 1, 1, 8, ARGS), name="stack overflow",
                  expect_cause=4 if b.cfg.stack_depth < 4 else None)


@cocotb.test()
async def caches_invalidated_per_launch(dut):
    """program and data rewritten by the host between launches at the same addresses: the second
    launch must see the new code (I$) and the new data (D$)"""
    b = await bench(dut)
    gpu, mem = b.gpu, b.mem
    from prism.asm import assemble
    p1 = assemble(f"LI r1, {A}\n LDW r2, 0(r1)\n ADDI r2, r2, 1\n LI r3, {OUT}\n S2R r4, %tid\n SHLI r4, r4, 2\n"
                  f" ADD r3, r3, r4\n STW r2, 0(r3)\n RET")
    p2 = assemble(f"LI r1, {A}\n LDW r2, 0(r1)\n ADDI r2, r2, 2\n LI r3, {OUT}\n S2R r4, %tid\n SHLI r4, r4, 2\n"
                  f" ADD r3, r3, r4\n STW r2, 0(r3)\n RET")
    L = Launch(PROG, 0, 4, 1, 8, ARGS)
    mem.write_bytes(PROG, b"".join(w.to_bytes(4, "little") for w in p1))
    mem.write_bytes(A, (10).to_bytes(4, "little"))
    await gpu.launch(L)
    assert int.from_bytes(mem.read_bytes(OUT, 4), "little") == 11
    mem.write_bytes(PROG, b"".join(w.to_bytes(4, "little") for w in p2))
    mem.write_bytes(A, (20).to_bytes(4, "little"))
    await gpu.launch(L)
    got = [int.from_bytes(mem.read_bytes(OUT + 4 * i, 4), "little") for i in range(8)]
    assert got == [22] * 8, got


CPI_OPS = [
    ("NOP", "NOP"), ("ADD", "ADD r5, r1, r2"), ("MUL / MAD", "MAD r5, r1, r2, r3"), ("QMUL", "QMUL r5, r1, r2"),
    ("S2R", "S2R r5, %tid"), ("BZ (not taken)", "BZ r1, {next}"), ("DIVU", "DIVU r5, r1, r2"),
    ("QDIV", "QDIV r5, r1, r2"), ("DIVU by 0", "DIVU r5, r1, r0"), ("LDW D$ hit, 4 lanes", "LDW r5, 0(r4)"),
    ("STW, 4 lanes", "STW r5, 0(r4)"), ("LDS, 4 lanes", "LDS r5, 0(r6)"), ("STS, 4 lanes", "STS r5, 0(r6)"),
    ("ATOMADD, 4 lanes", "ATOMADD r5, r7, r1"),
]


@cocotb.test()
async def cpi_table(dut):
    """measured cycles per warp instruction (one warp of 4 lanes, I$ warm after the first line, the
    test's AXI memory: 6-cycle read latency, 4-cycle write response): (cycles(64 ops) - cycles(0)) / 64"""
    import json
    import os
    from pathlib import Path
    b = await bench(dut)
    n = 64
    pre = f"S2R r1, %tid\n ADDI r1, r1, 1000\n LI r2, 7\n LI r3, 3\n LI r4, {A}\n SHLI r6, r1, 2\n" \
          f" ANDI r6, r6, 28\n LI r7, {B}\n SHLI r8, r1, 2\n ANDI r8, r8, 12\n ADD r4, r4, r8\n LDW r5, 0(r4)\n"
    rows = {}
    for name, ins in CPI_OPS:
        cyc = []
        for k in (0, n):
            body = "".join(" " + ins.format(next=f"n{i}") + f"\nn{i}:\n" for i in range(k))
            _, c, _ = await b.check(pre + body + " RET", Launch(PROG, 0, 1, 1, 4, ARGS), name=f"cpi {name}")
            cyc.append(c)
        rows[name] = (cyc[1] - cyc[0]) / n
    params = "PIPELINED=1" if int(os.environ.get("PRISM_PIPELINED", 0)) else "PIPELINED=0"
    dut._log.info(f"CPI ({params}): " + ", ".join(f"{k}: {v:.2f}" for k, v in rows.items()))
    out = os.environ.get("PRISM_CPI_REPORT")
    if out:
        Path(out).write_text(json.dumps(dict(params=params, cpi=rows), indent=1))
