# PRBS bit-error-rate tester models for the chroma tests (chroma_prbs_gen,
# chroma_prbs_chk): the reference PRBS-7 sequence, a source that drives a
# ui_in pin with it (with bit errors and slips on request), a monitor that
# recovers the bits a uo_out pin carries, an edge counter, and a wire that
# loops a uo_out pin back into a ui_in pin through the same error / slip
# injection.

import cocotb
from cocotb.triggers import RisingEdge

from user_peripherals.prism.models import Model, _uo_out


def prbs7(seed=0x7F, n=127):
    ''' The m-sequence of x^7 + x^6 + 1 as the chroma's LFSR produces it: the
        register holds the last seven bits (bit 0 the newest), the output is
        the oldest bit (stage 7) and the new bit is stage 7 xor stage 6.
        Any nonzero seed gives the same cycle at a different phase. '''
    reg = seed & 0x7F
    assert reg, "a zero seed never leaves zero"
    out = []
    for _ in range(n):
        new = ((reg >> 6) ^ (reg >> 5)) & 1
        out.append((reg >> 6) & 1)
        reg = ((reg << 1) & 0x7F) | new
    return out


def seed_of(bits7):
    ''' The LFSR state that outputs these seven bits next (the inverse of
        prbs7: the first bit is the oldest stage) '''
    assert len(bits7) == 7
    return sum(b << (6 - i) for i, b in enumerate(bits7))


def continuation(bits, n):
    ''' The n bits a PRBS-7 stream should continue with after `bits` (the
        last seven decide) '''
    return prbs7(seed_of(bits[-7:]), 7 + n)[7:]


def period(bits):
    ''' The shortest period of a bit list (len(bits) if none repeats) '''
    for p in range(1, len(bits)):
        if all(bits[i] == bits[i - p] for i in range(p, len(bits))):
            return p
    return len(bits)


def is_prbs7(bits):
    ''' True if the bits are a window of the PRBS-7 cycle (seven bits of an
        m-sequence fix the phase, so this checks every later bit) '''
    if len(bits) < 8:
        return False
    return bits[7:] == continuation(bits[:7], len(bits) - 7)


class PrbsSource(Model):
    ''' A PRBS-7 transmitter on ui_in[pin] at `period` clocks per bit.  Errors
        are queued with inject(n, gap): the next n bits go out inverted one
        at a time, `gap` bits apart.  slip(+1) repeats the current bit for
        one more period (an inserted bit), slip(-1) skips one bit of the
        sequence.  self.sent counts the bit periods on the pin, self.flips
        the errors actually applied. '''

    def __init__(self, dut, pin=2, period=8, seed=0x7F):
        super().__init__(dut)
        self.pin, self.period = pin, period
        self.seq = prbs7(seed, n=127)
        self.idx = 0
        self.sent = self.flips = 0
        self.errors = 0                      # errors still to inject
        self.gap = 1                         # bits between injected errors
        self._since = 0
        self._slip = 0
        self.dut.ui_in[pin].value = 1

    def inject(self, n=1, gap=1):
        self.errors += n
        self.gap = max(1, gap)
        self._since = self.gap

    def slip(self, n=1):
        self._slip += n

    async def run(self):
        while True:
            if self._slip < 0:               # a bit of the sequence dropped
                self.idx = (self.idx + 1) % 127
                self._slip += 1
            bit = self.seq[self.idx]
            if self.errors and self._since >= self.gap:
                bit ^= 1
                self.errors -= 1
                self.flips += 1
                self._since = 0
            else:
                self._since += 1
            self.dut.ui_in[self.pin].value = bit
            self.sent += 1
            await self.clocks(self.period)
            if self._slip > 0:               # the bit repeated: an inserted bit
                self.sent += 1
                await self.clocks(self.period)
                self._slip -= 1
            self.idx = (self.idx + 1) % 127


class PrbsMonitor(Model):
    ''' Recovers the bit stream a uo_out pin carries: it samples the pin every
        clock, takes the first transition as the phase reference and reads
        one bit per `period` clocks, half a period after each boundary;
        every later transition re-centres the phase (as the checker's
        sampler does).  self.bits is the stream from the first transition,
        self.edges the clock of every transition. '''

    def __init__(self, dut, pin=1, period=8):
        super().__init__(dut)
        self.pin, self.period = pin, period
        self.bits = []
        self.edges = []
        self.cycle = 0

    async def run(self):
        prev = None
        phase = None                         # clocks until the next sample
        while True:
            await RisingEdge(self.dut.clk)
            self.cycle += 1
            v = (_uo_out(self.dut) >> self.pin) & 1
            if prev is not None and v != prev:
                self.edges.append(self.cycle)
                phase = self.period // 2     # a boundary: sample half a bit later
            elif phase is not None:
                phase -= 1
                if phase == 0:
                    self.bits.append(v)
                    phase = self.period
            prev = v


class EdgeCounter(Model):
    ''' Counts the rising and falling edges of a uo_out pin and keeps the
        clock of each (the SYNC and ERR pins of the checker) '''

    def __init__(self, dut, pin):
        super().__init__(dut)
        self.pin = pin
        self.rises, self.falls = [], []
        self.cycle = 0

    async def run(self):
        prev = None
        while True:
            await RisingEdge(self.dut.clk)
            self.cycle += 1
            v = (_uo_out(self.dut) >> self.pin) & 1
            if prev is not None and v != prev:
                (self.rises if v else self.falls).append(self.cycle)
            prev = v

    def level(self):
        return (_uo_out(self.dut) >> self.pin) & 1


class PrbsWire(Model):
    ''' The loopback: uo_out[src] copied into ui_in[dst] every clock through
        a delay line of `period` + `delay` clocks, with error and slip
        injection at the bit boundaries (the transitions of the stream):
        inject(n, gap) inverts n bits, one every `gap` bits at most;
        slip(+1) repeats a bit (the line holds one extra period, the rest
        of the stream is delayed by it), slip(-1) removes a bit. '''

    def __init__(self, dut, src=1, dst=2, period=8, delay=0):
        super().__init__(dut)
        self.src, self.dst, self.period = src, dst, period
        self.lat = period + delay
        self.errors = 0
        self.gap = 1
        self._since = 0
        self._slip = 0
        self.flips = self.slips = 0
        self.clocks_out = 0

    def inject(self, n=1, gap=1):
        self.errors += n
        self.gap = max(1, gap)
        self._since = self.gap * self.period

    def slip(self, n=1):
        self._slip += n

    async def run(self):
        fifo = [1] * self.lat
        prev = 1
        flip = 0                             # clocks left of an inverted bit
        self.dut.ui_in[self.dst].value = 1
        while True:
            await RisingEdge(self.dut.clk)
            fifo.append((_uo_out(self.dut) >> self.src) & 1)
            self._since += 1
            if fifo[0] != prev:              # a bit boundary at the head of the line
                if self._slip > 0:           # repeat the previous bit
                    fifo[0:0] = [prev] * self.period
                    self._slip -= 1
                    self.slips += 1
                elif self._slip < 0:         # remove the bit that starts here
                    del fifo[0:self.period]
                    self._slip += 1
                    self.slips += 1
                if flip == 0 and self.errors and self._since >= self.gap * self.period:
                    flip = self.period
                    self.errors -= 1
                    self.flips += 1
                    self._since = 0
            v = fifo.pop(0)
            prev = v
            if flip:
                flip -= 1
                v ^= 1
            self.dut.ui_in[self.dst].value = v
            self.clocks_out += 1
