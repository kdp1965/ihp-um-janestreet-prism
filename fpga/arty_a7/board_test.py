#!/usr/bin/env python3
"""Flash a program over Ethernet, restart TinyQV and print what it says.
   board_test.py <image> [console|debug|loop] [seconds] [port]
console: the UART on uo_out[0] (the reset divider 520: 115163 baud at 60 MHz);
debug: the debug UART on uo_out[6] (clock / 15: 4 Mbaud at 60 MHz).  Opening the port
resets the board (JP2), so it is opened first.  loop: debug plus the
Ethernet TXD to RXD loopback inside the FPGA, and on "ETH INJECT" the
bridge's frame generator sends the ring test's three frames."""
import sys, time, serial
from prism_eth import PrismEth, load_image
image = sys.argv[1]
debug = len(sys.argv) > 2 and sys.argv[2] in ('debug', 'loop')
loop  = len(sys.argv) > 2 and sys.argv[2] == 'loop'
secs  = float(sys.argv[3]) if len(sys.argv) > 3 else 5
port  = sys.argv[4] if len(sys.argv) > 4 else '/dev/ttyUSB1'
MHZ = 60
ser = serial.Serial(port, int(MHZ * 1e6 / 15) if debug else int(MHZ * 1e6 / 521), timeout=0.05)
time.sleep(1.5)
io = PrismEth()
io.flash_write(0, load_image(image), log=print)
io.debug_uart(debug)
io.eth_loopback(loop)
if loop:                                 # the frames test_ethring_verify.py's bench injects
    def crc32(data):
        crc = 0xFFFFFFFF
        for byte in data:
            crc ^= byte
            for _ in range(8):
                crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
        return [((crc ^ 0xFFFFFFFF) >> (8 * i)) & 0xFF for i in range(4)]
    frames = []
    for n, seed, bad in ((100, 0xA1, False), (80, 0xA2, True), (60, 0xA3, False)):
        p = [0xFF] * 6 + [0x02, 0, 0, 0, 0, seed] + [0x88, 0xB5] + [(seed + i * 13 + (i >> 4)) & 0xFF for i in range(14, n)]
        frames.append([0x55] * 7 + [0xD5] + p + [b ^ (0xFF if bad else 0) for b in crc32(p)])
    io.inject_load(frames)
ser.reset_input_buffer()
io.run(1)
end, buf, fired = time.time() + secs, b'', False
while time.time() < end:
    buf += ser.read(4096)
    if loop and not fired and b'ETH INJECT' in buf:
        io.inject_fire(); fired = True
    if b' END' in buf and buf.endswith(b'\n'):
        break
print(buf.decode('latin1'))
