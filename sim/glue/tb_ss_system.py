"""End-to-end tests of the Pocket save-state path, minus the real SDRAM
controller: APF host commands + bridge -> ss_controller -> upstream engine
-> ss_sdram_buffer -> SNI port model.

DUT: sim/glue/hdl/tb_ss_system_top.sv (START_TIMEOUT shortened for sim).
"""

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

from models.apf_bridge import ApfBridge
from models.snes_cpu_bus import SnesCpuBus
from models.sni_port import SniSdram
from models.ss_routine import do_load, do_save, make_payload

SYS_NS = 46.0
MEM_NS = 11.5
APF_NS = 13.5  # ~74.25 MHz
BLOB_ADDR = 0x4000_0000


async def setup(dut, gap=70, start_clocks=True, **sni_kwargs):
    if start_clocks:
        cocotb.start_soon(Clock(dut.clk, SYS_NS, unit="ns").start())
        cocotb.start_soon(Clock(dut.clk_mem, MEM_NS, unit="ns").start())
        cocotb.start_soon(Clock(dut.clk_74a, APF_NS, unit="ns").start())

    for name, value in {
        "allow": 1, "save_sd": 0, "slot": 0,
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
    host = ApfBridge(dut, gap=gap)

    dut.ss.ddr_req.value = 0
    dut.ss.ddr_do.value = 0
    dut.reset_n.value = 0
    for _ in range(8):
        await RisingEdge(dut.clk)
    dut.reset_n.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)

    sdram.start()
    return bus, sdram, host


async def save_via_host(dut, bus, host, payload):
    await host.command("save")
    await bus.idle(64)  # controller -> engine request crosses clocks
    await do_save(dut, bus, payload, trigger=False)
    assert await host.wait_result("save") == "ok"
    size = int(dut.savestate_size.value)
    return size, await host.read_bytes(BLOB_ADDR, size)


async def load_via_host(dut, bus, host, blob, length):
    await host.write_bytes(BLOB_ADDR, blob)
    await host.command("load")
    await bus.idle(128)  # engine reads and checks the header first
    data = await do_load(dut, bus, length, trigger=False)
    assert await host.wait_result("load") == "ok"
    return data


@cocotb.test()
async def test_save_read_write_load(dut):
    """Save -> host reads the blob -> buffer wiped -> host writes it back -> load."""
    bus, sdram, host = await setup(dut)
    payload = make_payload(512, seed=31)

    size, blob = await save_via_host(dut, bus, host, payload)
    assert size % 8 == 0 and size >= 8 + len(payload)
    assert blob == bytes(sdram.mem[:size]), "host read differs from buffer"
    assert blob[8:8 + len(payload)] == payload

    sdram.mem[:size] = bytes(size)  # something else used the buffer meanwhile
    data = await load_via_host(dut, bus, host, blob, len(payload))
    assert bytes(sdram.mem[:size]) == blob, "host write didn't restore the buffer"
    assert data == payload
    assert int(dut.host_overflow.value) == 0


@cocotb.test()
async def test_load_without_valid_blob_fails(dut):
    """A blob without the 'SNES' header makes the engine refuse; host gets err."""
    bus, sdram, host = await setup(dut)
    await host.write_bytes(BLOB_ADDR, bytes(64))
    await host.command("load")
    assert await host.wait_result("load") == "err"
    assert int(dut.ss_busy.value) == 0


@cocotb.test()
async def test_save_without_nmi_times_out(dut):
    """If the game never reaches NMI/IRQ the save ends in err (after a timeout)."""
    bus, sdram, host = await setup(dut)
    await host.command("save")
    assert await host.wait_result("save") == "err"


@cocotb.test()
async def test_not_allowed_refuses_immediately(dut):
    """Cartridge without save-state support (SS_AVAIL=0): err without busy."""
    bus, sdram, host = await setup(dut)
    dut.allow.value = 0
    await host.command("save")
    assert await host.wait_result("save", timeout_cycles=2_000) == "err"
    await host.command("load")
    assert await host.wait_result("load", timeout_cycles=2_000) == "err"
    assert sdram.accesses == [], "nothing may touch the buffer"
    dut.allow.value = 1


GAPS = [int(x) for x in os.environ.get("APF_GAPS", "70,40,30,20").split(",")]


@cocotb.test()
async def test_bridge_read_gap_margin(dut):
    """How closely may bridge reads follow each other? (clk_74a cycles)

    Informational sweep; asserts the nominal gap (70) works.
    """
    first = True
    results = {}
    payload = make_payload(256, seed=41)
    for gap in GAPS:
        bus, sdram, host = await setup(dut, gap=gap, start_clocks=first)
        first = False
        try:
            size, blob = await save_via_host(dut, bus, host, payload)
            result = "OK" if blob == bytes(sdram.mem[:size]) else "read mismatch"
        except (AssertionError, TimeoutError) as e:
            result = f"protocol ({e})"
        finally:
            sdram.stop()
        results[gap] = result
        dut._log.info(f"bridge read gap {gap:3} clk_74a -> {result}")
    assert results[GAPS[0]] == "OK"
