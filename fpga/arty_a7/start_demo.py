# Restart the chip on the Arty through the Ethernet bridge (192.168.1.200),
# wait for the nsh prompt on the USB console and start vgademo.
#
#   openocd -f arty_openocd.cfg -f cpld/xilinx-xc7.cfg \
#           -c "init; pld load 0 bitstreams/prism_arty_rewind60c.bit; shutdown"
#   python3 start_demo.py            (needs pyserial)
#
# NuttX is in the Pmod's flash; the bitstream is not kept by the board.
import os, sys, time, serial
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from prism_eth import PrismEth
ser = serial.Serial('/dev/cu.usbserial-210319A288761', 115200, timeout=0.05)
io = PrismEth()
io.debug_uart(False); io.eth_loopback(False); ser.reset_input_buffer(); io.run(1)
def rd(secs, until=None):
    buf, end = b'', time.time() + secs
    while time.time() < end:
        buf += ser.read(4096)
        if until and until in buf: break
    return buf.decode('latin1')
def send(c):
    for ch in c.encode() + b'\r':
        ser.write(bytes([ch])); time.sleep(0.01)
print(repr(rd(12, b'nsh> ')[-300:]))
print('pins', io.read())
send('vgademo 4000000000')
time.sleep(3)
print(repr(rd(1)[-200:]))
a = io.vga_check(); time.sleep(1); b = io.vga_check()
print(a); print(b)
