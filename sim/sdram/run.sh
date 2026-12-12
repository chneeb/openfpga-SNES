#!/bin/sh
# Build and run tb_sdram_ss (real sdram.sv + ss_sdram_buffer) with Verilator.
# Usage: sim/sdram/run.sh [-G overrides, e.g. -GN_WORDS=4096 -GSEED=3]
# SDRAM_SRC=<file> tests another sdram.sv (default rtl/upstream/sdram.sv).
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${SIM_BUILD:-$ROOT/sim/sdram/sim_build}
mkdir -p "$OUT"

# Sim-only patch (never edit rtl/upstream): Verilator can't do the procedural
# tristate on SDRAM_DQ, so split it into SDRAM_DQ (out, X when idle) and
# SDRAM_DQ_IN. It also rejects variables initialised inside an always block
# (reset, init_old), so those move to module scope.
sed -e 's/inout  reg \[15:0\] SDRAM_DQ,/output reg [15:0] SDRAM_DQ, input wire [15:0] SDRAM_DQ_IN,/' \
    -e "s/SDRAM_DQ <= 'Z;/SDRAM_DQ <= 'x;/" \
    -e 's/if (data_read) rbuf <= SDRAM_DQ;/if (data_read) rbuf <= SDRAM_DQ_IN;/' \
    -e "/^\t\treg \[4:0\] reset = 5'h1f;/d" \
    -e '/^\t\treg init_old = 0;/d' \
    -e "s/^\treg       init_done = 0;/\treg       init_done = 0;\n\treg [4:0] reset = 5'h1f;\n\treg init_old = 0;/" \
    "${SDRAM_SRC:-$ROOT/rtl/upstream/sdram.sv}" > "$OUT/sdram_patched.sv"
grep -q "SDRAM_DQ_IN;" "$OUT/sdram_patched.sv" || { echo "sdram.sv patch failed"; exit 1; }

verilator --binary --timing -j 4 -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
    --timescale 1ns/1ps --top-module tb_sdram_ss -Mdir "$OUT/obj" "$@" \
    "$OUT/sdram_patched.sv" \
    "$ROOT/sim/sdram/altddio_out_stub.sv" \
    "$ROOT/sim/sdram/sdram_model.sv" \
    "$ROOT/target/pocket/ss_async_fifo.sv" \
    "$ROOT/target/pocket/ss_sdram_buffer.sv" \
    "$ROOT/sim/sdram/tb_sdram_ss.sv" > "$OUT/verilator.log" 2>&1 \
  || { grep -E "%Error" "$OUT/verilator.log" | head -20; exit 1; }
"$OUT/obj/Vtb_sdram_ss"
