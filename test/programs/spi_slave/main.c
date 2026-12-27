/*
 * spi_slave: the PRISM SPI slave chroma (chroma_spislave, 7 states,
 * unfractured) as an echo device, driven by an external SPI master.
 *
 * Pins (the chroma's): CSB = ui_in[0], SCLK = ui_in[1], MOSI = ui_in[2],
 * MISO = uo_out[2] (cond_out[0]).  On the test board they are J_LA_UI pins
 * 1, 2, 3 and J_LA_UO pin 3 (or the J_UI / J_UO pass-through sockets), GND
 * on pin 5; no row shunt on the ui1 / ui2 rows, JP_OD_B off.  Mode: SCLK
 * idle low, MOSI sampled on the rising edge, MISO changes on the rising
 * edge (the master samples it on the falling edge: CPOL 0, CPHA 1).
 *
 * Protocol: the slave answers each byte one byte later with the byte + 1
 * (the TX byte is staged in PRELOAD by this program at the interrupt the
 * chroma raises after every received byte, so the master must leave a gap
 * between bytes long enough for that: the master script sweeps the gap).
 * Frames are printed at their end (CS high for 100 us), which takes a few
 * hundred microseconds the master must also allow before its next frame.  The first byte of the very first frame returns
 * 0xA5.  Received bytes also land in FIFO A with a CRC-8 (poly 0x07) over
 * their bits; at the end of each frame (CS high) the FIFO is drained and
 * compared with the COMM bytes, and the CRC is printed, then preset to 0.
 *
 * Master: tools/spi_master_rp2350.py on the Tiny Tapeout demo board (SPI0:
 * GPIO 18 SCK, 19 MOSI, 20 MISO, 21 CS = its ui_in[1], [2], [3], [4] pins):
 *   mpremote connect /dev/cu.usbmodemXXXX run tools/spi_master_rp2350.py
 * Chip side, from fpga/arty_a7:
 *   /usr/local/bin/python3.11 board_test.py ../../test/spi_slave.hex console 90 /dev/cu.usbserial-210319A288761
 */

#include <stdint.h>
#include <stdbool.h>
#include <uart.h>
#include <gpio.h>
#include "tqv_prism.h"

extern const uint32_t chroma_spislave[];
extern const uint32_t chroma_spislave_ctrlReg;
extern const uint32_t chroma_spislave_pinmuxReg;

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#define CLK_HZ                  (CLK_MHZ * 1000000u)
#define RDCYCLE_HZ              (CLK_HZ / 8u)                          /* rdcycle counts instruction cycles */
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)

#define FIRST_REPLY             0xA5
#define MAX_FRAME               64

static void cputs(const char *s) { while (*s) uart_putc(*s++); }
static void put_hex(uint32_t v, int digits)
{
    static const char hex[] = "0123456789abcdef";
    for (int i = digits - 1; i >= 0; i--) uart_putc(hex[(v >> (4 * i)) & 0xf]);
}
static void put_dec(uint32_t v)
{
    char buf[12]; int i = sizeof buf;
    buf[--i] = 0;
    do { buf[--i] = '0' + v % 10; v /= 10; } while (v);
    cputs(buf + i);
}
static uint32_t elapsed(uint32_t since) { return (uint32_t)(read_cycle() - since); }

static uint32_t slave_setup(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    uint32_t errors = prism_load_chroma(chroma_spislave, PRISM_STATES);
    prism_write(PRISM_REG_CFG0, chroma_spislave_ctrlReg);
    prism_write(PRISM_REG_PINMUX, chroma_spislave_pinmuxReg);
    prism_write(PRISM_REG_FIFO_STATUS, 0);                               /* flush */
    prism_write(PRISM_REG_CRC_POLY, 0x07);
    prism_write(PRISM_REG_CRC, 0);
    prism_write(PRISM_REG_PRELOAD, FIRST_REPLY);                         /* the first byte's answer */
    prism_write_byte(PRISM_REG_INT_CLR, 0xC0);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins(1u << 2);                                            /* uo_out[2]: MISO */
    return errors;
}

int main(void)
{
    cputs("\r\nSPI SLAVE START\r\n");
    uint32_t errors = slave_setup();
    cputs(errors ? "  FAIL" : "  PASS"); cputs(" chroma loaded\r\n");
    for (uint32_t t0 = read_cycle(); elapsed(t0) < MS_CYCLES; ) ;
    uint32_t in = prism_read(PRISM_REG_IN_DATA);
    cputs("  idle levels: CS "); put_dec(in & 1); cputs(" SCLK "); put_dec((in >> 1) & 1);
    cputs(" MOSI "); put_dec((in >> 2) & 1); cputs(" (CS should be 1 once the master runs)\r\n");

    uint8_t frame[MAX_FRAME];
    uint32_t n = 0, frames = 0, bytes = 0, fifo_mismatch = 0, fifo_count_bad = 0, overlong = 0, print_max = 0;
    uint32_t last_irq = read_cycle();
    bool in_frame = false;

    while (1) {
        if (prism_read(PRISM_REG_CTRL) & (1u << 31)) {                  /* a byte came in */
            uint8_t rx = prism_read_byte(PRISM_REG_COMM);
            prism_write_byte(PRISM_REG_INT_CLR, 0xC0);
            prism_write(PRISM_REG_PRELOAD, (rx + 1) & 0xFF);             /* the answer, one byte later */
            if (n < MAX_FRAME) frame[n] = rx; else overlong++;
            n++; bytes++;
            in_frame = true;
            last_irq = read_cycle();
            continue;
        }
        if (in_frame && (prism_read(PRISM_REG_IN_DATA) & 1) && elapsed(last_irq) > MS_CYCLES / 10) {
            /* CS high for 100 us after the last byte: the frame is over */
            uint32_t crc = prism_read(PRISM_REG_CRC);
            prism_write(PRISM_REG_CRC, 0);
            /* the RX FIFO (16 bytes) holds the same bytes: drain and compare */
            uint32_t st = prism_read(PRISM_REG_FIFO_STATUS), count = (st >> 8) & 0x3FFF, bad = 0;
            if (count != n) fifo_count_bad++;
            for (uint32_t i = 0; i < count; i++) {
                uint8_t b = prism_read_byte(PRISM_REG_FIFO);
                if (i >= n || b != frame[i < MAX_FRAME ? i : 0]) bad++;
            }
            fifo_mismatch += bad;
            frames++;
            uint32_t t_print = read_cycle();
            cputs("frame "); put_dec(frames); cputs(": "); put_dec(n); cputs(" bytes, crc "); put_hex(crc & 0xFF, 2);
            cputs(":");
            for (uint32_t i = 0; i < n && i < MAX_FRAME; i++) { uart_putc(' '); put_hex(frame[i], 2); }
            if (count != n || bad) { cputs("  FIFO "); put_dec(count); cputs(" bytes, "); put_dec(bad); cputs(" differ"); }
            cputs("\r\n");
            if (elapsed(t_print) > print_max) print_max = elapsed(t_print);
            if ((frames % 32) == 0) {
                cputs("totals: "); put_dec(frames); cputs(" frames, "); put_dec(bytes); cputs(" bytes, FIFO mismatches ");
                put_dec(fifo_mismatch); cputs(", FIFO count wrong "); put_dec(fifo_count_bad);
                cputs(", bytes past "); put_dec(MAX_FRAME); cputs(": "); put_dec(overlong);
                cputs(", longest frame print "); put_dec(print_max * 1000 / MS_CYCLES); cputs(" us\r\n");
            }
            n = 0;
            in_frame = false;
        }
    }
}
