#!/usr/bin/env bash
# Build the CX-1 chip model (tb/chip/cx1_tb.sv + cx1_main.cpp) with Verilator (ADR 0010).
#   tb/chip/build.sh [OUTDIR] [extra verilator args, e.g. -GNPU=0]
# The boot ROM and DTB ROM images are built first (sw/Makefile, scripts/gen_cx1_sw.py output).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT"
VERILATOR=${VERILATOR:-$(command -v verilator || echo /opt/verilator-5.054/bin/verilator)}
OUT=${1:-build/chip}; shift || true
JOBS=${CHIP_JOBS:-2}
make -s -C sw bootrom
mkdir -p "$OUT"
t0=$(date +%s)
"$VERILATOR" --cc --exe --build -j "$JOBS" -O3 --x-assign fast --x-initial fast --threads 1 \
  -Wno-fatal -Wno-lint -Wno-style -Wno-UNOPTFLAT \
  -CFLAGS "-O2 -std=c++17" \
  sim/lint/cx_chip.vlt sim/lint/peakrdl.vlt sim/lint/cx_periph.vlt \
  -Ithird_party/nanoxl-accelerator/rtl -f rtl/chip/nanoxl.f -f rtl/chip/files.f \
  tb/mem/cx_sdram_model.sv tb/chip/cx1_tb.sv tb/chip/cx1_main.cpp \
  --top-module cx1_tb -GBOOTROM_FILE="\"$ROOT/build/sw/bootrom.hex64\"" \
  -GDTB_FILE="\"$ROOT/sw/dts/cx1-dtb.hex64\"" "$@" \
  -Mdir "$OUT" -o Vcx1_tb > "$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 2; }
echo "chip-build: $OUT/Vcx1_tb in $(( $(date +%s) - t0 )) s"
