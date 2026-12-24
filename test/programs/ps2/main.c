/*
 * ps2: the PRISM PS/2 host chroma (chroma_ps2_host, 16 states, one shard)
 * on the test board's J_PS2 with a mouse (or a keyboard) plugged in.
 *
 * The chroma does both directions of the PS/2 port: it receives the
 * device's frames (start, eight bits, odd parity, stop, the device clocks)
 * into FIFO A with an interrupt per byte, and sends a command byte when
 * host_in[0] toggles: CLK held low for the hold time, DATA low as the
 * request, then the device clocks the byte in from K0 with the parity
 * from K1, and acknowledges.  A bad parity, a bad stop bit, a frame that
 * stalls, a missing acknowledge or a device that never starts clocking
 * (timer 2) count in count3 and interrupt.
 *
 * What this program does: resets the device (0xFF: ACK, BAT 0xAA, ID 0x00),
 * reads its ID (0xF2), enables reporting (0xF4), then prints every byte and,
 * for a mouse, every 3-byte movement packet (buttons, dx, dy) with running
 * totals on the debug UART (uo_out[6]); a summary every 5 s.
 *
 * Pins: CLK pull-low uo_out[1], DATA pull-low uo_out[2] (the board's
 * open-drain FETs through JP_OD_A / JP_OD_B), CLK level ui_in[2], DATA
 * level ui_in[3] (the ui2 / ui3 row shunts on PS/2).
 */

#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"
#ifdef PS2_DEB
/* the glitch-rejecting 24-state chroma: every CLK edge is confirmed still
 * low QUAL_CLOCKS later (count2 against COMPARE) before it is used */
extern const uint32_t chroma_ps2_host_deb[];
extern const uint32_t chroma_ps2_host_deb_ctrlReg;
extern const uint32_t chroma_ps2_host_deb_pinmuxReg;
#define CHROMA                  chroma_ps2_host_deb
#define CHROMA_CTRL             chroma_ps2_host_deb_ctrlReg
#define CHROMA_PINMUX           chroma_ps2_host_deb_pinmuxReg
#define CHROMA_NAME             "ps2_host_deb"
#define WAIT1_STATE             14                         /* the state that drives pin_out[2]: timer 2 restarts on entry */
#define QUAL_CLOCKS             (CLK_HZ / 1000000u * 2u)   /* 2 us: longer than a crosstalk dip, shorter than DATA-to-CLK (5 us min) */
#else
extern const uint32_t chroma_ps2_host[];
extern const uint32_t chroma_ps2_host_ctrlReg;
extern const uint32_t chroma_ps2_host_pinmuxReg;
#define CHROMA                  chroma_ps2_host
#define CHROMA_CTRL             chroma_ps2_host_ctrlReg
#define CHROMA_PINMUX           chroma_ps2_host_pinmuxReg
#define CHROMA_NAME             "ps2_host"
#define WAIT1_STATE             10                         /* the state that drives pin_out[2]: timer 2 restarts on entry */
#endif

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#define CLK_HZ                  (CLK_MHZ * 1000000u)
#define RDCYCLE_HZ              (CLK_HZ / 8u)              /* rdcycle counts once per 8-clock instruction cycle */
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)

#define PRISM_REG_COUNT3        (PRISM_SHARD_BASE(0) + PRISM_SH_COUNT3)
#define PRISM_REG_CONST         (PRISM_SHARD_BASE(0) + PRISM_SH_CONST)
#define PRISM_REG_CFG2          (PRISM_SHARD_BASE(0) + PRISM_SH_CFG2)
#define PRISM_REG_CFG3          (PRISM_SHARD_BASE(0) + PRISM_SH_CFG3)
#define PRISM_REG_PRELOAD2      (PRISM_SHARD_BASE(0) + PRISM_SH_PRELOAD2)
#define PRISM_IRQ0              (1u << 31)

/* the chroma's timing (the cocotb test's values scaled to the clock) */
#define HOLD_CLOCKS             (CLK_HZ / 1000u * 2u)      /* count1: the CLK hold for a request and the frame time-out, 2 ms */
#define FIRST_CLOCKS            (CLK_HZ / 1000u * 15u)     /* timer 2: the device's first clock after a request, 15 ms */
#define T2_RELOAD               (1u << 24)
#define T2_STATE(si)            (((si) & 0x1fu) << 25)
#define T2_ONESHOT              (1u << 30)
#define CFG3_SMP_EN             (1u << 16)
#define CFG3_SMP_SRC(n)         (((n) & 0x1fu) << 17)
#define CFG3_SMP_FALL           (1u << 22)
#define CFG3_SMP_TIMER          (1u << 27)

/* ------------------------------------------------------------------ */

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
    char buf[11];
    int  n = 0;
    do {
        uint32_t q = 0, r = v;
        while (r >= 10) { r -= 10; q++; }
        buf[n++] = '0' + r;
        v = q;
    } while (v);
    while (n)
        debug_uart_putc(buf[--n]);
}

static void dput_sdec(int32_t v)
{
    if (v < 0) { debug_uart_putc('-'); v = -v; }
    dput_dec((uint32_t)v);
}

static uint32_t elapsed(uint32_t since) { return (uint32_t)(read_cycle() - since); }

/* ------------------------------------------------------------------ */

static uint32_t n_bytes, n_packets, n_errors, n_cmd, n_cmd_fail;

static uint32_t ps2_setup(void)
{
    uint32_t errors;
    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_chroma(CHROMA, PRISM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_CFG0, CHROMA_CTRL);
    prism_write(PRISM_REG_PINMUX, CHROMA_PINMUX);
#ifdef PS2_DEB
    prism_write_byte(PRISM_REG_COMPARE, QUAL_CLOCKS);                        /* the edge-qualifying time */
#endif
    prism_write(PRISM_REG_CFG1, 8);                                           /* in_prev0 <- host_in[0] */
    prism_write(PRISM_REG_CFG2, 15u << 4);                                    /* input 17 = sampler edge pending */
    prism_write(PRISM_REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_FALL | CFG3_SMP_TIMER);  /* DATA sampled on CLK's falling edge, count1 restarted */
    prism_write(PRISM_REG_CRC_POLY, 0x80);                                    /* CRC8 x^8 + x^7: the parity */
    prism_write(PRISM_REG_CRC_EXPECTED, 0x80);                                /* odd */
    prism_write(PRISM_REG_PRELOAD, HOLD_CLOCKS - 1);
    prism_write(PRISM_REG_PRELOAD2, (FIRST_CLOCKS - 1) | T2_RELOAD | T2_STATE(WAIT1_STATE) | T2_ONESHOT);
    prism_write_byte(PRISM_REG_COUNT3, 0);
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                    /* flush A */
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins((1u << 1) | (1u << 2));
    return errors;
}

static uint32_t errors(void) { return prism_read_byte(PRISM_REG_COUNT3); }
static bool     irq(void)    { return (prism_read(PRISM_REG_CTRL) & PRISM_IRQ0) != 0; }
static uint32_t fifo_count(void) { return PRISM_FIFO_COUNT(prism_read(PRISM_REG_FIFO_STATUS)); }

/* the next byte from the device within ms, or -1 */
static int ps2_read(uint32_t ms)
{
    uint32_t t0 = read_cycle();
    while (fifo_count() == 0)
        if (elapsed(t0) >= ms * MS_CYCLES) return -1;
    n_bytes++;
    return prism_read_byte(PRISM_REG_FIFO);
}

/* send a command byte; true when the chroma reported it done with no new error */
static bool ps2_command(uint8_t value)
{
    uint32_t before = errors(), parity = 1, t0;
    for (int k = 0; k < 8; k++) parity ^= (value >> k) & 1u;                 /* odd parity */
    n_cmd++;
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write(PRISM_REG_CONST, (parity << 8) | value);
    prism_write_byte(PRISM_REG_TOGGLE, 0);
    t0 = read_cycle();
    while (!irq())
        if (elapsed(t0) >= 40 * MS_CYCLES) { n_cmd_fail++; dputs("  no interrupt"); dnl(); return false; }
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    if (errors() != before) { n_cmd_fail++; dputs("  error, count3 "); dput_dec(errors()); dnl(); return false; }
    return true;
}

/* a command and its replies: prints them, returns the first reply or -1 */
static int ps2_cmd(const char *what, uint8_t value, int replies)
{
    int first = -1;
    dputs("cmd "); dput_hex(value, 2); dputs(" "); dputs(what); dputs(":");
    if (!ps2_command(value)) return -1;
    for (int i = 0; i < replies; i++) {
        int r = ps2_read(600);
        if (r < 0) { dputs(" (no reply)"); break; }
        dputs(" "); dput_hex((uint32_t)r, 2);
        if (first < 0) first = r;
    }
    dnl();
    return first;
}

static void stats(void)
{
    dputs("stats bytes="); dput_dec(n_bytes);
    dputs(" packets=");    dput_dec(n_packets);
    dputs(" errors=");     dput_dec(errors());
    dputs(" cmds=");       dput_dec(n_cmd); debug_uart_putc('/'); dput_dec(n_cmd_fail);
    dputs(" si=");         dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)));
    dputs(" in=");         dput_hex(prism_read(PRISM_REG_IN_DATA), 8);
    dputs(" out=");        dput_hex(prism_read(PRISM_REG_OUT_DATA), 6);
    dnl();
}

/* the board's open-drain paths, driven from the GPIO peripheral before the
   chroma owns the pins: pulling a line must read it low, releasing it high */
static void line_test(void)
{
    static const char *name[2] = { "CLK ", "DATA" };
    set_gpio_func(1, PERI_IDX_GPIO);
    set_gpio_func(2, PERI_IDX_GPIO);
    gpio_off(1); gpio_off(2);
    delay_cycles(MS_CYCLES);
    dputs("line test: released CLK "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 2) & 1);
    dputs(" DATA "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 3) & 1); dnl();
    for (int l = 0; l < 2; l++) {
        gpio_on(1 + l);
        delay_cycles(MS_CYCLES);
        dputs("  pull "); dputs(name[l]); dputs(": CLK "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 2) & 1);
        dputs(" DATA "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 3) & 1);
        gpio_off(1 + l);
        delay_cycles(MS_CYCLES);
        dputs("  released: CLK "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 2) & 1);
        dputs(" DATA "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 3) & 1); dnl();
    }
}

int main(void)
{
    uint32_t v, t_stat;
    int32_t  x = 0, y = 0;
    uint8_t  pkt[4];
    uint32_t np = 0;
    bool     mouse = false;

    dputs("PS2 START clk "); dput_dec(CLK_MHZ); dputs(" MHz, hold "); dput_dec(HOLD_CLOCKS); dputs(" clocks, first "); dput_dec(FIRST_CLOCKS); dnl();
    line_test();
    v = ps2_setup();
    dputs(v == 0 ? "chroma loaded" : "chroma load errors"); dnl();
    dputs("lines: CLK "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 2) & 1); dputs(" DATA "); dput_dec((prism_read(PRISM_REG_IN_DATA) >> 3) & 1); dnl();

    /* anything the device says on its own first (a power-up BAT) */
    for (int r; (r = ps2_read(500)) >= 0; ) { dputs("unsolicited "); dput_hex((uint32_t)r, 2); dnl(); }
    n_errors = errors();

    /* reset: ACK, then BAT ok and the ID after the self test */
    if (ps2_cmd("reset", 0xFF, 3) == 0xFA) {
        int id = ps2_cmd("read id", 0xF2, 2);
        if (id == 0xFA) {
            int t = ps2_read(100);
            (void)t;
        }
        mouse = true;                                       /* a keyboard answers F2 with AB 83; a mouse with 00 */
    }
    ps2_cmd("enable reporting", 0xF4, 1);
    stats();

    t_stat = read_cycle();
    while (1) {
        int r = ps2_read(1);
        if (r >= 0) {
            if (mouse) {
                if (np == 0 && !(r & 0x08)) { dputs("drop "); dput_hex((uint32_t)r, 2); dnl(); continue; }   /* bit 3 marks a packet's first byte */
                pkt[np++] = (uint8_t)r;
                if (np == 3) {
                    int32_t dx = pkt[1] - ((pkt[0] & 0x10) ? 256 : 0);
                    int32_t dy = pkt[2] - ((pkt[0] & 0x20) ? 256 : 0);
                    x += dx; y += dy; np = 0; n_packets++;
                    dputs("mouse "); dput_hex(pkt[0], 2); dputs(" "); dput_hex(pkt[1], 2); dputs(" "); dput_hex(pkt[2], 2);
                    dputs("  btn "); debug_uart_putc((pkt[0] & 1) ? 'L' : '-'); debug_uart_putc((pkt[0] & 4) ? 'M' : '-'); debug_uart_putc((pkt[0] & 2) ? 'R' : '-');
                    dputs("  dx "); dput_sdec(dx); dputs(" dy "); dput_sdec(dy);
                    dputs("  pos "); dput_sdec(x); debug_uart_putc(','); dput_sdec(y);
                    if (pkt[0] & 0xC0) dputs("  overflow");
                    dnl();
                }
            } else {
                dputs("byte "); dput_hex((uint32_t)r, 2); dnl();
            }
        }
        if (errors() != n_errors) { n_errors = errors(); dputs("error count3="); dput_dec(n_errors); dnl(); np = 0; }
        if (irq() && fifo_count() == 0) prism_write_byte(PRISM_REG_INT_CLR, 0x80);
        if (elapsed(t_stat) >= 5000 * MS_CYCLES) { t_stat = read_cycle(); stats(); }
    }
}
