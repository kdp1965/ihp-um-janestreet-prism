/*
 * usbhost_fs: the PRISM USB full-speed HOST chroma (chroma_usb_fs_host, 24
 * states, unfractured, on the NRZI front end CFG3[31:30]) on the test
 * board's J_USB in host configuration, with the host side of USB
 * enumeration in this program.  The chroma is the packet engine: this
 * program queues one transaction at a time in FIFO B (the token's three
 * bytes and, for SETUP / OUT, the DATA packet behind it), tells it with
 * COMPARE whether a DATA packet follows (0) or not (1) and raises
 * host_in[0]; the chroma sends the packets with the inter-packet gap,
 * waits for the device with a timeout, ACKs good data and interrupts with
 * the answer in FIFO A: a handshake PID, or the DATA PID, the payload and
 * its CRC16; nothing at all when the device did not answer.  host_in = 10
 * with FIFO B empty holds SE0 on the bus (the reset); host_in = 11 sends a
 * packet with no answer expected (the SOF every millisecond).
 *
 * What it does: waits for a full-speed device (D+ high at idle), resets the
 * bus for 20 ms, keeps SOFs going, reads the device descriptor, sets
 * address 1, reads the device, configuration, string descriptors, sets
 * configuration 1, and reports everything on the debug UART (uo_out[6]).
 * An FTDI serial cable (VID 0403) is then set to 115200 8N1 and a line is
 * sent out of its bulk OUT endpoint and read back from the bulk IN one: with
 * the cable's TX wired to its RX this is the host talking to the device.
 * A mass-storage device (class 08/06/50) gets the bulk-only transport:
 * TEST UNIT READY, INQUIRY, READ CAPACITY and a READ(10) of block 0, whose
 * partition table and 55 AA signature are printed.  A HID device (class
 * 03 interfaces: a keyboard, a mouse, a wireless keyboard / mouse dongle)
 * gets SET_IDLE and, for boot interfaces, SET_PROTOCOL boot, and its
 * interrupt IN endpoints are polled every 8 ms: each report is printed
 * decoded (keyboard modifiers and key codes, mouse buttons and movement).
 *
 * Pins: D+ ui_in[4] / uo_out[2], D- ui_in[5] / uo_out[3], buffer OE
 * uo_out[4]; the board's host jumpers give the 15 k pull-downs and VBUS.
 * FIFO A = shard 0's SRAM FIFO, FIFO B = shard 1's: 64-byte packets fit.
 * Not in the chroma: the resume signal, isochronous.
 *
 * Built with -DUSB_LS (make LS=1, test/usbhost_ls.hex) it is usbhost_ls: the
 * low-speed host chroma for a 1.5 Mb/s device on the port (D- high at idle),
 * 40 clocks per bit, PRELOAD2[31] for the line-code units' polarity and
 * rate, and a keep-alive (an EOP: SE0 for two bit times through the
 * bus-reset hook) every millisecond in place of the SOF.
 */

#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"
#ifdef USB_LS
extern const uint32_t chroma_usb_ls_host[];
extern const uint32_t chroma_usb_ls_host_ctrlReg;
extern const uint32_t chroma_usb_ls_host_pinmuxReg;
#define CHROMA                  chroma_usb_ls_host
#define CHROMA_CTRL             chroma_usb_ls_host_ctrlReg
#define CHROMA_PINMUX           chroma_usb_ls_host_pinmuxReg
#define PROGRAM_NAME            "USBHOST_LS"
#else
extern const uint32_t chroma_usb_fs_host[];
extern const uint32_t chroma_usb_fs_host_ctrlReg;
extern const uint32_t chroma_usb_fs_host_pinmuxReg;
#define CHROMA                  chroma_usb_fs_host
#define CHROMA_CTRL             chroma_usb_fs_host_ctrlReg
#define CHROMA_PINMUX           chroma_usb_fs_host_pinmuxReg
#define PROGRAM_NAME            "USBHOST_FS"
#endif

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#define CLK_HZ                  (CLK_MHZ * 1000000u)
#ifdef USB_LS
#define BIT_CLOCKS              (CLK_HZ / 1500000u)        /* 40 at 60 MHz, 32 at 48 */
#else
#define BIT_CLOCKS              (CLK_HZ / 12000000u)       /* 5 at 60 MHz, 4 at 48 */
#endif
#define RDCYCLE_HZ              (CLK_HZ / 8u)              /* rdcycle counts once per 8-clock instruction cycle */
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)
#ifndef HID_POLL_MS
#define HID_POLL_MS             8                          /* the HID interrupt endpoints' polling period */
#endif

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define PRISM_REG_LIMIT3        (PRISM_SHARD_BASE(0) + PRISM_SH_COUNT3 + 1)
#define PRISM_CFG_FIFO_SRAM     (1u << 31)
#define SRAM_FIFO_COUNT(v)      (((v) >> 8) & 0x3fffu)
#define PRISM_IRQ0              (1u << 31)
#ifdef USB_LS
#define CFG3_USB_FS             (4u | (1u << 3) | ((BIT_CLOCKS / 8) << 4) | (1u << 8) | (1u << 30) | (1u << 31))
                                /* pin 4, enable, steps of 4 clocks per half bit (5 at 60 MHz), shifter <- recovered bit, NRZI RX, NRZI TX */
#define PRELOAD2_USB            ((BIT_CLOCKS - 1) | (1u << 31))   /* the transmitter's bit clock, low speed */
/* The keep-alive: an EOP (SE0 for two low-speed bit times, 1.33 us) forced through the bus-reset
   hook every millisecond in place of the SOF.  Its length is CPU-timed, and that was the bug found on
   the board (2026-12-24, a 1A2C:2C27 "USB Keyboard"): the rdcycle loop as first written could not
   make a pulse shorter than 3.0 us on the bus (the Saleae on D+ / D-), the device took every pulse
   for a bus RESET (the spec lets it from 2.5 us), dropped its address after SET_ADDRESS and answered
   no token until the next one.  Timed by LS_KA_NOPS nops between the two stores (one instruction is
   8 clocks): 6 nops = 1.6 us, 12 = 2.4 us, both accepted; the loop's 3.0 us and 2 us + overhead were
   not; two back-to-back stores give 0.4 us, which is no EOP.  -DLS_NO_KEEPALIVE drops it (polling
   every millisecond keeps a keyboard awake then; at 8 ms polls it dozes and reports no keys). */
#ifndef LS_KA_NOPS
#define LS_KA_NOPS              6
#endif
#ifndef KEEPALIVE_CYCLES
#define KEEPALIVE_CYCLES        (RDCYCLE_HZ * 4u / 3000000u) /* 1.33 us of SE0 = an EOP, two low-speed bit times (2 us plus the write latency reached the 2.5 us a device may take for a RESET: the keyboard dropped its address every millisecond) */
#endif
#else
#define CFG3_USB_FS             (4u | (1u << 3) | (BIT_CLOCKS << 4) | (1u << 8) | (1u << 9) | (1u << 30) | (1u << 31))
                                /* pin 4, enable, half clocks per half bit, shifter <- recovered bit, DDR, NRZI RX, NRZI TX */
#define PRELOAD2_USB            (BIT_CLOCKS - 1)           /* the transmitter's bit clock */
#endif

#define PID_OUT    0xE1u
#define PID_IN     0x69u
#define PID_SOF    0xA5u
#define PID_SETUP  0x2Du
#define PID_DATA0  0xC3u
#define PID_DATA1  0x4Bu
#define PID_ACK    0xD2u
#define PID_NAK    0x5Au
#define PID_STALL  0x1Eu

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

static void dput_bytes(const uint8_t *p, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        if (i) debug_uart_putc(' ');
        dput_hex(p[i], 2);
    }
}

static uint32_t elapsed(uint32_t since) { return (uint32_t)(read_cycle() - since); }

/* ------------------------------------------------------------------ */

/* USB CRC-5 over the 11 token bits (LSB of the field first), the inverted
   remainder placed in the token's last byte above endp[3:1] */
static uint8_t token_byte2(uint32_t field11)
{
    uint32_t crc = 0x1F;
    for (int i = 0; i < 11; i++) {
        uint32_t fb = ((crc >> 4) ^ (field11 >> i)) & 1u;
        crc = ((crc << 1) & 0x1F) ^ (fb ? 0x05 : 0);
    }
    crc ^= 0x1F;
    uint8_t b = (uint8_t)((field11 >> 8) & 7u);           /* endp[3:1] */
    for (int i = 0; i < 5; i++)                             /* CRC MSB first on the wire = lowest bit position */
        b |= (uint8_t)(((crc >> (4 - i)) & 1u) << (3 + i));
    return b;
}

static void token(uint8_t *t, uint8_t pid, uint8_t addr, uint8_t endp)
{
    uint32_t field = (addr & 0x7Fu) | ((endp & 0xFu) << 7);
    t[0] = pid;
    t[1] = (uint8_t)field;
    t[2] = token_byte2(field);
}

/* USB CRC-16: x^16 + x^15 + x^2 + 1, init all ones, inverted, LSB first */
static uint16_t usb_crc16(const uint8_t *p, uint32_t n)
{
    uint16_t crc = 0xFFFF;
    for (uint32_t i = 0; i < n; i++) {
        uint8_t b = p[i];
        for (int k = 0; k < 8; k++) {
            uint32_t fb = (crc ^ (b >> k)) & 1u;
            crc >>= 1;
            if (fb) crc ^= 0xA001;
        }
    }
    return crc ^ 0xFFFF;
}

/* ------------------------------------------------------------------ */

static uint32_t n_sof, n_timeout, n_nak, n_retry, n_recover, n_xfer, n_loop, n_loop_ok, n_crc, n_hid;
static uint32_t t_sof;
static uint32_t frame;
static uint8_t  rx[260];                        /* the last answer: PID, payload, CRC */

static void chroma_regs(void)
{
    prism_write_byte(PRISM_REG_LIMIT3, 3);                                    /* token bytes; timeout periods */
}

static uint32_t usb_setup(void)
{
    uint32_t errors;
    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_chroma(CHROMA, PRISM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_CFG0, CHROMA_CTRL | PRISM_CFG_FIFO_SRAM);        /* FIFO A = the SRAM FIFO */
    prism_write(PRISM_REG_PINMUX, CHROMA_PINMUX);
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CFG3, CFG3_USB_FS);
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_PRELOAD2, PRELOAD2_USB);       /* the transmitter's bit clock (+ low speed) */
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_COMM_PINS, 0x22000u);          /* uo_out[2] D+, [3] D-, [4] OE */
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CFG2, 0x7806500Fu);            /* in16 busy, in19 comm0, in28 comm1, in29 count3_cmp, in30 comm3, in31 comm2 */
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CONST, (0xD2u << 8) | 0x80u);  /* K0 sync, K1 ACK */
    prism_write(PRISM_REG_PRELOAD, 5 * BIT_CLOCKS);                           /* one gap / turnaround / timeout period: 5 bit times */
    prism_write(PRISM_REG_CRC_POLY, 0xA001u);                                 /* CRC-16/USB, reflected */
    prism_write(PRISM_REG_CRC_EXPECTED, 0xB001u);                             /* its residual */
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                    /* flush A */
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX | PRISM_CFG_FIFO_SRAM);   /* FIFO B = TX (we write), the SRAM FIFO */
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                                /* flush B */
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    chroma_regs();                                                            /* holds only while enabled */
    prism_claim_pins((1u << 2) | (1u << 3) | (1u << 4));
    return errors;
}

/* the chroma off and on again: back to IDLE with both FIFOs empty */
static void recover(void)
{
    n_recover++;
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write(PRISM_REG_CTRL, 0);
    prism_write(PRISM_REG_FIFO_STATUS, 0);
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    chroma_regs();
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
}

/* one transaction: the token, the DATA packet behind it (data == NULL for
   none), the device's answer into rx.  Returns the answer's length (0: no
   answer within the chroma's timeout), -1 when the chroma never reported. */
static int xfer(const uint8_t *tok, const uint8_t *data, uint32_t dlen, bool no_answer)
{
    uint32_t t0;
    n_xfer++;
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                    /* FIFO A: only this answer */
    for (int i = 0; i < 3; i++)
        prism_write_byte(SH1(PRISM_SH_FIFO), tok[i]);
    if (data) {
        uint16_t crc = usb_crc16(data + 1, dlen - 1);                         /* data[0] is the PID */
        for (uint32_t i = 0; i < dlen; i++)
            prism_write_byte(SH1(PRISM_SH_FIFO), data[i]);
        prism_write_byte(SH1(PRISM_SH_FIFO), crc & 0xff);
        prism_write_byte(SH1(PRISM_SH_FIFO), crc >> 8);
    }
    prism_write_byte(PRISM_REG_COMPARE, data ? 0x00 : 0x01);
    prism_write_byte(PRISM_REG_HOST, no_answer ? 0x03 : 0x01);
    t0 = read_cycle();
    if (no_answer) {
        /* done when FIFO B is drained and the chroma is back in IDLE */
        while (!(prism_read(SH1(PRISM_SH_FIFO_STATUS)) & PRISM_FIFO_EMPTY) ||
               PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)) != 0) {
            if (elapsed(t0) > 2 * MS_CYCLES) { recover(); return -1; }
        }
        prism_write_byte(PRISM_REG_HOST, 0);
        return 0;
    }
    while (!(prism_read(PRISM_REG_CTRL) & PRISM_IRQ0)) {
        if (elapsed(t0) > 2 * MS_CYCLES) { recover(); return -1; }
    }
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write_byte(PRISM_REG_HOST, 0);
    uint32_t n = SRAM_FIFO_COUNT(prism_read(PRISM_REG_FIFO_STATUS));
    if (n > sizeof rx) n = sizeof rx;
    for (uint32_t i = 0; i < n; i++)
        rx[i] = prism_read_byte(PRISM_REG_FIFO);
    if (n == 0) n_timeout++;
    return (int)n;
}

/* the SOF: frame number, no answer.  Low speed: a keep-alive instead, an EOP
   (SE0 for two bit times) through the bus-reset hook, CPU-timed. */
static void sof(void)
{
#ifdef USB_LS
    uint32_t t0;
    n_sof++;
#ifdef LS_NO_KEEPALIVE
    return;                                     /* no keep-alives (see LS_NO_KEEPALIVE above) */
#endif
#ifdef LS_KA_B2B
    prism_write_byte(PRISM_REG_HOST, 0x02);     /* back-to-back: the SE0 is the two stores' spacing */
    prism_write_byte(PRISM_REG_HOST, 0x00);
    (void)t0;
#elif defined(LS_KA_NOPS)
    prism_write_byte(PRISM_REG_HOST, 0x02);     /* the SE0 timed by LS_KA_NOPS nops (one instruction = 8 clocks) */
    asm volatile(".rept %0\n nop\n .endr" :: "i"(LS_KA_NOPS));
    prism_write_byte(PRISM_REG_HOST, 0x00);
    (void)t0;
#else
    prism_write_byte(PRISM_REG_HOST, 0x02);
    t0 = read_cycle();
    while (elapsed(t0) < KEEPALIVE_CYCLES) ;
    prism_write_byte(PRISM_REG_HOST, 0x00);
#endif
    return;
#endif
    uint8_t t[3];
    uint32_t field = frame & 0x7FFu;
    t[0] = PID_SOF;
    t[1] = (uint8_t)field;
    t[2] = token_byte2(field);
    frame++;
    n_sof++;
    xfer(t, 0, 0, true);
}

/* a SOF when a millisecond has passed since the last */
static void sof_tick(void)
{
    if (elapsed(t_sof) >= MS_CYCLES) {
        t_sof = read_cycle();
        sof();
    }
}

/* n milliseconds of idle bus with its SOFs */
static void wait_ms(uint32_t ms)
{
    uint32_t t0 = read_cycle();
    while (elapsed(t0) < ms * MS_CYCLES)
        sof_tick();
}

/* ------------------------------------------------------------------ */

static uint8_t mps0 = 8;                        /* endpoint 0's packet size, from the device descriptor */
static uint16_t dev_vid, dev_pid;
static uint8_t  ep_in, ep_out;                  /* the first bulk IN / OUT endpoints of the configuration */
static uint8_t  dev_class;                      /* the first interface's class */
static bool     tog_in, tog_out;                /* their data toggles */
#define HID_MAX 4
static uint8_t  hid_n;                          /* HID interrupt IN endpoints found in the configuration */
static uint8_t  hid_if[HID_MAX], hid_ep[HID_MAX], hid_mps[HID_MAX], hid_sub[HID_MAX], hid_proto[HID_MAX];
static bool     hid_tog[HID_MAX];

/* SETUP token + DATA0 (8 bytes): the device must ACK */
static int ctrl_setup(uint8_t addr, const uint8_t *s8)
{
    uint8_t t[3], d[9];
    token(t, PID_SETUP, addr, 0);
    d[0] = PID_DATA0;
    for (int i = 0; i < 8; i++) d[i + 1] = s8[i];
    for (int tries = 0; tries < 4; tries++) {
        int n = xfer(t, d, 9, false);
        if (n == 1 && rx[0] == PID_ACK) return 0;
        n_retry++;
        sof_tick();
    }
    return -1;
}

/* IN: one packet into dst (at most max bytes).  Returns the payload length,
   -1 on no answer / too many NAKs, -2 on STALL. */
static int in_packet_n(uint8_t addr, uint8_t ep, uint8_t *dst, uint32_t max, bool *toggle, int max_tries)
{
    uint8_t t[3];
    token(t, PID_IN, addr, ep);
    for (int tries = 0; tries < max_tries; tries++) {
        int n = xfer(t, 0, 0, false);
        if (n <= 0) { n_retry++; sof_tick(); continue; }
        if (rx[0] == PID_NAK) { n_nak++; sof_tick(); continue; }
        if (rx[0] == PID_STALL) return -2;
        if (rx[0] == PID_DATA0 || rx[0] == PID_DATA1) {
            if (n < 3) { n_retry++; continue; }
            uint32_t len = (uint32_t)n - 3;                 /* PID and CRC16 off */
            uint16_t crc = usb_crc16(rx + 1, len);
            if (rx[1 + len] != (crc & 0xff) || rx[2 + len] != (crc >> 8)) {
                n_crc++;                                    /* the chroma sent no ACK: the device repeats it */
                sof_tick();
                continue;
            }
            bool is1 = rx[0] == PID_DATA1;
            if (is1 != *toggle) { n_retry++; sof_tick(); continue; }   /* a retransmission: our ACK was lost */
            *toggle = !*toggle;
            for (uint32_t i = 0; i < len && i < max; i++) dst[i] = rx[1 + i];
            return (int)(len < max ? len : max);
        }
        n_retry++;
    }
    return -1;
}

static int in_packet(uint8_t addr, uint8_t ep, uint8_t *dst, uint32_t max, bool *toggle)
{
    return in_packet_n(addr, ep, dst, max, toggle, 200);
}

/* OUT + DATA1 zero-length: the status stage of a control read */
static int out_zlp(uint8_t addr)
{
    uint8_t t[3], d[1] = { PID_DATA1 };
    token(t, PID_OUT, addr, 0);
    for (int tries = 0; tries < 50; tries++) {
        int n = xfer(t, d, 1, false);
        if (n == 1 && rx[0] == PID_ACK) return 0;
        if (n == 1 && rx[0] == PID_STALL) return -2;
        if (n == 1 && rx[0] == PID_NAK) n_nak++; else n_retry++;
        sof_tick();
    }
    return -1;
}

/* a control read: SETUP, the data stage in mps0 packets, the status ZLP */
static int control_read(uint8_t addr, const uint8_t *s8, uint8_t *dst, uint32_t max)
{
    uint32_t wlen = s8[6] | (s8[7] << 8), total = 0;
    bool toggle = true;
    if (wlen > max) wlen = max;
    if (ctrl_setup(addr, s8) < 0) return -1;
    while (total < wlen) {
        int n = in_packet(addr, 0, dst + total, wlen - total, &toggle);
        if (n < 0) return n;
        total += (uint32_t)n;
        if ((uint32_t)n < mps0) break;                      /* a short packet ends the stage */
    }
    if (out_zlp(addr) < 0) return -3;
    return (int)total;
}

/* a control write without data: SETUP, the status ZLP from the device */
static int control_nodata(uint8_t addr, const uint8_t *s8)
{
    bool toggle = true;
    uint8_t dummy[8];
    if (ctrl_setup(addr, s8) < 0) return -1;
    int n = in_packet(addr, 0, dummy, sizeof dummy, &toggle);
    return n < 0 ? n : 0;
}

/* bulk OUT: one packet of n bytes (n <= 64), retried on NAK */
static void stats(void);
static int bulk_out(uint8_t addr, uint8_t ep, const uint8_t *p, uint32_t n)
{
    uint8_t t[3], d[65];
    token(t, PID_OUT, addr, ep);
    d[0] = tog_out ? PID_DATA1 : PID_DATA0;
    for (uint32_t i = 0; i < n; i++) d[i + 1] = p[i];
    int r = 0;
    for (int tries = 0; tries < 10000; tries++) {
        r = xfer(t, d, n + 1, false);
        if (r == 1 && rx[0] == PID_ACK) { tog_out = !tog_out; return 0; }
        if (r == 1 && rx[0] == PID_STALL) return -2;
        if (r == 1 && rx[0] == PID_NAK) n_nak++; else n_retry++;
        if (tries % 2000 == 1999) {
            dputs("  bulk_out ep "); dput_dec(ep); dputs(" "); dput_dec(n); dputs(" bytes: "); dput_dec((uint32_t)tries + 1);
            dputs(" tries, last r="); dput_dec((uint32_t)(r < 0 ? 0 : r)); dputs(" pid "); dput_hex(r > 0 ? rx[0] : 0, 2);
            dputs(" si "); dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS))); dnl();
            stats();
        }
        sof_tick();
    }
    dputs("  bulk_out gave up, last r="); dput_dec((uint32_t)(r < 0 ? 0 : r)); dnl();
    return -1;
}

/* ------------------------------------------------------------------ */

static uint8_t buf[256];

static void print_result(const char *what, int n)
{
    dputs(what);
    if (n < 0) {
        dputs(n == -2 ? ": STALL" : n == -3 ? ": status stage failed" : ": no answer");
        dnl();
        return;
    }
    dputs(": "); dput_dec((uint32_t)n); dputs(" bytes: ");
    dput_bytes(buf, (uint32_t)n);
    dnl();
}

static void print_string(const uint8_t *p, int n)
{
    debug_uart_putc('"');
    for (int i = 2; i + 1 < n; i += 2)
        debug_uart_putc(p[i] >= 32 && p[i] < 127 && p[i + 1] == 0 ? (char)p[i] : '?');
    debug_uart_putc('"');
}

static int get_descriptor(uint8_t addr, uint8_t type, uint8_t index, uint16_t lang, uint32_t len)
{
    uint8_t s[8] = { 0x80, 0x06, index, type, (uint8_t)lang, (uint8_t)(lang >> 8), (uint8_t)len, (uint8_t)(len >> 8) };
    return control_read(addr, s, buf, len);
}

static void line_state(uint32_t *dp, uint32_t *dm)
{
    uint32_t v = prism_read(PRISM_REG_IN_DATA);
    *dp = (v >> 4) & 1;
    *dm = (v >> 5) & 1;
}

static void stats(void)
{
    dputs("stats xfer="); dput_dec(n_xfer);
    dputs(" sof=");       dput_dec(n_sof);
    dputs(" nak=");       dput_dec(n_nak);
    dputs(" timeout=");   dput_dec(n_timeout);
    dputs(" retry=");     dput_dec(n_retry);
    dputs(" crc=");       dput_dec(n_crc);
    dputs(" recover=");   dput_dec(n_recover);
    dputs(" loop=");      dput_dec(n_loop_ok); debug_uart_putc('/'); dput_dec(n_loop);
    dputs(" hid=");       dput_dec(n_hid);
    dputs(" si=");        dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)));
    dputs(" in=");        dput_hex(prism_read(PRISM_REG_IN_DATA), 8);
    dputs(" out=");       dput_hex(prism_read(PRISM_REG_OUT_DATA), 6);
    dnl();
}

static bool enumerate(void)
{
    static const uint8_t set_address[8] = { 0x00, 0x05, 0x01, 0, 0, 0, 0, 0 };
    static const uint8_t set_config[8]  = { 0x00, 0x09, 0x01, 0, 0, 0, 0, 0 };
    int n;
    uint8_t addr = 0;

    for (int attempt = 0; ; attempt++) {
        uint32_t ms = attempt ? 50 : 20;
        dputs("bus reset "); dput_dec(ms); dputs(" ms"); dnl();
        prism_write_byte(PRISM_REG_HOST, 0x00);
        prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);
        prism_write_byte(PRISM_REG_HOST, 0x02);
        {
            uint32_t t0 = read_cycle();
            while (elapsed(t0) < ms * MS_CYCLES) ;
        }
        prism_write_byte(PRISM_REG_HOST, 0x00);
        t_sof = read_cycle();
        wait_ms(attempt ? 100 : 20);                        /* the device's recovery, with SOFs */

        mps0 = 8;
        n = get_descriptor(0, 1, 0, 0, 8);
        print_result("GET_DESCRIPTOR device (8)", n);
        if (n >= 8) break;
        if (attempt == 2) return false;
        wait_ms(200);
    }
    mps0 = buf[7];
    dputs("  bMaxPacketSize0 "); dput_dec(mps0); dnl();
#ifdef USB_LS
    {   /* diagnostic: a 3-packet read at address 0 proves the host's ACKs reach the device
           (a lost ACK makes the device repeat DATA1: "retransmission" retries) */
        uint32_t r0 = n_retry, c0 = n_crc, t0 = n_timeout;
        n = get_descriptor(0, 1, 0, 0, 18);
        print_result("LS diag: GET_DESCRIPTOR device (18) at address 0", n);
        dputs("  LS diag: retries +"); dput_dec(n_retry - r0); dputs(" crc +"); dput_dec(n_crc - c0);
        dputs(" timeouts +"); dput_dec(n_timeout - t0); dnl();
        wait_ms(5);
    }
#endif

    n = control_nodata(0, set_address);
    print_result("SET_ADDRESS 1", n);
    if (n < 0) return false;
    addr = 1;
#ifdef USB_LS
    {   /* diagnostic: the recovery wait WITHOUT keep-alives (3 ms idle is still short of a suspend),
           then one SETUP at address 1 with no keep-alive in between */
        uint32_t t0 = read_cycle();
        while (elapsed(t0) < 3 * MS_CYCLES) ;
        n = get_descriptor(addr, 1, 0, 0, 8);
        print_result("LS diag: GET_DESCRIPTOR (8) at address 1, no keep-alives since SET_ADDRESS", n);
        if (n < 8) {
            int m = get_descriptor(0, 1, 0, 0, 8);
            print_result("LS diag: GET_DESCRIPTOR (8) at address 0, still no keep-alives", m);
        }
        t_sof = read_cycle();
    }
#else
    wait_ms(5);
#endif

    n = get_descriptor(addr, 1, 0, 0, 18);
    print_result("GET_DESCRIPTOR device", n);
#ifdef USB_LS
    if (n < 18) {   /* diagnostic: did the device keep address 0? */
        int m = get_descriptor(0, 1, 0, 0, 8);
        print_result("LS diag: GET_DESCRIPTOR (8) at address 0 after SET_ADDRESS", m);
        dputs(m >= 8 ? "  LS diag: the device still answers at address 0 (it did not take the address)" :
                       "  LS diag: the device answers neither address");
        dnl();
    }
#endif
    if (n < 18) return false;
    dputs("  USB "); dput_hex(buf[3], 1); debug_uart_putc('.'); dput_hex(buf[2], 2);
    dputs(" class "); dput_hex(buf[4], 2); debug_uart_putc('/'); dput_hex(buf[5], 2); debug_uart_putc('/'); dput_hex(buf[6], 2);
    dputs(" VID "); dput_hex(buf[8] | (buf[9] << 8), 4);
    dputs(" PID "); dput_hex(buf[10] | (buf[11] << 8), 4);
    dputs(" rev "); dput_hex(buf[13], 1); debug_uart_putc('.'); dput_hex(buf[12], 2);
    dputs(" strings "); dput_dec(buf[14]); debug_uart_putc('/'); dput_dec(buf[15]); debug_uart_putc('/'); dput_dec(buf[16]);
    dputs(" configs "); dput_dec(buf[17]); dnl();
    uint8_t i_mfr = buf[14], i_prod = buf[15], i_ser = buf[16];
    dev_vid = (uint16_t)(buf[8] | (buf[9] << 8));
    dev_pid = (uint16_t)(buf[10] | (buf[11] << 8));

    n = get_descriptor(addr, 2, 0, 0, 9);
    print_result("GET_DESCRIPTOR config (9)", n);
    if (n < 9) return false;
    uint32_t total = buf[2] | (buf[3] << 8);
    if (total > sizeof buf) total = sizeof buf;
    n = get_descriptor(addr, 2, 0, 0, total);
    print_result("GET_DESCRIPTOR config", n);
    if (n < 9) return false;
    dputs("  interfaces "); dput_dec(buf[4]); dputs(" power "); dput_dec(buf[8] * 2); dputs(" mA");
    dputs(buf[7] & 0x40 ? " self-powered" : " bus-powered"); dnl();
    uint8_t cur_if = 0, cur_class = 0, cur_sub = 0, cur_proto = 0;
    for (uint32_t pos = 0; pos + 1 < (uint32_t)n && buf[pos] >= 2; pos += buf[pos]) {
        const uint8_t *d = buf + pos;
        if (d[1] == 4 && d[0] >= 9) {
            if (!dev_class) dev_class = d[5];
            cur_if = d[2]; cur_class = d[5]; cur_sub = d[6]; cur_proto = d[7];
            dputs("  interface "); dput_dec(d[2]); dputs(" alt "); dput_dec(d[3]);
            dputs(" class "); dput_hex(d[5], 2); debug_uart_putc('/'); dput_hex(d[6], 2); debug_uart_putc('/'); dput_hex(d[7], 2);
            dputs(" endpoints "); dput_dec(d[4]); dnl();
        } else if (d[1] == 5 && d[0] >= 7) {
            static const char *const types[] = { "control", "isochronous", "bulk", "interrupt" };
            dputs("    endpoint "); dput_hex(d[2], 2); debug_uart_putc(' ');
            dputs(d[2] & 0x80 ? "IN  " : "OUT "); dputs(types[d[3] & 3]);
            dputs(" mps "); dput_dec(d[4] | (d[5] << 8)); dputs(" interval "); dput_dec(d[6]); dnl();
            if ((d[3] & 3) == 2) {
                if ((d[2] & 0x80) && !ep_in)  ep_in  = d[2] & 0xF;
                if (!(d[2] & 0x80) && !ep_out) ep_out = d[2] & 0xF;
            }
            if ((d[3] & 3) == 3 && (d[2] & 0x80) && cur_class == 3 && hid_n < HID_MAX) {
                hid_if[hid_n] = cur_if; hid_ep[hid_n] = d[2] & 0xF;
                hid_mps[hid_n] = d[4] > 64 ? 64 : d[4];
                hid_sub[hid_n] = cur_sub; hid_proto[hid_n] = cur_proto;
                hid_tog[hid_n] = false;
                hid_n++;
            }
        }
    }

    uint16_t lang = 0x0409;
    n = get_descriptor(addr, 3, 0, 0, 255);
    if (n >= 4) lang = buf[2] | (buf[3] << 8);
    dputs("string languages: "); if (n >= 4) dput_hex(lang, 4); else dputs("none"); dnl();
    const uint8_t idx[3] = { i_mfr, i_prod, i_ser };
    static const char *const names[3] = { "manufacturer ", "product      ", "serial       " };
    for (int k = 0; k < 3; k++) {
        if (!idx[k]) continue;
        n = get_descriptor(addr, 3, idx[k], lang, 255);
        dputs("  "); dputs(names[k]);
        if (n > 2) print_string(buf, n); else dputs("(none)");
        dnl();
    }

    n = control_nodata(addr, set_config);
    print_result("SET_CONFIGURATION 1", n);
    if (n < 0) return false;
    dputs("ENUMERATED: address 1, configuration 1"); dnl();
    return true;
}

/* ------------------------------------------------------------------ */
/* HID: SET_IDLE (reports only on a change) and, on a boot interface, SET_PROTOCOL
   boot (the fixed 8-byte keyboard / 3-byte mouse reports) for every HID interface */
static int hid_setup(uint8_t addr)
{
    int bad = 0;
    for (uint32_t k = 0; k < hid_n; k++) {
        uint8_t set_idle[8]  = { 0x21, 0x0A, 0x00, 0x00, hid_if[k], 0, 0, 0 };
        uint8_t set_proto[8] = { 0x21, 0x0B, 0x00, 0x00, hid_if[k], 0, 0, 0 };
        int n = control_nodata(addr, set_idle);
        dputs("HID interface "); dput_dec(hid_if[k]); dputs(" ep "); dput_hex(hid_ep[k] | 0x80, 2);
        dputs(hid_proto[k] == 1 ? " keyboard" : hid_proto[k] == 2 ? " mouse" : " other");
        dputs(" SET_IDLE"); dputs(n < 0 ? " failed" : " ok");
        if (hid_sub[k] == 1) {
            int m = control_nodata(addr, set_proto);
            dputs(", SET_PROTOCOL boot"); dputs(m < 0 ? " failed" : " ok");
            if (m < 0) bad++;
        }
        dnl();
        if (n < 0) bad++;
    }
    return bad == (int)hid_n ? -1 : 0;                          /* (a consumer-control interface may STALL SET_IDLE: poll anyway) */
}

/* one IN on every HID endpoint: a report is printed, a NAK is silence */
static void hid_poll(uint8_t addr)
{
    uint8_t rep[64];
    for (uint32_t k = 0; k < hid_n; k++) {
        int n = in_packet_n(addr, hid_ep[k], rep, hid_mps[k], &hid_tog[k], 1);
        if (n <= 0) continue;
        n_hid++;
        dputs(hid_proto[k] == 1 ? "KBD   " : hid_proto[k] == 2 ? "MOUSE " : "HID   ");
        dputs("if "); dput_dec(hid_if[k]); dputs(": "); dput_bytes(rep, (uint32_t)n);
        if (hid_proto[k] == 1 && n >= 3) {
            static const char *const mods[8] = { "LCtrl", "LShift", "LAlt", "LGui", "RCtrl", "RShift", "RAlt", "RGui" };
            dputs("  ");
            for (int b = 0; b < 8; b++) if (rep[0] & (1 << b)) { dputs(mods[b]); debug_uart_putc(' '); }
            for (int i = 2; i < n; i++) {
                uint8_t key = rep[i];
                if (!key) continue;
                if (key >= 0x04 && key <= 0x1D) { debug_uart_putc('\''); debug_uart_putc((char)('a' + key - 0x04)); debug_uart_putc('\''); }
                else if (key >= 0x1E && key <= 0x26) { debug_uart_putc('\''); debug_uart_putc((char)('1' + key - 0x1E)); debug_uart_putc('\''); }
                else if (key == 0x27) dputs("'0'");
                else if (key == 0x28) dputs("Enter");
                else if (key == 0x29) dputs("Esc");
                else if (key == 0x2A) dputs("Backspace");
                else if (key == 0x2B) dputs("Tab");
                else if (key == 0x2C) dputs("Space");
                else { dputs("key "); dput_hex(key, 2); }
                debug_uart_putc(' ');
            }
            if (!rep[0] && !rep[2]) dputs("  (released)");
        } else if (hid_proto[k] == 2 && n >= 3) {
            dputs("  buttons");
            if (rep[0] & 1) dputs(" L");
            if (rep[0] & 2) dputs(" R");
            if (rep[0] & 4) dputs(" M");
            if (!(rep[0] & 7)) dputs(" none");
            dputs(" dx "); if (rep[1] & 0x80) { debug_uart_putc('-'); dput_dec(256u - rep[1]); } else dput_dec(rep[1]);
            dputs(" dy "); if (rep[2] & 0x80) { debug_uart_putc('-'); dput_dec(256u - rep[2]); } else dput_dec(rep[2]);
            if (n >= 4) { dputs(" wheel "); if (rep[3] & 0x80) { debug_uart_putc('-'); dput_dec(256u - rep[3]); } else dput_dec(rep[3]); }
        }
        dnl();
    }
}

/* FTDI SIO vendor requests: reset, 115200 8N1, no flow control, DTR/RTS on, 2 ms latency */
static int ftdi_setup(uint8_t addr)
{
    static const uint8_t reqs[][8] = {
        { 0x40, 0x00, 0x00, 0x00, 0, 0, 0, 0 },     /* SIO_RESET */
        { 0x40, 0x03, 0x1A, 0x00, 0, 0, 0, 0 },     /* SIO_SET_BAUDRATE: 3 MHz / 26 = 115384 */
        { 0x40, 0x04, 0x08, 0x00, 0, 0, 0, 0 },     /* SIO_SET_DATA: 8 bits, no parity, 1 stop */
        { 0x40, 0x02, 0x00, 0x00, 0, 0, 0, 0 },     /* SIO_SET_FLOW_CTRL: none */
        { 0x40, 0x01, 0x03, 0x03, 0, 0, 0, 0 },     /* SIO_SET_MODEM_CTRL: DTR and RTS on */
        { 0x40, 0x09, 0x02, 0x00, 0, 0, 0, 0 },     /* SIO_SET_LATENCY_TIMER: 2 ms */
    };
    for (unsigned k = 0; k < sizeof reqs / sizeof reqs[0]; k++) {
        int n = control_nodata(addr, reqs[k]);
        if (n < 0) { dputs("FTDI request "); dput_hex(reqs[k][1], 2); dputs(" failed"); dnl(); return -1; }
    }
    tog_in = tog_out = false;                               /* bulk toggles start at DATA0 */
    dputs("FTDI cable set to 115200 8N1, DTR/RTS on"); dnl();
    return 0;
}

/* one line out of the bulk OUT endpoint, read back from the bulk IN one
   (every FTDI IN packet starts with two modem / line status bytes) */
static void ftdi_loopback(uint8_t addr, uint32_t seq, bool verbose)
{
    uint8_t msg[40], got[64];
    uint32_t n = 0, gn = 0, polls = 0;
    const char *m = "PRISM USB host loopback ";
    while (*m) msg[n++] = (uint8_t)*m++;
    uint32_t v = seq, d[10], k = 0;
    do { uint32_t q = 0, r = v; while (r >= 10) { r -= 10; q++; } d[k++] = r; v = q; } while (v);
    while (k) msg[n++] = (uint8_t)('0' + d[--k]);
    msg[n++] = '\n';
    n_loop++;
    if (bulk_out(addr, ep_out, msg, n) < 0) {
        dputs("loopback "); dput_dec(seq); dputs(": bulk OUT failed"); dnl();
        return;
    }
    uint32_t t0 = read_cycle();
    uint8_t status[2] = { 0, 0 };
    while (gn < n && elapsed(t0) < 200 * MS_CYCLES) {
        int r = in_packet(addr, ep_in, got, sizeof got, &tog_in);
        polls++;
        if (r < 0) { dputs("loopback "); dput_dec(seq); dputs(": bulk IN failed"); dnl(); return; }
        if (r >= 2) { status[0] = got[0]; status[1] = got[1]; }
        for (int i = 2; i < r && gn < sizeof buf; i++) buf[gn++] = got[i];
        sof_tick();
    }
    bool ok = gn == n;
    for (uint32_t i = 0; ok && i < n; i++) ok = buf[i] == msg[i];
    if (ok) n_loop_ok++;
    if (verbose || !ok) {
        dputs("loopback "); dput_dec(seq); dputs(ok ? ": OK " : ": MISMATCH ");
        dput_dec(gn); dputs(" of "); dput_dec(n); dputs(" bytes back in "); dput_dec(elapsed(t0) / (MS_CYCLES / 10)); dputs(" x 0.1 ms, ");
        dput_dec(polls); dputs(" INs, status "); dput_hex(status[0], 2); debug_uart_putc(' '); dput_hex(status[1], 2);
        if (ok) { dputs(": \""); for (uint32_t i = 0; i + 1 < gn; i++) debug_uart_putc((char)buf[i]); debug_uart_putc('"'); }
        else { dputs(": "); dput_bytes(buf, gn < 40 ? gn : 40); }
        dnl();
    }
}

/* ------------------------------------------------------------------ */
/* USB mass storage, bulk-only transport */

static uint8_t  sector[512];
static uint32_t bot_tag = 1;

/* CLEAR_FEATURE(ENDPOINT_HALT) on a stalled bulk endpoint; its toggle restarts at DATA0 */
static void clear_halt(uint8_t addr, uint8_t ep_addr)
{
    uint8_t s8[8] = { 0x02, 0x01, 0x00, 0x00, ep_addr, 0, 0, 0 };
    control_nodata(addr, s8);
    if (ep_addr & 0x80) tog_in = false; else tog_out = false;
}

/* one SCSI command: CBW out, the data in (dlen bytes at most), the CSW.
   Returns the CSW status (0 passed, 1 failed), -1 on a transport error;
   *got = the data bytes received */
static int bot_command(uint8_t addr, const uint8_t *cb, uint8_t cblen, uint8_t *data, uint32_t dlen, uint32_t *got)
{
    uint8_t cbw[31], csw[16];
    uint32_t tag = bot_tag++, total = 0;
    for (int i = 0; i < 31; i++) cbw[i] = 0;
    cbw[0] = 'U'; cbw[1] = 'S'; cbw[2] = 'B'; cbw[3] = 'C';
    cbw[4] = (uint8_t)tag; cbw[5] = (uint8_t)(tag >> 8); cbw[6] = (uint8_t)(tag >> 16); cbw[7] = (uint8_t)(tag >> 24);
    cbw[8] = (uint8_t)dlen; cbw[9] = (uint8_t)(dlen >> 8); cbw[10] = (uint8_t)(dlen >> 16); cbw[11] = (uint8_t)(dlen >> 24);
    cbw[12] = dlen ? 0x80 : 0x00;                           /* data in */
    cbw[13] = 0;                                            /* LUN 0 */
    cbw[14] = cblen;
    for (int i = 0; i < cblen; i++) cbw[15 + i] = cb[i];
    *got = 0;
    dputs("  CBW op "); dput_hex(cb[0], 2); dputs(" -> ep "); dput_dec(ep_out); dnl();
    if (bulk_out(addr, ep_out, cbw, 31) < 0) { dputs("  CBW not accepted"); dnl(); return -1; }
    dputs("  CBW accepted"); dnl();
    while (total < dlen) {
        int n = in_packet_n(addr, ep_in, data + total, dlen - total, &tog_in, 20000);
        if (n == -2) { clear_halt(addr, 0x80 | ep_in); break; }     /* the device had less: STALL, then the CSW */
        if (n < 0) { dputs("  data stage: no answer"); dnl(); return -1; }
        total += (uint32_t)n;
        if ((uint32_t)n < 64) break;
    }
    *got = total;
    int n = in_packet_n(addr, ep_in, csw, 13, &tog_in, 20000);
    if (n == -2) { clear_halt(addr, 0x80 | ep_in); n = in_packet_n(addr, ep_in, csw, 13, &tog_in, 20000); }
    if (n != 13 || csw[0] != 'U' || csw[1] != 'S' || csw[2] != 'B' || csw[3] != 'S') {
        dputs("  bad CSW ("); dput_dec(n < 0 ? 0 : (uint32_t)n); dputs(" bytes): "); if (n > 0) dput_bytes(csw, (uint32_t)n); dnl();
        return -1;
    }
    return csw[12];
}

static void print_sense(uint8_t addr)
{
    static const uint8_t cb[6] = { 0x03, 0, 0, 0, 18, 0 };
    uint32_t got;
    uint8_t sense[18];
    if (bot_command(addr, cb, 6, sense, 18, &got) == 0 && got >= 14) {
        dputs("  sense key "); dput_hex(sense[2] & 0xF, 1); dputs(" ASC "); dput_hex(sense[12], 2); dputs(" ASCQ "); dput_hex(sense[13], 2); dnl();
    }
}

static void mass_storage(uint8_t addr)
{
    static const uint8_t test_unit_ready[6] = { 0x00, 0, 0, 0, 0, 0 };
    static const uint8_t inquiry[6]         = { 0x12, 0, 0, 0, 36, 0 };
    static const uint8_t read_capacity[10]  = { 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    static const uint8_t read10[10]         = { 0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0 };    /* LBA 0, one block */
    uint32_t got;
    int st;

    {
        uint8_t s8[8] = { 0xA1, 0xFE, 0, 0, 0, 0, 1, 0 };   /* GET MAX LUN */
        int n = control_read(addr, s8, buf, 1);
        dputs("mass storage: max LUN "); if (n == 1) dput_dec(buf[0]); else dputs("(not supported)"); dnl();
    }
    for (int tries = 0; tries < 10; tries++) {
        st = bot_command(addr, test_unit_ready, 6, 0, 0, &got);
        dputs("TEST UNIT READY: "); dputs(st == 0 ? "ready" : st == 1 ? "not ready" : "transport error"); dnl();
        if (st == 0) break;
        if (st == 1) print_sense(addr);
        if (st < 0) return;
        wait_ms(200);
    }
    st = bot_command(addr, inquiry, 6, buf, 36, &got);
    if (st != 0 || got < 36) { dputs("INQUIRY failed"); dnl(); return; }
    dputs("INQUIRY: type "); dput_hex(buf[0] & 0x1F, 2); dputs(buf[1] & 0x80 ? " removable" : " fixed");
    dputs(" vendor \""); for (int i = 8; i < 16; i++) debug_uart_putc((char)buf[i]);
    dputs("\" product \""); for (int i = 16; i < 32; i++) debug_uart_putc((char)buf[i]);
    dputs("\" rev \""); for (int i = 32; i < 36; i++) debug_uart_putc((char)buf[i]); dputs("\""); dnl();

    st = bot_command(addr, read_capacity, 10, buf, 8, &got);
    if (st != 0 || got < 8) { dputs("READ CAPACITY failed"); dnl(); if (st == 1) print_sense(addr); return; }
    uint32_t last_lba = ((uint32_t)buf[0] << 24) | (buf[1] << 16) | (buf[2] << 8) | buf[3];
    uint32_t bsize    = ((uint32_t)buf[4] << 24) | (buf[5] << 16) | (buf[6] << 8) | buf[7];
    dputs("READ CAPACITY: "); dput_dec(last_lba + 1); dputs(" blocks of "); dput_dec(bsize); dputs(" bytes = ");
    dput_dec((uint32_t)(((uint64_t)(last_lba + 1) * bsize) >> 20)); dputs(" MB"); dnl();
    if (bsize != 512) { dputs("  (only 512-byte blocks are read here)"); dnl(); return; }

    uint32_t t0 = read_cycle();
    st = bot_command(addr, read10, 10, sector, 512, &got);
    uint32_t dt = elapsed(t0);
    if (st != 0 || got != 512) { dputs("READ(10) block 0 failed: status "); dput_dec((uint32_t)st); dputs(", "); dput_dec(got); dputs(" bytes"); dnl(); if (st == 1) print_sense(addr); return; }
    dputs("READ(10) block 0: 512 bytes in "); dput_dec(dt / (MS_CYCLES / 10)); dputs(" x 0.1 ms"); dnl();
    dputs("  bytes 0-31:  "); dput_bytes(sector, 32); dnl();
    dputs("  signature "); dput_hex(sector[510], 2); debug_uart_putc(' '); dput_hex(sector[511], 2);
    dputs(sector[510] == 0x55 && sector[511] == 0xAA ? " = boot sector OK" : " (no 55 AA)"); dnl();
    if (sector[510] == 0x55 && sector[511] == 0xAA) {
        bool any = false;
        for (int k = 0; k < 4; k++) {
            const uint8_t *e = sector + 446 + 16 * k;
            if (e[4] == 0) continue;
            any = true;
            uint32_t start = e[8] | (e[9] << 8) | ((uint32_t)e[10] << 16) | ((uint32_t)e[11] << 24);
            uint32_t size  = e[12] | (e[13] << 8) | ((uint32_t)e[14] << 16) | ((uint32_t)e[15] << 24);
            dputs("  partition "); dput_dec((uint32_t)k + 1); dputs(": type "); dput_hex(e[4], 2);
            dputs(e[0] & 0x80 ? " active" : ""); dputs(" start LBA "); dput_dec(start);
            dputs(" size "); dput_dec(size); dputs(" blocks = "); dput_dec(size >> 11); dputs(" MB"); dnl();
        }
        if (!any) {
            dputs("  no partition table: a volume boot record, OEM \"");
            for (int i = 3; i < 11; i++) debug_uart_putc(sector[i] >= 32 && sector[i] < 127 ? (char)sector[i] : '.');
            dputs("\""); dnl();
        }
    }
    dputs("MASS STORAGE OK"); dnl();
}

static void reset_session(void)
{
    n_xfer = n_sof = n_nak = n_timeout = n_retry = n_crc = n_recover = 0;
    n_loop = n_loop_ok = 0;
    tog_in = tog_out = false;
    ep_in = ep_out = 0;
    dev_vid = dev_pid = 0;
    dev_class = 0;
    hid_n = 0; n_hid = 0;
    frame = 0;
    bot_tag = 1;
}

int main(void)
{
    uint32_t v, dp, dm, t_stat;

    dputs(PROGRAM_NAME " START clk "); dput_dec(CLK_MHZ); dputs(" MHz, "); dput_dec(BIT_CLOCKS); dputs(" clocks per bit"); dnl();
    v = usb_setup();
    dputs(v == 0 ? "chroma loaded" : "chroma load errors");
    dnl();

    for (uint32_t session = 1; ; session++) {
        reset_session();
        while (1) {
            line_state(&dp, &dm);
#ifdef USB_LS
            if (dm && !dp) break;
            dputs(dp ? "a FULL-SPEED device is attached (D+ high): use usbhost_fs" : "no device (D+ and D- low)"); dnl();
#else
            if (dp && !dm) break;
            dputs(dm ? "a LOW-SPEED device is attached (D- high): use usbhost_ls" : "no device (D+ and D- low)"); dnl();
#endif
            uint32_t t0 = read_cycle();
            while (elapsed(t0) < 1000 * MS_CYCLES) ;
        }
#ifdef USB_LS
        dputs("low-speed device attached (D- high), session "); dput_dec(session); dnl();
#else
        dputs("full-speed device attached (D+ high), session "); dput_dec(session); dnl();
#endif
        {
            uint32_t t0 = read_cycle();
            while (elapsed(t0) < 100 * MS_CYCLES) ;            /* debounce / power up */
        }

        bool ok = enumerate();
        stats();
        if (!ok) { dputs("ENUMERATION FAILED: waiting for a re-plug"); dnl(); }
        bool ftdi = ok && dev_vid == 0x0403 && ep_in && ep_out && ftdi_setup(1) == 0;
        if (ok && !ftdi && dev_class == 0x08 && ep_in && ep_out) {
            wait_ms(50);
            mass_storage(1);
            stats();
        }
        bool hid = ok && !ftdi && hid_n > 0;
        if (hid) {
            wait_ms(20);
            hid = hid_setup(1) == 0;
            if (hid) { dputs("HID: polling "); dput_dec(hid_n); dputs(" interrupt endpoint(s) every "); dput_dec(HID_POLL_MS); dputs(" ms; type or move"); dnl(); }
        }
        if (ok && !ftdi && !hid && dev_class != 0x08) { dputs("not an FTDI serial, mass-storage or HID device: enumeration only"); dnl(); }

        t_stat = read_cycle();
        uint32_t t_loop = read_cycle(), t_line = read_cycle(), t_hid = read_cycle(), seq = 0, low = 0;
        while (1) {
#ifdef NO_SOF_WHILE_POLLING
            if (ok && !hid) sof_tick();                         /* experiment: no SOFs once the HID polling runs */
#else
            if (ok) sof_tick();                                 /* keep the device out of suspend */
#endif
            if (hid && elapsed(t_hid) >= HID_POLL_MS * MS_CYCLES) {
                t_hid = read_cycle();
                hid_poll(1);
            }
            if (ftdi && elapsed(t_loop) >= 1000 * MS_CYCLES) {
                t_loop = read_cycle();
                seq++;
                ftdi_loopback(1, seq, seq <= 3 || seq % 10 == 0);
            }
            if (elapsed(t_line) >= 20 * MS_CYCLES) {           /* detach: both lines low for 100 ms */
                t_line = read_cycle();
                line_state(&dp, &dm);
                low = (!dp && !dm) ? low + 1 : 0;
                if (low >= 5) { dputs("device removed"); dnl(); break; }
            }
            if (ok && elapsed(t_stat) >= 5000 * MS_CYCLES) {
                t_stat = read_cycle();
                stats();
            }
        }
    }
}
