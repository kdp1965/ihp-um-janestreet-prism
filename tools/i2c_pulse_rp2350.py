# Pulse one J_I2C line at a time from the Tiny Tapeout demo board's RP2350
# (MicroPython) for the chip's EDGE COUNT diagnostic: test/programs/i2c_slave
# built with  make PROJECT_NAME=i2c_edges_scl DEFS="-DEDGES=1 -DEDGES_SRC=2"
# (SCL = line A on ui2) or EDGES_SRC=0 (SDA = line B on ui0), run with
# board_test.py <hex> console 85, this script started 15 s later:
#   mpremote connect /dev/cu.usbmodemXXXX run tools/i2c_pulse_rp2350.py
# About 100 rising edges per second (10 ms period plus loop overhead: 2988
# in 30 s, so ~199 per 2 s window; open-drain, the test board's 4.7 k pull-up)
# on SCL (GPIO 21) for 30 s with SDA released, then on SDA (GPIO 20) for 30 s
# with SCL released.  The chip prints count2 every 2 s: ~100 on the pulsed
# line, 0 on the quiet one; a surplus is bounce on the read-back, a count on
# the quiet line is crosstalk.  2026-12-27 results are in the verification log.
from machine import Pin
import time
scl = Pin(21, Pin.OPEN_DRAIN, value=1)
sda = Pin(20, Pin.OPEN_DRAIN, value=1)
time.sleep(2)
for name, pin in (("SCL GPIO21", scl), ("SDA GPIO20", sda)):
    print("pulsing", name, "50 edges/s for 30 s")
    t_end = time.ticks_add(time.ticks_ms(), 30000)
    n = 0
    while time.ticks_diff(t_end, time.ticks_ms()) > 0:
        pin.value(0); time.sleep_us(5000)
        pin.value(1); time.sleep_us(5000)
        n += 1
    print("  sent", n, "rising edges")
    time.sleep(2)
print("PULSE END")
