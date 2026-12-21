#!/usr/bin/env python3
"""A terminal on the PRISM's USB low-speed device: NuttX's /dev/ttyUSB0
(arch/risc-v/src/tinyqv/tinyqv_usbser.c) or the usbdev test program.

The console travels in two vendor control requests on endpoint 0 (low speed
has no bulk endpoints and the usb_ls chroma does not tell endpoints apart):

  bmRequestType 0xC0, bRequest 1: GET up to 64 bytes of pending output
  bmRequestType 0x40, bRequest 2: SET, the data stage is input, at most 7
      bytes (an 8-byte data packet is byte for byte a SETUP packet)

    python3 tools/usbterm.py                      interactive; Ctrl-] leaves
    python3 tools/usbterm.py --cmd 'help' [--cmd 'free'] [--secs 3]
                                                  scripted: send, print what came

Needs libusb (brew install libusb) and pyusb.  Homebrew's python3 takes
packages only in a venv: `python3 -m venv .venv && .venv/bin/pip install
pyusb` at the repository root, and the script switches to that venv by
itself when pyusb is missing.  The device is vendor 0x1209 product 0x0001;
it is claimed by no driver, so libusb opens it as it is.
"""
import sys, time, select, os

def _have_pyusb():
    try:
        import usb.core
        import usb.backend.libusb1
        return usb.backend.libusb1.get_backend() is not None
    except ModuleNotFoundError:
        return False


if not _have_pyusb():
    # Homebrew's python3 takes packages only in a venv, and an arm64 python
    # needs an arm64 libusb (brew install libusb).  Try the interpreters
    # that may have both: the repository's .venv, then /usr/local's 3.11.
    here = os.path.dirname(os.path.abspath(__file__))
    for cand in (os.path.join(here, '..', '.venv', 'bin', 'python'),
                 '/usr/local/bin/python3.11'):
        if os.path.exists(cand) and \
           os.path.realpath(cand) != os.path.realpath(sys.executable) and \
           os.environ.get('USBTERM_TRIED', '').find(cand) < 0:
            os.environ['USBTERM_TRIED'] = os.environ.get('USBTERM_TRIED', '') + ':' + cand
            os.execv(cand, [cand] + sys.argv)
    sys.exit('pyusb with a libusb backend is missing: brew install libusb; '
             'python3 -m venv .venv && .venv/bin/pip install pyusb')

import usb.core

VID, PID = 0x1209, 0x0001
GET, SET = 1, 2
MAX_SET = 7


def find():
    d = usb.core.find(idVendor=VID, idProduct=PID)
    if d is None:
        sys.exit('no PRISM USB device (vendor 0x1209 product 0x0001) on the bus')
    return d


def get(d, n=64):
    try:
        return bytes(d.ctrl_transfer(0xC0, GET, 0, 0, n, timeout=500))
    except usb.core.USBError as e:
        return b''


def put(d, data):
    for i in range(0, len(data), MAX_SET):
        d.ctrl_transfer(0x40, SET, 0, 0, data[i:i + MAX_SET], timeout=500)


def scripted(cmds, secs):
    d = find()
    out = get(d) + get(d)                      # whatever was pending (a prompt)
    total = 0
    t0 = time.time()
    for c in cmds:
        put(d, c.encode() + b'\r')
        end = time.time() + secs
        last = time.time()
        while time.time() < end:
            r = get(d)
            if r:
                out += r
                total += len(r)
                last = time.time()
            else:
                time.sleep(0.005)
    sys.stdout.write(out.decode('latin1'))
    sys.stdout.write('\n[%d bytes in %.1f s]\n' % (total, time.time() - t0))
    sys.stdout.flush()


def term():
    import termios, tty
    d = find()
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    tty.setraw(fd)
    sys.stdout.write('[usbterm: Ctrl-] leaves]\r\n')
    sys.stdout.flush()
    try:
        idle = 0
        while True:
            busy = False
            if select.select([fd], [], [], 0)[0]:
                data = os.read(fd, MAX_SET)
                if b'\x1d' in data:
                    break
                put(d, data)                       # the device echoes and maps CR to LF
                busy = True
            r = get(d)
            if r:
                os.write(1, r)
                busy = True
            if busy:
                idle = 0
            else:
                idle = min(idle + 1, 10)
                time.sleep(0.002 * idle)       # 2 ms .. 20 ms between polls when quiet
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        sys.stdout.write('\r\n')


if __name__ == '__main__':
    args = sys.argv[1:]
    cmds, secs = [], 2.0
    while args:
        a = args.pop(0)
        if a == '--cmd':
            cmds.append(args.pop(0))
        elif a == '--secs':
            secs = float(args.pop(0))
        else:
            sys.exit(__doc__)
    if cmds:
        scripted(cmds, secs)
    else:
        term()
