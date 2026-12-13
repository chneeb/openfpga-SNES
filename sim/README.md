# Simulation and build helpers

Test harness for the Pocket save-state work. Background and plan:
`../analogue-pocket-snes-save-state-roadmap.md` and
`../analogue-pocket-snes-developer-recommendations.md`.

| Folder | What | Status |
|---|---|---|
| `glue/` | Layer 1: cocotb + Icarus tests for save-state RTL | Engine protocol/timing; SDRAM snapshot buffer |
| `sdram/` | Layer 1b: `ss_sdram_buffer` + the **real** `sdram.sv` + SDRAM model, Verilator | ROM traffic, protocol checks, save/read-back/write/load |
| `system/` | Layer 2: GHDL → Verilator full-system sim | Not started |
| `models/` | Behavioural models of Intel IP (dcfifo, altsyncram) | Not started |
| `scripts/` | Build helpers | `reverse_rbf.py` |

## What runs where

| Task | Where | Command (from repo root) |
|---|---|---|
| Layer 1 tests | Host, `.venv` | `make -C sim/glue` |
| Layer 1b (real SDRAM) | Host | `sim/sdram/run.sh` (`-GSEED=n`, `-GROM_PCT=95`, `-GHOST_GAP=40`, `-GN_WORDS=8192`, `-GRFS1=0` = no refresh) |
| Waveforms | Host | `make -C sim/glue waves`, then `gtkwave sim/glue/sim_build/<dut>/<dut>.fst` |
| Lint RTL | Host | `verilator --lint-only -Wall <files>` |
| VHDL → Verilog (Layer 2) | Host | `ghdl --synth --std=08 --out=verilog ...` |
| FPGA build | Docker (Quartus 21.1) | see below |
| `.rbf` → `.rev` | Host | `sim/scripts/reverse_rbf.py --variant ntsc` |

One-time setup on the host:

```bash
python3 -m venv .venv
.venv/bin/pip install cocotb pytest
```

FPGA build. Quartus must run as root inside the image: its bundled Java is only executable by root,
and Signal Tap IP generation needs it. Hand file ownership back afterwards:

```bash
docker run --rm -v "$PWD":/build -w /build raetro/quartus:21.1 \
  sh -c "quartus_sh -t generate.tcl ntsc; rc=\$?; chown -R $(id -u):$(id -g) /build; exit \$rc"
sim/scripts/reverse_rbf.py --variant ntsc
git checkout projects/snes_pocket.qsf   # generate.tcl saves its USE_* settings into the .qsf
```

## Layer 1: `glue/`

- `test_glue.py`: pytest entry points. Each function builds one DUT with Icarus and runs a
  cocotb test module against it.
- `tb_savestates_engine.py`: tests the **real upstream engine** (`rtl/upstream/savestates.sv`).
- `models/snes_cpu_bus.py`: replays the 65816 bus cycles of upstream `src/savestates.asm`
  (CPU reads/writes, NMI vector fetch, `rti`, DMA to/from `SSDATA` at 8 master clocks per byte).
  It doesn't execute 65816 code.
- `tb_ss_buffer.py` + `hdl/tb_ss_buffer_top.sv`: real engine + `target/pocket/ss_sdram_buffer.sv`
  against `models/sni_port.py`.
- `tb_ss_system.py` + `hdl/tb_ss_system_top.sv`: end to end. APF commands and bridge
  (`models/apf_bridge.py`) → `ss_controller.sv` → engine → `ss_sdram_buffer.sv` → SNI model.
- `models/ss_routine.py`: the routine's save/load bus sequence (`do_save`, `do_load`), shared.
- `models/sni_port.py`: the SDRAM controller's SNI port, written from `rtl/upstream/sdram.sv`. It's
  a model; the real controller doesn't run under Icarus (crash on arrays of packed structs), and
  cocotb 2.x needs Verilator ≥ 5.036.
- `models/ss_ddr_memory.py`: the snapshot buffer behind the engine's "DDR" port (toggle handshake,
  data latched when the request is seen, configurable latency, optional one-word prefetch). This is
  the behaviour the Pocket buffer adapter must reproduce.

Sim-only fixes (applied to copies in `sim_build/`, real sources untouched):
- `savestates.sv` declares `output [23:0] rom_addr` and assigns it in `always @(*)`. Icarus rejects
  that, so the copy gets `output reg`.
- `ddr_req` / `ddr_do` aren't reset in the RTL. They rely on FPGA power-up values, so the testbench
  deposits 0.

### Measured timing budget (`test_latency_budget`)

Latency = master clocks (~46.6 ns) from the engine's request to `ddr_ack`:

| Buffer behaviour | Save | Load |
|---|---|---|
| No prefetch | OK ≤ 32 clk, fails at 64 | **fails from 6 clk** |
| One-word prefetch | OK ≤ 32 clk, fails at 64 | OK ≤ 32 clk |

So the Pocket buffer adapter needs a **sequential read prefetch** (like MiSTer's `ddram.sv`
next-word cache) unless it can answer within ~5 master clocks. It must also **latch write data in
the request cycle**.
