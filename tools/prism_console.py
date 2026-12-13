#!/usr/bin/env python3
"""The NuttX console of the PRISM chip, with a file server for it.

A terminal on the chip's console that also serves a directory of this
computer to the chip: prismtui's ls, cat and load <file> read it through the
console link (the TQVFS frames of the prism-tui project's tqv.py, whose
Serial and HostFs classes these are).  Needs nothing but Python 3.8+; the
demo board route also needs mpremote.

    tools/prism_console.py                     the Arty's USB serial port
    tools/prism_console.py --port /dev/cu.usbserial-XXXX
    tools/prism_console.py --demoboard         through the Tiny Tapeout demo
                                               board's RP2350 (the VGA
                                               blanking-line console and the
                                               UART, tools/vga_console_rp2350.py)
    --fs-root DIR      the directory served (default chromas: the peripheral
                       files, and the compiled chromas in output/)
    --no-fs            terminal only

Ctrl-] leaves.  Opening the Arty's port restarts NuttX there.
"""

import argparse
import glob
import os
import select
import subprocess
import sys
import termios
import time
import tty

HERE = os.path.dirname(os.path.abspath(__file__))
DETACH = 0x1D


class BoardError(Exception):
    pass


class Serial:
    """The subset of a serial port this needs, on a raw file descriptor."""

    def __init__(self, path):
        try:
            self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        except OSError as e:
            raise BoardError("cannot open %s: %s" % (path, e.strerror))
        self.path = path
        try:
            attrs = termios.tcgetattr(self.fd)
        except termios.error as e:
            os.close(self.fd)
            raise BoardError("%s is not a serial port: %s" % (path, e))
        self._saved = list(attrs)
        cc = list(attrs[6])
        cc[termios.VMIN] = 0
        cc[termios.VTIME] = 0
        # Fully raw: no translation, no echo, no flow control.  The board is USB
        # CDC so the line speed is ignored, but something has to be set.
        termios.tcsetattr(self.fd, termios.TCSANOW, [
            0, 0, termios.CS8 | termios.CREAD | termios.CLOCAL, 0,
            termios.B115200, termios.B115200, cc])

    def write(self, data, timeout=10.0):
        view = memoryview(data)
        deadline = time.monotonic() + timeout
        while view:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise BoardError("timed out writing to %s" % self.path)
            _, writable, _ = select.select([], [self.fd], [], remaining)
            if not writable:
                continue
            try:
                view = view[os.write(self.fd, view):]
            except BlockingIOError:
                pass

    def read(self, timeout):
        if timeout > 0:
            readable, _, _ = select.select([self.fd], [], [], timeout)
            if not readable:
                return b""
        try:
            return os.read(self.fd, 65536)
        except (BlockingIOError, OSError):
            return b""

    def close(self):
        try:
            termios.tcsetattr(self.fd, termios.TCSANOW, self._saved)
        except (termios.error, OSError):
            pass
        os.close(self.fd)


# Requests arrive wrapped in an APC string (ESC _ ... ESC \) so that a
# design probing a plain terminal - no tqv.py, e.g. the web console -
# leaves nothing on screen: terminals discard APC strings silently.
FS_MARK = b"\x1b_\x05TQVFS\x05"
FS_TERM_LEN = 2                 # the closing ESC backslash
FS_RESP = b"\x06"
FS_MAX_HANDLES = 8              # must match tqv_fs.h
FS_MAX_PAYLOAD = 4096           # sanity bound on a WRITE we will buffer
# Payload bytes sent as 0x1a, byte + 0x20: XON / XOFF and the escape itself
# (tqv.py's set), and Ctrl-] and Ctrl-C, which the demo board's terminal
# loop (vga_console_rp2350.py) and MicroPython act on
FS_ESCAPED = (0x11, 0x13, 0x1a, 0x1d, 0x03)
FS_BURST = 32
FS_BURST_GAP = 0.006


class HostFs:
    """Serves a directory to the design over the console link.

    The design frames requests as \\x05TQVFS\\x05<VERB> <args>\\n[payload]
    and we answer \\x06<status><4 hex len>\\n<payload>.  feed() is handed
    every byte the design says and returns the subset the terminal should
    see: while a request is being collected nothing is displayed, so the
    frames stay invisible to the user.

    Everything resolves inside root - a path escaping it (via .. or a
    leading /) is refused rather than clamped, so a design cannot reach
    the rest of the disk.
    """

    def __init__(self, root, port, verbose=False):
        self.root = os.path.realpath(root)
        self.port = port
        self.verbose = verbose
        self.handles = {}
        self.reset()

    def reset(self):
        self.state = "idle"     # idle -> req -> [payload] -> term -> idle
        self.pending = b""      # request line (or payload) being collected
        self.hold = b""         # possible partial marker held back
        self.want = 0           # payload bytes still to collect
        self.term = 0           # terminator bytes still to swallow
        self.args = None
        self.payload = b""

    def close_all(self):
        for f in self.handles.values():
            try:
                f.close()
            except OSError:
                pass
        self.handles = {}

    def log(self, msg):
        if self.verbose:
            sys.stderr.write("  fs: %s\r\n" % msg)

    # -- path safety -------------------------------------------------
    def _resolve(self, rel):
        rel = rel.strip()
        if rel in ("", "."):
            return self.root
        p = os.path.realpath(os.path.join(self.root, rel.lstrip("/")))
        if p != self.root and not p.startswith(self.root + os.sep):
            raise ValueError("path outside the served root")
        return p

    # -- the byte stream ---------------------------------------------
    def feed(self, data):
        """Consume design output; return what the terminal should show."""
        out = bytearray()
        data = self.hold + data
        self.hold = b""

        while data:
            if self.state == "idle":
                idx = data.find(FS_MARK)
                if idx < 0:
                    # Hold back a trailing partial marker so a frame split
                    # across two reads is still recognised
                    keep = 0
                    for n in range(1, len(FS_MARK)):
                        if data.endswith(FS_MARK[:n]):
                            keep = n
                    if keep:
                        self.hold = data[-keep:]
                        data = data[:-keep]
                    out += data
                    break
                out += data[:idx]
                data = data[idx + len(FS_MARK):]
                self.state = "req"
                continue

            if self.state == "req":
                idx = data.find(b"\n")
                if idx < 0:
                    self.pending += data
                    break
                line = (self.pending + data[:idx]).decode("utf-8", "replace")
                data = data[idx + 1:]
                self.pending = b""
                self.args = line.split()
                self.payload = b""
                nbytes = self._payload_bytes(self.args)
                if nbytes > 0:
                    self.state = "payload"
                    self.want = nbytes
                else:
                    self.state = "term"
                    self.term = FS_TERM_LEN
                continue

            if self.state == "payload":
                take = min(self.want, len(data))
                self.pending += data[:take]
                data = data[take:]
                self.want -= take
                if self.want == 0:
                    self.payload, self.pending = self.pending, b""
                    self.state = "term"
                    self.term = FS_TERM_LEN
                continue

            # swallow the APC terminator, then answer
            take = min(self.term, len(data))
            data = data[take:]
            self.term -= take
            if self.term == 0:
                args, self.args = self.args, None
                payload, self.payload = self.payload, b""
                self.state = "idle"
                self._serve(args, payload)

        return bytes(out)

    def busy(self):
        """True while a frame is half-collected (keyboard stays parked)."""
        return self.state != "idle"

    @staticmethod
    def _payload_bytes(args):
        if len(args) >= 3 and args[0] == "WRITE":
            try:
                return max(0, min(int(args[2]), FS_MAX_PAYLOAD))
            except ValueError:
                return 0
        return 0

    # -- request handling --------------------------------------------
    @staticmethod
    def _escape(payload):
        """Protect bytes the RP2350 bridge eats on the way to the design.

        run_tinyqv.py watches everything it forwards for Ctrl-Q (0x11):
        it swallows every one, and 0x11 followed by 'q' STOPS the design.
        Binary files are full of 0x11, so reading one used to corrupt the
        data and could kill the run outright.  Escape it (and 0x13, in
        case anything downstream ever does XON/XOFF) as 0x1a followed by
        the byte plus 0x20, which lands on printable characters.
        """
        if not any(b in FS_ESCAPED for b in payload):
            return payload                  # the common case, untouched
        out = bytearray()
        for b in payload:
            if b in FS_ESCAPED:
                out += bytes((0x1a, b + 0x20))
            else:
                out.append(b)
        return bytes(out)

    def _reply(self, ok, payload=b""):
        if isinstance(payload, str):
            payload = payload.encode("utf-8", "replace")
        # The length is the DECODED byte count: the design unescapes as
        # it reads and stops when it has that many.
        header = b"%s%s%04x\n" % (FS_RESP, b"+" if ok else b"-", len(payload))
        data = header + self._escape(payload)
        # Paced a little under the UART's rate: the chip has 512 bytes of
        # receive buffer and a reader that looks every 10 ms
        for i in range(0, len(data), FS_BURST):
            self.port.write(data[i:i + FS_BURST])
            time.sleep(FS_BURST_GAP)

    def _file(self, args, idx=1):
        f = self.handles.get(int(args[idx]))
        if f is None:
            raise KeyError("bad handle")
        return f

    def _serve(self, args, payload):
        if not args:
            return
        verb = args[0]
        try:
            if verb == "PING":
                self._reply(True, "tqvfs 1 %s" % os.path.basename(self.root))
            elif verb == "LIST":
                self._reply(True, self._list(args[1] if len(args) > 1 else "."))
            elif verb == "OPEN":
                self._reply(True, "%d" % self._open(args[1],
                                                    " ".join(args[2:])))
            elif verb == "CLOSE":
                h = int(args[1])
                self._file(args).close()
                del self.handles[h]
                self._reply(True)
            elif verb == "READ":
                self._reply(True, self._file(args).read(int(args[2])))
            elif verb == "WRITE":
                self.log("WRITE %d bytes %r" % (len(payload), payload[:72]))
                self._reply(True, "%d" % self._file(args).write(payload))
            elif verb == "SEEK":
                f = self._file(args)
                f.seek(int(args[2]), int(args[3]))
                self._reply(True, "%d" % f.tell())
            else:
                self._reply(False, "unknown verb %s" % verb)
        except (OSError, ValueError, KeyError, IndexError) as e:
            self.log("%s -> %s" % (" ".join(args), e))
            self._reply(False, str(e))

    def _list(self, rel):
        path = self._resolve(rel)
        rows = []
        for name in sorted(os.listdir(path)):
            full = os.path.join(path, name)
            if os.path.isdir(full):
                rows.append("d 0 %s" % name)
            else:
                try:
                    rows.append("f %d %s" % (os.path.getsize(full), name))
                except OSError:
                    continue
        return "".join(r + "\n" for r in rows)

    def _open(self, mode, rel):
        if len(self.handles) >= FS_MAX_HANDLES:
            raise OSError("too many open files")
        mode = mode.replace("b", "") + "b"      # always binary on this side
        if mode not in ("rb", "wb", "ab", "r+b", "w+b", "a+b"):
            raise ValueError("bad mode")
        path = self._resolve(rel)
        if mode[0] in "wa":
            parent = os.path.dirname(path)
            if parent and not os.path.isdir(parent):
                os.makedirs(parent, exist_ok=True)
        f = open(path, mode)
        for h in range(FS_MAX_HANDLES):
            if h not in self.handles:
                self.handles[h] = f
                self.log("%s %s -> handle %d" % (mode, rel, h))
                return h
        raise OSError("no free handle")


def demoboard_start(port, mpremote):
    """Put the demo board's RP2350 into its console loop (vc.term())."""
    try:
        s = Serial(port)
        s.write(bytes([DETACH]))        # leave a console that is still running
        time.sleep(0.8)
        s.close()
    except BoardError:
        pass
    script = os.path.join(HERE, "vga_console_rp2350.py")
    for args in (["exec", "tt.shuttle.tt_um_prism_snoop_hiz.enable()"],
                 ["run", script]):
        r = subprocess.run([mpremote, "connect", port, "resume"] + args,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if r.returncode != 0:
            raise BoardError("mpremote %s failed:\n%s" %
                             (args[0], r.stdout.decode("utf-8", "replace")))


def console(port, fs, demoboard):
    stdin_fd = sys.stdin.fileno()
    interactive = os.isatty(stdin_fd)
    saved = termios.tcgetattr(stdin_fd) if interactive else None
    if interactive:
        tty.setraw(stdin_fd)
    try:
        if demoboard:
            port.write(b"\r\nvc.term()\r\n")
        eof = False
        while True:
            fds = [port.fd] if eof or (fs is not None and fs.busy()) else [port.fd, stdin_fd]
            readable, _, _ = select.select(fds, [], [], 0.05)
            if port.fd in readable:
                data = port.read(0)
                if fs is not None:
                    data = fs.feed(data)
                if data:
                    os.write(1, data)
            if stdin_fd in readable:
                keys = os.read(stdin_fd, 256)
                if not keys:
                    eof = True          # piped input ran out: keep showing output
                    continue
                if DETACH in keys:
                    keys = keys[:keys.index(DETACH)]
                    if keys:
                        port.write(keys)
                    break
                port.write(keys)
    finally:
        if demoboard:
            try:
                port.write(bytes([DETACH]))
            except BoardError:
                pass
        if interactive:
            termios.tcsetattr(stdin_fd, termios.TCSADRAIN, saved)
        if fs is not None:
            fs.close_all()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--port")
    ap.add_argument("--demoboard", action="store_true")
    ap.add_argument("--fs-root", default=os.path.join(HERE, "..", "chromas"))
    ap.add_argument("--no-fs", action="store_true")
    ap.add_argument("--mpremote", default="mpremote")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    path = args.port
    if path is None:
        found = sorted(glob.glob("/dev/cu.usbmodem*" if args.demoboard else "/dev/cu.usbserial-*"))
        if not found:
            sys.exit("no %s port: give --port" % ("demo board" if args.demoboard else "USB serial"))
        path = found[0] if args.demoboard else found[-1]
    try:
        if args.demoboard:
            demoboard_start(path, args.mpremote)
        port = Serial(path)
    except BoardError as e:
        sys.exit(str(e))
    fs = None
    if not args.no_fs:
        if not os.path.isdir(args.fs_root):
            sys.exit("%s is not a directory: give --fs-root" % args.fs_root)
        fs = HostFs(args.fs_root, port, args.verbose)
    sys.stderr.write("-- %s, serving %s, Ctrl-] leaves --\r\n" %
                     (path, fs.root if fs else "no files"))
    try:
        console(port, fs, args.demoboard)
    except BoardError as e:
        sys.stderr.write("\r\n%s\r\n" % e)
    finally:
        port.close()
        sys.stderr.write("\r\n")


if __name__ == "__main__":
    main()
