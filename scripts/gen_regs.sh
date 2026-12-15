#!/usr/bin/env bash
# Generate every register artefact from regs/*.rdl (ADR 0004). Never hand-edit regs/gen/.
#   scripts/gen_regs.sh [OUT]     OUT defaults to regs/gen (make regs-check uses a temp dir)
# RTL:  one PeakRDL regblock per new CSR block (AXI4-Lite, the mailbox APB4).
# RAL:  one UVM package for the whole SoC map; block types are reused by the block tests.
# C:    one header for firmware.  HTML (HTML=1, not committed: 8 MB of fonts): browsable docs.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=$(realpath -m "${1:-$ROOT/regs/gen}")
cd "$ROOT/regs"
rm -rf "$OUT/rtl" "$OUT/ral" "$OUT/c" "$OUT/html"; mkdir -p "$OUT/rtl" "$OUT/ral" "$OUT/c"
# Every block decodes its whole 4 KiB window (no aliasing behind the bridges) and answers an
# unmapped address with SLVERR, like MLACC (docs/ADDRESS_MAP.md).
RB_OPTS="--default-reset rst_n --addr-width 12 --err-if-bad-addr"
for b in cf_sys_ctrl cf_irq_ctrl cf_timer cf_dma_csr cf_spikemesh_ctl; do
  peakrdl regblock "$b.rdl" -o "$OUT/rtl" --cpuif axi4-lite-flat $RB_OPTS
done
peakrdl regblock cf_mailbox.rdl -o "$OUT/rtl" --cpuif apb4-flat $RB_OPTS
# CX-1 blocks (docs/computer/): the L2 maintenance CSRs (ADR 0007) plus their firmware header.
peakrdl regblock cx_l2_ctl.rdl -o "$OUT/rtl" --cpuif axi4-lite-flat $RB_OPTS
peakrdl c-header cx_l2_ctl.rdl -o "$OUT/c/cx_l2_ctl.h"
# CX-1 generated CSR blocks sit behind the peripheral subsystem's APB decoder (ADR 0008).
for b in cx_sys_ctrl_regs cx_hart1_ctl_regs cx_display_regs cx_i2s_regs; do
  peakrdl regblock "$b.rdl" -o "$OUT/rtl" --cpuif apb4-flat $RB_OPTS
done
# Prism GPU CSRs (ADR 0009): its 64 KiB window decodes the low 16 address bits, so the block is
# generated with a 16-bit address (unmapped offsets inside the window answer SLVERR).
peakrdl regblock cx_prism_regs.rdl -o "$OUT/rtl" --cpuif axi4-lite-flat --default-reset rst_n \
  --addr-width 16 --err-if-bad-addr
peakrdl c-header cx_prism_regs.rdl -o "$OUT/c/cx_prism_regs.h"
peakrdl uvm confluence_soc.rdl -o "$OUT/ral/confluence_soc_ral_pkg.sv"
# Post-process (ADR 0004 allows this, hand edits are not allowed): peakrdl-uvm creates maps with
# UVM_NO_ENDIAN, which Accellera UVM 1800.2-2017 rejects on every access (MAPNOENDIANESS) even
# when register and bus widths match. AXI4/AXI4-Lite/APB are little-endian.
sed -i 's/UVM_NO_ENDIAN/UVM_LITTLE_ENDIAN/g' "$OUT/ral/confluence_soc_ral_pkg.sv"
peakrdl c-header confluence_soc.rdl -o "$OUT/c/confluence_soc.h"
peakrdl c-header cx1_periph.rdl -o "$OUT/c/cx1_periph.h"
[ -n "${HTML:-}" ] && peakrdl html confluence_soc.rdl -o "$OUT/html" >/dev/null
true
