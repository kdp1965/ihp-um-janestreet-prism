# MIL-STD-1553B bus controller model for the PRISM remote terminal chromas
# (chroma_m1553_rx / chroma_m1553_tx, cocotb).
#
# The bus is seen single-ended, as a transceiver's receive output would show
# it: a 1 is high then low, a 0 low then high (Manchester II), a command /
# status sync is 1.5 bits high then 1.5 bits low, a data sync the inverse,
# idle is low.  BusController drives ui_in[rx_pin] every clock from a queue
# of half-bit levels at `bit` clocks per bit (a float: a rate error
# accumulates), and watches the RT's TXD / TXEN pins (uo_out) for edges so
# a transmission can be decoded afterwards and its timing measured.  Error
# injection: a wrong parity bit, a sync whose halves are only one bit long,
# a word for another RT address, a short gap before the next command.

from bisect import bisect_right
from cocotb.triggers import RisingEdge

CMD, DATA = "cmd", "data"
BROADCAST = 31


def command_word(rta, tr, sa, wc):
    ''' RT address [15:11], T/R [10], subaddress / mode [9:5], word count / mode code [4:0] '''
    return ((rta & 0x1F) << 11) | ((tr & 1) << 10) | ((sa & 0x1F) << 5) | (wc & 0x1F)


def status_word(rta, bits=0):
    ''' RT address [15:11] and the eleven status bits [10:0] '''
    return ((rta & 0x1F) << 11) | (bits & 0x7FF)


def odd_parity(value):
    ''' The parity bit that makes the 17 bits odd '''
    return 1 - (bin(value & 0xFFFF).count("1") & 1)


def word_halves(kind, value, parity_error=False, sync_error=False):
    ''' The 40 half-bit levels of a word: sync (3 + 3 halves, or 2 + 2 with
        sync_error: a Manchester-legal flat that is not a sync), 16 data
        bits MSB first, the parity bit '''
    n = 2 if sync_error else 3
    sync = [1] * n + [0] * n if kind == CMD else [0] * n + [1] * n
    bits = [(value >> (15 - k)) & 1 for k in range(16)]
    p = odd_parity(value) ^ (1 if parity_error else 0)
    halves = list(sync)
    for b in bits + [p]:
        halves += [b, 1 - b]
    return halves


class BusController:
    def __init__(self, dut, bit, rx_pin=3, txd_pin=1, txen_pin=2):
        self.dut = dut
        self.bit = float(bit)
        self.rx_pin, self.txd_pin, self.txen_pin = rx_pin, txd_pin, txen_pin
        self.level = 0
        self.t = 0
        self.acc = 0.0
        self.task = None
        self.txd_edges = [(0, 0)]        # (t, new level) of the RT's TXD
        self.txen_edges = [(0, 0)]
        self.last_parity_mid = None      # clock of the mid-bit crossing of the last parity bit sent
        dut.ui_in[rx_pin].value = 0

    # ---- the wire ---------------------------------------------------------
    def start(self):
        import cocotb
        self.task = cocotb.start_soon(self.run())
        return self

    def stop(self):
        if self.task is not None:
            self.task.kill()
            self.task = None
        self.dut.ui_in[self.rx_pin].value = 0

    def _uo(self, pin):
        v = self.dut.uo_out.value.binstr.replace('x', '0').replace('z', '0')
        return (int(v, 2) >> pin) & 1

    async def run(self):
        while True:
            await RisingEdge(self.dut.clk)
            self.t += 1
            self.dut.ui_in[self.rx_pin].value = self.level
            txd, txen = self._uo(self.txd_pin), self._uo(self.txen_pin)
            if txd != self.txd_edges[-1][1]:
                self.txd_edges.append((self.t, txd))
            if txen != self.txen_edges[-1][1]:
                self.txen_edges.append((self.t, txen))

    async def clocks(self, n):
        for _ in range(int(n)):
            await RisingEdge(self.dut.clk)

    async def halves(self, levels):
        ''' Drive a list of half-bit levels, fractional clocks carried over '''
        for lv in levels:
            self.level = lv
            self.acc += self.bit / 2
            k = int(self.acc)
            self.acc -= k
            await self.clocks(k)
        self.level = 0

    async def gap(self, bits):
        self.level = 0
        await self.clocks(int(bits * self.bit))

    # ---- transmit ---------------------------------------------------------
    async def send_word(self, kind, value, **err):
        await self.halves(word_halves(kind, value, **err))
        self.last_parity_mid = self.t - int(self.bit / 2)

    async def send_command(self, rta, tr, sa, wc, **err):
        await self.send_word(CMD, command_word(rta, tr, sa, wc), **err)

    async def send_data(self, value, **err):
        await self.send_word(DATA, value, **err)

    # ---- the RT's transmission --------------------------------------------
    def _level_at(self, edges, t):
        i = bisect_right(edges, (t, 2)) - 1
        return edges[i][1]

    async def wait_response(self, timeout_bits, max_words=40):
        ''' Wait up to timeout_bits for TXEN to rise, then for it to fall;
            returns (words, info) where words = [(kind, value, parity_ok)]
            and info holds the response time (parity mid-bit to status sync
            mid-bit, in bits = us at 1 Mb/s), or ([], None) if the RT did
            not answer '''
        t0 = self.t
        start = None
        while self.t - t0 < timeout_bits * self.bit:
            await self.clocks(int(self.bit / 4))
            if self.txen_edges[-1][1] == 1 and self.txen_edges[-1][0] >= t0:
                start = self.txen_edges[-1][0]
                break
        if start is None:
            return [], None
        while self.t - start < (max_words * 20 + 4) * self.bit:
            await self.clocks(int(self.bit / 4))
            if self.txen_edges[-1][1] == 0:
                end = self.txen_edges[-1][0]
                return self.decode(start, end), self.timing(start, end)
        raise AssertionError("TXEN never fell")

    def timing(self, start, end):
        edges = [t for t, _ in self.txd_edges if start <= t <= end]
        info = {"start": start, "end": end, "length_bits": (end - start) / self.bit}
        if edges and self.last_parity_mid is not None:
            sync_mid = edges[0] + 1.5 * self.bit
            info["response_bits"] = (sync_mid - self.last_parity_mid) / self.bit
        return info

    def decode(self, start, end):
        ''' Words from the TXD edges between start and end: a sync is a flat
            of >= 1.25 bits; bit k is sampled at 25 % and 75 % of its cell '''
        words = []
        edges = [(t, l) for t, l in self.txd_edges if start - 2 <= t <= end + 2]
        if not edges:
            return words
        t = edges[0][0]
        bit = self.bit
        while t + 20 * bit <= end + bit:
            # the sync starts at t: find its level and check the halves
            l0 = self._level_at(self.txd_edges, t + 0.5 * bit)
            l1 = self._level_at(self.txd_edges, t + 2.0 * bit)
            if l0 == l1:
                break
            kind = CMD if l0 == 1 else DATA
            value, ok = 0, True
            for k in range(17):
                c = t + (3 + k) * bit
                a = self._level_at(self.txd_edges, c + 0.25 * bit)
                b = self._level_at(self.txd_edges, c + 0.75 * bit)
                if a == b:
                    ok = False
                if k < 16:
                    value = (value << 1) | a
                else:
                    ok = ok and (a == odd_parity(value))
            words.append((kind, value, ok))
            t += 20 * bit
            # resync on the next sync's middle edge (always present; its first
            # edge is not when the parity bit ended at the sync's first level)
            nxt = [e for e, _ in self.txd_edges if t + 1.25 * bit <= e <= t + 1.9 * bit]
            if not nxt:
                break
            t = nxt[0] - 1.5 * bit
        return words
