#!/usr/bin/env python3
"""Flash a program over Ethernet, restart TinyQV and print what it says.
   board_test.py <image> [console|debug|loop] [seconds] [port]
console: the UART on uo_out[0] (108108 baud at 60 MHz); debug: the debug
UART on uo_out[6] (clock / 16: 3.75 Mbaud at 60 MHz).  Opening the port
resets the board (JP2), so it is opened first.  loop: debug plus the
Ethernet TXD to RXD loopback inside the FPGA."""
import sys, time, serial
from prism_eth import PrismEth, load_image
image = sys.argv[1]
debug = len(sys.argv) > 2 and sys.argv[2] in ('debug', 'loop')
loop  = len(sys.argv) > 2 and sys.argv[2] == 'loop'
secs  = float(sys.argv[3]) if len(sys.argv) > 3 else 5
port  = sys.argv[4] if len(sys.argv) > 4 else '/dev/ttyUSB1'
MHZ = 60
ser = serial.Serial(port, int(MHZ * 1e6 / 16) if debug else int(115200 * MHZ / 64), timeout=0.05)
time.sleep(1.5)
io = PrismEth()
io.flash_write(0, load_image(image), log=print)
io.debug_uart(debug)
io.eth_loopback(loop)
ser.reset_input_buffer()
io.run(1)
end, buf = time.time() + secs, b''
while time.time() < end:
    buf += ser.read(4096)
    if b' END' in buf and buf.endswith(b'\n'):
        break
print(buf.decode('latin1'))
