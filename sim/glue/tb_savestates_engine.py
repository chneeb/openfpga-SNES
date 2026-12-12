"""cocotb tests for the upstream save-state engine (rtl/upstream/savestates.sv).

These pin down the engine's external-memory ("DDR") protocol and timing,
which the Pocket buffer adapter must satisfy. The 65816 routine is replaced
by SnesCpuBus, which reproduces its bus cycles; the buffer is SsDdrMemory.
"""

import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

from models.snes_cpu_bus import (
    ENTRY_LOAD,
    ENTRY_SAVE,
    SS_END,
    SSADDR,
    SSDATA,
    SnesCpuBus,
)
from models.ss_ddr_memory import SLOT_BYTES, SsDdrMemory

CLK_PERIOD_NS = 46  # ~21.477 MHz SNES master clock
MAGIC = b"SNES"


async def setup(dut, latency=1, prefetch=False, start_clock=True):
    """Reset the engine and attach fresh bus/memory models.

    Call with start_clock=True once per cocotb test. Call mem.stop() before
    calling setup() again within the same test, or two memory models will
    answer the same requests.
    """
    if start_clock:
        cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())

    for name, value in {
        "save": 0, "save_sd": 0, "load": 0, "slot": 0,
        "ram_size": 0, "rom_type": 0,
        "romsel_n": 1, "rom_q": 0,
        "spc_di": 0, "ppu_di": 0, "bsram_di": 0, "dspn_di": 0, "gsu_di": 0, "cx4_di": 0,
        "cx4_ss_ok": 1,
        "sa1_active": 0, "sa1_a": 0, "sa1_di": 0, "sa1_rd_n": 1, "sa1_wr_n": 1,
        "sa1_sa1_romsel": 0, "sa1_sns_romsel": 0,
    }.items():
        getattr(dut, name).value = value

    bus = SnesCpuBus(dut)
    mem = SsDdrMemory(dut, latency=latency, prefetch=prefetch)

    # Registers the engine never resets: on the FPGA they power up as 0,
    # in simulation they start as X. Deposit the power-up value.
    for name in ("ddr_req", "ddr_do"):
        getattr(dut, name).value = 0
    dut.reset_n.value = 0
    for _ in range(8):
        await RisingEdge(dut.clk)
    dut.reset_n.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)

    mem.start()
    return bus, mem


async def pulse(dut, name):
    getattr(dut, name).value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    getattr(dut, name).value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)


def make_payload(length, seed=1):
    rng = random.Random(seed)
    body = bytes(rng.randrange(256) for _ in range(length - 8))
    return MAGIC + b"\x00" * 4 + body  # magic + reserved, as savestates.asm writes


async def do_save(dut, bus, payload):
    await pulse(dut, "save")
    assert await bus.enter_routine() == ENTRY_SAVE
    assert int(dut.ss_busy.value) == 1, "ss_busy should rise on the NMI vector fetch"

    await bus.write(SSADDR, 0)
    for b in payload[:8]:  # header bytes are written by plain `sta SSDATA`
        await bus.write(SSDATA, b)
    await bus.dma_to_ssdata(payload[8:])  # bulk data by DMA, no polling
    await bus.write(SS_END, 0)
    for _ in range(2):
        await bus.idle(16)
        await bus.wait_not_busy()
    await bus.leave_routine()
    await bus.idle(4)
    assert int(dut.ss_busy.value) == 0


async def do_load(dut, bus, length) -> bytes:
    await pulse(dut, "load")
    await bus.idle(32)  # engine reads the header (READ_HEAD) on its own
    vector = await bus.enter_routine()
    if int(dut.ss_busy.value) == 0:
        return None
    assert vector == ENTRY_LOAD

    await bus.write(SSADDR, 0)  # reset address, preload first word
    await bus.wait_not_busy()
    data = await bus.dma_from_ssdata(length)
    await bus.leave_routine()
    await bus.idle(4)
    assert int(dut.ss_busy.value) == 0
    return data


def header(mem):
    word = mem.word(0)
    return word & 0xFFFF_FFFF, word >> 32  # (counter, size/4)


@cocotb.test()
async def test_save_stream_and_header(dut):
    """Save writes the stream from offset 8, then the header at offset 0 last."""
    bus, mem = await setup(dut, latency=2)
    payload = make_payload(256)
    await do_save(dut, bus, payload)

    assert mem.slot_bytes(0, 8 + len(payload))[8:] == payload
    last_addr, last_be = mem.writes[-1]
    assert last_addr == 0, "header must be the final write"
    assert last_be == 0xF0, "without save_sd only the size dword is written"
    counter, size_dwords = header(mem)
    assert size_dwords == (8 + len(payload)) >> 2
    assert counter == 0


@cocotb.test()
async def test_save_sd_writes_counter(dut):
    """With save_sd (SS_TOSD) the header's lower dword gets the save counter."""
    bus, mem = await setup(dut, latency=2)
    dut.save_sd.value = 1
    await do_save(dut, bus, make_payload(64))
    _, last_be = mem.writes[-1]
    assert last_be == 0xFF
    counter, _ = header(mem)
    assert counter >= 1


@cocotb.test()
async def test_load_requires_magic(dut):
    """Load is refused when offset 8 doesn't start with 'SNES'."""
    bus, mem = await setup(dut, latency=2)
    data = await do_load(dut, bus, 16)
    assert data is None, "engine must not take over the CPU without a valid header"
    assert mem.reads == [8], "engine reads the header word at offset 8 first"


@cocotb.test()
async def test_save_load_roundtrip(dut):
    """Bytes saved through SSDATA come back unchanged on load."""
    bus, mem = await setup(dut, latency=2)
    payload = make_payload(512, seed=7)
    await do_save(dut, bus, payload)
    data = await do_load(dut, bus, len(payload))
    assert data == payload


async def roundtrip_ok(dut, latency, prefetch, start_clock, length=128):
    bus, mem = await setup(dut, latency=latency, prefetch=prefetch, start_clock=start_clock)
    payload = make_payload(length, seed=latency)
    try:
        await do_save(dut, bus, payload)
        if mem.slot_bytes(0, 8 + length)[8:] != payload:
            return "save"
        data = await do_load(dut, bus, length)
    except (AssertionError, TimeoutError):
        return "protocol"
    finally:
        mem.stop()
    if data != payload:
        return "load"
    return None


LATENCIES = [int(x) for x in os.environ.get("SS_LATENCIES", "1,2,4,6,8,12,16,32,64").split(",")]


@cocotb.test()
async def test_latency_budget(dut):
    """Measure how much buffer latency the DMA-driven routine tolerates.

    Logs the first latency (in master clocks, ~46.6 ns each) at which save or
    load corrupts data, with and without a one-word read prefetch.

    Result at the time of writing (128-byte DMA transfers):
      * no prefetch: loads fail from 6 clk on (the next DMA read comes 8 clk
        after the engine requests the next word, minus pipeline delay)
      * with prefetch: loads OK up to at least 32 clk
      * saves fail at 64 clk (8 DMA bytes x 8 clk before ddr_do is reused)
    The prefetch model is idealized: a prefetched word is served in 1 clk.
    """
    results = {}
    first = True
    for prefetch in (False, True):
        for latency in LATENCIES:
            failure = await roundtrip_ok(dut, latency, prefetch, start_clock=first)
            first = False
            results[(prefetch, latency)] = failure
            dut._log.info(f"prefetch={prefetch!s:5} latency={latency:3} clk -> {failure or 'OK'}")

    assert results[(False, 2)] is None
    if (True, 32) in results:
        assert results[(True, 32)] is None, "one-word prefetch should hide 32 clk of read latency"
    worst_plain = [lat for lat in LATENCIES if results[(False, lat)]]
    worst_pref = [lat for lat in LATENCIES if results[(True, lat)]]
    dut._log.info(f"first failing latency without prefetch: {min(worst_plain) if worst_plain else 'none'}")
    dut._log.info(f"first failing latency with prefetch:    {min(worst_pref) if worst_pref else 'none'}")

