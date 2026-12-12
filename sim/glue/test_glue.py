"""pytest entry points: build each DUT with Icarus and run its cocotb tests.

Run from the repo root (with .venv active):
    pytest sim/glue            # all
    pytest sim/glue -k engine  # one DUT
    WAVES=1 pytest sim/glue    # also dump waveforms (sim/glue/sim_build/<dut>/*.fst)
"""

import os
import re
import shutil
from pathlib import Path

from cocotb_tools.runner import get_runner

GLUE = Path(__file__).resolve().parent
REPO = GLUE.parents[1]
BUILD = GLUE / "sim_build"

# Sim-only source fixes for constructs Icarus rejects but Quartus/Verilator accept.
# Applied to copies in sim_build/; the real sources stay untouched.
ICARUS_PATCHES = {
    "rtl/upstream/savestates.sv": [
        # `output [23:0] rom_addr` is assigned in an always @(*) block.
        (r"output(\s+)\[23:0\] rom_addr", r"output reg\1[23:0] rom_addr"),
    ],
}


def _sources(paths, build_dir):
    out = []
    patched = build_dir / "patched"
    for rel in paths:
        src = REPO / rel
        if rel in ICARUS_PATCHES:
            text = src.read_text()
            for pattern, repl in ICARUS_PATCHES[rel]:
                text, n = re.subn(pattern, repl, text)
                assert n, f"sim patch for {rel} no longer applies: {pattern}"
            patched.mkdir(parents=True, exist_ok=True)
            dst = patched / src.name
            dst.write_text(text)
            out.append(dst)
        else:
            out.append(src)
    return out


def run(toplevel, sources, test_module):
    build_dir = BUILD / toplevel
    if build_dir.exists():
        shutil.rmtree(build_dir)
    waves = os.environ.get("WAVES") == "1"
    runner = get_runner(os.environ.get("SIM", "icarus"))
    runner.build(
        sources=_sources(sources, build_dir),
        hdl_toplevel=toplevel,
        build_dir=build_dir,
        timescale=("1ns", "1ps"),
        waves=waves,
    )
    runner.test(
        hdl_toplevel=toplevel,
        test_module=test_module,
        test_dir=GLUE,
        build_dir=build_dir,
        waves=waves,
        extra_env={"PYTHONPATH": str(GLUE)},
    )


def test_savestates_engine():
    run(
        "savestates",
        [
            "rtl/upstream/savestates.sv",
            "rtl/upstream/savestates_regs.sv",
            "rtl/upstream/savestates_map.sv",
            "rtl/upstream/savestates_sa1.sv",
        ],
        "tb_savestates_engine",
    )


def test_ss_sdram_buffer():
    run(
        "tb_ss_buffer_top",
        [
            "rtl/upstream/savestates.sv",
            "rtl/upstream/savestates_regs.sv",
            "rtl/upstream/savestates_map.sv",
            "rtl/upstream/savestates_sa1.sv",
            "target/pocket/ss_async_fifo.sv",
            "target/pocket/ss_sdram_buffer.sv",
            "sim/glue/hdl/tb_ss_buffer_top.sv",
        ],
        "tb_ss_buffer",
    )


def test_ss_system():
    run(
        "tb_ss_system_top",
        [
            "rtl/upstream/savestates.sv",
            "rtl/upstream/savestates_regs.sv",
            "rtl/upstream/savestates_map.sv",
            "rtl/upstream/savestates_sa1.sv",
            "target/pocket/ss_async_fifo.sv",
            "target/pocket/ss_sdram_buffer.sv",
            "target/pocket/ss_controller.sv",
            "sim/glue/hdl/tb_ss_system_top.sv",
        ],
        "tb_ss_system",
    )


def test_ss_boot_rom():
    run("ss_boot_rom", ["target/pocket/ss_boot_rom.sv"], "tb_ss_boot_rom")
