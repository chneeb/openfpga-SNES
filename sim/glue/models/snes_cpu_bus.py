"""Minimal model of the 65816 A-bus / B-bus as seen by savestates.sv.

It doesn't execute 65816 code. It reproduces the bus cycles that
the save/load routine (upstream src/savestates.asm) generates:

  * CPU read/write cycles: address on `ca`, cpurd_n/cpuwr_n low, one
    sysclkf_ce pulse near the end of the cycle (where the engine latches
    write data), then the strobe is released.
  * General-purpose DMA between a B-bus port and the fixed A-bus address
    SSDATA ($C0:6000): 8 master clocks per byte, no busy polling, as in the
    routine's SetupDMA(... DMA_FIXED_A ..., SSDATA, ...) transfers.

One clk is one SNES master clock (~21.477 MHz).
"""

from cocotb.triggers import RisingEdge, ReadOnly

SSDATA = 0xC06000
SSADDR = 0xC06001
SS_EXT_ADDR = 0xC06002
SS_BSRAMSIZE = 0xC06003
SS_ROMTYPE = 0xC06004
SS_END = 0xC0600E
SS_STATUS = 0xC0600F
STATUS_SAVE = 0x01
STATUS_BUSY = 0x02

NMI_VECTOR = 0x00FFEA
RETURN_RTI = 0x008008  # `rti` at $8008 in savestates.bin
ENTRY_SAVE = 0x8000
ENTRY_LOAD = 0x8004

CPU_CYCLE_CLKS = 8
DMA_CYCLE_CLKS = 8


class SnesCpuBus:
    def __init__(self, dut):
        self.dut = dut
        dut.ca.value = 0
        dut.cpurd_n.value = 1
        dut.cpuwr_n.value = 1
        dut.di.value = 0
        dut.pa.value = 0xFF
        dut.pard_n.value = 1
        dut.pawr_n.value = 1
        dut.sysclkf_ce.value = 0
        dut.sysclkr_ce.value = 0

    async def _cycle(self, clks: int, setup, sample=None):
        """Run one bus cycle of `clks` master clocks.

        `setup` drives the strobes low; sysclkf_ce pulses in the last clk;
        `sample` (optional) reads the bus right before the strobes rise.
        """
        dut = self.dut
        clk = dut.clk
        dut.sysclkr_ce.value = 1
        await RisingEdge(clk)
        dut.sysclkr_ce.value = 0
        setup()
        for _ in range(clks - 3):
            await RisingEdge(clk)
        dut.sysclkf_ce.value = 1
        await RisingEdge(clk)
        dut.sysclkf_ce.value = 0
        value = None
        if sample is not None:
            await ReadOnly()
            value = sample()
            await RisingEdge(clk)
        else:
            await RisingEdge(clk)
        dut.cpurd_n.value = 1
        dut.cpuwr_n.value = 1
        dut.pard_n.value = 1
        dut.pawr_n.value = 1
        dut.pa.value = 0xFF
        return value

    async def read(self, addr: int) -> int:
        def setup():
            self.dut.ca.value = addr
            self.dut.cpurd_n.value = 0

        return await self._cycle(CPU_CYCLE_CLKS, setup, lambda: int(self.dut.ss_do.value))

    async def write(self, addr: int, data: int):
        def setup():
            self.dut.ca.value = addr
            self.dut.di.value = data & 0xFF
            self.dut.cpuwr_n.value = 0

        await self._cycle(CPU_CYCLE_CLKS, setup)

    async def idle(self, clks: int):
        for _ in range(clks):
            await RisingEdge(self.dut.clk)

    async def wait_not_busy(self, max_polls: int = 10_000):
        for _ in range(max_polls):
            if not (await self.read(SS_STATUS)) & STATUS_BUSY:
                return
        raise TimeoutError("SS_STATUS busy never cleared")

    async def dma_to_ssdata(self, data: bytes, b_port: int = 0x80):
        """DMA B-bus -> SSDATA (save direction): one byte per 8 clks."""
        for byte in data:
            def setup(byte=byte):
                self.dut.ca.value = SSDATA
                self.dut.pa.value = b_port
                self.dut.pard_n.value = 0
                self.dut.cpuwr_n.value = 0
                self.dut.di.value = byte

            await self._cycle(DMA_CYCLE_CLKS, setup)

    async def dma_from_ssdata(self, length: int, b_port: int = 0x80) -> bytes:
        """DMA SSDATA -> B-bus (load direction): one byte per 8 clks."""
        out = bytearray()
        for _ in range(length):
            def setup():
                self.dut.ca.value = SSDATA
                self.dut.pa.value = b_port
                self.dut.cpurd_n.value = 0
                self.dut.pawr_n.value = 0

            out.append(await self._cycle(DMA_CYCLE_CLKS, setup, lambda: int(self.dut.ss_do.value)))
        return bytes(out)

    async def enter_routine(self) -> int:
        """Fetch the NMI vector the way the CPU does; returns the vector."""
        lo = await self.read(NMI_VECTOR)
        hi = await self.read(NMI_VECTOR + 1)
        return lo | (hi << 8)

    async def leave_routine(self):
        """Fetch the `rti` at $00:8008, which ends ss_busy."""
        await self.read(RETURN_RTI)
