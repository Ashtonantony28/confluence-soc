# OS boot logs on the CX-1 RTL (ADR 0011)

All numbers are **simulated**: Verilator model of `cx1_chip` (`make chip-build`, GPU=1 NPU=1,
hart 0 vortex-v a5f235f PRIV=1 FPU=1) at 25 MHz, on a shared 4-core host (wall times vary with
load). Images: the OS thread's `vortexos-cx1-{nommu,mmu}.bin` from
`/mnt/project-files/computer/os-images/` (built 2026-12-15 09:20 UTC), loaded at 0x8000_0000 and
entered through the real boot ROM (sim fast boot, mode 3). Input typed on UART0 RX after the
first `vortex:/# `: `uname -a`, `ls /bin`, `poweroff` (`boot-os.uart_in.txt`).

| Run | Prompt at cycle | End | Cycles | Wall | Speed |
|---|---|---|---|---|---|
| nommu, first run (`vortexos-nommu.*`, input `ls /bin`, `uname -a`, `poweroff`) | (not logged) | poweroff, PASS | 45,454,508 (1.82 s at 25 MHz) | 1493 s | 30.5 k cycles/s |
| nommu, `make boot-os` (`vortexos-nommu.boot-os.*`) | 34,896,140 (1.40 s) | 1800 s wall bound, after `ls`, before `poweroff` ran (PROMPT) | 44,706,025 | 1800 s | 24.8 k cycles/s |
| mmu, first run (`vortexos-mmu.*`) | (not logged) | poweroff, PASS | 33,568,565 (1.34 s) | 1157 s | 29.0 k cycles/s |
| mmu, `make boot-os` (`vortexos-mmu.boot-os.*`) | 26,994,090 (1.08 s) | poweroff, PASS | 33,577,056 | 1514 s | 22.2 k cycles/s |

The nommu kernel spends ~8 M cycles more than mmu before the prompt (its page allocator and
initramfs setup touch more memory through the write-through L1 D$). `cx1-emu-*.console.log` are
the emulator's logs of the same images and input (cx1-emu, `--uart-in-delay 17000000`).

## RTL vs cx1-emu console (milestone I2)

`diff <(tr -d '\r' < cx1-emu-mmu.console.log) <(tr -d '\r' < vortexos-mmu.boot-os.console.log)`:
apart from the boot ROM banner (the emulator's built-in ROM is silent), every line matches except:

| Line | cx1-emu | RTL | Cause | Owner |
|---|---|---|---|---|
| `l2:` | `64 KiB, 4-way, 32 B lines` | missing | OS reads `L2_CONFIG` at +0x00; the chip RDL has `START` there and `GEOMETRY` at +0x1C (and `CMD` +0x08, `STATUS` +0x0C, `START`/`LENGTH`). The OS's L2 clean/flush writes land on the wrong registers, so DMA buffers (fb0, gpu0, npu0) are not cleaned on the RTL | OS: use generated `cx1_regs.h` |
| `sys_ctrl:` | `hw_cfg 20f, reset cause 1` | `hw_cfg 0, reset cause 0` | OS reads `HW_CFG` at +0x14 and `RESET_CAUSE` at +0x10; the chip has `HW_CFG` at +0x24 (value 0x20f) and nothing at +0x10..0x1C | OS; chip gap: SPEC 6.2 also lists `RESET_CAUSE`, `SCRATCH` and the watchdog, which `regs/cx_sys_ctrl_regs.rdl` does not have yet |
| `fb0:` | `CX-1 display engine` | `RAM only (no display engine)` | OS probes `DISP_ID` "DISP" at +0x00; the chip display has `CTRL` at +0x00 and no ID register; `FB_BASE`/`STRIDE`/`STATUS` offsets also differ | OS + chip (an ID register is cheap; propose in the RDL) |
| `rtc0`, `usb`, `mtd0` | present | missing | the chip bench has no I2C RTC, MAX3421E or SPI NOR models (SPI MISO tied high, I2C pulled up) | bench (not a chip bug) |
| `ls /bin` | lists `/bin` | `[7 ls] load misaligned at pc=11b84 tval=15024: killed` | user libc `readdir()`: `DIR` is `{int fd, pos, len; char buf[1024]; ...}`, so `buf` is at offset 12 and `ld a4,0(a1)` on `d_ino` of the first `linux_dirent64` is 4-byte aligned. Hart 0 traps misaligned accesses (allowed by the privileged spec); cx1-emu performs them in hardware. Minimal repro: any `ld` from an address = 4 mod 8 in U or M mode on hart 0 raises cause 4 | OS: align `DIR.buf` to 8 (or emulate misaligned loads/stores in the trap handler, as OpenSBI does) |

Hart 0 shows no divergence of its own in these runs: both profiles reach the shell, run
processes (mmu: Sv39 S-mode kernel, U-mode programs, own M-mode SBI) and power off; `uname -a`
prints the same line as on the emulator.

## Linux (OpenSBI v1.6 + Linux 6.12 + BusyBox, cx1-emu payload)

See the estimate in `docs/computer/INTEGRATION.md`.
