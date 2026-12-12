"""cocotb tests for target/pocket/ss_sdram_buffer.sv.

DUT: sim/glue/hdl/tb_ss_buffer_top.sv = real upstream save-state engine +
SDRAM snapshot buffer. The 65816 side is SnesCpuBus; the SDRAM controller's
SNI port is SniSdram (a model, see models/sni_port.py).
"""

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge
from cocotb.utils import get_sim_time

from models.snes_cpu_bus import SnesCpuBus
from models.sni_port import SniSdram
from models.ss_routine import do_load, do_save, make_payload

SYS_NS = 46.0  # ~21.477 MHz
MEM_NS_RELATED = 11.5  # 4x clk_sys, as on the Pocket (85.9 MHz)
MEM_NS_UNRELATED = 11.9  # drifts against clk_sys to exercise the CDC


def rom_traffic(period=24, busy=8, mem_ns=MEM_NS_RELATED):
    """Channel 0 busy for `busy` of every `period` clk_mem cycles."""
    def is_busy():
        cycle = int(get_sim_time(unit="ns") / mem_ns)
        return cycle % period < busy
    return is_busy


async def setup(dut, mem_ns=MEM_NS_RELATED, start_clocks=True, **sni_kwargs):
    if start_clocks:
        cocotb.start_soon(Clock(dut.clk, SYS_NS, unit="ns").start())
        cocotb.start_soon(Clock(dut.clk_mem, mem_ns, unit="ns").start())

    for name, value in {
        "save": 0, "save_sd": 0, "load": 0, "slot": 0, "flush": 0,
        "ram_size": 0, "rom_type": 0,
        "romsel_n": 1, "rom_q": 0,
        "spc_di": 0, "ppu_di": 0, "bsram_di": 0, "dspn_di": 0, "gsu_di": 0, "cx4_di": 0,
        "cx4_ss_ok": 1,
        "sa1_active": 0, "sa1_a": 0, "sa1_di": 0, "sa1_rd_n": 1, "sa1_wr_n": 1,
        "sa1_sa1_romsel": 0, "sa1_sns_romsel": 0,
    }.items():
        getattr(dut, name).value = value

    bus = SnesCpuBus(dut)
    sdram = SniSdram(dut, **sni_kwargs)

    # Engine registers without reset power up as 0 on the FPGA
    dut.ss.ddr_req.value = 0
    dut.ss.ddr_do.value = 0
    dut.reset_n.value = 0
    for _ in range(8):
        await RisingEdge(dut.clk)
    dut.reset_n.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)

    sdram.start()
    return bus, sdram


@cocotb.test()
async def test_roundtrip(dut):
    """Save then load through the SDRAM buffer returns identical data."""
    bus, sdram = await setup(dut)
    payload = make_payload(1024, seed=11)
    await do_save(dut, bus, payload)

    assert bytes(sdram.mem[8:8 + len(payload)]) == payload, "snapshot in SDRAM differs"
    size_dwords = int.from_bytes(sdram.mem[4:8], "little")
    assert size_dwords == (8 + len(payload)) >> 2

    data = await do_load(dut, bus, len(payload))
    assert data == payload


@cocotb.test()
async def test_header_byte_enables(dut):
    """Without save_sd the header's counter dword (bytes 0..3) is left untouched."""
    bus, sdram = await setup(dut)
    sdram.mem[0:4] = b"\xAA\xBB\xCC\xDD"
    await do_save(dut, bus, make_payload(64))
    assert bytes(sdram.mem[0:4]) == b"\xAA\xBB\xCC\xDD"
    assert int.from_bytes(sdram.mem[4:8], "little") == (8 + 64) >> 2


@cocotb.test()
async def test_roundtrip_rom_traffic_unrelated_clock(dut):
    """ROM traffic delays SNI accesses; clk_mem drifts against clk_sys."""
    bus, sdram = await setup(
        dut, mem_ns=MEM_NS_UNRELATED,
        rom_busy=rom_traffic(mem_ns=MEM_NS_UNRELATED), jitter=6, seed=3)
    payload = make_payload(1024, seed=12)
    await do_save(dut, bus, payload)
    data = await do_load(dut, bus, len(payload))
    assert data == payload


@cocotb.test()
async def test_roundtrip_lost_sni_ready(dut):
    """Real sdram.sv drops sni_ready for writes hit by a ROM read (see
    models/sni_port.py). The buffer must recover and keep the data intact."""
    bus, sdram = await setup(dut, rom_busy=rom_traffic(), jitter=4, seed=5, lost_ready=0.1)
    payload = make_payload(1024, seed=13)
    await do_save(dut, bus, payload)
    assert sdram.lost > 0, "test didn't exercise the quirk"
    assert bytes(sdram.mem[8:8 + len(payload)]) == payload
    assert int.from_bytes(sdram.mem[4:8], "little") == (8 + len(payload)) >> 2
    data = await do_load(dut, bus, len(payload))
    assert data == payload
    assert int(dut.engine_idle.value) == 1, "buffer stuck after lost sni_ready"


@cocotb.test()
async def test_flush_after_host_write(dut):
    """After the host replaces the buffer contents, flush drops stale prefetch data."""
    bus, sdram = await setup(dut)
    first = make_payload(256, seed=21)
    await do_save(dut, bus, first)
    assert await do_load(dut, bus, len(first)) == first

    # Host writes a different snapshot directly into SDRAM, then flushes
    second = make_payload(256, seed=22)
    sdram.mem[8:8 + len(second)] = second
    dut.flush.value = 1
    await RisingEdge(dut.clk)
    dut.flush.value = 0
    assert await do_load(dut, bus, len(second)) == second


LATENCIES = [int(x) for x in os.environ.get("SNI_LATENCIES", "8,16,24,32,48").split(",")]


@cocotb.test()
async def test_sni_latency_margin(dut):
    """How slow may each 16-bit SNI access be (clk_mem cycles) with ROM traffic?

    Informational sweep; asserts that the controller's nominal timing (read 5,
    write 8) plus heavy ROM traffic works, and logs where it breaks.
    """
    first = True
    results = {}
    for lat in LATENCIES:
        bus, sdram = await setup(
            dut, start_clocks=first, read_latency=lat, write_latency=lat,
            rom_busy=rom_traffic(period=24, busy=12), seed=lat)
        first = False
        payload = make_payload(256, seed=lat)
        try:
            await do_save(dut, bus, payload)
            ok_save = bytes(sdram.mem[8:8 + len(payload)]) == payload
            data = await do_load(dut, bus, len(payload))
            result = "OK" if ok_save and data == payload else ("save" if not ok_save else "load")
        except (AssertionError, TimeoutError) as e:
            result = f"protocol ({e})"
        finally:
            sdram.stop()
        results[lat] = result
        dut._log.info(f"SNI latency {lat:3} clk_mem/access, ROM busy 50% -> {result}")
    assert results[LATENCIES[0]] == "OK"
