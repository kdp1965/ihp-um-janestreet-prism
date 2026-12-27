# An I2C master for the PRISM I2C slave chroma, on the Tiny Tapeout demo board's
# RP2350 (MicroPython): checks the echo device test/programs/i2c_slave runs on
# the chip, at the speeds in SPEEDS (10 kHz bit-banged, 100 and 400 kHz on the
# hardware block).
#
# Wiring: demo board GPIO 20 (I2C0 SDA, its ui_in[3] pin) to the test board's
# J_I2C pin 3 SDA, GPIO 21 (I2C0 SCL, ui_in[4]) to pin 4 SCL, grounds joined.
# The pull-ups are the test board's 4.7 k to VPU; JP_VPU at 3V3.  The demo
# board's firmware leaves these GPIOs as outputs driving low until this
# script reconfigures them, so the chip sees both lines low before it runs.
#
#   mpremote connect /dev/cu.usbmodemXXXX run tools/i2c_master_rp2350.py
#
# Per speed: the bus scan must show the slave alone; another address must
# NAK; PAIRS write-then-read transactions of LEN bytes, the read must return
# each written byte + 1; a second read with FIFO B empty must return 0xFF;
# a write of one byte followed by a repeated-START read (writeto with
# stop=False) must return that byte + 1.  The data patterns alternate between
# bytes with bit 7 clear (SDA stays low after each ACK) and bytes with bit 7
# set (SDA rises right after the ACK), to tell a coupling problem from a
# timing one; the tally is kept per pattern.  After any error the bus is
# recovered (nine clocks with SDA released, then a STOP) so the trials stay
# independent.

from machine import I2C, SoftI2C, Pin
import time

ADDR = 0x42
PAIRS = 40
LEN = 8
SDA, SCL = 20, 21
SPEEDS = (10_000, 100_000, 400_000)


def recover():
    """Nine SCL pulses with SDA released, then a STOP: frees a slave holding SDA."""
    scl = Pin(SCL, Pin.OPEN_DRAIN, value=1)
    sda = Pin(SDA, Pin.OPEN_DRAIN, value=1)
    time.sleep_us(20)
    for _ in range(9):
        scl.value(0); time.sleep_us(10)
        scl.value(1); time.sleep_us(10)
    sda.value(0); time.sleep_us(10)
    scl.value(1); time.sleep_us(10)
    sda.value(1); time.sleep_us(50)


def make_bus(freq):
    if freq < 50_000:
        return SoftI2C(sda=Pin(SDA), scl=Pin(SCL), freq=freq, timeout=20_000)
    return I2C(0, sda=Pin(SDA), scl=Pin(SCL), freq=freq, timeout=20_000)


def pattern(trial):
    msb = 0x80 if trial & 1 else 0x00                      # odd trials: every byte starts with a 1
    return bytes(((((trial * 7 + i) * 13 + 1) & 0x7F) | msb) for i in range(LEN))


def run(freq):
    recover()
    i2c = make_bus(freq)
    time.sleep_ms(10)
    errors = 0
    found = i2c.scan()
    print("%d kHz: scan %s" % (freq // 1000, [hex(a) for a in found]))
    if found != [ADDR]:
        errors += 1
        print("  FAIL scan: expected [%s]" % hex(ADDR))
    try:
        i2c.writeto(ADDR ^ 0x11, b"\x00")
        errors += 1
        print("  FAIL another address was ACKed")
    except OSError:
        print("  PASS another address NAKs")
    bad = [0, 0]                                           # per pattern: bit 7 clear, bit 7 set
    shown = 0
    for trial in range(PAIRS):
        data = pattern(trial)
        want = bytes((b + 1) & 0xFF for b in data)
        try:
            i2c.writeto(ADDR, data)
            time.sleep_ms(8)                               # the chip pops FIFO A and reloads FIFO B
            got = i2c.readfrom(ADDR, LEN)
        except OSError as e:
            bad[trial & 1] += 1
            if shown < 4:
                shown += 1
                print("  trial %d (%s): bus error %s" % (trial, "msb1" if trial & 1 else "msb0", e))
            recover(); i2c = make_bus(freq); time.sleep_ms(20)
            continue
        if got != want:
            bad[trial & 1] += 1
            if shown < 4:
                shown += 1
                print("  trial %d (%s): wrote %s read %s" % (trial, "msb1" if trial & 1 else "msb0", data.hex(), got.hex()))
            recover(); i2c = make_bus(freq); time.sleep_ms(20)
    errors += bad[0] + bad[1]
    print("  %s %d pairs of %d bytes: %d bad with bit 7 clear, %d bad with bit 7 set"
          % ("FAIL" if bad[0] + bad[1] else "PASS", PAIRS, LEN, bad[0], bad[1]))
    try:
        got = i2c.readfrom(ADDR, 2)                        # FIFO B is empty after the last good read
        ok = got == b"\xff\xff"
        print("  %s read with FIFO B empty: %s" % ("PASS" if ok else "FAIL", got.hex()))
        errors += 0 if ok else 1
    except OSError as e:
        errors += 1
        print("  FAIL read with FIFO B empty: %s" % e)
        recover(); i2c = make_bus(freq); time.sleep_ms(20)
    try:
        i2c.writeto(ADDR, b"\x5a", False)                  # no STOP: repeated START into the read
        got = i2c.readfrom(ADDR, 1)
        ok = got == b"\x5b"
        print("  %s repeated-START read: %s" % ("PASS" if ok else "FAIL", got.hex()))
        errors += 0 if ok else 1
    except OSError as e:
        errors += 1
        print("  FAIL repeated-START read: %s" % e)
        recover()
    return errors


total = 0
for f in SPEEDS:
    total += run(f)
    time.sleep_ms(50)
print("I2C MASTER END: %d errors" % total)
