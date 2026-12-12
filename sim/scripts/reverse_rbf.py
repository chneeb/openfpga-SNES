#!/usr/bin/env python3
"""Convert a Quartus .rbf into the bit-reversed .rev format the Analogue Pocket loads.

Linux replacement for the Windows-only `reverse.exe` step in build.ps1.
Each byte of the input has its bit order reversed (bit 7 <-> bit 0, ...).

Usage:
    sim/scripts/reverse_rbf.py --variant ntsc          # rbf -> pkg/.../snes_main.rev
    sim/scripts/reverse_rbf.py in.rbf out.rev           # explicit paths
"""

import argparse
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DEFAULT_RBF = REPO / "projects/output_files/snes_pocket.rbf"
CORE_DIR = REPO / "pkg/pocket/Cores/agg23.SNES"

# Same mapping as build.ps1
VARIANT_OUTPUT = {
    "ntsc": "snes_main.rev",
    "none": "snes_main.rev",
    "pal": "snes_pal.rev",
    "none_pal": "snes_pal.rev",
    "ntsc_spc": "snes_spc.rev",
    "ntsc_ss": "snes_main_ss.rev",
    "pal_ss": "snes_pal_ss.rev",
}

REVERSE_TABLE = bytes(int(f"{i:08b}"[::-1], 2) for i in range(256))


def reverse_bits(data: bytes) -> bytes:
    return data.translate(REVERSE_TABLE)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("input", nargs="?", type=Path, help=f"input .rbf (default: {DEFAULT_RBF.relative_to(REPO)})")
    parser.add_argument("output", nargs="?", type=Path, help="output .rev (default: from --variant)")
    parser.add_argument("--variant", choices=sorted(VARIANT_OUTPUT), help="build variant; picks the output name in pkg/")
    args = parser.parse_args()

    src = args.input or DEFAULT_RBF
    if args.output:
        dst = args.output
    elif args.variant:
        dst = CORE_DIR / VARIANT_OUTPUT[args.variant]
    else:
        parser.error("give an output path or --variant")

    if not src.is_file():
        print(f"error: input not found: {src}", file=sys.stderr)
        return 1

    data = src.read_bytes()
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(reverse_bits(data))
    print(f"{src} -> {dst} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
