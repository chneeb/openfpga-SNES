"""Model of the Analogue Pocket host side: APF bridge reads/writes and the
save-state host commands as core_bridge_cmd.v presents them to the core.

Bridge reads are buffered (Analogue docs, "Bus communication"): the core
"has up until the next read strobe to drive bridge_rd_data". So the data for
read N is sampled when strobe N+1 happens (or after one more gap for the last
read). `gap` is the number of clk_74a cycles between strobes; the docs give
the bridge's throughput as "only a few megabytes per second", i.e. roughly 70+
cycles per 32-bit word.

Commands (core_bridge_cmd.v): for 0x00A0/0x00A4 with "start"/"load" set, the
bridge raises savestate_start/savestate_load and holds it until the core
acks, then keeps polling busy/ok/err.
"""

from cocotb.triggers import ReadOnly, RisingEdge


class ApfBridge:
    def __init__(self, dut, gap=70):
        self.dut = dut
        self.gap = gap
        dut.bridge_rd.value = 0
        dut.bridge_wr.value = 0
        dut.bridge_addr.value = 0
        dut.bridge_wr_data.value = 0
        dut.savestate_start.value = 0
        dut.savestate_load.value = 0

    async def cycles(self, n):
        for _ in range(n):
            await RisingEdge(self.dut.clk_74a)

    async def _sample(self):
        await ReadOnly()
        value = int(self.dut.bridge_rd_data.value)
        await RisingEdge(self.dut.clk_74a)
        return value

    async def read_words(self, addr, count):
        dut = self.dut
        words = []
        for i in range(count):
            if i:
                words.append(await self._sample())
            dut.bridge_addr.value = addr + 4 * i
            dut.bridge_rd.value = 1
            await self.cycles(2)
            dut.bridge_rd.value = 0
            await self.cycles(self.gap - 2)
        words.append(await self._sample())
        return words

    async def read_bytes(self, addr, length):
        words = await self.read_words(addr, (length + 3) // 4)
        return b"".join(w.to_bytes(4, "big") for w in words)[:length]

    async def write_bytes(self, addr, data):
        dut = self.dut
        data = data + b"\x00" * (-len(data) % 4)
        for i in range(0, len(data), 4):
            dut.bridge_addr.value = addr + i
            dut.bridge_wr_data.value = int.from_bytes(data[i:i + 4], "big")
            dut.bridge_wr.value = 1
            await self.cycles(1)
            dut.bridge_wr.value = 0
            await self.cycles(self.gap - 1)

    async def command(self, kind, timeout=10_000):
        """Raise savestate_start ('save') or savestate_load ('load') until acked."""
        line = getattr(self.dut, "savestate_start" if kind == "save" else "savestate_load")
        ack = getattr(self.dut, "savestate_start_ack" if kind == "save" else "savestate_load_ack")
        line.value = 1
        for _ in range(timeout):
            await RisingEdge(self.dut.clk_74a)
            if int(ack.value):
                break
        else:
            raise TimeoutError(f"{kind} command not acked")
        await self.cycles(8)
        line.value = 0

    async def wait_result(self, kind, timeout_cycles=2_000_000):
        """Poll busy/ok/err like the host does; returns 'ok' or 'err'."""
        prefix = "savestate_start" if kind == "save" else "savestate_load"
        busy = getattr(self.dut, f"{prefix}_busy")
        ok = getattr(self.dut, f"{prefix}_ok")
        err = getattr(self.dut, f"{prefix}_err")
        for _ in range(timeout_cycles // 16):
            await self.cycles(16)
            if not int(busy.value):
                if int(ok.value):
                    return "ok"
                if int(err.value):
                    return "err"
        raise TimeoutError(f"{kind} result never reported")
