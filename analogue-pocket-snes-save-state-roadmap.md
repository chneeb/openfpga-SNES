# Analogue Pocket SNES Save-State Roadmap

Roadmap for adding save-state ("Memories") support to this Analogue Pocket SNES core.

> **Revision note (2026-12-12):** An earlier version of this document assumed save states had to be
> investigated, ported or designed from scratch. A review of the repository showed that the MiSTer
> save-state engine is **already merged** here and that part of the Pocket plumbing exists. The
> remaining work is mainly **Pocket integration**. This version reflects that.
> Updated the same day with simulation results from `sim/glue` (timing budget) and the
> `savestates.bin` ROM requirement.

---

## 1. Current state of the repository (verified)

### Already present

| What | Where | Notes |
|---|---|---|
| MiSTer save-state engine | `rtl/upstream/savestates.sv`, `savestates_map.sv`, `savestates_regs.sv`, `savestates_sa1.sv`, `savestate_ui.sv` | Synced from upstream in `6ee9fba` (2025-07-07, "[UPSTREAM] Add Save states"). CX4 support followed in `7b1b99d`. |
| Engine wired into the SNES | `rtl/upstream/main.v` (generate block at the `USE_SS == 1'b1` check) | Includes the APU/SMP/DSP, PPU, DSPn, GSU, CX4 and SA-1 save-state taps. |
| Pocket host commands `0x00A0` / `0x00A4` | `target/pocket/core_bridge_cmd.v:400,422` | Reports `savestate_supported`, `savestate_addr`, `savestate_size` / `savestate_maxloadsize` and busy/ok/err result codes; raises `savestate_start` / `savestate_load` until acked. |
| Save-state controller (leftover) | `target/pocket/save_state_controller.sv` | Listed in `target/pocket/core.qip` but **never instantiated**. Written for a different (streaming) interface; see §2. |

### Disabled or missing

| What | Where | State |
|---|---|---|
| Engine compiled into the build | `MAIN_SNES` parameter `USE_SS` (`rtl/mister_top/SNES.sv:158`), `generate.tcl` | `USE_SS = 0` everywhere, so the engine isn't synthesized. |
| Core save-state ports | `rtl/mister_top/SNES.sv:457-477` | `SS_SAVE/SS_LOAD/SS_TOSD/SS_SLOT/SS_DDR_DI/SS_DDR_ACK` tied to 0; outputs unconnected. |
| Pocket advertises support | `target/pocket/core_top.sv:414` | `savestate_supported = 0`; `savestate_addr/size/maxloadsize` undriven. |
| Snapshot buffer | none | Upstream expects external memory (MiSTer DDR3). Nothing on the Pocket provides it yet. |
| README | `README.md:9-13, 53-59` | Still says save states "will not be coming". This predates the 2025 upstream support. |

### How the upstream engine works

The upstream engine doesn't freeze the hardware and copy flip-flops. Instead:

1. On `save`/`load` it hijacks the CPU's **NMI/IRQ vectors** and runs a **65816 save/load routine** on
   the emulated CPU (`ss_rom_ovr`, `ss_do_ovr`).
2. The routine reads and writes machine state through memory-mapped registers at `$C0:6000-$6004`
   (data, address reset, ext-address, RAM size, ROM type). Extra select lines expose APU, DSP, PPU,
   BSRAM and enhancement-chip state (`aram_sel`, `dsp_regs_sel`, `smp_regs_sel`, `gsu_regs_sel`,
   `cx4_*`, `dspn_*`, ...).
3. Data goes to an external buffer through a 64-bit **"DDR" port**:
   - `ddr_addr[21:3] = {slot[1:0], byte_addr[19:3]}`: 4 slots × up to **1 MiB** each.
   - **Toggle handshake:** a request is outstanding while `ddr_req != ddr_ack`. The memory side must
     flip `ddr_ack` to match once the access is done (and return `ddr_di` for reads).
   - **Not sequential:** on save, the data is written from offset 8 upward, and the **header
     (size + counter) is written to offset 0 last** (`WRITE_CNTSIZE`). On load, the **header at
     offset 8 is read first** (`READ_HEAD`) before the data.

So the Pocket side must supply a **random-access buffer of at least 1 MiB** (one slot is enough for
the Pocket) that both the engine and the host bridge can access.

4. The 65816 routine itself isn't in the RTL. It's assembled from upstream `src/savestates*.asm`
   (bass assembler, output `savestates.bin`) and lives in **ROM space at `$FF:0000`**: during
   `ss_busy` the engine redirects ROM fetches there (`rom_addr = {8'hFF, ...}`). On MiSTer it's
   shipped as `boot1.rom` and downloaded into SDRAM (`ssbin_download`, ioctl index `0x40`). MiSTer
   only allows save states once it's loaded (`ss_allow = ss_avail & cart_ready & ssbin_ready`).
   Copybara only syncs upstream `rtl/`, so this repo has neither the source nor the binary.
5. **Timing:** the routine moves WRAM, VRAM, ARAM etc. by DMA (one byte per 8 master clocks) and
   doesn't poll the buffer's busy flag between words. Simulation of the real engine
   (`sim/glue`, `test_latency_budget`) shows:
   - **Load:** the buffer must return the next 64-bit word within ~5 master clocks (~230 ns), or
     provide a **sequential one-word prefetch** (as MiSTer's `ddram.sv` does). With prefetch,
     ≥ 32 clocks of latency are fine.
   - **Save:** each word must be acknowledged within 32–64 master clocks. The write data must be
     **latched in the cycle the request is seen**, because the next DMA byte starts overwriting
     `ddr_do`.

---

## 2. Remaining work

### 2.1 Enable the engine
- Set `USE_SS = 1` for the relevant builds (`generate.tcl` via `set_parameter -name USE_SS -entity MAIN_SNES '1`).
- **Risk: FPGA fit and timing.** The Pocket's Cyclone V is already well used by the SNES core and its
  enhancement chips. Check resource usage early with the `ntsc` build. If it doesn't fit, consider
  enabling save states only for variants without some chips.
- **Baseline (2026-12-12, unmodified `ntsc` build, Quartus 21.1.1, 5CEBA4F23C8):** build OK in
  34 min. Logic **17,740 / 18,480 ALMs (96 %)**, block RAM 257 / 308 blocks (83 %), DSP 24 / 66,
  pins 224 / 224. Timing analysis already reports **negative setup slack** before any change:
  21.48 MHz SNES clock worst slack −6.1 ns (TNS −1912 ns) and 85.9 MHz memory clock −2.9 ns
  (TNS −105 ns) in the slow 85 °C model. Per-clock Fmax (29.6 / 95.2 MHz) is above target, so the
  failing paths are likely crossings between the two related PLL clocks. With only ~740 ALMs
  free, `USE_SS = 1` may not fit without trimming something. Compare against these numbers.
- **`USE_SS = 1` fit checks (synthesis estimates, 2026-12-12).** The engine's ports were driven by a
  temporary fit probe (APF `savestate_start/load` + loopback buffer stub), because with the ports
  tied to 0 Quartus removes 227 engine registers and the numbers mean nothing.

  | Configuration | Est. ALMs | Of 18,480 | Registers |
  |---|---|---|---|
  | Baseline `ntsc` (CX4+GSU+SA-1+DSPn, no SS) | 17,627 | 95 % | 11,957 |
  | `ntsc` + SS (all chips) | 20,967 | **113 %: doesn't fit** | 12,809 |
  | DSPn + SS (no CX4/GSU/SA-1) | 12,797 | **69 %** | 9,507 |

  **Full build `ntsc_ss` (DSPn + SS, with the fit probe), 2026-12-12:** fits,
  **12,650 / 18,480 ALMs (68 %)**, 10,524 registers, 247 / 308 RAM blocks, 19 DSP blocks; 19 min.
  Timing (slow 85 °C model) compared with the baseline `ntsc`:

  | Clock | Baseline worst slack / TNS | `ntsc_ss` worst slack / TNS |
  |---|---|---|
  | 21.48 MHz SNES (`general[1]`) | −6.1 ns / −1912 ns | −3.4 ns / −652 ns |
  | 85.9 MHz memory (`general[0]`) | −2.9 ns / −105 ns | **−6.6 ns / −510 ns** |

  All failing paths cross between the two related PLL clocks. Into the memory clock, the top 400
  failing paths all run from the 65816 address logic (`P65C816` `AddrGen`/`MCode`) into the
  **ARAM PSRAM controller** (`psram:aram`). This is very likely new with `USE_SS`: the save-state
  routine reaches ARAM through the CPU bus (`aram_sel`, `SS_EXT_ADDR`), so the ARAM address/data
  mux now depends on CPU address decoding. Fix options: register the ARAM request in `clk_sys`
  before it reaches the PSRAM controller, or add a justified multicycle constraint. Into the SNES
  clock, the failing paths are PSRAM/SDRAM read data → SMP/SPC700, DSP and 65816, similar in kind to
  the baseline's violations.

  **Full build `ntsc_ss` with the real wiring (controller + SDRAM buffer + refresh), 2026-12-12:**
  13,153 ALMs (71 %), 249 RAM blocks. Setup: memory clock −7.2 ns / TNS −633 ns, SNES clock
  −3.8 ns / TNS −673 ns; hold clean. **None** of the failing paths touch the new save-state RTL
  (controller, buffer, FIFO, clk_74a side). They are all PSRAM/SDRAM ↔ SNES crossings between the two
  related PLL clocks: `psram:aram` data → SNES (319 paths), `sdram` → SNES (110), SNES → `psram`
  `latched_data_in`/`cram_data`/`state`, SNES → `sdram` address.

  **Existing SDC bug (all variants):** `target/pocket/core_constraints.sdc` declares multicycle paths
  for exactly these crossings, but on `ic|nes|sdram|*`, a leftover from the NES core. Quartus
  ignores them ("could not be matched"), so the shipped bitstreams are analysed with single-cycle
  crossings too. Fixing this needs the real hierarchy (`ic|snes|sdram|*`, `ic|snes|aram|*`,
  `ic|snes|wram|*`) **and** a check that each crossing really has a multicycle protocol; then the
  remaining violations show what is actually at risk. Done for the clock groups and `sdram` in 2.5f;
  the `psram` crossings remain.

  The `savestates` module itself is small (852 ALUTs, 397 registers in the DSPn + SS build). Most of
  the +3,340 ALMs in the all-chips build come from the save-state hooks spread across the PPU, SMP,
  DSP and the enhancement chips.

- **Decision (2026-12-12): save states only in a new bitstream for chipless and DSP-1..4 games**
  (e.g. *Super Mario Kart*, *Dungeon Master*). SA-1, GSU and CX4 games keep using the existing
  `main` bitstream without save states. Their in-game battery saves are unaffected. Implementation:
  - New bitstreams (`generate.tcl` variants `ntsc_ss` / `pal_ss`) built with `USE_DSPn = 1`, `USE_SS = 1`,
    `USE_CX4 = USE_GSU = USE_SA1 = 0`. Add it to `core.json` `cores`, `generate.tcl`, `build.ps1`,
    `sim/scripts/reverse_rbf.py` and the CI matrix.
  - Chip32 loader (`support/loader.asm`): route chipless and DSP games (upstream ROM type `$8x`, see
    `ROM_DSP`/`ROM_DSP_MASK` in `savestates.asm`) to the new bitstream. Everything else keeps the
    current routing.
  - Bitstreams without save states keep `savestate_supported = 0`.
  - PAL: the loader sends PAL games to `snes_pal.rev` before any other check, and an NTSC
    bitstream can't run them correctly (different master clock via `PAL_PLL`, PAL video timing).
    So PAL games get save states only through a matching `pal_ss` bitstream. `generate.tcl` has
    both `ntsc_ss` and `pal_ss` variants. The loader's PAL branch then has to choose between
    `pal` and `pal_ss` by chip type, the same way as for NTSC.

### 2.2 Provide `savestates.bin` at `$FF:0000`: done (simulation)
- Upstream's `releases/boot1.rom` (3,558 bytes, from `src/savestates*.asm` as of upstream
  `777ca96`, CX4 support) is embedded as block RAM: `target/pocket/ss_boot_rom.sv`, generated by
  `sim/scripts/gen_ss_boot_rom.py` (header records source and SHA-256; `tb_ss_boot_rom.py` checks
  the contents against it).
- `MAIN_SNES` muxes it into `ROM_Q` for `ROM_ADDR[23:12] == $FF0` in `USE_SS` builds, with the
  same odd-byte lane behaviour as `sdram.sv`. No supported cartridge is large enough to reach
  `$FF:0000` (16 MiB), so nothing is shadowed, and no SD-card file or SDRAM copy is needed.
- On upstream changes to `src/savestates*.asm`: fetch the new `boot1.rom`, rerun the generator.

### 2.3 Snapshot buffer and adapter (new RTL)
Write an adapter that implements the toggle `ddr_req/ddr_ack` protocol on top of Pocket memory.

| Option | Pros | Cons |
|---|---|---|
| PSRAM `cram0` (holds WRAM, 128 KiB used of 16 MiB) | Plenty of free space | Single-port controller (`target/pocket/psram.sv`) is busy with WRAM accesses **while the save routine runs**; needs an arbiter. |
| PSRAM `cram1` (holds ARAM, 64 KiB used) | Same as above | Same arbitration problem; ARAM access timing is sensitive. |
| SDRAM (holds ROM) | Large; upstream `sdram.sv` may have spare capacity | ROM fetch timing is critical; check if the controller has a spare port. |
| BRAM | Simplest | 1 MiB doesn't fit in the device's block RAM. |

Whatever memory is chosen, the adapter must meet the timing in §1 item 5: a sequential read
prefetch, write data latched on request, and write acknowledge well under 64 master clocks. This
matters most for PSRAM, which is shared with WRAM/ARAM and sits behind a clock-domain crossing.

**Decision (2026-12-12): SDRAM through the upstream controller's SNI port, channel 1 (banks 2/3).**
- `rtl/upstream/sdram.sv` has two channels plus an `sni_*` port. On MiSTer, channel 0 = ROM
  (banks 0/1) and channel 1 = WRAM (banks 2/3). The Pocket moved WRAM to PSRAM, so
  **channel 1 and banks 2/3 are unused** (`SNES.sv` ties port 1 and SNI to 0).
- Port 1 itself is unsuitable: its requests are edge-triggered in lock-step with the SNES bus, and
  any `rd1`/`wr1` edge restarts the controller's shared 8-step command sequence, which could
  disturb an in-flight ROM access. The SNI port was made for this: an access only starts while no
  channel 0/1 access is in flight (`can_start_sni`), and colliding ROM requests pre-empt it.
  `sni_addr[24] = 1` selects channel 1.
- This avoids PSRAM entirely: no arbitration with WRAM/ARAM, and no extra load on the PSRAM paths
  that already fail timing.
- Implemented in `target/pocket/ss_sdram_buffer.sv`: engine toggle handshake (clk_sys) → up to four
  16-bit SNI accesses per 64-bit word (clk_mem), write data latched on request, one-word sequential
  prefetch, `flush` input for after host writes, byte enables honoured.
- Tested in `sim/glue/tb_ss_buffer.py` with the **real engine** and a **model** of the SNI port
  (Python, written from the controller source): round trip, header byte enables, ROM traffic plus a
  drifting clk_mem, flush after host write. Margin: works with up to 24 clk_mem per 16-bit access
  under 50 % ROM traffic; nominal is ~5 (read) / ~8 (write). Disabling the prefetch makes the
  round-trip test fail, as it should.
- Not yet tested against the real `sdram.sv`: Icarus crashes on it (array of packed structs), and
  cocotb 2.x needs Verilator ≥ 5.036 (Debian 13 has 5.032). Options: oss-cad-suite Verilator, or
  the Layer 2 C++ simulation.

**Possible existing problem: SDRAM refresh.** The controller only issues auto-refresh when `rfs1`
is high. MiSTer drives it from `SNES_REFRESH`; the Pocket ties `rfs1` to 0 and leaves `main`'s
`REFRESH` output unconnected, so **the Pocket core never refreshes SDRAM**. ROM survives because
constant reads re-activate its rows, and DRAM retains data far longer than the worst-case 64 ms at
room temperature. A snapshot sitting in banks 2/3 has no such protection between the engine
writing it and the host reading it. Fix: connect `main.REFRESH` to `rfs1`, as MiSTer does. Check
ROM behaviour on hardware afterwards.

### 2.4 Save-state controller: done (simulation)
`target/pocket/ss_controller.sv` replaces the old `save_state_controller.sv` (deleted; it was written
for a streaming interface that doesn't match the engine).
- **Save (`0x00A0`):** ack → busy → pulse `SS_SAVE` → engine runs at the next NMI/IRQ → done when
  `SS_ENGINE_BUSY` has fallen and the buffer has been idle for 256 cycles (the header write comes
  after the routine's last data) → ok, `savestate_size` = header size rounded up to 8 bytes. The
  host then reads the blob from `0x4000_0000`.
- **Load (`0x00A4`):** host writes the blob to `0x4000_0000` first (as in the old controller and
  agg23's NES core; Analogue's docs don't state the order) → ack → busy → flush prefetch → pulse
  `SS_LOAD` → engine checks the `SNES` header → restores at the next NMI/IRQ → ok.
- **Errors:** cartridge without save-state support (`SS_AVAIL = 0`) or core in reset → immediate
  err. Engine doesn't start within ~0.47 s (invalid header, or the game never reaches NMI/IRQ) →
  err. Doesn't finish within ~1.9 s → err.
- **Bridge (from Analogue's docs):** reads are buffered; the core "has up until the next read
  strobe to drive `bridge_rd_data`". The buffer's host port prefetches the next 32-bit word.
  Simulation: OK down to 30 clk_74a between reads (≈ 10 MB/s; the docs say "a few MB/s").
  Writes go through an 8-entry dual-clock FIFO (`ss_async_fifo.sv`, no vendor IP).
- **Blob format:** the raw buffer bytes, big-endian on the bridge, so the file equals the buffer
  (header at offset 0, `SNES` at offset 8).
- Known upstream limitation: a request the engine can't serve (no NMI/IRQ) stays latched in the
  engine and may run later.

### 2.5 Wiring: done (pending hardware test)
- `MAIN_SNES` (`rtl/mister_top/SNES.sv`) instantiates controller + buffer when `USE_SS = 1`; the
  buffer uses the SDRAM controller's SNI port. With `USE_SS = 0` everything is tied off and
  `savestate_supported = 0`.
- `SDRAM rfs1` is driven from `main.REFRESH` in `USE_SS` builds only, so existing bitstreams
  are unchanged.
- `core_top.sv`: `savestate_supported` from `MAIN_SNES`, blob address `0x4000_0000`, max load size
  1 MiB, bridge read mux for `0x4xxxxxxx`.
- Upstream `main.v` gets one extra output, `SS_ENGINE_BUSY`. The change lives in
  `.github/upstream_patches/main.v.patch` (regenerated from pristine upstream and verified to
  reproduce the repo's `main.v`), so the daily sync keeps it.
- Loader (`support/loader.asm`): no chip (incl. S-RTC) or chip nibble `0x8`-`0xB` (DSP1-4,
  ST010/011) → core 3 `main_ss` (`snes_ss.rev`) / core 4 `PAL_SS` (`snes_pal_ss.rev`);
  everything else unchanged. `core.json`, `reverse_rbf.py` and the CI matrix know the new cores.
  `loader.bin` is assembled with `support/build_loader.sh` (see 2.5e).
  Chipless games lose nothing: the `_ss` builds only drop chips those games don't use (MSU-1 is
  off in every Pocket variant).
- Still open: the CPU → ARAM timing path.

### 2.5a Findings from the first hardware test (2026-12-12)
- **`core.json` `"sleep_supported"` must be `true`.** With `false` (as shipped) the Pocket shows
  "save states not supported" without ever asking the core; the NES core has it `true`. Sleep and
  Memories share the same save-state commands. Open question: the flag covers every bitstream of
  the core, so games routed to non-save-state bitstreams report `savestate_supported = 0` while
  the flag says yes. Check on hardware what the Pocket does then (Memories, sleep).
- **`sdram.sv` loses `sni_ready`** when a ROM read restarts the shared sequencer during an SNI
  write (it clears `is_sni` at `st_num` 3; the write completes but `sni_ready` is only set if
  `is_sni` is still set). During a save the CPU fetches the routine through the ROM port, so this
  is practically certain. `ss_sdram_buffer` re-issues a write after 32 `clk_mem` without
  `sni_ready`. The SNI model reproduces the quirk (`lost_ready`). A root-cause fix would be an
  upstream patch to `sdram.sv` (clear `is_sni` per channel), worth reporting upstream.
- Host writes now go before engine requests (the blob must be in SDRAM before the engine reads
  its header), the write FIFO has 32 entries, and a load after a FIFO overflow reports `err`.

### 2.5b Second hardware round (2026-12-12): `sdram.sv` SNI is not safe during gameplay
- Memories were offered and a save produced a `.sta`, but restore failed. The `.sta` (Pocket
  container: 596-byte header with author/core/version/ROM name, then our blob, then an `API`
  screenshot) showed a correct header, then `SNSN` instead of `SNES`, then one word repeated
  ~66,000 times: the buffer hung on a lost SNI read.
- `sim/sdram/` (real `sdram.sv` + SDRAM model + buffer, CPU-like ROM traffic) reproduced it:
  846 data errors, 2,383 "ACTIVE on open bank" violations. Cause: a ROM `rd0` edge restarts the
  shared sequencer during an SNI access: a dropped SNI read CAS (no `sni_ready`), a dropped SNI
  write CAS **with** `sni_ready` (silent data loss), and bank 2 left open.
- Fix: `.github/upstream_patches/sdram.sv.patch`: channel 0 edges wait while an SNI access is in
  its command phase (≤4 clk_mem, ~45 ns later ROM data), SNI never starts together with a channel 0
  edge. Result: 0 data errors, 0 protocol violations, all ROM reads in time (also at 95 % ROM
  traffic, twice the bridge rate, 64 KiB). Builds without SNI traffic are unaffected.
- `rfs1` back to 0: superseded in 2.5d (that analysis was wrong; rfs1 = 0 means no refresh at all).
- The buffer's SNI watchdog stays as a safety net (0 re-issues with the fix).
- Worth reporting upstream (MiSTer SNES `sdram.sv`).

### 2.5c Third hardware round (2026-12-12): save states work
- Test core `chneeb.SNES` 0.4.4-ss3 (`ntsc_ss` as `snes_main.rev`, `pal_ss` as `snes_pal.rev`,
  `sleep_supported: true`): saving and restoring Memories works for NTSC and PAL games.
- `pal_ss` build: 13,192 ALMs (71 %). Its timing report is misleading: `core_constraints.sdc`
  only puts the NTSC PLL (`mf_pllbase_inst`) into the asynchronous clock groups, so for the PAL PLL
  (`mf_pllbase_pal_inst`) every clk_74a <-> PLL crossing is analysed as synchronous (-18 ns,
  TNS -70,839 ns) and the fitter needs 55 min. Within each clock all paths meet timing; memory <->
  SNES clock crossings are -4.2 / -8.3 ns. Same constraint bug in the original PAL builds.

Still open: SNES<->psram timing (RTL, see 2.5f), sleep/wake on hardware, behaviour of `sleep_supported` with the non-SS bitstreams,
more games (DSP, HiROM, SRAM), reporting the `sdram.sv` SNI issue upstream.

### 2.5d SDRAM refresh (2026-12-13)
- Symptom: in Super Star Wars (PAL) the stage 1 explosion was blocky and the stage 2 afterburners
  broken. Cause: with `rfs1 = 0` sdram.sv never issues AUTO REFRESH, so rarely read ROM rows decay.
  Not a save-state bug; it affects every build of the new controller with `rfs1 = 0` (agg23's
  unreleased port too; 0.4.4 still had the old controller, which refreshed when idle).
- Earlier analysis was wrong: during REFRESH the CPU is halted, but `DSP_LHRomMap` (and the other
  maps) pulse ROM_OE_N at every SYSCLKR/SYSCLKF with an unchanged address, and those edges are what
  sdram.sv turns into refreshes. The layer 1b testbench didn't model those pulses.
- Fix: `rfs1 = RESET_N ? main.REFRESH : RFSH` (as MiSTer). The sdram.sv patch no longer blocks SNI
  for the whole rfs1 window (~160 clk_mem per scanline, which broke host reads: 34 errors), only
  during each refresh plus tRFC (`rfs_guard`, 10 cycles).
- Testbench: ROM_OE pulses as in the ROM maps (also during REFRESH), model counts refreshes and
  tRFC violations. Without rfs1: 0 refreshes. With the fix: ~10 refreshes per scanline (~10,000
  per 64 ms), 0 data, protocol, ROM and tRFC errors (seeds 1/2/11, and the 95 % ROM / gap 40 /
  64 KiB stress run).
- Hardware (test core 0.4.4-ss4): effects correct in new games. A save state made with an older
  build still showed the broken afterburners until the game reloaded its graphics (lost life):
  states store VRAM, so graphics that were already corrupted when saved come back. Delete
  Memories made with ss1..ss3.

### 2.5e Loader assembled (2026-12-13)
- Assembler: bass `devel` (ARM9/bass, 828ad2c; GCC 13+ needs `#include <stdexcept>` in
  `nall/arithmetic/natural.hpp`) + `architectures/chip32.vm.arch` from open-fpga/bass-chip32
  (9e4a919). Checks: Analogue's `chip32_test.asm` gives their `chip32_test.bin`; the pre-ec54f51
  `loader.asm` gives the 0.4.4 `loader.bin` byte for byte. Script: `support/build_loader.sh`.
- Chip32 simulator (agg23/openfpga-chip32-sim, `cargo build --release`, `chip32-sim-cli --bin
  loader.bin --data-json <slot json> --json`): NTSC chipless/DSP ROMs → core 3, PAL → core 4;
  headers patched to Super FX, SA-1, CX4 → 0/2, S-DD1, SPC7110 → 1; ST010 → 3/4; chip value sent
  to the core is unchanged.
- `core.json` `filename` is limited to **15 characters**: `snes_main_ss.rev` (16) made the Pocket
  report the bitstream as unsupported. Renamed to `snes_ss.rev` (CI matrix entry `ss`).
- Hardware (test core 0.4.4-ss6: new loader, `snes_ss.rev`/`snes_pal_ss.rev` with the refresh fix,
  0.4.4 release bitstreams for the rest): F-Zero (NTSC) and Super Star Wars (PAL) load and save.

### 2.5f Timing constraints (2026-12-13)
- `core_constraints.sdc` named only the NTSC PLL in the clock groups, so in PAL builds every
  clk_74a <-> PLL crossing was analysed as synchronous (-18 ns, 55 min fitter). The SDRAM multicycles
  (`ic|nes|sdram|*`), `ic|nes|mapper_flags*` and an audio PLL group matched nothing (NES template).
- New: clock groups on `ic|mp1|mf_pllbase*|...` (both PLLs); SNES <-> `sdram` max delays 20/23 ns
  as in MiSTer's `SNES.sdc`, on `ic|snes|main|*` / `ic|snes|sdram|*`; dead lines removed. No
  "Ignored filter" warnings.
- STA on the existing fits (slow 85C setup): PAL clk_74a -15.1 -> +1.9 ns, SNES clock -18.1 ->
  -3.1 ns, memory clock -8.3 -> -7.6 ns; NTSC unchanged apart from sdram paths (-5.8 / -3.7 ns).
- Full `pal_ss` build with the new SDC: 24 min (was 55), 13,262 ALMs (72 %), setup memory clock
  -6.4 ns, SNES clock -3.3 ns, clk_74a +2.9 ns, hold clean, no ignored constraints.
- Left: SNES <-> `psram` (WRAM/ARAM) crossings (NTSC: 418 endpoints psram data_out -> SMP/CPU/DSP,
  worst -3.7 ns; 230 SNES -> psram latched_data_in/cram_data, worst -5.8 ns, mostly the save-state
  ARAM path). The released 0.4.4 all-chips build fails the same class (SNES clock -6.1 ns). psram.sv latches `write_en`/`read_en`/`data_in`
  in any clk_mem cycle, so there's no multicycle to declare; fixing it needs RTL (e.g. sample one
  clk_mem cycle after the request). Fast-corner hold -0.001/-0.037 ns on clk_mem is unchanged from
  the old SDC.

### 2.6 Keep upstream syncs working
`rtl/upstream/` is synced daily from `MiSTer-devel/SNES_MiSTer` by Copybara
(`.github/copy.bara.sky`, `.github/workflows/upstream.yml`). **Don't edit upstream files directly.**
If an upstream file must change, add or extend a patch in `.github/upstream_patches/`. Keep Pocket
glue in `target/pocket/` and `rtl/mister_top/`.

### 2.7 Documentation
- Update the README save-state section once it works on hardware.

---

## 3. Milestones

| # | Milestone | Verified by |
|---|---|---|
| M0 | Baseline: unmodified core builds with Quartus 21.1 (Docker) and runs on the Pocket | Hardware |
| M1 | `USE_SS = 1` build fits and meets timing | Quartus report |
| M1b ✅ | `savestates.bin` is available at `$FF:0000` on the Pocket (embedded ROM) | Hardware |
| M2 ✅ | `ss_sdram_buffer` meets the engine protocol and timing | `sim/glue/tb_ss_buffer.py` |
| M3 ✅ | `ss_controller` handles `0xA0`/`0xA4` + bridge read/write | `sim/glue/tb_ss_system.py` |
| M4 | Full-system sim: save, run, load reproduces the same WRAM/VRAM/ARAM and frame hashes | Layer 2 sim (Verilator) |
| M5 ✅ | Save/load works on the Pocket, NTSC and PAL (test core `0.4.4-ss3`, 2026-12-12) | Hardware |
| M6 | Enhancement chips: SA-1, GSU (Super FX), CX4, DSPn | Hardware + Layer 2 |
| M7 | README updated; release | — |

Test cases for M5/M6 on hardware:

| Test | Expected |
|---|---|
| Save, play 10 s, load | Returns to the saved point |
| Save while music plays | Audio resumes cleanly |
| Save during a screen transition / mode change | No lasting graphical corruption |
| Save with battery SRAM in use | Cartridge save data intact |
| Repeated save/load cycles | No progressive corruption |
| Load a state after power cycle | Works (data comes from the Pocket's storage) |

Upstream has no S-DD1, SPC7110 or BSX save-state taps visible in `savestates.sv` inputs, and those
chips are disabled in the Pocket builds (`generate.tcl`). They're out of scope.

---

## 4. Estimate

Because the engine already exists, this is an **integration project**. The main uncertainties are:

1. Whether `USE_SS = 1` fits on the FPGA alongside the enhancement chips.
2. How hard memory arbitration for the snapshot buffer turns out to be.

Rough part-time estimate: a few weeks to reach M5 if fit and arbitration go smoothly. Longer if the
design has to be trimmed to fit.

---

## 5. Background reading

- Analogue openFPGA developer docs (bridge, host commands, Memories): https://www.analogue.co/developer
- Upstream MiSTer SNES core: https://github.com/MiSTer-devel/SNES_MiSTer
- Pocket NES core (another Pocket core with save states, useful for comparing the APF side): https://github.com/agg23/openfpga-NES
- Verilog intro for software developers: https://projectf.io/posts/verilog-introduction/

See `analogue-pocket-snes-developer-recommendations.md` for the test harness and tooling.
