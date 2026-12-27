# An SPI master for the PRISM SPI slave chroma, on the Tiny Tapeout demo board's
# RP2350 (MicroPython): checks the echo device test/programs/spi_slave runs on
# the chip.
#
# Wiring (demo board pin -> test board pin, both labelled by the chip's own
# bit names): demo ui_in[1] (GPIO 18, SPI0 SCK) -> ui_in[1] SCLK; demo
# ui_in[2] (GPIO 19, SPI0 TX) -> ui_in[2] MOSI; demo ui_in[4] (GPIO 21) ->
# ui_in[0] CS; demo ui_in[3] (GPIO 20, SPI0 RX) <- uo_out[2] MISO; grounds
# joined.  Test board: J_LA_UI pins 1-3 and J_LA_UO pin 3, GND pin 5.
#
#   mpremote connect /dev/cu.usbmodemXXXX run tools/spi_master_rp2350.py
#
# The slave answers every byte one byte later with the byte + 1 (its program
# stages the answer at the per-byte interrupt), the first byte of all with
# 0xA5.  Per SCLK rate in SPEEDS and per inter-byte gap in GAPS_US (one
# transfer per byte, the gap is the firmware's staging time; 0 = one transfer
# per frame, back to back): FRAMES frames of 1..16 bytes.  Each frame's first
# answer must be the previous frame's last byte + 1.  FRAME_GAP_MS between
# frames lets the chip print the frame it just received.  CPOL 0, CPHA 1 (the
# chroma changes MISO on the rising SCLK edge); CPHA 0 is tried once at the
# lowest rate for the record; rates above PASS_SPEED are reported but do not
# count as errors.  The CRC-8 (poly 0x07) of the first frames is
# printed so it can be compared with the chip's console.

from machine import SPI, Pin
import time

SCK, MOSI, MISO, CS = 18, 19, 20, 21
SPEEDS = (100_000, 1_000_000, 2_000_000, 4_000_000, 5_000_000, 6_000_000, 8_000_000)
PASS_SPEED = 4_000_000                   # rates above this are measured for the record only
GAPS_US = (200, 50, 20, 10, 5, 0)
FRAMES = 20
FRAME_GAP_MS = 20
FIRST = 0xA5


def crc8(data):
    crc = 0
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


def pattern(i, k):
    return (i * 29 + k * 7 + 3) & 0xFF


class Master:
    def __init__(self):
        self.cs = Pin(CS, Pin.OUT, value=1)
        self.expect_first = FIRST            # what the next frame's first byte should answer
        self.errors = 0

    def frames(self, spi, gap_us, show=False):
        ok = bad = 0
        first_bad = None
        for i in range(FRAMES):
            n = 1 + (i % 16)
            tx = bytes(pattern(i, k) for k in range(n))
            rx = bytearray(n)
            self.cs.value(0)
            time.sleep_us(20)
            if gap_us:
                one = bytearray(1)
                for k in range(n):
                    spi.write_readinto(tx[k:k + 1], one)
                    rx[k] = one[0]
                    time.sleep_us(gap_us)
            else:
                spi.write_readinto(tx, rx)
            time.sleep_us(20)
            self.cs.value(1)
            expect = bytes([self.expect_first] + [(b + 1) & 0xFF for b in tx[:-1]])
            self.expect_first = (tx[-1] + 1) & 0xFF
            if bytes(rx) == expect:
                ok += 1
            else:
                bad += 1
                if first_bad is None:
                    first_bad = (i + 1, tx.hex(), bytes(rx).hex(), expect.hex())
            if show and i < 2:
                print("  frame %d: %d bytes crc %02x" % (i + 1, n, crc8(tx)))
            time.sleep_ms(FRAME_GAP_MS)      # the chip prints the frame now
        return ok, bad, first_bad


def main():
    m = Master()
    for speed in SPEEDS:
        spi = SPI(0, baudrate=speed, polarity=0, phase=1, sck=Pin(SCK), mosi=Pin(MOSI), miso=Pin(MISO))
        print("--- %d kHz, CPOL 0 CPHA 1" % (speed // 1000))
        for gap in GAPS_US:
            ok, bad, first_bad = m.frames(spi, gap, show=(gap == GAPS_US[0]))
            print("  gap %3d us: %2d ok, %2d bad" % (gap, ok, bad) + ("" if not first_bad else "   first bad: frame %d tx %s rx %s expected %s" % first_bad))
            if gap == GAPS_US[0] and speed <= PASS_SPEED:
                m.errors += bad                # the generous gap at a supported rate is the criterion
        spi.deinit()
    spi = SPI(0, baudrate=SPEEDS[0], polarity=0, phase=0, sck=Pin(SCK), mosi=Pin(MOSI), miso=Pin(MISO))
    ok, bad, first_bad = m.frames(spi, GAPS_US[0])
    print("--- %d kHz, CPOL 0 CPHA 0 (for the record): %d ok, %d bad" % (SPEEDS[0] // 1000, ok, bad))
    spi.deinit()
    print("SPI MASTER END: %d errors (CPHA 1, %d us gaps, up to %d kHz)" % (m.errors, GAPS_US[0], PASS_SPEED // 1000))


main()
