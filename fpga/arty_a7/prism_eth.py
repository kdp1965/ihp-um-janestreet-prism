#!/usr/bin/env python3
"""The Arty's host port over Ethernet for the PRISM / TinyQV build
(eth_prism.v): UDP datagrams to port 14500 at the board's address
(192.168.1.200).  Derived from the LISA build's ttlc_io.py.

    from prism_eth import PrismEth, load_image
    io = PrismEth()
    st = io.read()                          # st.uo_out, st.uio, st.uio_oe, st.ui_in, st.us, ...
    io.ui_override(value=0x01, mask=0x01)   # drive ui_in[0] high from the host; mask 0 gives JA back
    io.flash_write(0, load_image('firmware.bin'))   # chip held in reset, erase, program, verify, restart
    io.flash_read(0x10000, 64)

Command line: prism_eth.py [host] read | ui <hexvalue> <hexmask> | watch [quiet seconds] | ping
               | reset | flash id | flash read <hexaddr> <n> | flash erase <hexaddr>
               | flash write <file> [hexbase] | flash release

Protocol (prism_eth_app.v): a command byte, I with six little-endian bytes
(the host register: ui_in override value, mask, four spare); every datagram
is answered with the 20-byte status; E is the same for a change of the pins
after S.  X takes the QSPI Pmod's flash bus (the chip is held in reset), Y
gives it back (the chip restarts), T <bytes> is one SPI transaction answered
with T and the bytes read."""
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
        want = len(payload) - 1 if kind == b'T' else None
        self.drain()
        for attempt in range(self.retries):
            self.sock.sendto(payload, self.addr)
            try:
                while True:
                    data, src = self.sock.recvfrom(2048)
                    if not data:
                        continue
                    if data[0] == ord('T') and kind == b'T':
                        if len(data) - 1 == want:
                            return data[1:]
                        if self.trace:
                            print('prism_eth: a stale T reply of %d bytes skipped (%d wanted)' % (len(data) - 1, want), file=sys.stderr)
                        continue
                    if data[0] == ord('S') and len(data) >= 20:
                        st = self.parse(data)
                        if kind != b'T':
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
    def ui_override(self, value=0, mask=0):
        """ui_in bits with a 1 in mask come from value instead of Pmod JA"""
        return self.inputs((value & 0xff) | ((mask & 0xff) << 8))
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
