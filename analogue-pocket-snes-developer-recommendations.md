# Analogue Pocket SNES Save-State Development: Tooling and Test Harness

Companion to `analogue-pocket-snes-save-state-roadmap.md`. It covers how to build, simulate and
test the save-state work for this repository.

> **Revision note (2026-12-12):** Rewritten after reviewing the repository. Key corrections to the
> earlier version:
> - The core is **mostly VHDL**: 56 `.vhd` files (CPU, PPU, SMP, DSP, all enhancement chips)
>   against 25 Verilog/SystemVerilog files. Verilator only reads Verilog, so it **can't** simulate
>   the full core directly.
> - The save-state engine runs a **65816 routine on the emulated CPU**. A CPU-only save/restore
>   testbench therefore doesn't reflect how it works. Full-system tests are needed for the engine;
>   unit tests are useful for the **new Pocket glue**.
> - The Quartus version is fixed at **21.1.1 Lite** (`projects/snes_pocket.qsf`). CI builds with the
>   Docker image `raetro/quartus:21.1`.

---

## 1. Test layers

| Layer | What it tests | Tools | Speed |
|---|---|---|---|
| 1. Pocket glue unit tests | New buffer adapter and reworked `save_state_controller.sv` | Icarus Verilog + cocotb (or Verilator) | Seconds |
| 2. Full-system simulation | Upstream engine end-to-end: save, run, load, compare | GHDL (VHDL→Verilog) + Verilator + C++ testbench | Minutes |
| 3. Hardware | Real Pocket, Analogue OS, Memories UI | Quartus 21.1 (Docker), SD card, optionally Signal Tap | Build ≈ tens of minutes |

Most effort should go into Layer 1, because almost all new RTL is Pocket glue. Layer 2 confirms the
upstream engine behaves with the Pocket's configuration. Layer 3 is final validation.

### Layer 1: Pocket glue unit tests (cocotb)

Device under test: the new SystemVerilog modules only. Python models stand in for everything around them:

- **Bridge/host model:** drives `savestate_start` / `savestate_load` as `core_bridge_cmd.v` does
  for commands `0x00A0` / `0x00A4` (hold until `*_ack`, then poll busy/ok/err). Also performs
  `bridge_rd` / `bridge_wr` cycles in the save-state address range (`bridge_addr[31:28] == 4'h4` in
  the existing code) with big-endian byte order (`bridge_endian_little = 0`).
- **Fake engine model:** emulates `savestates.sv`'s DDR port. It uses the toggle handshake
  (`ddr_req != ddr_ack` = busy) and writes the data from offset 8, then the header at offset 0
  **last**. On load it reads the header at offset 8 **first**. `ss_busy` frames the whole operation.
- **Memory model:** a Python dict or behavioural RAM for PSRAM/SDRAM, including wait states and a
  competing "WRAM" access stream to test arbitration.
- **Intel IP:** `dcfifo_mixed_widths`, `altsyncram`, etc. need simulation models. Either write small
  behavioural replacements under `sim/models/`, or compile Quartus's
  `quartus/eda/sim_lib/altera_mf.v` (copy it out of the Docker image). Icarus handles `altera_mf.v`
  better than Verilator does.

Tests to write:
- Save round trip: fake engine writes a known pattern → host reads it back over the bridge and
  gets identical bytes in the correct byte order.
- Load round trip: host writes a pattern → `0xA4` → fake engine reads identical data, header first.
- Result codes: busy → ok sequence; error paths; repeated save/load; load without a prior save.
- Clock-domain crossing: run the bridge at 74.25 MHz, the SNES at ~21.48 MHz and memory at ~85.9 MHz,
  with randomized phase.
- Arbitration: snapshot traffic interleaved with WRAM/ARAM traffic gives no corrupt reads or writes.

### Layer 2: Full-system simulation

1. Convert the VHDL to Verilog: `ghdl --synth --std=08 --out=verilog ...` for each top-level VHDL
   entity used by `rtl/upstream/main.v` (`SNES.vhd` and the enhancement chips). Alternatively use
   Yosys with the `ghdl` plugin.
2. Build `main.v` with `USE_SS = 1` in Verilator, using behavioural RAM models for ROM, WRAM, ARAM,
   VRAM and BSRAM, plus a C++ model of the 1 MiB DDR buffer (toggle handshake).
3. C++ testbench flow:
   - Load a ROM, run N frames.
   - Pulse `SS_SAVE`; wait for `ss_busy` to fall; copy the buffer.
   - Run M frames and record WRAM/VRAM/ARAM hashes and frame hashes (the **reference**).
   - Pulse `SS_LOAD` with the saved buffer; run M frames.
   - Compare against the reference.
4. Dump waveforms (FST) only around save/load to keep files small.

This layer targets the **upstream core only** (`main.v`), without Pocket PSRAM or the bridge; Layer 1
covers those. Questa-Intel FPGA Starter Edition (ships with Quartus 21.1, free license) can simulate
mixed VHDL/Verilog directly, but it's too slow for whole frames. It's only useful for short traces.

Use homebrew or freely redistributable test ROMs for automated tests committed to the repo. Keep
commercial ROMs outside the repo.

### Layer 3: Hardware

Build (matches CI in `.github/workflows/build.yml`):

```bash
docker run --rm -v "$PWD":/build -w /build raetro/quartus:21.1 \
    quartus_sh -t generate.tcl ntsc      # also: pal, ntsc_spc
```

The output is `projects/output_files/snes_pocket.rbf`. The Pocket needs it **bit-reversed** as
`snes_main.rev` (or `snes_pal.rev` / `snes_spc.rev`) in `pkg/pocket/Cores/agg23.SNES/`. `build.ps1`
does this with a hardcoded Windows `reverse.exe`; on Linux a short Python script that reverses the
bit order of every byte does the same job.

Then copy `pkg/pocket/*` to the SD card root (card reader, or USB Link mode) and test.

**Debugging on hardware:** a Signal Tap file already exists (`target/pocket/stp1.stp`). Useful taps:
`SS_BUSY`, `SS_DDR_REQ/ACK`, `ddr_state`, the controller's state register, `savestate_*` handshake
signals, CPU address bus during the save routine. Signal Tap needs JTAG access to the Pocket; follow
Analogue's developer documentation for the supported hardware. Postpone buying JTAG hardware until
Layers 1 and 2 are working and a hardware-only bug appears.

---

## 2. Tool installation (Debian 13 "trixie")

| Tool | Layer | Purpose |
|---|---|---|
| Icarus Verilog | 1 | Simulator for the glue tests |
| cocotb (pip) | 1 | Python testbenches |
| Verilator | 1 (opt.), 2 | Fast full-system simulation |
| GHDL with synthesis | 2 | VHDL → Verilog |
| Yosys | 2 (opt.) | Fallback conversion route |
| GTKWave | all | Waveform viewer |
| build-essential, make | 1, 2 | Verilator compiles to C++ |
| Docker + `raetro/quartus:21.1` | 3 | Bitstream build, same as CI |

```bash
sudo apt update
sudo apt install build-essential make git \
    iverilog verilator ghdl yosys gtkwave \
    python3 python3-venv python3-pip

cd ~/Source/openfpga-SNES
python3 -m venv .venv
. .venv/bin/activate
pip install cocotb pytest
echo ".venv/" >> .git/info/exclude

sudo apt install docker.io
sudo usermod -aG docker $USER     # log out and back in
docker pull raetro/quartus:21.1
```

Check:

```bash
iverilog -V | head -1
verilator --version
ghdl --version | head -1
printf 'entity t is port(a: in bit; y: out bit); end; architecture r of t is begin y <= a; end;\n' > /tmp/t.vhd \
    && ghdl --synth --std=08 --out=verilog /tmp/t.vhd -e t >/dev/null && echo "ghdl synth OK"
yosys -V
cocotb-config --version          # with .venv active
docker run --rm raetro/quartus:21.1 quartus_sh --version
```

Possible problems:
- **Verilator vs. cocotb versions:** recent cocotb needs a recent Verilator (≈ 5.036+). If Debian's
  is older (Debian 13 ships 5.032), use Icarus for cocotb tests; Verilator is still fine for
  linting and the Layer 2 C++ testbench, which doesn't need cocotb.
- **Icarus `-V` noise:** `iverilog -V` prints "Unable to get version from ...ivlpp/ivl" lines when
  run without input files. That's harmless.
- **Docker permission denied** right after `usermod`: log out and back in (or run `newgrp docker`
  in the current shell).
- **GHDL without synthesis:** Debian 13's GHDL 5.0.1 (mcode) supports `--synth --out=verilog`
  (tested on 2026-12-12). If a different build lacks it, install the YosysHQ **oss-cad-suite**
  (https://github.com/YosysHQ/oss-cad-suite-build/releases): unpack it, then
  `source oss-cad-suite/environment`. It bundles a current Verilator, GHDL with synthesis, Yosys and
  GTKWave.

---

## 3. Proposed repository layout

Kept inside this repo so tests version together with the RTL:

```text
sim/
├── README.md
├── models/            # behavioural replacements for Intel IP (dcfifo, altsyncram, PLL)
├── glue/              # Layer 1: cocotb tests
│   ├── Makefile
│   ├── bridge_model.py
│   ├── ss_engine_model.py
│   ├── test_ss_buffer.py
│   └── test_ss_controller.py
├── system/            # Layer 2: GHDL + Verilator full-system sim
│   ├── Makefile
│   ├── tb_main.cpp
│   └── roms/          # freely redistributable test ROMs only
└── scripts/
    └── reverse_rbf.py # Linux replacement for build.ps1's reverse.exe
```

---

## 4. Development loop

1. Change Pocket glue in `target/pocket/` or `rtl/mister_top/` (not `rtl/upstream/`; see the roadmap §2.5).
2. Lint: `verilator --lint-only` on the changed SV modules.
3. Run Layer 1 cocotb tests; inspect failures in GTKWave.
4. Periodically run Layer 2 against a few ROMs.
5. Build with Quartus (Docker). Check fit/timing reports.
6. Test on the Pocket. Keep a known-good `.rev` around to tell hardware regressions apart.
7. Commit with the toolchain and test status noted.

## 5. Suggested order of work

1. Install tools; build the unmodified core with Docker Quartus; run it on the Pocket (baseline).
2. Build with `USE_SS = 1` (ports still tied off) to measure fit and timing.
3. Choose the snapshot buffer memory (PSRAM vs. SDRAM) and design the arbiter.
4. Layer 1: buffer adapter + cocotb tests.
5. Layer 1: rewrite `save_state_controller.sv` + cocotb tests.
6. Wire into `SNES.sv` / `core_top.sv`; build; test on hardware.
7. Layer 2 full-system sim for regression and for debugging divergences.
8. Enhancement-chip games (SA-1, GSU, CX4, DSPn).

---

## References

- Analogue developer docs: https://www.analogue.co/developer
- MiSTer SNES (upstream): https://github.com/MiSTer-devel/SNES_MiSTer
- Pocket NES core (Pocket save-state reference): https://github.com/agg23/openfpga-NES
- cocotb: https://www.cocotb.org/
- Verilator: https://verilator.org/
- GHDL: https://ghdl.github.io/ghdl/
- Icarus Verilog: https://steveicarus.github.io/iverilog/
- GTKWave: https://gtkwave.sourceforge.net/
- oss-cad-suite: https://github.com/YosysHQ/oss-cad-suite-build
- Project F Verilog intro: https://projectf.io/posts/verilog-introduction/
