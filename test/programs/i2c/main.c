/*
 * i2c: the PRISM I2C master chroma (chroma_i2c_master, 25 states,
 * unfractured) driving an SSD1306 128 x 64 OLED module on the test
 * board's J_I2C header.
 *
 * The chroma drives the bus through the board's two open-drain FETs:
 * uo_out[1] = 1 pulls SDA low (line A, JP_OD_A), uo_out[2] = 1 pulls SCL
 * low (line B, JP_OD_B), and the lines come back on ui_in[2] (SDA) and
 * ui_in[0] (SCL) through the 10 k + BAT54S clamp, so VPU may be 3.3 or
 * 5 V.  Swapped against the board's silkscreen on purpose: J_I2C is
 * GND / VPU / SDA / SCL and the common OLED modules are GND / VCC / SCL /
 * SDA, so the module plugs straight in.  Standard mode: every SCL phase
 * is HALF clocks, three phases per bit (HALF 200 = 100 kHz at 60 MHz).
 *
 * Frame protocol (the chroma's header): the bytes to send go into FIFO B
 * (shard 1's window, TX mode, here the SRAM FIFO so a whole 1 KB frame
 * buffer fits), the first one the address with R/W = 0; K0 = the address
 * with R/W = 1; COMPARE = bytes to read (after the writes, with a repeated
 * START); host bit 0 = 1 starts, the FSM ends in DONE (24) with the
 * interrupt, host bit 0 = 0 returns it to IDLE.  A NAK aborts the frame
 * with a STOP and leaves the unsent bytes in FIFO B.
 *
 * Result 2026-12-25 (JP_VPU 3V3, the line A capacitor removed): every check
 * passes at 20, 100 and 400 kHz, 271 frames, 0 failures; the 1026-byte frame
 * takes 470 / 98 / 29 ms; a wrong address NAKs and the status byte reads
 * 41 (off) / 01 (on) at every speed.  On 2026-12-24, with the 1 nF still on
 * line A, writes worked at all three speeds but ACK / NAK and reads were
 * right at 20 kHz only, see below.
 *
 * What this program does, on TinyQV's console UART:
 *   1. probe: a frame with only the address; a NAK means no module
 *   2. the SSD1306 init sequence (one command frame), display on
 *   3. a wrong address: must NAK; the status byte read back (bit 6 = display
 *      off) before and after, informational: most modules answer reads with 00
 *   4. a frame buffer: border, text at 2x, sent as one 1026-byte frame
 *   5. ANIM frames of a moving box, the time per frame printed
 *   6. all of it at 20 kHz, 100 kHz (HALF) and 400 kHz (HALF 50)
 *
 * The test board reads line A back through 10 k and a BAT54S clamp.  Until
 * 2026-12-25 a 1 nF (the PS/2 CLK debounce) sat on that node, a 10 us time
 * constant: the chroma then saw ACK / NAK and read data right only below
 * about 20 kHz, and at 400 kHz a slave ACK after a byte of ones read as a
 * NAK (the frame aborted around byte 130, the first all-ones border column
 * of page 1); writes worked regardless, the module does not need the
 * read-back.  The capacitor is gone (PS/2 uses chroma_ps2_host_deb instead).
 * SCOPE=1 prints the lines as the PRISM sees them.
 *
 * Board: the OLED on J_I2C, JP_OD_A and JP_OD_B fitted, JP_VPU at 3V3 or
 * 5V (the module's VCC is VPU), the ui0 row on its OD_B position and the
 * ui2 row on OD_A.  Run from fpga/arty_a7:
 *   /usr/local/bin/python3.11 board_test.py ../../test/i2c.hex console 30 /dev/cu.usbserial-210319A288761
 */

#include <stdint.h>
#include <stdbool.h>
#include <uart.h>
#include <gpio.h>
#include "tqv_prism.h"

extern const uint32_t chroma_i2c_master[];
extern const uint32_t chroma_i2c_master_ctrlReg;
extern const uint32_t chroma_i2c_master_pinmuxReg;

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#ifndef HALF
#define HALF                    200                        /* clocks per SCL phase: 200 = 100 kHz at 60 MHz */
#endif
#ifndef ADDR
#define ADDR                    0x3C
#endif
#ifndef SCOPE
#define SCOPE                   0                          /* 1: print the two lines as the PRISM sees them, 10 kHz frames */
#endif
#ifndef ANIM
#ifndef FILTERED_A
#define FILTERED_A              0                          /* 1: line A's read-back is RC filtered (the board before 2026-12-25): a NAK is expected only at 20 kHz */
#endif
#ifndef DIAG
#define DIAG                    0                          /* 1: the panel diagnostic at 20 kHz instead of the test (make DEFS=-DDIAG=1) */
#endif
#define ANIM                    40                         /* animation frames per speed */
#endif
#define CLK_HZ                  (CLK_MHZ * 1000000u)
#define RDCYCLE_HZ              (CLK_HZ / 8u)
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define PRISM_REG_CONST         (PRISM_SHARD_BASE(0) + PRISM_SH_CONST)
#define PRISM_REG_CFG2          (PRISM_SHARD_BASE(0) + PRISM_SH_CFG2)
#define CFG_FIFO_SRAM           (1u << 31)
#define FIFO_SRAM_COUNT(v)      (((v) >> 8) & 0x3fff)
#define STATE_IDLE              0
#define STATE_DONE              24

#define OLED_W                  128
#define OLED_H                  64
#define FB_BYTES                (OLED_W * OLED_H / 8)

static uint8_t fb[FB_BYTES];
static uint32_t n_frames, n_fail, half = HALF;

/* ---- console ------------------------------------------------------------- */

static void cputs(const char *s) { while (*s) uart_putc(*s++); }
static void put_hex(uint32_t v, int digits)
{
    static const char hex[] = "0123456789abcdef";
    for (int d = digits - 1; d >= 0; d--) uart_putc(hex[(v >> (d * 4)) & 0xf]);
}
static void put_dec(uint32_t v)
{
    char buf[12]; int n = 0;
    do { buf[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) uart_putc(buf[--n]);
}
static uint32_t elapsed(uint32_t since) { return (uint32_t)(read_cycle() - since); }
static void verdict(const char *what, bool ok)
{
    cputs(ok ? "  PASS " : "  FAIL "); cputs(what); cputs("\r\n");
    if (!ok) n_fail++;
}

/* ---- the chroma ---------------------------------------------------------- */

static uint32_t state(void) { return PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)); }

static bool wait_state(uint32_t si, uint32_t ms)
{
    uint32_t t0 = read_cycle();
    while (state() != si)
        if (elapsed(t0) >= ms * MS_CYCLES) return false;
    return true;
}

static uint32_t i2c_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_chroma(chroma_i2c_master, PRISM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_PINMUX, chroma_i2c_master_pinmuxReg);
    prism_write(PRISM_REG_CFG0, chroma_i2c_master_ctrlReg);
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX | CFG_FIFO_SRAM);   /* FIFO B: the bytes to send, on SRAM[1] */
    prism_write(PRISM_REG_CFG2, 14);                                      /* input 16 = flag2, the read-phase flag */
    prism_write(PRISM_REG_PRELOAD, half - 1);
    prism_write(PRISM_REG_CONST, (ADDR << 1) | 1);                        /* K0 = the read address */
    prism_write_byte(PRISM_REG_COMPARE, 0);
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                /* flush A */
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                            /* flush B */
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins(0x06);                                               /* uo_out[1], uo_out[2] */
    return errors;
}

/* One transaction: `n` bytes of `tx` written (tx[0] = the address byte, or n = 0 for a
   pure read), then `nread` bytes read into `rx`.  Returns the bytes read, or -1 on a
   NAK (the unsent bytes are reported and flushed), -2 on a timeout. */
static int transaction(const uint8_t *tx, int n, uint8_t *rx, int nread)
{
    n_frames++;
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                /* flush A */
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    for (int i = 0; i < n; i++) prism_write_byte(SH1(PRISM_SH_FIFO), tx[i]);
    prism_write_byte(PRISM_REG_COMPARE, (uint8_t)nread);
    uint32_t t0 = read_cycle();
    prism_write_byte(PRISM_REG_HOST, 1);
    /* a 1 KB frame at 100 kHz takes 95 ms */
    uint32_t limit = (uint32_t)(n + nread + 2) * 9u * 3u * half / 8u + 50 * MS_CYCLES;
    int rc = 0;
    while (state() != STATE_DONE)
        if (elapsed(t0) >= limit) { cputs("  timeout in state "); put_dec(state()); cputs("\r\n"); rc = -2; break; }
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    if (!wait_state(STATE_IDLE, 10)) { cputs("  no return to IDLE\r\n"); rc = -2; }
    uint32_t left = FIFO_SRAM_COUNT(prism_read(SH1(PRISM_SH_FIFO_STATUS)));
    if (left) {
        cputs("  NAK: "); put_dec(left); cputs(" of "); put_dec((uint32_t)n); cputs(" bytes unsent\r\n");
        prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);
        if (rc == 0) rc = -1;
    }
    uint32_t got = FIFO_SRAM_COUNT(prism_read(PRISM_REG_FIFO_STATUS));
    for (uint32_t i = 0; i < got; i++) {
        uint8_t b = (uint8_t)prism_read_byte(PRISM_REG_FIFO);
        if (rx && (int)i < nread) rx[i] = b;
    }
    if (rc == 0 && (int)got != nread) { cputs("  read "); put_dec(got); cputs(" bytes, wanted "); put_dec((uint32_t)nread); cputs("\r\n"); rc = -1; }
    return rc < 0 ? rc : (int)got;
}

/* ---- SSD1306 ------------------------------------------------------------- */

static const uint8_t oled_init[] = {
    ADDR << 1, 0x00,                 /* control byte: a stream of commands */
    0xAE,                            /* display off */
    0xD5, 0x80,                      /* clock divide / oscillator */
    0xA8, 0x3F,                      /* multiplex 64 */
    0xD3, 0x00,                      /* display offset 0 */
    0x40,                            /* start line 0 */
    0x8D, 0x14,                      /* charge pump on */
    0x20, 0x00,                      /* horizontal addressing: the GDDRAM pointer runs through all 1024 bytes */
    0xA1, 0xC8,                      /* segment remap, COM scan reversed: (0,0) top left */
    0xDA, 0x12,                      /* COM pins: alternative, no remap */
    0x81, 0xCF,                      /* contrast */
    0xD9, 0xF1,                      /* precharge */
    0xDB, 0x40,                      /* VCOMH */
    0xA4, 0xA6,                      /* RAM content, not inverted */
    0x2E,                            /* no scrolling */
};
static const uint8_t oled_on[]  = { ADDR << 1, 0x00, 0xAF };
static const uint8_t oled_off[] = { ADDR << 1, 0x00, 0xAE };
static const uint8_t oled_home[] = { ADDR << 1, 0x00, 0x21, 0, 127, 0x22, 0, 7 };   /* column 0..127, page 0..7 */

static int oled_status(void)
{
    uint8_t st = 0;
    int rc = transaction(0, 0, &st, 1);
    return rc < 0 ? rc : st;
}

/* the frame buffer as one frame: address, the data control byte, 1024 bytes */
static uint8_t txbuf[2 + FB_BYTES];
static bool oled_show(void)
{
    if (transaction(oled_home, sizeof oled_home, 0, 0) < 0) return false;
    txbuf[0] = ADDR << 1; txbuf[1] = 0x40;
    for (int i = 0; i < FB_BYTES; i++) txbuf[2 + i] = fb[i];
    return transaction(txbuf, sizeof txbuf, 0, 0) == 0;
}

/* ---- drawing ------------------------------------------------------------- */

static void fb_clear(void) { for (int i = 0; i < FB_BYTES; i++) fb[i] = 0; }
static void pixel(int x, int y, bool on)
{
    if ((unsigned)x >= OLED_W || (unsigned)y >= OLED_H) return;
    uint8_t m = (uint8_t)(1u << (y & 7));
    if (on) fb[(y >> 3) * OLED_W + x] |= m; else fb[(y >> 3) * OLED_W + x] &= (uint8_t)~m;
}
static void rect(int x0, int y0, int w, int h, bool on)
{
    for (int x = x0; x < x0 + w; x++) { pixel(x, y0, on); pixel(x, y0 + h - 1, on); }
    for (int y = y0; y < y0 + h; y++) { pixel(x0, y, on); pixel(x0 + w - 1, y, on); }
}
static void fill(int x0, int y0, int w, int h, bool on)
{
    for (int y = y0; y < y0 + h; y++) for (int x = x0; x < x0 + w; x++) pixel(x, y, on);
}

/* 5 x 7 glyphs, one byte per column, bit 0 = top row; the letters this program prints */
struct glyph { char c; uint8_t col[5]; };
static const struct glyph font[] = {
    { ' ', { 0x00, 0x00, 0x00, 0x00, 0x00 } },
    { '0', { 0x3E, 0x51, 0x49, 0x45, 0x3E } },
    { '1', { 0x00, 0x42, 0x7F, 0x40, 0x00 } },
    { '2', { 0x42, 0x61, 0x51, 0x49, 0x46 } },
    { '3', { 0x21, 0x41, 0x45, 0x4B, 0x31 } },
    { '4', { 0x18, 0x14, 0x12, 0x7F, 0x10 } },
    { '5', { 0x27, 0x45, 0x45, 0x45, 0x39 } },
    { '6', { 0x3C, 0x4A, 0x49, 0x49, 0x30 } },
    { '7', { 0x01, 0x71, 0x09, 0x05, 0x03 } },
    { '8', { 0x36, 0x49, 0x49, 0x49, 0x36 } },
    { '9', { 0x06, 0x49, 0x49, 0x29, 0x1E } },
    { 'A', { 0x7E, 0x11, 0x11, 0x11, 0x7E } },
    { 'C', { 0x3E, 0x41, 0x41, 0x41, 0x22 } },
    { 'D', { 0x7F, 0x41, 0x41, 0x22, 0x1C } },
    { 'E', { 0x7F, 0x49, 0x49, 0x49, 0x41 } },
    { 'H', { 0x7F, 0x08, 0x08, 0x08, 0x7F } },
    { 'I', { 0x00, 0x41, 0x7F, 0x41, 0x00 } },
    { 'J', { 0x20, 0x40, 0x41, 0x3F, 0x01 } },
    { 'K', { 0x7F, 0x08, 0x14, 0x22, 0x41 } },
    { 'L', { 0x7F, 0x40, 0x40, 0x40, 0x40 } },
    { 'M', { 0x7F, 0x02, 0x0C, 0x02, 0x7F } },
    { 'N', { 0x7F, 0x04, 0x08, 0x10, 0x7F } },
    { 'O', { 0x3E, 0x41, 0x41, 0x41, 0x3E } },
    { 'P', { 0x7F, 0x09, 0x09, 0x09, 0x06 } },
    { 'Q', { 0x3E, 0x41, 0x51, 0x21, 0x5E } },
    { 'R', { 0x7F, 0x09, 0x19, 0x29, 0x46 } },
    { 'S', { 0x46, 0x49, 0x49, 0x49, 0x31 } },
    { 'T', { 0x01, 0x01, 0x7F, 0x01, 0x01 } },
    { 'V', { 0x1F, 0x20, 0x40, 0x20, 0x1F } },
    { 'Y', { 0x07, 0x08, 0x70, 0x08, 0x07 } },
    { 'Z', { 0x61, 0x51, 0x49, 0x45, 0x43 } },
};
static const uint8_t *glyph(char c)
{
    for (unsigned i = 0; i < sizeof font / sizeof font[0]; i++) if (font[i].c == c) return font[i].col;
    return font[0].col;
}
/* text at scale s (1 = 5 x 7, 2 = 10 x 14), advance 6 s per character */
static void text(int x, int y, const char *str, int s)
{
    for (; *str; str++, x += 6 * s) {
        const uint8_t *g = glyph(*str);
        for (int cx = 0; cx < 5; cx++)
            for (int cy = 0; cy < 7; cy++)
                if (g[cx] & (1u << cy)) fill(x + cx * s, y + cy * s, s, s, true);
    }
}

static void draw_title(void)
{
    fb_clear();
    rect(0, 0, OLED_W, OLED_H, true);
    rect(2, 2, OLED_W - 4, OLED_H - 4, true);
    text(10, 6, "PRISM I2C", 2);                       /* rows 6..19 */
    text(7, 24, "SSD1306 OLED", 1);                     /* three 5 x 7 lines at a pitch of 9: rows 24..48 */
    text(7, 33, "TINYQV JANE ST", 1);
    text(7, 42, "CHROMA 25 STATES", 1);                 /* the fourth line, rows 51..57, is the speed or the box;
                                                           the inner border starts at row 60 */
}

/* ---- what the PRISM sees ------------------------------------------------- */

#if SCOPE
#define SCOPE_N 1000
#define scope   txbuf                            /* the frame buffer's transmit copy, idle while scoping */

/* run a frame of `tx` and sample ui_in (bit 2 = SDA, bit 0 = SCL) as fast as TinyQV reads
   the PRISM's IN_DATA register, then print the two lines: what the chroma itself sees */
static void scope_frame(const uint8_t *tx, int n, const char *what)
{
    prism_write(PRISM_REG_FIFO_STATUS, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    for (int i = 0; i < n; i++) prism_write_byte(SH1(PRISM_SH_FIFO), tx[i]);
    prism_write_byte(PRISM_REG_COMPARE, 0);
    uint32_t t0 = read_cycle();
    prism_write_byte(PRISM_REG_HOST, 1);
    for (int i = 0; i < SCOPE_N; i++) scope[i] = (uint8_t)prism_read(PRISM_REG_IN_DATA);
    uint32_t t = elapsed(t0);
    wait_state(STATE_DONE, 50);
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    wait_state(STATE_IDLE, 10);
    uint32_t left = FIFO_SRAM_COUNT(prism_read(SH1(PRISM_SH_FIFO_STATUS)));
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);
    cputs("  scope: "); cputs(what); cputs(", "); put_dec(SCOPE_N); cputs(" samples in ");
    put_dec(t * 1000u / MS_CYCLES); cputs(" us, "); put_dec(left); cputs(" bytes left unsent\r\n  SCL ");
    for (int i = 0; i < SCOPE_N; i++) uart_putc((scope[i] & 1) ? '-' : '_');
    cputs("\r\n  SDA ");
    for (int i = 0; i < SCOPE_N; i++) uart_putc((scope[i] & 4) ? '-' : '_');
    cputs("\r\n");
}
#endif

/* ---- main ---------------------------------------------------------------- */

static bool run_speed(void)
{
    int st;
    cputs("SCL "); put_dec(CLK_HZ / (3u * half) / 1000u); cputs(" kHz (HALF "); put_dec(half); cputs(")\r\n");
    prism_write(PRISM_REG_PRELOAD, half - 1);

    uint8_t probe[] = { ADDR << 1 };
    int rc = transaction(probe, 1, 0, 0);
    verdict("probe: the module ACKs its address", rc == 0);
    if (rc != 0) return false;
    /* a wrong address must NAK: with the SDA read-back stuck low every address would "ACK"
       (the ui2 row not on its OD_A position, or no module and no pull-up) */
    uint8_t wrong[] = { (ADDR ^ 0x11) << 1, 0x00 };
    rc = transaction(wrong, 2, 0, 0);
    /* with a filter on the read-back (the 1 nF that was on line A until 2026-12-25) the ACK
       sample, two phases after the master releases SDA, sees the NAK only when a phase is
       longer than about 15 us, i.e. below ~20 kHz: FILTERED_A=1 expects that */
    verdict(half >= 1000 || !FILTERED_A ? "a wrong address NAKs (SDA read-back works)"
                         : "a wrong address NAKs (expected to fail: the 1 nF on line A)", rc == -1);
    if (FILTERED_A && half < 1000 && rc != -1) n_fail--;

    rc = transaction(oled_off, sizeof oled_off, 0, 0);
    st = oled_status();
    cputs("  status with the display off: "); if (st >= 0) put_hex((uint32_t)st, 2); else cputs("read failed"); cputs("\r\n");
    cputs(st >= 0 && (st & 0x40) ? "  status bit 6 = 1: display off, the module answers reads\r\n"
                                  : "  (no display-off bit: many SSD1306 modules do not implement I2C reads)\r\n");

    rc = transaction(oled_init, sizeof oled_init, 0, 0);
    verdict("init sequence (26 command bytes, one frame)", rc == 0);
    draw_title();
    uint32_t t0 = read_cycle();
    bool ok = oled_show();
    uint32_t t = elapsed(t0);
    verdict("frame buffer (1026-byte frame)", ok);
    cputs("  frame time "); put_dec(t / MS_CYCLES); cputs(" ms\r\n");
    rc = transaction(oled_on, sizeof oled_on, 0, 0);
    st = oled_status();
    cputs("  status with the display on: "); if (st >= 0) put_hex((uint32_t)st, 2); else cputs("read failed"); cputs("\r\n");
    verdict("display on", rc == 0 && st >= 0);

    /* a box running along the fourth text line, ANIM frames */
    t0 = read_cycle();
    int bad = 0;
    for (int f = 0; f < ANIM; f++) {
        fill(4, 52, OLED_W - 8, 5, false);
        int x = 4 + (f * (OLED_W - 8 - 12)) / (ANIM - 1);
        fill(x, 52, 12, 5, true);
        if (!oled_show()) bad++;
    }
    t = elapsed(t0);
    verdict("animation frames", bad == 0);
    cputs("  "); put_dec(ANIM); cputs(" frames in "); put_dec(t / MS_CYCLES); cputs(" ms = ");
    put_dec(t / MS_CYCLES / ANIM); cputs(" ms per frame\r\n");
    return true;
}

int main(void)
{

    cputs("\r\nI2C START clk "); put_dec(CLK_MHZ); cputs(" MHz, OLED at 0x"); put_hex(ADDR, 2); cputs("\r\n");
    uint32_t errors = i2c_setup();
    verdict("chroma loaded", errors == 0);
    /* the idle bus: both lines pulled up, read back on ui_in[2] (SDA) and ui_in[0] (SCL);
       a millisecond for the lines to settle after the pins changed hands */
    for (uint32_t t0 = read_cycle(); elapsed(t0) < MS_CYCLES; ) ;
    uint32_t in = prism_read(PRISM_REG_IN_DATA);
    cputs("  idle lines: SDA (ui2) = "); put_dec((in >> 2) & 1); cputs(", SCL (ui0) = "); put_dec(in & 1);
    cputs("  (ui_in = 0x"); put_hex(in & 0xff, 2); cputs(")\r\n");
    verdict("SDA idle high (the ui2 row on OD_A, JP_OD_A, JP_VPU; SCL's read-back on ui0 is not used)", (in >> 2) & 1);

    {
        uint8_t right[] = { ADDR << 1, 0x00 }, wrong[] = { (ADDR ^ 0x11) << 1, 0x00 };
#if SCOPE
        prism_write(PRISM_REG_PRELOAD, 2000 - 1);                   /* 10 kHz: ~30 samples per bit */
        scope_frame(right, 2, "10 kHz, the module's address, then 00");
        scope_frame(wrong, 2, "10 kHz, a wrong address, then 00");
        prism_write(PRISM_REG_PRELOAD, half - 1);
#else
        (void)right; (void)wrong;
#endif
    }
    /* bus recovery: a display reset in the middle of a frame leaves the slave holding SDA
       low until it sees clocks; a read frame to an absent address is START, 9 clocks, STOP */
    prism_write(PRISM_REG_CONST, (0x7F << 1) | 1);
    transaction(0, 0, 0, 1);
    prism_write(PRISM_REG_CONST, (ADDR << 1) | 1);
    n_frames = 0; n_fail = 0;

#if DIAG
    /* DIAG=1: the panel itself, at 20 kHz, three seconds a step, the status byte after
       each: init, every pixel on (0xA5, independent of the RAM), display on, the RAM
       again with the picture, inverted, normal.  Tells the charge pump / panel from the
       command path when the module ACKs but shows nothing. */
    {
        static const uint8_t all_on[] = { ADDR << 1, 0x00, 0xA5 }, ram[] = { ADDR << 1, 0x00, 0xA4 };
        static const uint8_t inv[]    = { ADDR << 1, 0x00, 0xA7 }, norm[] = { ADDR << 1, 0x00, 0xA6 };
        static const uint8_t pump[]   = { ADDR << 1, 0x00, 0x8D, 0x14, 0xAF };
#define STEP(what, frame) do { int r = transaction(frame, sizeof frame, 0, 0); int s_ = oled_status(); \
        cputs("  DIAG " what ": rc "); put_dec((uint32_t)(r + 2)); cputs(" (2 = ok), status "); \
        if (s_ >= 0) put_hex((uint32_t)s_, 2); else cputs("read failed"); cputs("\r\n"); \
        for (uint32_t t0 = read_cycle(); elapsed(t0) < 3000 * MS_CYCLES; ) ; } while (0)
        half = 1000;
        prism_write(PRISM_REG_PRELOAD, half - 1);
        for (;;) {
        cputs("DIAG at 20 kHz, 3 s per step, repeating: watch the panel\r\n");
        STEP("init sequence", oled_init);
        STEP("all pixels on (0xA5)", all_on);
        STEP("display on (0xAF)", oled_on);
        STEP("charge pump on + display on (0x8D 0x14 0xAF)", pump);
        draw_title(); text(7, 51, "DIAG 20 KHZ", 1); oled_show();
        STEP("RAM content (0xA4) after the picture", ram);
        STEP("inverted (0xA7)", inv);
        STEP("normal (0xA6)", norm);
        STEP("display off (0xAE)", oled_off);
        STEP("display on (0xAF)", oled_on);
        cputs("DIAG END\r\n");
        }
    }
#endif

    half = 1000;                                         /* 20 kHz: slow enough for the board's filtered read-back */
    bool present = run_speed();
    if (present) {
        half = HALF;
        run_speed();
        uint32_t fail_before = n_fail;
        half = 50;                                       /* 400 kHz */
        run_speed();
        bool ok400 = n_fail == fail_before;
        /* the final picture, at 100 kHz after a full re-init: a frame NAKed at a faster
           speed can leave the module half configured or off (the init sequence starts
           with display off), and a frame sent into that shows nothing */
        half = HALF;
        prism_write(PRISM_REG_PRELOAD, half - 1);
        int rc = transaction(oled_init, sizeof oled_init, 0, 0);
        draw_title();
        text(7, 51, ok400 ? "100 KHZ AND 400 KHZ" : "100 KHZ ONLY", 1);
        bool shown = oled_show();
        int rc_on = transaction(oled_on, sizeof oled_on, 0, 0);
        verdict("final picture at 100 kHz (re-init, frame, display on)", rc == 0 && shown && rc_on == 0);
    }
    cputs("I2C END frames "); put_dec(n_frames); cputs(" failures "); put_dec(n_fail); cputs("\r\n");
    while (1) ;
}
