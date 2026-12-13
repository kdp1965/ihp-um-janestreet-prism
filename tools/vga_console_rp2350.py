# The NuttX console through the VGA pins, on the Tiny Tapeout demo board's RP2350.
#
# NuttX (CONFIG_TINYQV_VGA_CONSOLE) shows one more source line above the
# picture, right after vsync (lines 4-7 from its start, then 28 black lines
# and the picture): 160 six-bit pixels that carry up to
# 108 console bytes a frame (arch/risc-v/src/tinyqv/tinyqv_vgacon.c has the
# format).  This reads that line once a frame and turns it back into
# characters; the other way, what is typed goes out of UART1 (GPIO 36, the
# demo board's uo_out[3]) into the chip's UART rx (ui_in[7]).
#
# Wiring as tools/vga_snoop_rp2350.py: the VGA pins on ui_in[7:0] = GPIO
# 17..24, ground, and GPIO 36 to the chip's ui_in[7].  The breakout FPGA
# must not drive uo_out (fpga/tt_breakout_hiz).
#
#   mpremote connect /dev/cu.usbmodemXXXX resume run tools/vga_console_rp2350.py
#   mpremote connect /dev/cu.usbmodemXXXX resume repl      then  vc.term()
# vc.term() is a terminal: Ctrl-] leaves it.  vc.run(seconds, send=b'ps\r')
# sends, listens and returns what came (for scripts).
#
# Two state machines of PIO2 at 120 MHz (18 cycles a pixel; the system clock
# is changed while a console is open and put back at close): one counts
# hsync pulses from the start of vsync and raises a flag before the console
# line, the other then takes 184 samples of the line after the next hsync.
# A DMA channel collects 256 frames' worth and is started again between two
# frames.

import rp2, machine, time, sys, select
from machine import Pin, UART

BASE = 17
LINE = 5                     # hsync pulses from the start of vsync: the second showing (lines 4-7)
PER_LINE = 184               # samples (46 words)
FIRST = 18                   # the sample of pixel 0
FRAMES = 256                 # per DMA transfer
MAGIC = (0x2a, 0x15, 0x33, 0x0c)
HEADER = 7
MAXBYTES = 108
SUM = HEADER + MAXBYTES // 3 * 4

_PIO2_RXF1 = 0x50400024      # PIO2 state machine 1's RX FIFO
_DREQ_PIO2_RX1 = 21


@rp2.asm_pio()
def _count():
    pull(block)                      # OSR = LINE - 1, kept
    wrap_target()
    wait(1, pin, 3)
    wait(0, pin, 3)                  # the start of vsync
    mov(y, osr)
    label('line')
    wait(0, pin, 7)
    wait(1, pin, 7)                  # one hsync pulse
    jmp(y_dec, 'line')
    irq(4)                           # the next line is the console line
    wrap()


@rp2.asm_pio(in_shiftdir=rp2.PIO.SHIFT_RIGHT, autopush=True, push_thresh=32)
def _sample():
    pull(block)                      # OSR = PER_LINE - 1, kept
    wrap_target()
    wait(1, irq, 4)                  # (and clear it)
    wait(0, pin, 7)
    wait(1, pin, 7)[9]               # the end of hsync, then half a pixel
    mov(x, osr)
    label('s')
    in_(pins, 8)[16]                 # 18 cycles a sample
    jmp(x_dec, 's')
    wrap()


def _sym(b):
    """A sample's pixel value, 00RRGGBB, from the Tiny VGA Pmod's pin order."""
    return (((b >> 0) & 1) << 5 | ((b >> 4) & 1) << 4 | ((b >> 1) & 1) << 3 |
            ((b >> 5) & 1) << 2 | ((b >> 2) & 1) << 1 | ((b >> 6) & 1))


_SYM = bytes(_sym(b) for b in range(256))
_RAW_MAGIC = [[b for b in range(128) if _SYM[b] == m and not b & 0x08] for m in MAGIC]


class Console:
    def __init__(self, line=LINE, baud=115200):
        for g in range(BASE, BASE + 8):
            Pin(g, Pin.IN, pull=None)
        self.old_freq = machine.freq()
        machine.freq(120_000_000)
        self.uart = UART(1, baudrate=baud, tx=Pin(36), rx=Pin(37))
        rp2.PIO(2).remove_program()
        self.sm_count = rp2.StateMachine(8, _count, freq=120_000_000, in_base=Pin(BASE))
        self.sm_sample = rp2.StateMachine(9, _sample, freq=120_000_000, in_base=Pin(BASE))
        self.buf = bytearray(PER_LINE * FRAMES)
        self.mv = memoryview(self.buf)
        self.dma = rp2.DMA()
        self.ctrl = self.dma.pack_ctrl(size=2, inc_read=False, inc_write=True,
                                       treq_sel=_DREQ_PIO2_RX1)
        self.done = 0                # frames of this transfer already looked at
        self.seq = None
        self.stats = {'frames': 0, 'lines': 0, 'bad': 0, 'lost': 0, 'bytes': 0}
        self.sm_count.put(line - 1)
        self.sm_sample.put(PER_LINE - 1)
        self._arm()
        self.sm_sample.active(1)
        self.sm_count.active(1)

    def _arm(self):
        self.dma.config(read=_PIO2_RXF1, write=self.buf, count=PER_LINE // 4 * FRAMES,
                        ctrl=self.ctrl, trigger=True)
        self.done = 0

    def close(self):
        self.sm_count.active(0)
        self.sm_sample.active(0)
        self.dma.active(0)
        self.dma.close()
        rp2.PIO(2).remove_program()
        machine.freq(self.old_freq)

    def _decode(self, ln):
        """The bytes of one captured line, b'' for a repeat, None if it is not a console line."""
        st = self.stats
        for i in range(4):
            if (ln[FIRST + i] & 0x77) not in _RAW_MAGIC[i]:
                return None
        sym = _SYM
        seq = sym[ln[FIRST + 4]]
        if seq == self.seq:
            return b''
        s1 = s2 = 0
        for i in range(FIRST + 4, FIRST + SUM):
            s1 += sym[ln[i]]
            s2 += s1
        if sym[ln[FIRST + SUM]] != s1 & 63 or sym[ln[FIRST + SUM + 1]] != s2 & 63:
            st['bad'] += 1
            return b''
        n = sym[ln[FIRST + 5]] | sym[ln[FIRST + 6]] << 6
        if n > MAXBYTES:
            st['bad'] += 1
            return b''
        if self.seq is not None and seq != (self.seq + 1) & 63:
            st['lost'] += (seq - self.seq - 1) & 63
        self.seq = seq
        out = bytearray(n)
        p = FIRST + HEADER
        for i in range(0, n, 3):
            a, b, c, d = sym[ln[p]], sym[ln[p + 1]], sym[ln[p + 2]], sym[ln[p + 3]]
            p += 4
            out[i] = a | (b & 3) << 6
            if i + 1 < n:
                out[i + 1] = b >> 2 | (c & 15) << 4
            if i + 2 < n:
                out[i + 2] = c >> 4 | d << 2
        st['lines'] += 1
        st['bytes'] += n
        return out

    def poll(self):
        """Console bytes of the frames that have arrived since the last call."""
        out = b''
        total = PER_LINE // 4 * FRAMES
        have = (total - self.dma.count) // (PER_LINE // 4)
        while self.done < have:
            ln = self.mv[self.done * PER_LINE:(self.done + 1) * PER_LINE]
            self.done += 1
            self.stats['frames'] += 1
            d = self._decode(ln)
            if d:
                out += d
        if have == FRAMES:
            self._arm()
        return out

    def write(self, data):
        self.uart.write(data)


def run(seconds, send=None, pace_ms=10):
    """Open, send (a byte every pace_ms: the chip's UART holds one), listen, close."""
    c = Console()
    out = b''
    try:
        t0 = time.ticks_ms()
        k = 0
        nxt = time.ticks_add(t0, 300)
        while time.ticks_diff(time.ticks_ms(), t0) < seconds * 1000:
            if send and k < len(send) and time.ticks_diff(time.ticks_ms(), nxt) >= 0:
                c.write(send[k:k + 1])
                k += 1
                nxt = time.ticks_add(time.ticks_ms(), pace_ms)
            out += c.poll()
    finally:
        c.close()
    return out, c.stats


def term():
    """A terminal on the USB serial port.  Ctrl-] leaves."""
    import micropython
    c = Console()
    micropython.kbd_intr(-1)             # Ctrl-C goes to NuttX
    p = select.poll()
    p.register(sys.stdin, select.POLLIN)
    try:
        while True:
            d = c.poll()
            if d:
                sys.stdout.buffer.write(d)
            if p.poll(0):
                ch = sys.stdin.buffer.read(1)
                if ch == b'\x1d':
                    break
                c.write(ch)
    finally:
        micropython.kbd_intr(3)
        c.close()
        print('\n', c.stats)


class _NS:
    pass


vc = _NS()
vc.Console, vc.run, vc.term = Console, run, term
print('vga console ready: vc.term()  or  vc.run(seconds, send=b"ps\\r")')
