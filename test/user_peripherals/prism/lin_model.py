# LIN 2.x bus model for the PRISM LIN slave chroma (cocotb).
#
# The bus is one pulled-up wire: recessive (1) unless the master or the
# slave pulls it dominant (0).  LinMaster resolves it every clock from its
# own drive and the slave's pull-low output (uo_out[tx_pin], 1 = dominant)
# and puts the level on ui_in[rx_pin].  It sends headers (break, sync, PID)
# and responses as UART 8N1 bytes LSB first at `bit` clocks per bit (a
# float: a baud-rate error accumulates), receives the slave's responses
# with a mid-bit sampling UART receiver, and keeps the edge times so the
# tests can measure the response space, the inter-byte spaces and the
# slave's bit timing.

from cocotb.triggers import RisingEdge

SLEEP_ID = 0x3C          # the master request frame: data[0] = 0 is go-to-sleep
SLAVE_RESP_ID = 0x3D


def pid(ident):
    ''' The protected identifier: ID[5:0], P0 = ID0^ID1^ID2^ID4, P1 = !(ID1^ID3^ID4^ID5) '''
    b = [(ident >> k) & 1 for k in range(6)]
    p0 = b[0] ^ b[1] ^ b[2] ^ b[4]
    p1 = 1 - (b[1] ^ b[3] ^ b[4] ^ b[5])
    return (ident & 0x3F) | (p0 << 6) | (p1 << 7)


def checksum(data, pid_byte=None):
    ''' Inverted modulo-256 sum with end-around carry over the data, and the
        PID too for the enhanced checksum (pid_byte given) '''
    s = 0
    for b in ([pid_byte] if pid_byte is not None else []) + list(data):
        s += b
        if s > 0xFF:
            s -= 0xFF
    return (~s) & 0xFF


def enhanced(ident):
    ''' LIN 2.x: enhanced checksum except for the diagnostic frames 60-63 '''
    return ident < 60


class LinMaster:
    def __init__(self, dut, bit, rx_pin=0, tx_pin=1):
        self.dut = dut
        self.bit = float(bit)            # the master's bit (a test may detune it)
        self.nominal = float(bit)        # the slave's bit: its edges are judged against this grid
        self.rx_pin, self.tx_pin = rx_pin, tx_pin
        self.drive_low = False           # the master pulling the bus dominant
        self.level = 1                   # the resolved bus level
        self.t = 0                       # clocks since start()
        self.edges = []                  # (t, new level)
        self.slave_pulls = 0             # clocks the slave drove dominant
        self.task = None
        self.acc = 0.0                   # fractional bit accumulator
        dut.ui_in[rx_pin].value = 1

    # ---- the wire ---------------------------------------------------------
    def start(self):
        import cocotb
        self.task = cocotb.start_soon(self.run())
        return self

    def stop(self):
        if self.task is not None:
            self.task.kill()
            self.task = None
        self.dut.ui_in[self.rx_pin].value = 1

    def slave_pull(self):
        v = self.dut.uo_out.value.binstr.replace('x', '0').replace('z', '0')
        return (int(v, 2) >> self.tx_pin) & 1

    async def run(self):
        while True:
            await RisingEdge(self.dut.clk)
            self.t += 1
            pull = self.slave_pull()
            self.slave_pulls += pull
            level = 0 if (self.drive_low or pull) else 1
            if level != self.level:
                self.edges.append((self.t, level))
                self.level = level
            self.dut.ui_in[self.rx_pin].value = level

    async def clocks(self, n):
        for _ in range(int(n)):
            await RisingEdge(self.dut.clk)

    async def bits(self, n):
        ''' n bit times at the master's rate, fractional clocks carried over '''
        self.acc += n * self.bit
        k = int(self.acc)
        self.acc -= k
        await self.clocks(k)

    # ---- transmit ---------------------------------------------------------
    async def send_bits(self, levels):
        for b in levels:
            self.drive_low = not b
            await self.bits(1)
        self.drive_low = False

    async def send_break(self, length=13, delimiter=1):
        self.drive_low = True
        await self.bits(length)
        self.drive_low = False
        await self.bits(delimiter)

    async def send_byte(self, value):
        await self.send_bits([0] + [(value >> k) & 1 for k in range(8)] + [1])

    async def send_header(self, ident, break_bits=13, delimiter=1, pid_byte=None, sync=0x55):
        ''' Break, sync and PID; returns the clock at which the PID's stop bit ended '''
        await self.send_break(break_bits, delimiter)
        await self.send_byte(sync)
        await self.send_byte(pid(ident) if pid_byte is None else pid_byte)
        self.header_end = self.t
        return self.t

    async def send_response(self, data, chk, space=0, gaps=0):
        ''' The response of another node: `space` bits before the first byte,
            `gaps` bits between the bytes '''
        await self.bits(space)
        for i, b in enumerate(list(data) + [chk]):
            if i and gaps:
                await self.bits(gaps)
            await self.send_byte(b)

    async def send_frame(self, ident, data, bad_checksum=False, **kw):
        ''' A complete frame from the master (a header and the master's own
            or another node's response): the slave subscribes '''
        p = pid(ident)
        chk = checksum(data, p if enhanced(ident) else None)
        if bad_checksum:
            chk ^= 0x01
        await self.send_header(ident, **{k: v for k, v in kw.items() if k in ('break_bits', 'delimiter', 'pid_byte', 'sync')})
        await self.send_response(data, chk, **{k: v for k, v in kw.items() if k in ('space', 'gaps')})
        return chk

    # ---- receive ----------------------------------------------------------
    async def receive_bytes(self, n, timeout_bits=20):
        ''' Up to n UART bytes from the bus (the master not driving): each is
            sampled mid-bit from its start edge.  Returns (bytes, info) with
            info a list per byte: dict(start=clock of the start edge,
            frame_ok, dev=max edge deviation from the bit grid in bits). '''
        out, info = [], []
        bit = self.bit
        while len(out) < n:
            # the start edge
            waited = 0
            prev = self.level
            while True:
                await RisingEdge(self.dut.clk)
                waited += 1
                if prev == 1 and self.level == 0:
                    break
                prev = self.level
                if waited > timeout_bits * bit:
                    return out, info
            t0 = self.t
            await self.clocks(round(bit / 2))
            start_ok = self.level == 0
            value = 0
            for k in range(8):
                await self.clocks(round(bit))
                value |= self.level << k
            await self.clocks(round(bit))
            stop_ok = self.level == 1
            # the edges of this byte against the nominal bit grid anchored at its start edge
            dev = 0.0
            for (t, _) in self.edges:
                if t0 < t <= t0 + 9.5 * self.nominal:
                    x = (t - t0) / self.nominal
                    dev = max(dev, abs(x - round(x)))
            out.append(value)
            info.append({"start": t0, "frame_ok": start_ok and stop_ok, "dev": dev})
        return out, info

    async def measure_pulse(self, timeout_bits=30):
        ''' The length in bits of the next dominant pulse (falling to rising edge), or None '''
        waited = 0
        while self.level == 1:
            await RisingEdge(self.dut.clk)
            waited += 1
            if waited > timeout_bits * self.bit:
                return None
        t0 = self.t
        while self.level == 0:
            await RisingEdge(self.dut.clk)
            waited += 1
            if waited > timeout_bits * self.bit:
                return None
        return (self.t - t0) / self.bit
