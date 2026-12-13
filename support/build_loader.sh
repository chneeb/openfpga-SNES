#!/bin/sh
# Assemble support/loader.asm into loader.bin (support/ and the package).
# Needs bass (devel branch, https://github.com/ARM9/bass) and the Chip32
# architecture from https://github.com/open-fpga/bass-chip32:
#   git clone -b devel https://github.com/ARM9/bass.git
#   git clone https://github.com/open-fpga/bass-chip32.git
#   (GCC 13+: add '#include <stdexcept>' at the top of bass/nall/arithmetic/natural.hpp)
#   make -C bass/bass
# Usage: BASS=/path/to/bass/bass/out/bass CHIP32=/path/to/bass-chip32 support/build_loader.sh
# Check: the old loader.asm (before ec54f51) reproduces the 0.4.4 loader.bin exactly.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
: "${BASS:?set BASS to the bass executable}"
: "${CHIP32:?set CHIP32 to the bass-chip32 checkout}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# bass looks for architectures/ next to its executable
cp "$BASS" "$TMP/bass"
cp -r "$CHIP32/architectures" "$TMP/"
cp "$ROOT/support/loader.asm" "$ROOT/support/util.asm" "$ROOT/support/check_header.asm" "$TMP/"
(cd "$TMP" && ./bass loader.asm)
cp "$TMP/loader.bin" "$ROOT/support/loader.bin"
cp "$TMP/loader.bin" "$ROOT/pkg/pocket/Cores/agg23.SNES/loader.bin"
ls -l "$ROOT/support/loader.bin"
