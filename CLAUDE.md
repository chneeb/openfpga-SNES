# CLAUDE.md

Analogue Pocket (openFPGA) port of the MiSTer SNES core. Fork of `agg23/openfpga-SNES`.

## Repository layout

| Path | Contents |
|---|---|
| `rtl/upstream/` | MiSTer SNES core (`main.v` top, mostly VHDL: `SNES.vhd`, `CPU.vhd`, `PPU.vhd`, `SMP.vhd`, `DSP.vhd`, `chip/*`). **Synced automatically; don't hand-edit** (see below). |
| `rtl/mister_top/SNES.sv` | `MAIN_SNES`: Pocket-side wrapper around upstream `main`. Ties off unused upstream ports, PSRAM for WRAM (`cram0`) and ARAM (`cram1`), `USE_*` feature parameters. |
| `target/pocket/` | Pocket glue: `core_top.sv` (APF top), `core_bridge_cmd.v` (host commands incl. `0x00A0`/`0x00A4` save states), `psram.sv`, `data_loader.sv`/`data_unloader.sv`, `save_state_controller.sv` (unused), PLLs, Signal Tap file `stp1.stp`. |
| `platform/pocket/` | Analogue-provided APF platform files. Treat as vendor code. |
| `projects/` | Quartus project (`snes_pocket.qpf/.qsf`), Quartus **21.1.1 Lite**, Cyclone V. |
| `generate.tcl` | Build entry point; argument selects the variant (`ntsc`, `pal`, `ntsc_spc`, `none`, `none_pal`) and sets `USE_*` parameters on `MAIN_SNES`. |
| `pkg/pocket/` | SD card package (core JSONs, platform, assets). Bitstreams go in `pkg/pocket/Cores/agg23.SNES/*.rev`. |
| `support/` | 65816 loader/test assembly, test data. |
| `.github/` | CI build (`workflows/build.yml`), upstream sync (`workflows/upstream.yml`, `copy.bara.sky`, `upstream_patches/`). |

## Upstream sync rules

- `rtl/upstream/**` is synced daily from `MiSTer-devel/SNES_MiSTer` by Copybara. Synced commits are
  prefixed `[UPSTREAM]`.
- Pocket-specific changes to upstream files must be **patches in `.github/upstream_patches/`**
  (registered in `copy.bara.sky`), or the next sync will undo them. Prefer putting changes in
  `rtl/mister_top/` or `target/pocket/` instead.
- When upstream adds ports to `main`, `rtl/mister_top/SNES.sv` must tie them off or connect them.

## Building

Quartus 21.1 via Docker (same as CI):

```bash
docker run --rm -v "$PWD":/build -w /build raetro/quartus:21.1 quartus_sh -t generate.tcl ntsc
```

Append `fast` (e.g. `generate.tcl ntsc_ss fast`) for a quicker local test build with lower fitter
effort; its timing results aren't comparable, so never use it for releases.

Output: `projects/output_files/snes_pocket.rbf`. The Pocket needs it bit-reversed (bit order within
each byte) as `pkg/pocket/Cores/agg23.SNES/snes_main.rev` (`snes_pal.rev`, `snes_spc.rev` for the
other variants). `build.ps1` does this with hardcoded Windows paths and isn't usable on Linux.

## Current work: save states ("Memories")

Goal: enable the already-merged upstream save-state engine on the Pocket.

- Plan and verified repo state: `analogue-pocket-snes-save-state-roadmap.md`
- Test harness and tooling: `analogue-pocket-snes-developer-recommendations.md`

Key facts:
- Engine: `rtl/upstream/savestates*.sv`. It's compiled only when `USE_SS = 1`, which is currently 0
  everywhere (`SNES.sv`, `generate.tcl`).
- Engine runs a 65816 routine on the emulated CPU; data goes over a 64-bit "DDR" port with a
  **toggle** handshake (`ddr_req != ddr_ack` = busy), 1 MiB per slot. The header is written to
  offset 0 **after** the data on save and read **first** on load, so the buffer must be random
  access, not a FIFO.
- `target/pocket/save_state_controller.sv` was written for a streaming interface and doesn't match
  the engine. It needs a rewrite.
- `core_top.sv` has `savestate_supported = 0`; `SNES.sv` ties the `SS_*` ports to 0.
- Status: save/restore of Memories works on hardware for NTSC and PAL (test core 0.4.4-ss6 in a
  separate `Cores/chneeb.SNES` folder: new loader, `snes_ss.rev`/`snes_pal_ss.rev`, 0.4.4 release
  bitstreams for chip games).
- `core.json` `cores[].filename` and `name`: at most 15 characters, or the Pocket reports the
  bitstream as unsupported.
- `loader.bin` is built from `support/loader.asm` by `support/build_loader.sh` (bass + Chip32
  arch, see the script header). Check routing with agg23/openfpga-chip32-sim.
- `core.json` needs `"sleep_supported": true`, or the Pocket refuses Memories without asking the core.
- `core_constraints.sdc`: clock groups match both PLLs (`mf_pllbase*`: NTSC `mf_pllbase_inst`, PAL
  `mf_pllbase_pal_inst`); SNES<->`sdram` use MiSTer's max delays (20/23 ns) on `ic|snes|...`.
  Remaining setup violations are real SNES<->`psram` (WRAM/ARAM) crossings: psram.sv samples its
  inputs every clk_mem cycle, so they need an RTL fix, not a constraint. Check the STA report for
  "Ignored filter" warnings after changing the SDC.
- Scope decision: save states only for chipless + DSP-1..4 games, in a **separate bitstream**
  (DSPn + `USE_SS`, no SA-1/GSU/CX4), chosen by the Chip32 loader. All chips + SS is ~113 % of the
  FPGA; DSPn + SS is ~69 % (synthesis estimates).
- Save-state RTL (all in `target/pocket/`, instantiated in `MAIN_SNES` when `USE_SS = 1`):
  `ss_controller.sv` (APF `0x00A0`/`0x00A4` + bridge at `0x4000_0000`), `ss_sdram_buffer.sv`
  (snapshot in SDRAM channel 1 = banks 2/3 via the controller's SNI port), `ss_async_fifo.sv`.
  Upstream `main.v` exports `SS_ENGINE_BUSY` via `.github/upstream_patches/main.v.patch`. When
  changing that patch, regenerate it from pristine upstream and check it reproduces `main.v`.
- `sdram.sv` SNI port: upstream lets channel 0 (ROM) requests cut an SNI access (dropped CAS,
  lost or false `sni_ready`, ACTIVE on an open bank). `.github/upstream_patches/sdram.sv.patch`
  makes ROM edges wait for the SNI command phase (≤4 clk_mem); no effect without SNI traffic.
  Regenerate it from pristine upstream like `main.v.patch`. Test: `sim/sdram/run.sh` (real
  `sdram.sv` + SDRAM model + buffer, Verilator).
- SDRAM refresh: sdram.sv only refreshes on a `rd0` edge that repeats the last address while `rfs1`
  is high. `rfs1` = `main.REFRESH` (SNES WRAM refresh window; the CPU is halted but the ROM maps keep
  pulsing ROM_OE_N with the same address), ~10 refreshes per scanline, as on MiSTer. With `rfs1 = 0`
  (agg23's port of the new controller, never released) the SDRAM is never refreshed and rarely read
  ROM data decays (broken graphics, confirmed on hardware). The sdram.sv patch only blocks SNI around
  each refresh (`rfs_guard`, tRFC), not for the whole window.
- With the `SS_*` ports tied to constants, Quartus prunes the whole engine; resource numbers are
  only meaningful with the real wiring.
- The engine's 65816 routine (`savestates.bin`, from upstream `src/savestates*.asm`) must be
  present in ROM space at `$FF:0000`. It isn't in this repo (Copybara only syncs `rtl/`).
- Timing (measured in `sim/glue`): load needs the buffer to answer within ~5 master clocks or use a
  sequential one-word prefetch; save needs write data latched on request.

## Simulation

See `sim/README.md`. Layer 1 tests: `make -C sim/glue` (needs `.venv` with cocotb + pytest; Icarus).
`sim/glue/models/` holds the reusable 65816-bus and snapshot-buffer models; new glue RTL should be
tested against them. Upstream files that Icarus rejects get sim-only patches in
`sim/glue/test_glue.py` (`ICARUS_PATCHES`), never edits to `rtl/upstream/`.

FPGA build in Docker must run as root (the image's Java is root-only). `generate.tcl` writes
`USE_*` settings into `projects/snes_pocket.qsf`; restore it with `git checkout` after building.

## Conventions

- Clocks: `clk_74a` (APF bridge), `clk_sys_21_48` (SNES system), `clk_mem_85_9` (PSRAM/SDRAM),
  `clk_video_5_37` (video). The unused `save_state_controller.sv` calls the SNES clock `clk_ppu_21_47`.
  Anything crossing between them needs synchronizers or dual-clock FIFOs (see `synch_3`, `dcfifo`).
- APF bridge is big-endian (`bridge_endian_little = 0`).
- Pocket glue is SystemVerilog, formatted in the style of the existing `target/pocket/*.sv` files
  (2-space indent).
- Don't commit commercial ROMs. Test ROMs in the repo must be freely redistributable.
