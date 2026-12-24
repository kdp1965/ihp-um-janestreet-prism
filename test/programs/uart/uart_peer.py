#!/usr/bin/env python3
# The host side of test/programs/uart: the echo trials against the program already in
# flash (board_test.py <hex> debug 3 first).  The Arty's UART is opened first (opening it
# resets the chip), the adapter second; no bridge traffic.  uart_peer.py [baud] [adapter port]
import serial, time, sys
BAUD = int(sys.argv[1]) if len(sys.argv) > 1 else 115200
PORT = sys.argv[2] if len(sys.argv) > 2 else '/dev/cu.usbserial-FTEIOAIE'
FAST = BAUD > 230400   # the firmware loop (7.5 MIPS) cannot drain a long burst faster than ~115200: bursts of 16 then
dbg = serial.Serial('/dev/cu.usbserial-210319A288761', 4000000, timeout=0.05)
ser = serial.Serial(PORT, BAUD, timeout=0.05)
log = b''; t0 = time.time(); banner = b''   # log: the debug UART, if the bridge left it selected
while time.time() - t0 < 6:
    log += dbg.read(65536); banner += ser.read(1024)
    if b'comes back' in banner: break
print('%d baud: banner %d bytes after %.1f s: %r' % (BAUD, len(banner), time.time() - t0, banner[-40:]))
def trial(name, data, gap=0.0):
    global log
    ser.reset_input_buffer()
    if gap:
        for b in data: ser.write(bytes([b])); time.sleep(gap)
    else: ser.write(data)
    got = b''; t = time.time()
    while len(got) < len(data) and time.time() - t < 3.0: got += ser.read(4096); log += dbg.read(65536)
    time.sleep(0.2); extra = ser.read(4096); log += dbg.read(65536)
    want = bytes((x + 1) & 0xff for x in data)
    ok = got == want
    print('%-26s sent %4d got %4d %s%s' % (name, len(data), len(got), 'OK' if ok else 'MISMATCH at %s' %
          next((i for i in range(min(len(got), len(want))) if got[i] != want[i]), 'end'), ' +%d extra' % len(extra) if extra else ''))
trial('single byte', b'U')
trial('short text', b'Hello, PRISM!\r\n')
trial('256 values, paced 2 ms', bytes(range(256)), gap=0.002)
if FAST:
    trial('16-byte burst (the FIFO)', bytes(range(0x30, 0x40)))
    trial('256 values, paced 0.3 ms', bytes(range(256)), gap=0.0003)
    trial('2000 bytes, paced 0.3 ms', bytes((i * 13 + 5) & 0xff for i in range(2000)), gap=0.0003)
else:
    trial('256 values, burst', bytes(range(256)))
    trial('1000-byte burst', bytes((i * 7 + 3) & 0xff for i in range(1000)))
    trial('2000 bytes, paced 1 ms', bytes((i * 13 + 5) & 0xff for i in range(2000)), gap=0.001)

