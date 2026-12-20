#!/usr/bin/env python3
"""The Arty's host port over Ethernet for the PRISM / TinyQV build
(eth_prism.v): UDP datagrams to port 14500 at the board's address
(192.168.1.200).  Derived from the LISA build's ttlc_io.py.

    from prism_eth import PrismEth, load_image
    io = PrismEth()
    st = io.read()                          # st.uo_out, st.uio, st.uio_oe, st.ui_in, st.us, ...
    io.ui_override(value=0x01, mask=0x01)   # drive ui_in[0] high from the host; mask 0 gives the ui_in Pmod back
    io.flash_write(0, load_image('firmware.bin'))   # chip held in reset, erase, program, verify, restart
    io.flash_read(0x10000, 64)

Command line: prism_eth.py [host] read | ui <hexvalue> <hexmask> | watch [quiet seconds] | ping
               | reset | run [latency] | flash id | flash read <hexaddr> <n> | flash erase <hexaddr>
               | flash write <file> [hexbase] | flash release

Protocol (prism_eth_app.v): a command byte, I with six little-endian bytes
(the host register: ui_in override value, mask, four spare); every datagram
is answered with the 20-byte status; E is the same for a change of the pins
after S.  X takes the QSPI Pmod's flash bus (the chip is held in reset), Y
gives it back (the chip restarts), T <bytes> is one SPI transaction answered
with T and the bytes read, B <oe> <bytes> bit-bangs the uio pins.  `run` puts
the PSRAMs into QPI mode and the flash into continuous quad read, as TinyQV
expects, and restarts the chip; `flash write` leaves the flash in plain SPI,
so `run` comes after it."""
import os
import socket
import struct
import sys
import time
from collections import namedtuple

HOST = '192.168.1.200'
PORT = 14500
Status = namedtuple('Status', 'type flags us outputs inputs events uo_out uio uio_oe ui_in')


class PrismEth:
    def __init__(self, host=HOST, port=PORT, timeout=0.2, retries=5):
        self.addr = (host, port)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.settimeout(timeout)
        self.sock_timeout = timeout
        self.retries = retries

    @staticmethod
    def parse(data):
        t, flags, us, out, inp, events = struct.unpack('<BBI6s6sH', data[:20])
        return Status(chr(t), flags, us, int.from_bytes(out, 'little'), int.from_bytes(inp, 'little'), events,
                      out[0], out[1], out[2], out[3])

    trace = bool(os.environ.get('PRISM_ETH_TRACE'))    # the retries, stale replies and busy answers on stderr

    def drain(self):
        """throw away datagrams already waiting (a late reply to an earlier
        request, an event): the next reply must be the next request's"""
        self.sock.setblocking(False)
        n = 0
        try:
            while True:
                self.sock.recvfrom(2048); n += 1
        except (BlockingIOError, socket.error):
            pass
        finally:
            self.sock.settimeout(self.sock_timeout)
        if n and self.trace:
            print('prism_eth: %d stale datagram(s) dropped' % n, file=sys.stderr)

    def request(self, payload, kind=b'S'):
        """send a command, return its reply: the Status for an S reply, the
        bytes read for a T reply.  A reply lost on the wire (or dropped by
        the bridge under a burst) is retried, and the replies are kept in
        step with the requests: whatever waits in the socket before a request
        is dropped, a T reply must carry exactly the transaction's bytes (a
        shorter or longer one is a late reply to an earlier T and is skipped),
        and a status answering a T while the bridge still holds the bus means
        the T was refused as busy - sent again after a moment.  A status with
        the bus not held means it was never taken, or timed out (2 s quiet)."""
        want = len(payload) - 1 if kind in (b'T', b'B') else None
        self.drain()
        for attempt in range(self.retries):
            self.sock.sendto(payload, self.addr)
            try:
                while True:
                    data, src = self.sock.recvfrom(2048)
                    if not data:
                        continue
                    if data[0] == kind[0] and kind in (b'T', b'B'):
                        if len(data) - 1 == want:
                            return data[1:]
                        if self.trace:
                            print('prism_eth: a stale T reply of %d bytes skipped (%d wanted)' % (len(data) - 1, want), file=sys.stderr)
                        continue
                    if data[0] == ord('S') and len(data) >= 20:
                        st = self.parse(data)
                        if kind not in (b'T', b'B'):
                            return st
                        if not st.flags & 4:
                            raise RuntimeError('the bridge does not hold the flash bus (flash_take first)')
                        if self.trace:
                            print('prism_eth: the bridge was busy, the T is sent again', file=sys.stderr)
                        time.sleep(0.002)
                        break                       # resend
            except socket.timeout:
                if self.trace:
                    print('prism_eth: no reply to %s in %.1f s, sent again' % (payload[:1].decode(), self.sock_timeout), file=sys.stderr)
                continue
        raise TimeoutError('no reply from %s:%d' % self.addr)

    def read(self):
        return self.request(b'R')

    def inputs(self, value):
        return self.request(b'I' + (value & 0xffffffffffff).to_bytes(6, 'little'))
    host = 0            # the host register as last written: ui value, ui mask, latency
    def ui_override(self, value=0, mask=0):
        """ui_in bits with a 1 in mask come from value instead of the ui_in Pmod"""
        self.host = (self.host & ~0xffff) | (value & 0xff) | ((mask & 0xff) << 8)
        return self.inputs(self.host)
    def latency(self, n=1):
        """TinyQV's QSPI read latency (1 to 3), strapped onto SD2..SD0 while
        the chip is in reset: takes effect at the next restart"""
        self.host = (self.host & ~0x070000) | ((n & 7) << 16)
        return self.inputs(self.host)
    def debug_uart(self, on=True):
        """the USB-UART carries TinyQV's debug UART (uo_out[6], clock / 16
        baud) instead of the console on uo_out[0]"""
        self.host = (self.host & ~0x080000) | (0x080000 if on else 0)
        return self.inputs(self.host)
    def eth_loopback(self, on=True):
        """ui_in[3] = uo_out[1] while uo_out[2], else low: the Ethernet
        chroma's TXD looped to its RXD inside the FPGA"""
        self.host = (self.host & ~0x100000) | (0x100000 if on else 0)
        return self.inputs(self.host)
    def vga_check(self):
        """the FPGA's measurement of the VGA signal on uo_out (vga_check.v),
        of the last whole frame: the hsync period's range in clocks, the
        lines, the sum and a signature of the colour over every clock, and
        the counts of frames and of frames that differed from the one before"""
        v = []
        for sel in range(1, 8):
            self.host = (self.host & ~0xe00000) | (sel << 21)
            self.inputs(self.host)
            v.append(self.read().outputs >> 32)
        self.host &= ~0xe00000
        self.inputs(self.host)
        return dict(hmin=v[0], hmax=v[1], lines=v[2], sum=v[3] | (v[4] << 16), sig=v[5],
                    changed=v[6] >> 8, frames=v[6] & 0xff)
    inject_tag = 0
    def inject_load(self, frames):
        """load line frames (each the bytes on the wire: preamble, SFD, frame,
        FCS) into the bridge's frame generator (eth_inject.v, 2048 bytes)"""
        pairs = []
        for f in frames:
            for k, b in enumerate(f):
                pairs += [1 if k == len(f) - 1 else 0, b]
        if len(pairs) > 4096:
            raise ValueError('%d line bytes, the generator holds 2048' % (len(pairs) // 2))
        for off in range(0, len(pairs), 800):
            a = off // 2
            self.request(b'J\x00' + bytes([a & 0xff, a >> 8]) + bytes(pairs[off:off + 800]))
    def inject_fire(self, half=3, gap=576):
        """play the loaded frames once on ui_in[3] (with eth_loopback on):
        half clocks per half bit, gap clocks low after each frame"""
        PrismEth.inject_tag = (PrismEth.inject_tag + 1) & 0xff or 1
        return self.request(b'J\x01' + bytes([PrismEth.inject_tag, half, gap & 0xff, gap >> 8]))
    def reset(self):
        """restart the chip: take the flash bus and give it straight back"""
        self.flash_take()
        return self.flash_release()

    def subscribe(self):
        return self.request(b'S')

    def unsubscribe(self):
        return self.request(b'U')

    # ------------------------------------------------------------- the flash
    def flash_take(self):
        st = self.request(b'X')
        if not st.flags & 4:
            raise RuntimeError('the bridge did not take the flash bus')
        return st

    def flash_release(self):
        return self.request(b'Y')

    def spi(self, data):
        """one transaction while the bus is held: CS low, the bytes out, the
        bytes read on MISO back (up to 1024)"""
        return self.request(b'T' + bytes(data), kind=b'T')

    # ------------------------------------------------ the uio pins, bit-banged
    @staticmethod
    def pins(sd=0xc, sck=0, cs=1, ra=1, rb=1):
        """a uio byte: bit 0 flash CS, 1 SD0, 2 SD1, 3 SCK, 4 SD2, 5 SD3, 6 RAM A
        CS, 7 RAM B CS (sd = SD3..SD0; the default keeps HOLD# and WP# high)"""
        return (cs | ((sd & 1) << 1) | (((sd >> 1) & 1) << 2) | (sck << 3) | (((sd >> 2) & 1) << 4) |
                (((sd >> 3) & 1) << 5) | (ra << 6) | (rb << 7))
    def bitbang(self, steps, oe=0xff):
        """drive the uio pins through the steps (two clocks each) with the bus
        held; returns the pins before the first step and after each"""
        return self.request(b'B' + bytes([oe]) + bytes(steps), kind=b'B')
    def _clock(self, nibbles, **sel):
        out = []
        for n in nibbles:
            out += [self.pins(n, 0, **sel), self.pins(n, 1, **sel)]
        return out
    def _frame(self, body, **sel):
        return [self.pins()] + body + [self.pins(0xc, 0, **sel), self.pins()]     # idle, the clocks, SCK low, select high
    def tinyqv_setup(self):
        """what TinyQV expects of the QSPI Pmod when it leaves reset (the demo
        board's RP2040 does this; run_tinyqv.py in the TinyQV tree): both
        PSRAMs in QPI mode (35h) and the flash in continuous quad read (EBh,
        address 0, mode bits A0h).  The bus must be held."""
        self.spi(b'\xff\xff')                           # the flash out of continuous read, if it was in it
        serial = lambda byte: [0xc | ((byte >> (7 - i)) & 1) for i in range(8)]     # on SD0, HOLD# / WP# high
        for sel in ({'ra': 0}, {'rb': 0}):
            self.bitbang(self._frame(self._clock([0xf, 0x5], **sel), **sel))       # out of QPI, if it was in it
            self.bitbang(self._frame(self._clock(serial(0x35), **sel), **sel))     # into QPI
        body = self._clock(serial(0xeb) + [0] * 6 + [0xa, 0x0] + [0xf] * 4, cs=0)
        self.bitbang(self._frame(body, cs=0))
    def run(self, latency=None):
        """set the QSPI Pmod up for TinyQV and restart the chip"""
        if latency is not None:
            self.latency(latency)
        self.flash_take()
        try:
            self.tinyqv_setup()
        finally:
            self.flash_release()
    def flash_id(self):
        return self.spi(b'\x9f\0\0\0')[1:4]

    def flash_status(self):
        return self.spi(b'\x05\0')[1]

    def flash_wait(self, timeout=5.0):
        t = time.time()
        while self.flash_status() & 1:
            if time.time() - t > timeout:
                raise TimeoutError('the flash stayed busy')

    def flash_erase_block(self, addr):
        """the 64 KB block holding addr"""
        self.spi(b'\x06')
        self.spi(bytes([0xd8, (addr >> 16) & 0xff, (addr >> 8) & 0xff, addr & 0xff]))
        self.flash_wait()

    def flash_program_page(self, addr, data):
        """up to 256 bytes within one page"""
        assert len(data) <= 256 - (addr & 0xff)
        self.spi(b'\x06')
        self.spi(bytes([0x02, (addr >> 16) & 0xff, (addr >> 8) & 0xff, addr & 0xff]) + bytes(data))
        self.flash_wait()

    def flash_read(self, addr, n):
        out = b''
        while len(out) < n:
            k = min(1020, n - len(out))
            a = addr + len(out)
            out += self.spi(bytes([0x03, (a >> 16) & 0xff, (a >> 8) & 0xff, a & 0xff]) + b'\0' * k)[4:]
        return out

    def flash_write(self, addr, data, erase=True, verify=True, log=None):
        """take the bus, erase the 64 KB blocks the image covers, program
        it page by page, read it back, give the bus back.  The chip
        restarts when the bus is released."""
        log = log or (lambda *a: None)
        t0 = time.time()
        self.flash_take()
        try:
            self.spi(b'\xff\xff')                     # out of a continuous-read mode, if the chip left it there
            ident = self.flash_id()
            log('flash id %s' % ident.hex())
            if ident in (b'\x00\x00\x00', b'\xff\xff\xff'):
                raise RuntimeError('no flash answers (id %s)' % ident.hex())
            # the runs of the image: what the file holds (load_image's
            # Image.runs, from the hex records), the gaps between them (the
            # unused rest of a code bank) skipped and left erased.  A flat
            # byte string has no gaps: every byte is programmed - a zero
            # byte at the start of a run after a gap is program (the first
            # word of a bank that begins with a ret, 0x8A00, lost its 00
            # here until 2026-10-18, and NuttX fell through its first bank
            # 4 function)
            n = len(data)
            runs = [(r0, r1) for r0, r1 in getattr(data, 'runs', [(0, n)]) if r1 > r0]
            if erase:
                blocks = sorted({b for r0, r1 in runs for b in range((addr + r0) >> 16, ((addr + r1 - 1) >> 16) + 1)})
                for b in blocks:
                    self.flash_erase_block(b << 16)
                log('erased %d block(s) of 64 KB in %.2f s' % (len(blocks), time.time() - t0))
            written = 0
            for r0, r1 in runs:
                a = addr + r0
                while a < addr + r1:
                    k = min(256 - (a & 0xff), addr + r1 - a)
                    self.flash_program_page(a, data[a - addr:a - addr + k])
                    a += k
                written += r1 - r0
            log('programmed %d bytes at 0x%x in %.2f s%s' % (written, addr, time.time() - t0,
                '' if written == len(data) else ' (%d run(s), the gaps left erased)' % len(runs)))
            if verify:
                for r0, r1 in runs:
                    back = self.flash_read(addr + r0, r1 - r0)
                    bad = [i for i in range(r1 - r0) if back[i] != data[r0 + i]]
                    if bad:
                        raise RuntimeError('verify failed at %d bytes, the first at 0x%x: %02x read, %02x written' % (len(bad), addr + r0 + bad[0], back[bad[0]], data[r0 + bad[0]]))
                log('verified in %.2f s' % (time.time() - t0))
        finally:
            self.flash_release()

    def events(self, timeout=None):
        """subscribe and yield each E datagram (an output change) as it
        comes, until timeout seconds (None: forever) pass without one"""
        self.subscribe()
        self.sock.settimeout(timeout)
        try:
            while True:
                try:
                    data, src = self.sock.recvfrom(64)
                except socket.timeout:
                    return
                if len(data) >= 20 and data[0] == ord('E'):
                    yield self.parse(data)
        finally:
            self.sock.settimeout(0.2)
            try:
                self.unsubscribe()
            except TimeoutError:
                pass


class Image(bytes):
    """a program image as flash bytes, with the runs of addresses the file
    holds (start, end) in .runs; the bytes between runs are zero"""
    runs = ()


def load_image(path):
    """a program image as flash bytes (an Image: .runs are the extents the
    file holds): Intel HEX (byte addresses, gaps zero as
    the debug loader writes them), readmemh bytes ('@addr' then hex bytes,
    the testbench's flash images), or raw binary (one run)"""
    data = {}
    text = open(path, 'rb').read()
    if text.startswith(b':'):
        upper = 0                       # type 02 / 04: the address above 64 KB (code banks)
        for line in text.decode().split():
            n, a, t = int(line[1:3], 16), int(line[3:7], 16), int(line[7:9], 16)
            if t == 1:
                break
            if t in (2, 4):
                upper = int(line[9:13], 16) << (16 if t == 4 else 4)
            if t == 0:
                for i in range(n):
                    data[upper + a + i] = int(line[9 + 2 * i:11 + 2 * i], 16)
    elif text.lstrip().startswith(b'@') or all(c in b'0123456789abcdefABCDEF@ \t\r\n' for c in text[:64]):
        a = 0
        for tok in text.decode().split():
            if tok.startswith('@'):
                a = int(tok[1:], 16)
            else:
                data[a] = int(tok, 16); a += 1
    else:
        img = Image(text)
        img.runs = [(0, len(text))]
        return img
    if not data:
        return Image()
    img = Image(data.get(i, 0) for i in range(max(data) + 1))
    runs, start, prev = [], None, None
    for a in sorted(data):
        if prev is None or a != prev + 1:
            if start is not None:
                runs.append((start, prev + 1))
            start = a
        prev = a
    runs.append((start, prev + 1))
    img.runs = runs
    return img


def main(argv):
    args = list(argv)
    host = HOST
    if args and args[0][0].isdigit():
        host = args.pop(0)
    io = PrismEth(host)
    cmd = args[0] if args else 'read'
    if cmd == 'read':
        st = io.read()
    elif cmd == 'ui':
        st = io.ui_override(int(args[1], 16), int(args[2], 16) if len(args) > 2 else 0xff)
    elif cmd == 'reset':
        st = io.reset()
    elif cmd == 'run':
        io.run(int(args[1]) if len(args) > 1 else None)
        st = io.read()
    elif cmd == 'ping':
        t = time.time()
        for _ in range(100):
            io.read()
        print('100 round trips: %.2f ms each' % ((time.time() - t) * 10))
        return
    elif cmd == 'flash':
        sub = args[1] if len(args) > 1 else 'id'
        if sub == 'id':
            io.flash_take()
            try:
                io.spi(b'\xff\xff'); print('flash id', io.flash_id().hex(), 'status %02x' % io.flash_status())
            finally:
                io.flash_release()
        elif sub == 'read':
            a, n = int(args[2], 16), int(args[3])
            io.flash_take()
            try:
                io.spi(b'\xff\xff'); d = io.flash_read(a, n)
            finally:
                io.flash_release()
            for i in range(0, len(d), 16):
                print('%06x: %s' % (a + i, ' '.join('%02x' % b for b in d[i:i + 16])))
        elif sub == 'erase':
            io.flash_take()
            try:
                io.spi(b'\xff\xff'); io.flash_erase_block(int(args[2], 16)); print('erased the 64 KB block at 0x%x' % (int(args[2], 16) & ~0xffff))
            finally:
                io.flash_release()
        elif sub == 'write':
            base = int(args[3], 16) if len(args) > 3 else 0
            io.flash_write(base, load_image(args[2]), log=print)
        elif sub == 'release':
            print(io.flash_release())
        else:
            print(__doc__)
        return
    elif cmd == 'watch':
        quiet = float(args[1]) if len(args) > 1 else None
        print('pins as they change (%s):' % ('ctrl-C ends' if quiet is None else 'until %g s pass without one' % quiet), flush=True)
        for ev in io.events(quiet):
            print('%10.3f s  uo_out %02x  uio %02x (oe %02x)  ui_in %02x  event %d' % (ev.us / 1e6, ev.uo_out, ev.uio, ev.uio_oe, ev.ui_in, ev.events), flush=True)
        return
    else:
        print(__doc__)
        return
    print('uo_out %02x  uio %02x (oe %02x)  ui_in %02x  override value %02x mask %02x  %.3f s  flags %02x (%s%s%s)' % (
        st.uo_out, st.uio, st.uio_oe, st.ui_in, st.inputs & 0xff, (st.inputs >> 8) & 0xff, st.us / 1e6, st.flags,
        'chip in reset' if st.flags & 2 else 'chip running', ', flash bus held' if st.flags & 4 else '',
        ', subscribed' if st.flags & 1 else ''))
if __name__ == '__main__':
    main(sys.argv[1:])
