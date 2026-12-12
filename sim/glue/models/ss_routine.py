"""The save/load routine's sequence of bus operations, shared by the tests.

Mirrors upstream src/savestates.asm at the bus level: enter via the NMI
vector, reset the data address, stream data through SSDATA (header bytes by
CPU writes, bulk by DMA), end with SS_END (save) and leave via `rti`.
"""

import random

from cocotb.triggers import RisingEdge

from models.snes_cpu_bus import ENTRY_LOAD, ENTRY_SAVE, SS_END, SSADDR, SSDATA

MAGIC = b"SNES"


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


async def do_save(dut, bus, payload, trigger=True):
    """Run the save routine. trigger=False when something else (the
    controller) already requested the save from the engine."""
    if trigger:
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


async def do_load(dut, bus, length, trigger=True) -> bytes:
    if trigger:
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


