"""Checks target/pocket/ss_boot_rom.sv (generated) against the size and
SHA-256 recorded in its own header, by reading every word back in sim."""

import hashlib
import re
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

ROM_SV = Path(__file__).resolve().parents[2] / "target/pocket/ss_boot_rom.sv"


@cocotb.test()
async def test_contents_match_header(dut):
    header = ROM_SV.read_text()
    size = int(re.search(r"Size: (\d+) bytes", header).group(1))
    sha = re.search(r"SHA-256: ([0-9a-f]{64})", header).group(1)

    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    data = bytearray()
    for word in range((size + 1) // 2):
        dut.addr.value = word
        await RisingEdge(dut.clk)
        await ReadOnly()
        q = int(dut.q.value)
        data += bytes([q & 0xFF, q >> 8])
        await RisingEdge(dut.clk)
    data = bytes(data[:size])

    assert hashlib.sha256(data).hexdigest() == sha
    # jml Save_start ($8000), jml Load_start ($8004), rti ($8008)
    assert data[0] == 0x5C and data[4] == 0x5C and data[8] == 0x40
