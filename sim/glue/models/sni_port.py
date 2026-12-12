"""Model of the SNI port of rtl/upstream/sdram.sv, plus the SDRAM behind it.

Behaviour taken from the controller source:
  * sni_rd_req / sni_wr_req are edge-triggered (rising edge starts an access).
  * In the cycle after the edge sni_ready drops to 0; it rises again when the
    access is done. For reads, sni_dout is valid from that cycle on.
  * SNI accesses only start while no channel 0/1 access is in flight, so ROM
    traffic delays them. `rom_busy` (a callable returning True while channel 0
    is busy) models that.
  * Writes: word ? din : {2{din[7:0]}}, byte lane selected by addr[0].
  * Reads: sni_dout = addr[0] && !word ? {buf[15:8], buf[15:8]} : buf.

Known controller quirk (`lost_ready`): when a ROM read (rd0 edge) arrives
while an SNI write on channel 1 is in progress, the shared sequencer restarts
and clears is_sni at st_num 3; the write still completes at st_num 7, but
sni_ready is only set if is_sni is still set, so it never rises. The data is
written; the acknowledgement is lost. Reads can vanish completely: a rd0 edge
in the st_num 3 cycle takes over the command slot, so the read's CAS is never
issued, and read/is_sni are cleared. `lost_ready` is the probability that an
access (read or write) is hit by this. On real hardware during a save it is close to certain
for some writes, because the CPU keeps fetching the routine through the ROM port.

Timing is approximate: `latency` clk_mem cycles from start to sni_ready,
roughly matching the controller's 4 (read) / 7 (write) state steps.
"""

import random

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge


class SniSdram:
    def __init__(self, dut, size=1 << 25, read_latency=5, write_latency=8,
                 rom_busy=None, jitter=0, seed=0, lost_ready=0.0):
        self.dut = dut
        self.mem = bytearray(size)
        self.read_latency = read_latency
        self.write_latency = write_latency
        self.rom_busy = rom_busy or (lambda: False)
        self.jitter = jitter
        self.lost_ready = lost_ready
        self.lost = 0  # writes whose acknowledgement was dropped
        self.rng = random.Random(seed)
        self.accesses = []  # (kind, byte address, word)
        self._task = None
        dut.sni_ready.value = 1
        dut.sni_dout.value = 0

    def start(self):
        self._task = cocotb.start_soon(self._run())
        return self._task

    def stop(self):
        if self._task is not None:
            self._task.cancel()
            self._task = None

    def read16(self, addr):
        addr &= ~1
        return self.mem[addr] | (self.mem[addr + 1] << 8)

    async def _run(self):
        dut = self.dut
        clk = dut.clk_mem
        old_rd = old_wr = 0
        while True:
            await RisingEdge(clk)
            await ReadOnly()
            rd = int(dut.sni_rd_req.value)
            wr = int(dut.sni_wr_req.value)
            rd_edge = rd and not old_rd
            wr_edge = wr and not old_wr
            old_rd, old_wr = rd, wr
            if not (rd_edge or wr_edge):
                continue

            addr = int(dut.sni_addr.value) & 0xFFFFFF  # channel bit 24 dropped
            word = int(dut.sni_word.value)
            din = int(dut.sni_din.value)

            await RisingEdge(clk)
            dut.sni_ready.value = 0

            # Wait for a gap in ROM traffic, then for the access itself
            while self.rom_busy():
                await RisingEdge(clk)
            latency = self.write_latency if wr_edge else self.read_latency
            latency += self.rng.randint(0, self.jitter) if self.jitter else 0
            for _ in range(latency):
                await RisingEdge(clk)

            if wr_edge:
                self.accesses.append(("w", addr, word))
                if word:
                    self.mem[addr & ~1] = din & 0xFF
                    self.mem[(addr & ~1) + 1] = (din >> 8) & 0xFF
                else:
                    self.mem[addr] = din & 0xFF
                if self.lost_ready and self.rng.random() < self.lost_ready:
                    # Write done, sni_ready stays low (see module docstring)
                    self.lost += 1
                    await ReadOnly()
                    old_rd = int(dut.sni_rd_req.value)
                    old_wr = int(dut.sni_wr_req.value)
                    continue
            else:
                if self.lost_ready and self.rng.random() < self.lost_ready:
                    # Read dropped, sni_ready stays low (see module docstring)
                    self.lost += 1
                    await ReadOnly()
                    old_rd = int(dut.sni_rd_req.value)
                    old_wr = int(dut.sni_wr_req.value)
                    continue
                self.accesses.append(("r", addr, word))
                buf = self.read16(addr)
                if addr & 1 and not word:
                    buf = ((buf >> 8) << 8) | (buf >> 8)
                dut.sni_dout.value = buf
            dut.sni_ready.value = 1
            # The controller samples the request edge again only after the
            # line was low; old_rd/old_wr are updated as the lines change.
            await ReadOnly()
            old_rd = int(dut.sni_rd_req.value)
            old_wr = int(dut.sni_wr_req.value)
