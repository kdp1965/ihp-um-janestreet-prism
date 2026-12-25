/*
 * spi: the PRISM SPI / QSPI master chroma (chroma_spi_master, 16 states,
 * unfractured) against the test board's W25Q128JVSIQ target flash.
 *
 * The chroma is a mode-0 controller on the multi-bit comm shift: one bit
 * per SCLK on a single lane or four on the quad lanes, the width chosen by
 * host bit 1 for every byte.  The board drives IO0..IO3 from uo_out[7:4]
 * through a 74LVC126 whose OE is uo_out[3] (EN_QSPI fitted), the lane
 * levels return on ui_in[4:1], SCLK is uo_out[1], CS uo_out[2], and the
 * flash's chip select goes through JP_TGT_CS.  JP_QSPI_IO1 stays open: IO1
 * is the flash's MISO in single mode and our buffer must not fight it, so
 * the quad test uses Quad Output Fast Read (6Bh: command and address on
 * one lane, data on four), not Quad I/O (EBh, which needs IO1 driven).
 *
 * What this program does, printing on TinyQV's console UART (uo_out[0]
 * tapped inside the FPGA, so a chroma owning uo_out[6:7] does not matter):
 *   1. JEDEC ID (9Fh), expected EF 40 18; status registers 1 and 2
 *   2. the 64-bit unique ID (4Bh, four dummy bytes)
 *   3. READ_BYTES bytes at ADDR with Read Data (03h), single lane
 *   4. the same with Fast Read (0Bh, one dummy byte): must match
 *   5. the same with Quad Output Fast Read (6Bh): the command, address and
 *      dummy byte on one lane, then the width switched to quad for the
 *      data phase; must match
 *   6. PROG: sector erase (20h) at the top sector, page program (02h) of a
 *      pattern, read back on one lane and on four: must match the pattern
 *   6b. QUAD_IN (JP_QSPI_IO1 fitted): Quad I/O Fast Read (EBh, address on
 *      four lanes) and Quad Input Page Program (32h, data on four lanes)
 *   7. a timing sweep: the quad read repeated at SCLK = 30, 15, 7.5 MHz
 *
 * Frame protocol (see the chroma's header): the bytes to send go into
 * FIFO B (shard 1's window, TX mode), COMPARE = bytes to read after the
 * send, host bit 0 = 1 runs the frame (CS low), the FSM parks in NEXT2
 * (going round states 2, 4, 16) when done, host bit 0 = 0 ends it (CS
 * high, interrupt); the
 * bytes read are in FIFO A, here the SRAM FIFO so a 240-byte read needs no
 * host attention.  Two rules a host must keep (found with a Saleae on the
 * board, 2026-12-24): the first bytes are in FIFO B BEFORE host bit 0
 * rises (START pops at once, an empty FIFO sends a 00 first and the flash
 * never sees the command), and a frame's whole payload is in FIFO B
 * before the frame opens (the FSM parks when FIFO B runs dry and sends
 * nothing pushed later), hence FIFO B on the SRAM FIFO for the page
 * program.  Bytes of a later phase (quad data after a single-lane command)
 * are pushed after the width change while the FSM is parked.
 *
 * Board: EN_QSPI and JP_TGT_CS on, JP_QSPI_IO1 open, ui1..ui4 rows on
 * their QSPI positions.  Run from fpga/arty_a7:
 *   /usr/local/bin/python3.11 board_test.py ../../test/spi.hex console 30 /dev/cu.usbserial-210319A288761
 * Result 2026-12-24: 755 frames, 0 failures (ID, 03h = 0Bh = 6Bh, erase,
 * program, SCLK 30 / 15 / 7.5 MHz).
 */

#include <stdint.h>
#include <stdbool.h>
#include <uart.h>
#include <gpio.h>
#include "tqv_prism.h"

extern const uint32_t chroma_spi_master[];
extern const uint32_t chroma_spi_master_ctrlReg;
extern const uint32_t chroma_spi_master_pinmuxReg;

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#ifndef SCLK_HALF
#define SCLK_HALF               4                          /* clocks per half SCLK period: 4 = 7.5 MHz at 60 MHz */
#endif
#ifndef PROG
#define PROG                    1                          /* 0: read-only, the flash is not written */
#endif
#define CLK_HZ                  (CLK_MHZ * 1000000u)
#define RDCYCLE_HZ              (CLK_HZ / 8u)
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)

/* TinyQV's GPIO_OUT_SEL (peripheral 3): bit 6 = 1 gives uo_out[6] to the peripherals (else it is the
   debug UART TX), bit 7 = 1 uo_out[7] (else a debug signal; its reset value is !ui_in[0]).  Without
   this IO2 / IO3 (uo6 / uo7) are never driven: quad reads still work (the flash drives the lanes),
   quad writes and quad addresses do not (bits 2 and 3 of every nibble read 1, the pull-ups). */
#define TQV_GPIO_OUT_SEL        (*(volatile uint32_t *)0x800000Cu)
#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define PRISM_REG_COMM_PINS     (PRISM_SHARD_BASE(0) + PRISM_SH_COMM_PINS)
#define PRISM_IRQ0              (1u << 31)
#define PRISM_REG_CONST         (PRISM_SHARD_BASE(0) + PRISM_SH_CONST)
#define CFG_FIFO_SRAM           (1u << 31)                 /* CFG0[31]: the shard's FIFO is the 2 KB SRAM FIFO */
#define FIFO_SRAM_COUNT(v)      (((v) >> 8) & 0x3fff)

#define STATE_NEXT2             4                          /* parked: sent everything, read COMPARE bytes ... */
#define STATE_NEXT_A            2                          /* ... going round NEXT_A (FIFO B), NEXT2 (reads), */
#define STATE_NEXT3             16                         /* NEXT3 (the host bit) while parked */
#ifndef LINE_LOOP
#define LINE_LOOP               0
#endif
#ifndef QUAD_IN
#define QUAD_IN                 1                          /* 0: skip EBh / 32h (IO1 an input to the flash: JP_QSPI_IO1 fitted) */
#endif
#define STATE_IDLE              0
#define FRAME                   1                          /* host bit 0: CS low, run */
#define QUAD                    2                          /* host bit 1: the next byte on four lanes */

/* COMM_PINS: [2:0] the window base (comm[base + 5 : base]), then 3 bits per
   uo_out pin p at [3p + 6 : 3p + 4] = the lane's comm bit minus the base */
#define COMM_PIN(p, bit, base)  (((bit) - (base)) << (4 + 3 * (p)))
#define COMM_PINS_SINGLE        (2u | COMM_PIN(4, 7, 2))                                   /* IO0 = uo_out[4] <- comm[7] */
#define COMM_PINS_QUAD          (2u | COMM_PIN(4, 4, 2) | COMM_PIN(5, 5, 2) | COMM_PIN(6, 6, 2) | COMM_PIN(7, 7, 2))

#define READ_BYTES              240                        /* COMPARE is 8 bits; the SRAM FIFO holds 2 KB */
#define ADDR                    0x000000u
#define PROG_ADDR               0xFF0000u                  /* the top 64 KB sector of the 16 MB part */
#define PROG_BYTES              64

static uint8_t buf1[READ_BYTES], buf2[READ_BYTES];
static uint32_t n_frames, n_fail;

/* ---- console ------------------------------------------------------------- */

static void cputs(const char *s) { while (*s) uart_putc(*s++); }   /* the SDK's uart_puts appends a newline */
static void put_hex(uint32_t v, int digits)
{
    static const char hex[] = "0123456789abcdef";
    for (int d = digits - 1; d >= 0; d--)
        uart_putc(hex[(v >> (d * 4)) & 0xf]);
}
static void put_dec(uint32_t v)
{
    char buf[12]; int n = 0;
    do { buf[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) uart_putc(buf[--n]);
}
static void put_bytes(const uint8_t *b, int n)
{
    for (int i = 0; i < n; i++) { if (i) uart_putc(' '); put_hex(b[i], 2); }
}
static uint32_t elapsed(uint32_t since) { return (uint32_t)(read_cycle() - since); }

static void verdict(const char *what, bool ok)
{
    cputs(ok ? "  PASS " : "  FAIL "); cputs(what); cputs("\r\n");
    if (!ok) n_fail++;
}

/* ---- the chroma ---------------------------------------------------------- */

static uint32_t sclk_half = SCLK_HALF;
static uint32_t sync_sel = 0;                     /* CFG0[19:18]: 0 = 2 flops, 1 = 1 flop, 2 = raw */
static uint32_t phase_cycles;                      /* rdcycle ticks from the host bit to parked, last phase */

static void set_width(bool quad)
{
    /* shift_in_sel (CFG0[1:0]): 2 = MISO on ui_in[2] for single, 1 = IO0..IO3 on ui_in[4:1] for quad */
    prism_write(PRISM_REG_CFG0, (chroma_spi_master_ctrlReg & ~3u & ~(3u << 18)) | (sync_sel << 18) | (quad ? 1u : 2u) | CFG_FIFO_SRAM);
    prism_write(PRISM_REG_COMM_PINS, quad ? COMM_PINS_QUAD : COMM_PINS_SINGLE);
}

static uint32_t spi_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_chroma(chroma_spi_master, PRISM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_PINMUX, chroma_spi_master_pinmuxReg);
    set_width(false);
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX | CFG_FIFO_SRAM);   /* FIFO B: the bytes to send, on SRAM[1]:
                                                                                a whole page-program frame fits before it opens */
    prism_write(PRISM_REG_CONST, 0xA5000000u | 0xFF);                     /* K3 = quad dummy, K0 = 0xFF */
    prism_write(PRISM_REG_PRELOAD, sclk_half - 1);
    prism_write_byte(PRISM_REG_COMPARE, 0);
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                /* flush A */
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                            /* flush B */
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins(0xFE);
    TQV_GPIO_OUT_SEL = 0xC0;                                           /* uo6 / uo7 are peripheral pins, not debug outputs */                                               /* SCLK, CS, OE, IO0..IO3 */
    return errors;
}

static uint32_t state(void) { return PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)); }
static bool parked(void) { uint32_t s = state(); return s == STATE_NEXT2 || s == STATE_NEXT_A || s == STATE_NEXT3; }

static bool wait_state(uint32_t si, uint32_t ms)
{
    uint32_t t0 = read_cycle();
    while (state() != si)
        if (elapsed(t0) >= ms * MS_CYCLES) return false;
    return true;
}

/* one phase of a frame: `n` bytes of `tx` at `quad` width, then `nread` bytes read.  The
   first phase opens the frame: its bytes must be in FIFO B BEFORE host bit 0 rises
   (START pops at once; with FIFO B empty a 00 byte went out first and the flash saw
   "00 9F").  A later phase finds the FSM parked in NEXT2 and pushes after the width
   change; the read count is set last, with FIFO B empty it would read at once. */
static bool phase(const uint8_t *tx, int n, int nread, bool quad, bool first)
{
    set_width(quad);
    if (first)
        for (int i = 0; i < n; i++) prism_write_byte(SH1(PRISM_SH_FIFO), tx[i]);
    uint32_t t_host = read_cycle();
    prism_write_byte(PRISM_REG_HOST, FRAME | (quad ? QUAD : 0));          /* CS low (or already low), the width for the next bytes */
    if (!first)
        for (int i = 0; i < n; i++) prism_write_byte(SH1(PRISM_SH_FIFO), tx[i]);
    prism_write_byte(PRISM_REG_COMPARE, (uint8_t)nread);
    /* the FSM leaves NEXT2 to send / read and comes back: wait for FIFO B empty and the read count */
    uint32_t t0 = read_cycle();
    while (!(prism_read(SH1(PRISM_SH_FIFO_STATUS)) & PRISM_FIFO_EMPTY) || prism_read_byte(PRISM_REG_COUNT2) != (uint32_t)nread ||
           !parked())
        if (elapsed(t0) >= 200 * MS_CYCLES) { cputs("  phase timeout, state "); put_dec(state()); cputs("\r\n"); return false; }
    phase_cycles = elapsed(t_host);
    return true;
}

/* one whole frame: `tx` on one lane, then `nread` bytes at `quad_read`; the bytes read land in `rx` */
static bool frame(const uint8_t *tx, int n, uint8_t *rx, int nread, bool quad_read)
{
    bool ok;
    n_frames++;
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                /* flush A */
    prism_write_byte(PRISM_REG_COMPARE, 0);                               /* the previous frame's read count must not start a read */
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    if (!quad_read || nread == 0)
        ok = phase(tx, n, nread, false, true);
    else
        ok = phase(tx, n, 0, false, true) && phase(0, 0, nread, true, false);
    set_width(false);
    prism_write_byte(PRISM_REG_HOST, 0);                                  /* end the frame: CS high, interrupt */
    if (!wait_state(STATE_IDLE, 10)) { cputs("  no end of frame\r\n"); return false; }
    uint32_t got = FIFO_SRAM_COUNT(prism_read(PRISM_REG_FIFO_STATUS));
    if (prism_read(PRISM_REG_CTRL) & PRISM_IRQ0) prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    /* FIFO A holds one byte per byte clocked on one lane (full duplex) plus the bytes read: keep the last nread */
    uint32_t want = (uint32_t)n + (uint32_t)nread;
    if (got != want) { cputs("  FIFO A has "); put_dec(got); cputs(" bytes, expected "); put_dec(want); cputs("\r\n"); ok = false; }
    for (uint32_t i = 0; i < got; i++) {
        uint8_t b = prism_read_byte(PRISM_REG_FIFO);
        if (i >= (uint32_t)n && (int)(i - n) < nread) rx[i - n] = b;
    }
    return ok;
}

/* ---- flash commands -------------------------------------------------------- */

/* a frame of two phases with bytes to send in both: `tx1` on one lane, then `txq` on four lanes,
   then `nread` bytes read on four lanes.  FIFO A keeps one byte per single-lane byte sent (full
   duplex) and the bytes read; quad-lane bytes sent are not kept. */
static bool frame2(const uint8_t *tx1, int n1, const uint8_t *txq, int nq, uint8_t *rx, int nread)
{
    bool ok;
    n_frames++;
    prism_write(PRISM_REG_FIFO_STATUS, 0);
    prism_write_byte(PRISM_REG_COMPARE, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    ok = phase(tx1, n1, 0, false, true) && phase(txq, nq, nread, true, false);
    set_width(false);
    prism_write_byte(PRISM_REG_HOST, 0);
    if (!wait_state(STATE_IDLE, 10)) { cputs("  no end of frame\r\n"); return false; }
    uint32_t got = FIFO_SRAM_COUNT(prism_read(PRISM_REG_FIFO_STATUS));
    if (prism_read(PRISM_REG_CTRL) & PRISM_IRQ0) prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    uint32_t want = (uint32_t)n1 + (uint32_t)nread;
    if (got != want) { cputs("  FIFO A has "); put_dec(got); cputs(" bytes, expected "); put_dec(want); cputs("\r\n"); ok = false; }
    for (uint32_t i = 0; i < got; i++) {
        uint8_t b = prism_read_byte(PRISM_REG_FIFO);
        if (i >= (uint32_t)n1 && (int)(i - n1) < nread) rx[i - n1] = b;
    }
    return ok;
}

/* Quad I/O Fast Read: the command on one lane, the address, the mode byte (00: no continuous
   read) and 4 dummy clocks (= 2 quad bytes) on four lanes, then the data on four lanes */
static bool quad_io_read(uint32_t addr, uint8_t *rx, int n)
{
    uint8_t cmd = 0xEB;
    uint8_t q[6] = { (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr, 0x00, 0x00, 0x00 };
    return frame2(&cmd, 1, q, 6, rx, n);
}

static bool cmd_read(uint8_t cmd, uint32_t addr, int dummy, uint8_t *rx, int n, bool quad)
{
    uint8_t tx[8]; int k = 0;
    tx[k++] = cmd;
    tx[k++] = (uint8_t)(addr >> 16); tx[k++] = (uint8_t)(addr >> 8); tx[k++] = (uint8_t)addr;
    while (dummy--) tx[k++] = 0x00;
    return frame(tx, k, rx, n, quad);
}

static uint8_t status1(void)
{
    uint8_t tx = 0x05, rx = 0xFF;
    frame(&tx, 1, &rx, 1, false);
    return rx;
}

static bool wait_ready(uint32_t ms)
{
    uint32_t t0 = read_cycle();
    while (status1() & 1)
        if (elapsed(t0) >= ms * MS_CYCLES) return false;
    return true;
}

static bool same(const uint8_t *a, const uint8_t *b, int n)
{
    for (int i = 0; i < n; i++) if (a[i] != b[i]) return false;
    return true;
}

static void show_first(const uint8_t *b)
{
    cputs("    "); put_bytes(b, 16); cputs(" ...\r\n");
}

/* the board's lane buffers and jumper rows, driven from the GPIO peripheral before
   the chroma owns the pins: OE (uo3) high and a lane driven high or low must read
   back on its ui row; OE low leaves IO2 / IO3 to their pull-ups and IO0 / IO1 to
   the rows' pull-downs (MISO is the flash's, high-Z while CS is high) */
static uint32_t lanes(void) { return (prism_read(PRISM_REG_IN_DATA) >> 1) & 0xf; }
static void line_test(void)
{
    TQV_GPIO_OUT_SEL = 0xC0;                                           /* uo6 / uo7 as peripheral (GPIO) pins */
    cputs("GPIO_OUT_SEL reads "); put_hex(TQV_GPIO_OUT_SEL, 2); cputs(" (expect c0)\r\n");
    for (int p = 1; p <= 7; p++) { set_gpio_func(p, PERI_IDX_GPIO); gpio_off(p); }
    gpio_on(2);                                                           /* CS high */
    delay_cycles(MS_CYCLES);
    cputs("line test: OE low, lanes IO3..IO0 = "); put_hex(lanes(), 1); cputs(" (expect 1100: IO2 / IO3 pull-ups)\r\n");
    gpio_on(3);                                                           /* OE high: the buffer drives the lanes */
    for (int k = 0; k < 4; k++) {
        gpio_on(4 + k); delay_cycles(MS_CYCLES);
        uint32_t hi = lanes();
        gpio_off(4 + k); delay_cycles(MS_CYCLES);
        uint32_t lo = lanes();
        cputs("  OE high, IO"); put_dec(k); cputs(" driven 1: lanes "); put_hex(hi, 1); cputs(", driven 0: "); put_hex(lo, 1);
        cputs(((hi >> k) & 1) && !((lo >> k) & 1) ? "  ok\r\n" : "  NOT FOLLOWING\r\n");
    }
    gpio_off(3);
    delay_cycles(MS_CYCLES);
}

int main(void)
{
    uint8_t tx[8], rx[16];
    uint32_t v, t0;

    cputs("\r\nSPI START clk "); put_dec(CLK_MHZ); cputs(" MHz, SCLK half period "); put_dec(SCLK_HALF);
    cputs(" clocks = "); put_dec(CLK_HZ / (2 * SCLK_HALF) / 1000); cputs(" kHz\r\n");
    v = prism_read(PRISM_REG_IN_DATA) & 0xff;
    cputs("lanes idle: ui_in "); put_hex(v, 2);
    cputs(" (IO0 "); put_dec((v >> 1) & 1); cputs(" IO1 "); put_dec((v >> 2) & 1); cputs(" IO2 "); put_dec((v >> 3) & 1);
    cputs(" IO3 "); put_dec((v >> 4) & 1); cputs("; IO2 and IO3 have pull-ups: 1 expected, 0 means the ui row is not on its QSPI position)\r\n");
    line_test();
#if LINE_LOOP
    /* LINE_LOOP=1 build: walk a 1 on uo4..uo7 with OE high, one second each, for ever (a meter on the
       buffer's pins: 74LVC126 inputs 2 / 5 / 9 / 12, outputs 3 / 6 / 8 / 11, enables 1 / 4 / 10 / 13) */
    for (int p = 1; p <= 7; p++) set_gpio_func(p, PERI_IDX_GPIO);
    gpio_on(2); gpio_on(3);                                                /* CS high, OE high */
    for (;;)
        for (int k = 0; k < 4; k++) {
            for (int j = 0; j < 4; j++) { if (j == k) gpio_on(4 + j); else gpio_off(4 + j); }
            cputs("IO"); put_dec(k); cputs(" = 1, others 0: lanes "); put_hex(lanes(), 1); cputs("\r\n");
            delay_cycles(1000 * MS_CYCLES);
        }
#endif
    cputs("starting in 2 s (time for an analyser to arm)\r\n");
    delay_cycles(2000 * MS_CYCLES);
    v = spi_setup();
    cputs(v == 0 ? "chroma loaded\r\n" : "chroma load errors\r\n");

    /* 1. JEDEC ID and the status registers */
    tx[0] = 0x9F;
    frame(tx, 1, rx, 3, false);
    cputs("JEDEC ID: "); put_bytes(rx, 3); cputs("\r\n");
    verdict("JEDEC ID EF 40 18 (Winbond W25Q128JV)", rx[0] == 0xEF && rx[1] == 0x40 && rx[2] == 0x18);
    tx[0] = 0x05; frame(tx, 1, rx, 1, false);
    tx[0] = 0x35; frame(tx, 1, rx + 1, 1, false);
    cputs("status 1 "); put_hex(rx[0], 2); cputs(" status 2 "); put_hex(rx[1], 2);
    cputs(rx[1] & 2 ? " (QE set)\r\n" : " (QE clear: quad reads will fail)\r\n");

    /* 2. the unique ID */
    tx[0] = 0x4B; tx[1] = tx[2] = tx[3] = tx[4] = 0;
    frame(tx, 5, rx, 8, false);
    cputs("unique ID: "); put_bytes(rx, 8); cputs("\r\n");

    /* 3, 4, 5: the same bytes three ways */
    bool ok = cmd_read(0x03, ADDR, 0, buf1, READ_BYTES, false);
    cputs("read 03h, "); put_dec(READ_BYTES); cputs(" bytes at "); put_hex(ADDR, 6); cputs("\r\n"); show_first(buf1);
    verdict("read data (03h) frame", ok);
    {   bool flat = true;
        for (int i = 1; i < READ_BYTES; i++) if (buf1[i] != buf1[0]) flat = false;
        if (flat) { cputs("  (every byte "); put_hex(buf1[0], 2); cputs(": a blank flash, or MISO not reaching ui_in[2])\r\n"); }
    }
    ok = cmd_read(0x0B, ADDR, 1, buf2, READ_BYTES, false);
    verdict("fast read (0Bh) equals read data", ok && same(buf1, buf2, READ_BYTES));
    if (!same(buf1, buf2, READ_BYTES)) show_first(buf2);
    ok = cmd_read(0x6B, ADDR, 1, buf2, READ_BYTES, true);
    verdict("quad output fast read (6Bh) equals read data", ok && same(buf1, buf2, READ_BYTES));
    if (!same(buf1, buf2, READ_BYTES)) show_first(buf2);

#if PROG
    /* 6. erase, program, read back */
    cputs("erase sector at "); put_hex(PROG_ADDR, 6); cputs("\r\n");
    tx[0] = 0x06; frame(tx, 1, rx, 0, false);                                 /* write enable */
    verdict("WEL set after 06h", status1() & 2);
    tx[0] = 0x20; tx[1] = PROG_ADDR >> 16; tx[2] = (PROG_ADDR >> 8) & 0xff; tx[3] = PROG_ADDR & 0xff;
    frame(tx, 4, rx, 0, false);
    t0 = read_cycle();
    ok = wait_ready(2000);
    cputs("  erase done in "); put_dec(elapsed(t0) / MS_CYCLES); cputs(" ms\r\n");
    verdict("sector erase completes", ok);
    cmd_read(0x03, PROG_ADDR, 0, buf2, PROG_BYTES, false);
    bool blank = true;
    for (int i = 0; i < PROG_BYTES; i++) if (buf2[i] != 0xFF) blank = false;
    verdict("sector reads FF after the erase", blank);

    uint8_t pat[PROG_BYTES];
    for (int i = 0; i < PROG_BYTES; i++) pat[i] = (uint8_t)(i * 7 + 0x31);
    tx[0] = 0x06; frame(tx, 1, rx, 0, false);
    {   /* page program: the command, address and data in one frame.  Every byte must be in
           FIFO B before the frame opens: once the FSM finds FIFO B empty it parks in NEXT2
           and nothing pushed later is sent (the first version pushed while it ran and
           deadlocked with 5 bytes out and FIFO B full); the SRAM FIFO holds the 68 bytes. */
        uint8_t hdr[4] = { 0x02, PROG_ADDR >> 16, (PROG_ADDR >> 8) & 0xff, PROG_ADDR & 0xff };
        n_frames++;
        prism_write(PRISM_REG_FIFO_STATUS, 0);
        set_width(false);
        prism_write_byte(PRISM_REG_COMPARE, 0);
        for (int i = 0; i < 4; i++) prism_write_byte(SH1(PRISM_SH_FIFO), hdr[i]);
        for (int i = 0; i < PROG_BYTES; i++) prism_write_byte(SH1(PRISM_SH_FIFO), pat[i]);
        prism_write_byte(PRISM_REG_HOST, FRAME);
        t0 = read_cycle();
        while (!(prism_read(SH1(PRISM_SH_FIFO_STATUS)) & PRISM_FIFO_EMPTY) || !parked())
            if (elapsed(t0) >= 200 * MS_CYCLES) break;
        prism_write_byte(PRISM_REG_HOST, 0);
        wait_state(STATE_IDLE, 10);
        prism_write(PRISM_REG_FIFO_STATUS, 0);                                /* the full-duplex bytes: not wanted */
        prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    }
    t0 = read_cycle();
    ok = wait_ready(100);
    cputs("  program done in "); put_dec(elapsed(t0) * 1000 / MS_CYCLES); cputs(" us\r\n");
    verdict("page program completes", ok);
    cmd_read(0x03, PROG_ADDR, 0, buf2, PROG_BYTES, false);
    verdict("read back (03h) equals the pattern", same(pat, buf2, PROG_BYTES));
    if (!same(pat, buf2, PROG_BYTES)) show_first(buf2);
    cmd_read(0x6B, PROG_ADDR, 1, buf2, PROG_BYTES, true);
    verdict("read back (6Bh, quad) equals the pattern", same(pat, buf2, PROG_BYTES));
    if (!same(pat, buf2, PROG_BYTES)) show_first(buf2);
#endif

#if PROG && QUAD_IN
    /* 6b. IO1 as an input to the flash (JP_QSPI_IO1 fitted): Quad I/O Fast Read (EBh, the address on
       four lanes) of the pattern, then Quad Input Page Program (32h, the data on four lanes) of a
       second pattern into the next page, read back on one lane (03h) and by EBh */
    cputs("quad I/O read (EBh) and quad input page program (32h)\r\n");
    ok = quad_io_read(PROG_ADDR, buf2, PROG_BYTES);
    verdict("quad I/O fast read (EBh) equals the pattern", ok && same(pat, buf2, PROG_BYTES));
    if (!same(pat, buf2, PROG_BYTES)) show_first(buf2);
    uint8_t pat2[PROG_BYTES];
    for (int i = 0; i < PROG_BYTES; i++) pat2[i] = (uint8_t)(0xE7 - i * 3);
    tx[0] = 0x06; frame(tx, 1, rx, 0, false);
    {
        uint32_t a = PROG_ADDR + 256;
        uint8_t hdr[4] = { 0x32, (uint8_t)(a >> 16), (uint8_t)(a >> 8), (uint8_t)a };
        ok = frame2(hdr, 4, pat2, PROG_BYTES, rx, 0);
        t0 = read_cycle();
        ok = wait_ready(100) && ok;
        cputs("  quad program done in "); put_dec(elapsed(t0) * 1000 / MS_CYCLES); cputs(" us\r\n");
        verdict("quad input page program (32h) completes", ok);
        cmd_read(0x03, a, 0, buf2, PROG_BYTES, false);
        verdict("read back (03h) equals the second pattern", same(pat2, buf2, PROG_BYTES));
        if (!same(pat2, buf2, PROG_BYTES)) show_first(buf2);
        quad_io_read(a, buf2, PROG_BYTES);                                 /* (buf1 stays the sweep's reference) */
        verdict("read back (EBh) equals the second pattern", same(pat2, buf2, PROG_BYTES));
    }
    {   /* the same 32h shape with FIFO B on the 16-deep flop FIFO: 12 data bytes */
        uint32_t a = PROG_ADDR + 512;
        uint8_t hdr[4] = { 0x32, (uint8_t)(a >> 16), (uint8_t)(a >> 8), (uint8_t)a };
        prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX);                   /* flop FIFO B */
        prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                                /* flush it */
        tx[0] = 0x06; frame(tx, 1, rx, 0, false);
        ok = frame2(hdr, 4, pat2, 12, rx, 0);
        ok = wait_ready(100) && ok;
        prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX | CFG_FIFO_SRAM);   /* back on the SRAM FIFO */
        prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);
        cmd_read(0x03, a, 0, buf2, 12, false);
        verdict("32h with FIFO B on the flop FIFO (12 bytes) equals the pattern", ok && same(pat2, buf2, 12));
        if (!same(pat2, buf2, 12)) show_first(buf2);
    }
#endif

    /* 6b. odd addresses and short reads (a file system reads 5-byte headers at sector + 5) */
    {
        uint8_t r[16];
        cputs("0x1000 03h x16:"); cmd_read(0x03, 0x1000, 0, r, 16, false); put_bytes(r, 16); cputs("\r\n");
        cputs("0x1005 03h x5: "); cmd_read(0x03, 0x1005, 0, r, 5, false); put_bytes(r, 5); cputs("\r\n");
        cputs("0x1005 EBh x5: "); quad_io_read(0x1005, r, 5); put_bytes(r, 5); cputs("\r\n");
        cputs("0x1000 EBh x16:"); quad_io_read(0x1000, r, 16); put_bytes(r, 16); cputs("\r\n");
        cputs("0x1003 6Bh x7: "); cmd_read(0x6B, 0x1003, 1, r, 7, true); put_bytes(r, 7); cputs("\r\n");
    }

    /* 7. the SCLK sweep: half periods 1, 2, 4 clocks = 30, 15, 7.5 MHz, the inputs through
       the two-flop synchronizer (CFG0[19:18] = 0) and raw.  The reads are of the page
       programmed in step 5 (the first PROG_BYTES bytes compared; address 0 is erased flash,
       0xFF, which a late sample point cannot be told on - the sweep read it until 2026-12-24).
       The chroma samples a lane at the end of SCLK high, one period after the flash launched
       the bit: the round trip (the flash's 6-7 ns, the pads and traces, on the FPGA the unconstrained fabric routing to the pads)
       must fit in a period. */
    static const uint32_t halves[3] = { 1, 2, 4 };
    uint8_t ref[PROG_BYTES];
    for (int i = 0; i < PROG_BYTES; i++) ref[i] = (uint8_t)(i * 7 + 0x31);
    for (int k = 0; k < 6; k++) {
        sclk_half = halves[k % 3];
        sync_sel = k < 3 ? 0 : 2;
        prism_write(PRISM_REG_PRELOAD, sclk_half - 1);
        cputs("SCLK "); put_dec(CLK_HZ / (2 * sclk_half) / 1000); cputs(sync_sel ? " kHz raw:" : " kHz 2ff:");
#if PROG
        const uint32_t a = PROG_ADDR;
        const uint8_t *want = ref;
        const int nwant = PROG_BYTES;
#else
        const uint32_t a = ADDR;
        const uint8_t *want = buf1;
        const int nwant = READ_BYTES;
#endif
        bool ok1 = cmd_read(0x03, a, 0, buf2, READ_BYTES, false) && same(want, buf2, nwant);
        cputs(" 03h "); put_dec(phase_cycles); cputs(" ticks");
        bool ok2 = cmd_read(0x0B, a, 1, buf2, READ_BYTES, false) && same(want, buf2, nwant);
        bool ok3 = cmd_read(0x6B, a, 1, buf2, READ_BYTES, true) && same(want, buf2, nwant);
#if QUAD_IN
        bool ok4 = quad_io_read(a, buf2, READ_BYTES) && same(want, buf2, nwant);
#endif
        cputs(ok1 ? " 03h ok" : " 03h FAIL"); cputs(ok2 ? " 0Bh ok" : " 0Bh FAIL"); cputs(ok3 ? " 6Bh ok" : " 6Bh FAIL");
#if QUAD_IN
        cputs(ok4 ? " EBh ok" : " EBh FAIL");
        if (!ok4 && (sync_sel ? sclk_half >= 2 : sclk_half >= 4)) n_fail++;
#endif
        /* expected on the FPGA board: raw inputs read right to 15 MHz, the two-flop
           synchronizer only at 7.5 MHz, 30 MHz a bit late either way (round trip 35-65 ns);
           only the expected-good legs count as failures, the rest is the measurement */
        bool expect_ok = sync_sel ? sclk_half >= 2 : sclk_half >= 4;
        cputs(expect_ok ? "\r\n" : "  (expected on the FPGA)\r\n");
        if (expect_ok && (!ok1 || !ok2 || !ok3)) n_fail++;
        if (!ok1 && expect_ok) show_first(buf2);
    }

    cputs("SPI END frames "); put_dec(n_frames); cputs(" failures "); put_dec(n_fail); cputs("\r\n");
    while (1) ;
}
