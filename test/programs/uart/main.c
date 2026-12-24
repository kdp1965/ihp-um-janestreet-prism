/*
 * uart: the PRISM UART pair on the test board, talking to an external
 * USB-to-serial adapter cross-connected to the PMOD's TX and RX pins.
 *
 * PRISM is fractured: chroma_uart_tx (10 states) in shard 0 with FIFO A as
 * its transmit FIFO, chroma_uart_rx (5 states) in shard 1 with FIFO B as
 * its receive FIFO.  Both at BAUD (115200 by default) from the CLK_MHZ
 * clock: the transmitter's count1 counts a bit period down, the receiver's
 * count1 wraps at the bit period and the edge sampler re-centres it on every
 * falling edge of RXD, so each bit is sampled at its middle.
 *
 * What this program does: prints a banner on TXD, then echoes every byte
 * received on RXD back on TXD as byte + 1 (so a loopback in the wiring
 * cannot pass for the echo), and reports every byte (and a summary every
 * 5 s: bytes each way, the receiver's running CRC-8, the state indices) on
 * the debug UART (uo_out[6]).  Nothing is sent with the CRC trailer: host
 * bit 0 of the transmitter stays 0, so the FIFO's bytes go out as they are.
 *
 * Pins: TXD uo_out[1] (idle high), RXD ui_in[0] (idle high).  On the test
 * board that is the uo_out / ui_in pass-through sockets, NOT J_UART (which
 * is TinyQV's own UART on uo0 / ui7).  The adapter's TXD wire goes to ui0.
 *
 * Host side: uart_peer.py <baud> (the adapter at /dev/cu.usbserial-FTEIOAIE)
 * opens the Arty's UART first (that resets the chip), waits for the banner,
 * then sends single bytes, the 256 values, and 1000 / 2000-byte streams
 * and checks every echo.  Do not run the trials under board_test.py: it
 * opens the UART (reset: the PREVIOUS image runs for 1.5 s and answers)
 * before it flashes the new one.  Results 2026-12-24 (make BAUD=...):
 * 115200 (521 clocks per bit), 921600, 2 M and 3 M (20 clocks per bit) all
 * error-free; above ~115200 the firmware loop is the limit for long bursts
 * (FIFO B is 16 deep), not the chromas, so the fast trials pace the bytes.
 */

#include <stdint.h>
#include <stdbool.h>
#include <uart.h>
#include "tqv_prism.h"

extern const uint32_t chroma_uart_tx[];
extern const uint32_t chroma_uart_tx_ctrlReg;
extern const uint32_t chroma_uart_tx_pinmuxReg;
extern const uint32_t chroma_uart_rx[];
extern const uint32_t chroma_uart_rx_ctrlReg;
extern const uint32_t chroma_uart_rx_pinmuxReg;

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#ifndef BAUD
#define BAUD                    115200
#endif
#define CLK_HZ                  (CLK_MHZ * 1000000u)
#define BIT_CLOCKS              ((CLK_HZ + BAUD / 2) / BAUD)   /* 521 at 60 MHz and 115200 */
#define RDCYCLE_HZ              (CLK_HZ / 8u)                  /* rdcycle counts once per 8-clock instruction cycle */
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define CFG3_SMP_EN             (1u << 16)
#define CFG3_SMP_SRC(n)         (((n) & 0x1fu) << 17)
#define CFG3_SMP_FALL           (1u << 22)
#define CFG3_SMP_TIMER          (1u << 27)
#define CFG3_SMP_PRESET(k)      (((k) & 3u) << 12)             /* timer action presets count1 to PRELOAD >> k */
#define ALL_PINS_OFF            0x1FFFFFu                      /* every uo_out[7:1] source = 7 (off) */
#define FIFO_DEPTH              16
#ifndef BUILD_TAG
#define BUILD_TAG               ""
#endif
#ifndef ECHO_ADD
#define ECHO_ADD                1                          /* echo = byte + 1 */
#endif
#define PRISM_IRQ0              (1u << 31)

static uint32_t n_rx, n_tx;

static void dputs(const char *s) { while (*s) debug_uart_putc(*s++); }
static void dnl(void) { debug_uart_putc('\n'); }
static void dput_hex(uint32_t v, int digits)
{
    static const char hex[] = "0123456789abcdef";
    for (int d = digits - 1; d >= 0; d--)
        debug_uart_putc(hex[(v >> (d * 4)) & 0xf]);
}
static void dput_dec(uint32_t v)
{
    char buf[12]; int n = 0;
    do { buf[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) debug_uart_putc(buf[--n]);
}
static uint32_t elapsed(uint32_t since) { return (uint32_t)(read_cycle() - since); }

/* ---- the pair ------------------------------------------------------------ */

static uint32_t uart_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    /* the 16 lowest states of each table: the yosys-prism output is 32 rows,
       highest state first */
    errors = prism_load_banks(chroma_uart_tx + PRISM_BANK_STATES * PRISM_STEW_WORDS,
                              chroma_uart_rx + PRISM_BANK_STATES * PRISM_STEW_WORDS);
    prism_write(PRISM_REG_FRAC_CFG, 1);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_OUT_MASK1, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK1, 0x3);

    /* shard 0: the transmitter, TXD = cond_out[0] on uo_out[1] */
    prism_write(PRISM_REG_CFG0, chroma_uart_tx_ctrlReg);
    prism_write(PRISM_REG_PINMUX, chroma_uart_tx_pinmuxReg);
    prism_write(PRISM_REG_PRELOAD, BIT_CLOCKS - 2);                 /* count1 counts the bit down */
    prism_write(PRISM_REG_CRC_POLY, 0x07);
    prism_write(PRISM_REG_CRC, 0);
    prism_write_byte(PRISM_REG_HOST, 0);                            /* no CRC trailer */
    prism_write(PRISM_REG_FIFO_STATUS, 0);                          /* flush A */
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);

    /* shard 1: the receiver on ui_in[0], no pins */
    prism_write(SH1(PRISM_SH_CFG0), chroma_uart_rx_ctrlReg);
    prism_write(SH1(PRISM_SH_PINMUX), ALL_PINS_OFF);
    prism_write(SH1(PRISM_SH_PRELOAD), BIT_CLOCKS - 1);             /* count1 wraps at the bit period */
    prism_write(SH1(PRISM_SH_CFG2), 15u << 4);                      /* input 17 = the sampler's pending flag */
    prism_write(SH1(PRISM_SH_CFG3), CFG3_SMP_EN | CFG3_SMP_SRC(0) | CFG3_SMP_FALL | CFG3_SMP_TIMER |
                                    CFG3_SMP_PRESET(1));            /* a falling edge: count1 <= PRELOAD / 2 */
    prism_write(SH1(PRISM_SH_CONST), 0);                            /* K0 = 0: the byte cleared at the start bit */
    prism_write(SH1(PRISM_SH_CRC_POLY), 0x07);
    prism_write(SH1(PRISM_SH_CRC), 0);
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                      /* flush B */
    prism_write_byte(PRISM_REG_INT_CLR1, 0x80);

    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins(1u << 1);                                      /* TXD */
    return errors;
}

static uint32_t tx_count(void) { return PRISM_FIFO_COUNT(prism_read(PRISM_REG_FIFO_STATUS)); }
static uint32_t rx_count(void) { return PRISM_FIFO_COUNT(prism_read(SH1(PRISM_SH_FIFO_STATUS))); }

static void tx_byte(uint8_t b)
{
    while (tx_count() >= FIFO_DEPTH)
        ;
    prism_write_byte(PRISM_REG_FIFO, b);
    n_tx++;
}

static void tx_string(const char *s) { while (*s) tx_byte((uint8_t)*s++); }
static void tx_dec(uint32_t v)
{
    char buf[12]; int n = 0;
    do { buf[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) tx_byte((uint8_t)buf[--n]);
}

static void stats(void)
{
    uint32_t dbg = prism_read(PRISM_REG_DBG_STATUS);
    dputs("stats rx="); dput_dec(n_rx);
    dputs(" tx=");      dput_dec(n_tx);
    dputs(" rxcrc=");   dput_hex(prism_read(SH1(PRISM_SH_CRC)) & 0xff, 2);
    dputs(" si0=");     dput_dec(PRISM_DBGS_CURR_SI(dbg));
    dputs(" si1=");     dput_dec(PRISM_DBGS_CURR_SI(dbg >> 13));
    dputs(" ui_in=");   dput_hex(prism_read(PRISM_REG_IN_DATA) & 0xff, 2);
    dputs(" uo_out=");  dput_hex(prism_read(PRISM_REG_OUT_DATA) & 0xff, 2);
    dputs(" fifoA=");   dput_dec(tx_count());
    dputs(" fifoB=");   dput_dec(rx_count());
    dnl();
}

int main(void)
{
    uint32_t v, t_stat;

    dputs("UART START clk "); dput_dec(CLK_MHZ); dputs(" MHz, "); dput_dec(BAUD);
    dputs(" baud, "); dput_dec(BIT_CLOCKS); dputs(" clocks per bit"); dnl();
    dputs("ui_in before the chroma: "); dput_hex(prism_read(PRISM_REG_IN_DATA) & 0xff, 2); dnl();
    v = uart_setup();
    dputs(v == 0 ? "chromas loaded" : "chroma load errors"); dnl();
    delay_cycles(10 * MS_CYCLES);
    stats();

    tx_string("\r\nPRISM uart_tx (shard 0) + uart_rx (shard 1), ");
    tx_dec(BAUD); tx_string(" baud: type, it comes back" BUILD_TAG "\r\n");

    t_stat = read_cycle();
    while (1) {
        if (rx_count()) {
            uint8_t b = prism_read_byte(SH1(PRISM_SH_FIFO));
            n_rx++;
            if (n_rx <= 32) {                                       /* the first bytes in full, then only the counters:
                                                                       the debug print costs more than a 115200 bit time */
                dputs("rx "); dput_hex(b, 2);
                if (b >= 0x20 && b < 0x7f) { dputs(" '"); debug_uart_putc((char)b); debug_uart_putc('\''); }
                dnl();
            }
#ifndef ECHO_OFF
            tx_byte((uint8_t)(b + ECHO_ADD));
#endif                       /* the echo is transformed so a wiring loopback
                                                                       cannot pass for the chip's answer */
        } else if (prism_read(PRISM_REG_CTRL) & PRISM_CTRL_IRQ1) {
            prism_write_byte(PRISM_REG_INT_CLR1, 0x80);
        }
        if (prism_read(PRISM_REG_CTRL) & PRISM_IRQ0)
            prism_write_byte(PRISM_REG_INT_CLR, 0x80);
        if (elapsed(t_stat) >= 5000 * MS_CYCLES) { t_stat = read_cycle(); stats(); }
    }
}
