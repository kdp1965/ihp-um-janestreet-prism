# VGA snoop on the Tiny Tapeout demo board's RP2350 (MicroPython, the TT firmware).
#
# The Arty's uo_out[7:0] (Tiny VGA Pmod order) jumpered 1:1 to the demo
# board's ui_in[7:0] = GPIO 17..24, plus ground:
#   bit 0 R1, 1 G1, 2 B1, 3 VSYNC, 4 R0, 5 G0, 6 B0, 7 HSYNC
#
# On the Mac (resume: no soft reset, so the TT firmware is not restarted):
#   mpremote connect /dev/cu.usbmodem12201 resume run tools/vga_snoop_rp2350.py
#   mpremote connect /dev/cu.usbmodem12201 resume exec "vs.report(vs.raw())"
#   mpremote connect /dev/cu.usbmodem12201 resume exec "f = vs.frame(); vs.lines(f)"
#   mpremote connect /dev/cu.usbmodem12201 resume exec "vs.dump(f, 493)"
# or paste into the REPL.  Running the file leaves the functions in `vs`.
#
# The system clock is set to 120 MHz for a capture and put back afterwards:
# the picture's pixel is 9 clocks of 60 MHz = 150 ns = 18 cycles exactly.
# Sampling is not locked to the Arty's clock; every line restarts from its
# own hsync edge (about 2 cycles = 17 ns of jitter), and the two crystals
# drift less than 0.03 pixel across a line.

import rp2, machine, time
from machine import Pin

BASE = 17                    # ui_in[0]
HS, VS = 7, 3                # bit numbers in a sample
RGB = 0x77
PIX = 18                     # system clock cycles per pixel at 120 MHz
LINE_PIX = 212               # 1908 clocks / 9
FRAME_LINES = 525

_PIO2_RXF0 = 0x50400020      # PIO2 (the RP2350's third block), state machine 0
_DREQ_PIO2_RX0 = 20
_SM = 8

for _g in range(BASE, BASE + 8):
    Pin(_g, Pin.IN, pull=None)


def _run(prog, nbytes, first_word=None, freq=120_000_000, timeout_ms=1000):
    """Run prog on PIO2 SM0 at the system clock and take nbytes through a DMA channel."""
    buf = bytearray(nbytes)
    old = machine.freq()
    machine.freq(120_000_000)
    sm = rp2.StateMachine(_SM, prog, freq=freq, in_base=Pin(BASE))
    dma = rp2.DMA()
    try:
        while sm.rx_fifo():
            sm.get()
        ctrl = dma.pack_ctrl(size=2, inc_read=False, inc_write=True, treq_sel=_DREQ_PIO2_RX0)
        dma.config(read=_PIO2_RXF0, write=buf, count=nbytes // 4, ctrl=ctrl, trigger=True)
        if first_word is not None:
            sm.put(first_word)
        sm.active(1)
        t = time.ticks_ms()
        while dma.active():
            if time.ticks_diff(time.ticks_ms(), t) > timeout_ms:
                left = dma.count
                raise OSError('timeout: %d of %d words missing (no sync edges? polarity?)'
                              % (left, nbytes // 4))
    finally:
        sm.active(0)
        rp2.PIO(2).remove_program(prog)   # or the 32 instruction slots fill up
        dma.active(0)
        dma.close()
        machine.freq(old)
    return buf


@rp2.asm_pio(in_shiftdir=rp2.PIO.SHIFT_RIGHT, autopush=True, push_thresh=32,
             fifo_join=rp2.PIO.JOIN_RX)
def _free():
    in_(pins, 8)


def raw(nbytes=240_000, per_pixel=2):
    """Free-running capture, per_pixel samples a pixel (240,000 at 2 = 18 ms: one frame and a bit)."""
    return _run(_free, nbytes & ~3, freq=120_000_000 * per_pixel // PIX), per_pixel


def report(cap):
    """Sync polarities, line and frame periods, sync widths, from a raw capture."""
    buf, per_pixel = cap
    n = len(buf)
    for name, bit in (('hsync', HS), ('vsync', VS)):
        m = 1 << bit
        ones = 0
        edges = []                       # (index, new level)
        prev = buf[0] & m
        for i in range(n):
            b = buf[i] & m
            if b:
                ones += 1
            if b != prev:
                edges.append((i, 1 if b else 0))
                prev = b
        active = 0 if ones * 2 > n else 1          # the pulse is the minority level
        starts = [i for i, l in edges if l == active]
        ends = [i for i, l in edges if l != active]
        width = None
        if starts and ends:
            e = [x for x in ends if x > starts[0]]
            if e:
                width = e[0] - starts[0]
        period = (starts[-1] - starts[0]) / (len(starts) - 1) if len(starts) > 1 else None
        print('%s: pulse level %d, %d pulses, period %s, width %s (in pixels: period %s, width %s)' % (
            name, active, len(starts), period, width,
            None if period is None else period / per_pixel,
            None if width is None else width / per_pixel))
    c = 0
    for i in range(n):
        if buf[i] & RGB:
            c += 1
    print('samples with a colour bit set: %d of %d' % (c, n))


def program(hpol=0, vpol=0, phase=9, cycles=PIX):
    """The line-locked capture.  hpol / vpol: pin level during the sync pulse.
    phase: cycles from the end of hsync to the first sample (0..31; 18 = one pixel).
    cycles: system clock cycles per sample (18 = one per pixel, 6 = three, 3 = six)."""
    assert 0 <= phase <= 31 and 2 <= cycles <= 33

    # no FIFO join here: the TX FIFO carries the line length in
    @rp2.asm_pio(in_shiftdir=rp2.PIO.SHIFT_RIGHT, autopush=True, push_thresh=32)
    def cap():
        pull(block)                      # OSR = samples per line - 1, kept for good
        wait(1 - vpol, pin, 3)
        wait(vpol, pin, 3)               # the start of vsync: line 0 is the next hsync
        wrap_target()
        wait(hpol, pin, 7)
        wait(1 - hpol, pin, 7)[phase]    # the end of the hsync pulse, then the phase
        mov(x, osr)
        label('sample')
        in_(pins, 8)[cycles - 2]
        jmp(x_dec, 'sample')
        wrap()
    return cap


class Frame:
    def __init__(self, buf, per_line, lines, cycles):
        self.buf, self.per_line, self.lines, self.cycles = buf, per_line, lines, cycles

    def line(self, n):
        return memoryview(self.buf)[n * self.per_line:(n + 1) * self.per_line]


def frame(hpol=0, vpol=0, phase=9, cycles=PIX, pixels=184, lines=FRAME_LINES):
    """`lines` lines from the first hsync after vsync, `pixels` pixel times of each
    starting at the end of its hsync pulse (184 of the 212, so the capture is
    back at the wait before the next pulse ends)."""
    per_line = (pixels * PIX // cycles) & ~3
    buf = _run(program(hpol, vpol, phase, cycles), per_line * lines, first_word=per_line - 1)
    return Frame(buf, per_line, lines, cycles)


def lines(f):
    """Which lines carry anything: runs of lines by (first lit sample, last lit sample, count)."""
    prev = None
    start = 0
    for n in range(f.lines + 1):
        key = None
        if n < f.lines:
            ln = f.line(n)
            first = last = -1
            cnt = 0
            for i in range(f.per_line):
                if ln[i] & RGB:
                    if first < 0:
                        first = i
                    last = i
                    cnt += 1
            key = (first, last) if cnt else 'black'
        if key != prev:
            if prev is not None:
                print('lines %3d-%3d: %s' % (start, n - 1,
                      prev if prev == 'black' else 'lit samples %d..%d' % prev))
            prev, start = key, n


def rgb222(b):
    """A sample's colour as RRGGBB (0..63)."""
    return (((b >> 0) & 1) << 5 | ((b >> 4) & 1) << 4 | ((b >> 1) & 1) << 3 |
            ((b >> 5) & 1) << 2 | ((b >> 2) & 1) << 1 | ((b >> 6) & 1))


def dump(f, n, raw_bytes=False):
    """One line: the samples as colours (two hex digits each, '..' for black)."""
    ln = f.line(n)
    out = []
    for i in range(f.per_line):
        b = ln[i]
        out.append('%02x' % b if raw_bytes else ('..' if not b & RGB else '%02x' % rgb222(b)))
    for i in range(0, len(out), 32):
        print('%4d  %s' % (i, ' '.join(out[i:i + 32])))


def save(f, name='vga_frame.bin'):
    """Write a frame to the board's file system (mpremote cp :vga_frame.bin . to fetch it)."""
    with open(name, 'wb') as fh:
        fh.write(bytes([f.per_line & 255, f.per_line >> 8, f.lines & 255, f.lines >> 8]))
        fh.write(f.buf)


class _NS:
    pass


vs = _NS()
for _k in ('raw', 'report', 'program', 'frame', 'lines', 'dump', 'save', 'rgb222'):
    setattr(vs, _k, globals()[_k])
print('vga snoop ready: vs.report(vs.raw()), f = vs.frame(), vs.lines(f), vs.dump(f, n)')
