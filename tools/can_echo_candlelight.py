#!/usr/bin/env python3
# Exercises the PRISM CAN node (test/programs/can) from a candleLight USB-CAN
# adapter (gs_usb protocol) on the Mac.
#
#   /usr/local/bin/python3.11 tools/can_echo_candlelight.py [--kbit 500] [--frames 40]
#
# Waits for the node's hello frame (ID 0x7E0 "PRISM", sent every 5 s of silence),
# then sends FRAMES standard data frames of every length 0..8 and checks each
# echo: ID + 1 (mod 0x800), every data byte + 1, within a second.  Needs
# python-can with the gs_usb backend (pip install python-can gs_usb pyusb) and
# libusb (brew install libusb).

import argparse
import sys
import time

import can
import usb.core


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--kbit", type=int, default=500)
    ap.add_argument("--frames", type=int, default=40)
    ap.add_argument("--hello-wait", type=float, default=12.0)
    args = ap.parse_args()

    dev = usb.core.find(idVendor=0x1D50, idProduct=0x606F)
    if dev is None:
        sys.exit("no candleLight adapter (1d50:606f) on USB")
    # macOS: libusb reports a kernel driver on a freshly plugged stick and the
    # detach is refused (then the stick's control endpoint wedges until a
    # replug); a vendor-class device has nothing to detach, so skip the check
    if sys.platform == "darwin":
        usb.core.Device.is_kernel_driver_active = lambda self, intf: False
    bus = can.Bus(interface="gs_usb", channel=dev.product, index=0, bitrate=args.kbit * 1000)
    print("%s at %d kbit/s" % (dev.product, args.kbit))

    try:
        t0 = time.time()
        hello = None
        while time.time() - t0 < args.hello_wait:
            m = bus.recv(timeout=0.5)
            if m is None:
                continue
            if m.arbitration_id == 0x7E0 and bytes(m.data) == b"PRISM":
                hello = m
                break
            print("  other frame while waiting: id %03x %s" % (m.arbitration_id, bytes(m.data).hex()))
        if hello is None:
            print("FAIL: no hello frame from the node in %.0f s (chip program running? wiring? bit rate?)" % args.hello_wait)
            return 1
        print("PASS hello frame received: id 7e0 'PRISM' (the node transmits and we acknowledged)")

        errors = 0
        per_len = {}
        rtts = []
        for i in range(args.frames):
            dlc = i % 9
            ident = (0x100 + 37 * i) & 0x7FF
            if ident == 0x7E0:
                ident = 0x7E1
            data = bytes(((i * 13 + k * 7 + 1) & 0xFF) for k in range(dlc))
            want_id = (ident + 1) & 0x7FF
            want = bytes((b + 1) & 0xFF for b in data)
            bus.send(can.Message(arbitration_id=ident, data=data, is_extended_id=False))
            ts = time.time()
            got = None
            while time.time() - ts < 1.0:
                m = bus.recv(timeout=0.2)
                if m is None:
                    continue
                if m.is_error_frame:
                    print("  frame %d: error frame %s" % (i, m))
                    continue
                if m.arbitration_id == ident and bytes(m.data) == data:
                    continue                                   # our own frame looped by the adapter
                got = m
                break
            ok = got is not None and got.arbitration_id == want_id and bytes(got.data) == want
            per_len.setdefault(dlc, [0, 0])[0 if ok else 1] += 1
            if ok:
                rtts.append(time.time() - ts)
            else:
                errors += 1
                if got is None:
                    print("  frame %d: id %03x %s -> no echo" % (i, ident, data.hex()))
                else:
                    print("  frame %d: id %03x %s -> id %03x %s, wanted id %03x %s"
                          % (i, ident, data.hex(), got.arbitration_id, bytes(got.data).hex(), want_id, want.hex()))
            time.sleep(0.02)
        print("%s %d echo frames, %d bad" % ("FAIL" if errors else "PASS", args.frames, errors))
        print("  per DLC (ok/bad): " + "  ".join("%d:%d/%d" % (d, v[0], v[1]) for d, v in sorted(per_len.items())))
        if rtts:
            print("  round trip min %.1f ms, median %.1f ms, max %.1f ms"
                  % (min(rtts) * 1e3, sorted(rtts)[len(rtts) // 2] * 1e3, max(rtts) * 1e3))
        return 1 if errors else 0
    finally:
        bus.shutdown()


if __name__ == "__main__":
    sys.exit(main())
