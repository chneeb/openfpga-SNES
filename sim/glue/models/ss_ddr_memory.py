"""Model of the external snapshot buffer behind savestates.sv's "DDR" port.

Protocol (rtl/upstream/savestates.sv):
  * A request is outstanding while ddr_req != ddr_ack (toggle handshake).
  * ddr_addr[21:3] is a 64-bit word index: {slot[1:0], byte_addr[19:3]}.
  * Writes carry ddr_do with byte enables ddr_be; reads return ddr_di.
  * The engine keeps modifying ddr_do after issuing a write (the next DMA
    byte clears ddr_do[63:8]), so the memory must latch the data in the
    cycle it sees the request, like MiSTer's ddram.sv does.

This is the behaviour the Pocket buffer adapter has to implement. `latency`
is the number of clk cycles between seeing a request and toggling ack.
"""

import cocotb
from cocotb.triggers import RisingEdge, ReadOnly

SLOT_BYTES = 1 << 20  # 1 MiB per slot
NUM_SLOTS = 4


class SsDdrMemory:
    def __init__(self, dut, latency: int = 1, prefetch: bool = False):
        self.dut = dut
        self.latency = max(1, latency)
        self.prefetch = prefetch
        self.mem = bytearray(SLOT_BYTES * NUM_SLOTS)
        self.reads = []   # byte addresses, in order
        self.writes = []  # (byte address, byte enable mask), in order
        self._prefetched = None  # word index held in the prefetch buffer
        self._task = None
        dut.ddr_di.value = 0
        dut.ddr_ack.value = 0

    def start(self):
        self._task = cocotb.start_soon(self._run())
        return self._task

    def stop(self):
        if self._task is not None:
            self._task.cancel()
            self._task = None

    def word(self, byte_addr: int) -> int:
        return int.from_bytes(self.mem[byte_addr:byte_addr + 8], "little")

    def load_slot(self, slot: int, data: bytes):
        base = slot * SLOT_BYTES
        self.mem[base:base + len(data)] = data

    def slot_bytes(self, slot: int, length: int) -> bytes:
        base = slot * SLOT_BYTES
        return bytes(self.mem[base:base + length])

    async def _run(self):
        dut = self.dut
        clk = dut.clk
        while True:
            await RisingEdge(clk)
            await ReadOnly()
            req = int(dut.ddr_req.value)
            ack = int(dut.ddr_ack.value)
            if req == ack:
                continue

            # Latch everything in the cycle the request is seen.
            word_idx = int(dut.ddr_addr.value)
            byte_addr = word_idx * 8
            we = int(dut.ddr_we.value)
            be = int(dut.ddr_be.value)
            data = int(dut.ddr_do.value)

            latency = self.latency
            if not we and self.prefetch and self._prefetched == word_idx:
                latency = 1  # served from the prefetch buffer

            for _ in range(latency - 1):
                await RisingEdge(clk)
            await RisingEdge(clk)

            if we:
                self.writes.append((byte_addr, be))
                for i in range(8):
                    if be & (1 << i):
                        self.mem[byte_addr + i] = (data >> (8 * i)) & 0xFF
                self._prefetched = None
            else:
                self.reads.append(byte_addr)
                dut.ddr_di.value = self.word(byte_addr)
                self._prefetched = word_idx + 1
            dut.ddr_ack.value = req
