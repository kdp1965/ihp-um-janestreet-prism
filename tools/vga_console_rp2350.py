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
# While the VGA chromas are not running the chip's uo_out[0] (GPIO 17) is its
# UART TX again and NuttX talks there: a third state machine receives it,
# and the console shows whichever of the two is alive (the UART's bytes are
# dropped while frames arrive, when the pin is a colour bit).
#
# vc.term() is a terminal: Ctrl-] leaves it.  vc.run(seconds, send=b'ps\r')
# sends, listens and returns what came (for scripts).
#
# Two state machines of PIO2 at 120 MHz (18 cycles a pixel; the system clock
# is changed while a console is open and put back at close): one counts
# hsync pulses from the start of vsync and raises a flag before the console
# line, the other then takes 184 samples of the line after the next hsync.
# A DMA channel writes them into a ring it wraps in by itself, so no frame is
# missed however late a poll comes (up to 89 frames).

import rp2, machine, time, sys, select
from machine import Pin, UART

BASE = 17
LINE = 5                     # hsync pulses from the start of vsync: the second showing (lines 4-7)
PER_LINE = 184               # samples (46 words)
FIRST = 18                   # the sample of pixel 0
LINE_RING = 16384            # bytes of captured lines the DMA wraps in: 89 frames
MAGIC = (0x2a, 0x15, 0x33, 0x0c)
HEADER = 7
MAXBYTES = 108
SUM = HEADER + MAXBYTES // 3 * 4

_PIO2_RXF1 = 0x50400024      # PIO2 state machine 1's RX FIFO
_DREQ_PIO2_RX1 = 21
_PIO2_RXF2 = 0x50400028      # state machine 2's: the UART receiver
_DREQ_PIO2_RX2 = 22
UART_RING = 4096             # bytes, a power of two (the DMA wraps in it)
VGA_HOLD_MS = 35             # no frame for this long: the UART's bytes count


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


@rp2.asm_pio(in_shiftdir=rp2.PIO.SHIFT_RIGHT, fifo_join=rp2.PIO.JOIN_RX)
def _uart():
    label('start')
    wait(0, pin, 0)                  # the start bit
    set(x, 7)[10]                    # 8 cycles a bit: to the middle of bit 0
    label('bit')
    in_(pins, 1)
    jmp(x_dec, 'bit')[6]
    jmp(pin, 'ok')                   # the stop bit
    wait(1, pin, 0)                  # a framing error: drop it
    jmp('start')
    label('ok')
    push(noblock)                    # the byte is the word's top eight bits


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
        import uctypes
        self.buf = bytearray(2 * LINE_RING)
        self.off = -uctypes.addressof(self.buf) % LINE_RING
        self.dma = rp2.DMA()
        self.count0 = 0x0fffffff
        self.dma.config(read=_PIO2_RXF1, write=uctypes.addressof(self.buf) + self.off,
                        count=self.count0,
                        ctrl=self.dma.pack_ctrl(size=2, inc_read=False, inc_write=True,
                                                ring_size=14, ring_sel=True,
                                                treq_sel=_DREQ_PIO2_RX1),
                        trigger=True)
        self.done = 0                # frames already looked at
        self.seq = None
        self.stats = {'frames': 0, 'lines': 0, 'bad': 0, 'lost': 0, 'bytes': 0, 'uart': 0}
        # The UART on uo_out[0]: bytes into a ring the DMA wraps in by itself
        self.ubuf = bytearray(2 * UART_RING)
        base = uctypes.addressof(self.ubuf)
        self.uoff = -base % UART_RING
        self.sm_uart = rp2.StateMachine(10, _uart, freq=8 * baud, in_base=Pin(BASE),
                                        jmp_pin=Pin(BASE))
        self.udma = rp2.DMA()
        self.ucount = 0x0fffffff
        self.udma.config(read=_PIO2_RXF2 + 3, write=base + self.uoff, count=self.ucount,
                         ctrl=self.udma.pack_ctrl(size=0, inc_read=False, inc_write=True,
                                                  ring_size=12, ring_sel=True,
                                                  treq_sel=_DREQ_PIO2_RX2),
                         trigger=True)
        self.utail = 0               # bytes of the ring already taken
        self.last_vga = time.ticks_ms()
        self.sm_uart.active(1)
        self.sm_count.put(line - 1)
        self.sm_sample.put(PER_LINE - 1)
        self.sm_sample.active(1)
        self.sm_count.active(1)

    def _frame(self, k):
        """The samples of captured line k."""
        a = k * PER_LINE % LINE_RING
        b = a + PER_LINE
        if b <= LINE_RING:
            return self.buf[self.off + a:self.off + b]
        return self.buf[self.off + a:self.off + LINE_RING] + \
            self.buf[self.off:self.off + b - LINE_RING]

    def close(self):
        self.sm_count.active(0)
        self.sm_sample.active(0)
        self.sm_uart.active(0)
        self.dma.active(0)
        self.dma.close()
        self.udma.active(0)
        self.udma.close()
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
        have = (self.count0 - self.dma.count) // (PER_LINE // 4)
        frames = have - self.done
        if frames > LINE_RING // PER_LINE - 1:      # the ring went round: those are gone
            self.stats['late'] = self.stats.get('late', 0) + frames
            self.done = have - 1
        while self.done < have:
            ln = self._frame(self.done)
            self.done += 1
            self.stats['frames'] += 1
            d = self._decode(ln)
            if d:
                out += d
        # The UART.  What it took up to the last frame seen was a colour bit:
        # dropped.  What came since counts once no frame has followed for
        # VGA_HOLD_MS (two frame times), so the first text after the display
        # stops is kept.
        head = self.ucount - self.udma.count
        if frames:
            self.last_vga = time.ticks_ms()
            self.utail = head
        elif head != self.utail and \
                time.ticks_diff(time.ticks_ms(), self.last_vga) > VGA_HOLD_MS:
            n = min(head - self.utail, UART_RING)
            a = self.uoff + (head - n) % UART_RING
            b = self.uoff + head % UART_RING
            u = self.ubuf[a:b] if a < b else \
                self.ubuf[a:self.uoff + UART_RING] + self.ubuf[self.uoff:b]
            self.stats['uart'] += len(u)
            out += u
            self.utail = head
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
    stop = False
    try:
        while True:
            d = c.poll()
            if d:
                sys.stdout.buffer.write(d)
            n = 0
            while n < 64 and p.poll(0):          # a file server answers in bursts
                ch = sys.stdin.buffer.read(1)
                if ch == b'\x1d':
                    stop = True
                    break
                c.write(ch)
                n += 1
            if stop:
                break
    finally:
        micropython.kbd_intr(3)
        c.close()
        print('\n', c.stats)


class _NS:
    pass


vc = _NS()
vc.Console, vc.run, vc.term = Console, run, term
print('vga console ready: vc.term()  or  vc.run(seconds, send=b"ps\\r")')
