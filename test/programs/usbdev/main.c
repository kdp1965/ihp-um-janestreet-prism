/*
 * usbdev: the PRISM USB low-speed device chroma (chroma_usb_ls, 32 states,
 * unfractured) on the test board's J_USB, with the control-transfer side
 * of a USB device in this program: SETUP packets land in FIFO A, the
 * replies to IN tokens are queued in FIFO B (PID, payload, CRC-16).  The
 * device enumerates as a vendor-specific device with one interface and no
 * endpoints, enough for a host to list it with its strings.
 *
 * Pins: D+ ui_in[4] / uo_out[2], D- ui_in[5] / uo_out[3], buffer OE
 * uo_out[4]; the 1.5 k pull-up on D- (JP_USB_PU) marks low speed.  The
 * debug UART on uo_out[6] reports every SETUP and what was answered.
 *
 * Not in the chroma (v1): address match (so one device on a root port),
 * CRC-5 on tokens, STALL.  Unsupported requests are answered with a
 * zero-length packet so the host moves on instead of timing out.
 */

#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"
extern const uint32_t chroma_usb_ls[];
extern const uint32_t chroma_usb_ls_ctrlReg;
extern const uint32_t chroma_usb_ls_pinmuxReg;

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))

#define CLK_HZ                  60000000u
#define BIT_CLOCKS              (CLK_HZ / 1500000u)        /* 40 at 60 MHz */
#define RDCYCLE_HZ              (CLK_HZ / 8u)              /* rdcycle counts once per 8-clock instruction cycle */
#define STABLE_CYCLES           (RDCYCLE_HZ / 50000u)      /* 20 us: three byte times with no new byte = the packet is complete */

#define PID_DATA0               0xC3u
#define PID_DATA1               0x4Bu
#define EP0_SIZE                8u

/* ------------------------------------------------------------------ */

static void dputs(const char *s)
{
    while (*s)
        debug_uart_putc(*s++);
}

static void dnl(void)
{
    debug_uart_putc('\n');
}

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

/* ------------------------------------------------------------------ */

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

static const uint8_t desc_device[18] = {
    18, 1,          /* bLength, DEVICE */
    0x10, 0x01,     /* bcdUSB 1.10 */
    0, 0, 0,        /* class / subclass / protocol: per interface */
    EP0_SIZE,       /* bMaxPacketSize0 */
    0x09, 0x12,     /* idVendor 0x1209 (pid.codes) */
    0x01, 0x00,     /* idProduct 0x0001 (test) */
    0x00, 0x01,     /* bcdDevice 1.00 */
    1, 2, 3,        /* iManufacturer, iProduct, iSerialNumber */
    1               /* bNumConfigurations */
};

static const uint8_t desc_config[18] = {
    9, 2,           /* bLength, CONFIGURATION */
    18, 0,          /* wTotalLength */
    1,              /* bNumInterfaces */
    1,              /* bConfigurationValue */
    0,              /* iConfiguration */
    0x80,           /* bus powered */
    50,             /* 100 mA */
    9, 4,           /* bLength, INTERFACE */
    0, 0,           /* bInterfaceNumber, bAlternateSetting */
    0,              /* bNumEndpoints */
    0xFF, 0, 0,     /* vendor specific */
    0               /* iInterface */
};

static const uint8_t str_langid[4] = { 4, 3, 0x09, 0x04 };
static const char *const strings[] = { "Tiny Tapeout", "PRISM USB LS device", "0001" };

/* a string descriptor (UTF-16LE) into buf; returns its length */
static uint32_t string_desc(uint8_t *buf, const char *s)
{
    uint32_t n = 2;
    while (*s) {
        buf[n++] = (uint8_t)*s++;
        buf[n++] = 0;
    }
    buf[0] = (uint8_t)n;
    buf[1] = 3;
    return n;
}

/* ------------------------------------------------------------------ */

static uint8_t  tx_buf[64];
static uint32_t tx_len, tx_pos, tx_wlen;
static bool     tx_active, tx_toggle, tx_zlp;
static uint8_t  configured;
static uint32_t n_setup, n_zlp, n_other, n_pkts, n_merged, n_get, n_set, rx_expect, rx_total;
static uint8_t  rx_buf[64];
static uint32_t rx_len;

static void fifo_b_flush(void)
{
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);
}

static bool fifo_b_empty(void)
{
    return (prism_read(SH1(PRISM_SH_FIFO_STATUS)) & PRISM_FIFO_EMPTY) != 0;
}

/* the chroma pops FIFO B's last byte before its bits are on the wire: a
   refill then would run into the same packet.  Wait for OE (out_data[2])
   to drop: the packet and its EOP are done. */
static bool chroma_idle(void)
{
    return (prism_read(PRISM_REG_OUT_DATA) & (1u << 2)) == 0;
}

/* queue one DATAx packet: PID, payload, CRC-16 */
static void queue_packet(const uint8_t *p, uint32_t n, bool data1)
{
    uint16_t crc = usb_crc16(p, n);
    prism_write_byte(SH1(PRISM_SH_FIFO), data1 ? PID_DATA1 : PID_DATA0);
    for (uint32_t i = 0; i < n; i++)
        prism_write_byte(SH1(PRISM_SH_FIFO), p[i]);
    prism_write_byte(SH1(PRISM_SH_FIFO), crc & 0xff);
    prism_write_byte(SH1(PRISM_SH_FIFO), crc >> 8);
    n_pkts++;
}

/* the next packet of the data stage, or the status-stage ZLP */
static void tx_next(void)
{
    if (tx_pos < tx_len) {
        uint32_t n = tx_len - tx_pos;
        if (n > EP0_SIZE) n = EP0_SIZE;
        queue_packet(tx_buf + tx_pos, n, tx_toggle);
        tx_pos += n;
        tx_toggle = !tx_toggle;
        if (tx_pos == tx_len && n == EP0_SIZE && tx_len < tx_wlen)
            tx_zlp = true;                      /* a short transfer that ended on a full packet */
        return;
    }
    if (tx_zlp) {
        tx_zlp = false;
        queue_packet(tx_buf, 0, tx_toggle);
        tx_toggle = !tx_toggle;
        return;
    }
    tx_active = false;
}

/* start a data stage of n bytes (clipped to wLength), DATA1 first */
static void tx_start(uint32_t n, uint32_t wlen)
{
    tx_len    = n < wlen ? n : wlen;
    tx_wlen   = wlen;
    tx_pos    = 0;
    tx_toggle = true;
    tx_zlp    = tx_len == 0;                    /* nothing to send: the answer is a zero-length DATA1 */
    tx_active = true;
    tx_next();
}

static void handle_setup(const uint8_t *s)
{
    uint8_t  bm_type  = s[0];
    uint8_t  request  = s[1];
    uint32_t w_value  = s[2] | (s[3] << 8);
    uint32_t w_length = s[6] | (s[7] << 8);
    uint32_t n = 0;
    const char *what = "zlp";

    n_setup++;
    fifo_b_flush();                             /* nothing stale answers this transfer */
    tx_active = false;

    if ((bm_type & 0x60) == 0x40) {             /* vendor: the console transport over EP0 */
        if (bm_type & 0x80) {                   /* 1 = GET: pending output, here a counter line */
            n_get++;
            const char *m = "PRISM ";
            while (*m) tx_buf[n++] = (uint8_t)*m++;
            uint32_t v = n_get, d[10], k = 0;
            do { uint32_t q = 0, r = v; while (r >= 10) { r -= 10; q++; } d[k++] = r; v = q; } while (v);
            while (k) tx_buf[n++] = (uint8_t)('0' + d[--k]);
            tx_buf[n++] = '\n';
            tx_start(n, w_length);
            what = "get";
        } else {                                /* 2 = SET: w_length bytes follow in OUT packets */
            n_set++;
            rx_expect = w_length;
            rx_len = 0;
            tx_start(0, 0);                     /* the status ZLP, taken after the data */
            what = "set";
        }
        if (n_get + n_set <= 3 || (n_get + n_set) % 500 == 0) {
            dputs("SETUP ");
            dput_bytes(s, 8);
            dputs(" -> ");
            dputs(what);
            dnl();
        }
        return;
    }

    if (bm_type & 0x80) {                       /* device to host: a data stage from us */
        if (request == 6) {                     /* GET_DESCRIPTOR */
            uint32_t type = w_value >> 8, index = w_value & 0xff;
            if (type == 1) {
                for (uint32_t i = 0; i < sizeof desc_device; i++) tx_buf[i] = desc_device[i];
                n = sizeof desc_device; what = "device";
            } else if (type == 2) {
                for (uint32_t i = 0; i < sizeof desc_config; i++) tx_buf[i] = desc_config[i];
                n = sizeof desc_config; what = "config";
            } else if (type == 3) {
                if (index == 0) {
                    for (uint32_t i = 0; i < 4; i++) tx_buf[i] = str_langid[i];
                    n = 4;
                } else if (index <= 3) {
                    n = string_desc(tx_buf, strings[index - 1]);
                }
                what = "string";
            } else {
                what = "desc?";                 /* qualifier, BOS, ...: a short (empty) answer */
            }
        } else if (request == 0) {              /* GET_STATUS */
            tx_buf[0] = 0; tx_buf[1] = 0; n = 2; what = "status";
        } else if (request == 8) {              /* GET_CONFIGURATION */
            tx_buf[0] = configured; n = 1; what = "getcfg";
        } else if (request == 10) {             /* GET_INTERFACE */
            tx_buf[0] = 0; n = 1; what = "getif";
        } else {
            what = "req?";
        }
        tx_start(n, w_length);
    } else {                                    /* host to device: our status stage is a ZLP on IN */
        if (request == 5)       what = "set_address";
        else if (request == 9) { what = "set_config"; configured = (uint8_t)w_value; }
        else if (request == 11) what = "set_interface";
        else if (request == 1 || request == 3) what = "feature";
        tx_start(0, 0);                         /* the ZLP; any OUT data lands in FIFO A and is dropped */
    }

    dputs("SETUP ");
    dput_bytes(s, 8);
    dputs(" -> ");
    dputs(what);
    if (bm_type & 0x80) {
        debug_uart_putc(' ');
        dput_dec(tx_len);
        debug_uart_putc('/');
        dput_dec(w_length);
    }
    dnl();
}

/* ------------------------------------------------------------------ */

static uint32_t usb_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_chroma(chroma_usb_ls, PRISM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_CFG0, chroma_usb_ls_ctrlReg);
    prism_write(PRISM_REG_PINMUX, chroma_usb_ls_pinmuxReg);
    prism_write(PRISM_REG_CFG1, (5u << 4) | 4u);                      /* in_prev1 <- D- (input 5) */
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CFG2, 0xD876500Eu);    /* in16 flag2, in19 comm0, in28-30 comm1-3, in31 match */
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CONST,
                (0x00u << 24) | (0x5Au << 16) | (0xD2u << 8) | 0x80u);  /* K3 address (unused), NAK, ACK, sync */
    prism_write_byte(PRISM_REG_COMPARE, 6);                           /* bit stuffing: six ones */
    prism_write(PRISM_REG_PRELOAD, BIT_CLOCKS / 2 - 1);               /* half-bit timer */
    prism_write(PRISM_REG_CRC_POLY, 0xA001u);                         /* CRC-16/USB, reflected */
    prism_write(PRISM_REG_CRC_EXPECTED, 0xB001u);                     /* its residual */
    prism_write(PRISM_REG_FIFO_STATUS, 0);                            /* flush A */
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX);           /* FIFO B = TX (host writes) */
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                        /* flush B */
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins((1u << 2) | (1u << 3) | (1u << 4));
    return errors;
}

int main(void)
{
    uint8_t  pkt[32];
    uint32_t v, t_sum;

    dputs("USBDEV START");
    dnl();
    v = usb_setup();
    dputs(v == 0 ? "chroma loaded" : "chroma load errors");
    dnl();
    t_sum = read_cycle();

    while (1) {
        uint32_t n = PRISM_FIFO_COUNT(prism_read(PRISM_REG_FIFO_STATUS));

        if (n) {
            /* wait until no byte has arrived for three byte times: the packet is complete */
            uint32_t t = read_cycle();
            while ((uint32_t)(read_cycle() - t) < STABLE_CYCLES) {
                uint32_t m = PRISM_FIFO_COUNT(prism_read(PRISM_REG_FIFO_STATUS));
                if (m != n) { n = m; t = read_cycle(); }
            }
            for (uint32_t i = 0; i < n; i++) {
                uint8_t b = prism_read_byte(PRISM_REG_FIFO);
                if (i < sizeof pkt) pkt[i] = b;
            }
            if (n > sizeof pkt) n = sizeof pkt;
            /* back-to-back packets (a status ZLP and the next SETUP) can
               share one read: split them by their CRC-16 */
            uint32_t pos = 0;
            while (pos < n) {
                uint32_t left = n - pos;
                if (left >= 10) {                       /* a SETUP first, whatever stage we think we are in: 8 bytes + a valid CRC-16 */
                    uint16_t crc = usb_crc16(pkt + pos, 8);
                    if (pkt[pos + 8] == (crc & 0xff) && pkt[pos + 9] == (crc >> 8)) {
                        if (pos) n_merged++;
                        rx_expect = 0;
                        handle_setup(pkt + pos);
                        pos += 10;
                        continue;
                    }
                }
                if (rx_expect) {                        /* an OUT data stage: up to 8 bytes + CRC per packet */
                    uint32_t d = rx_expect < 8 ? rx_expect : 8;
                    if (left < d + 2) {                 /* short: a retransmitted or stray packet, dropped */
                        n_other++;
                        break;
                    }
                    for (uint32_t i = 0; i < d; i++)
                        if (rx_len < sizeof rx_buf) rx_buf[rx_len++] = pkt[pos + i];
                    rx_expect -= d;
                    rx_total  += d;
                    pos += d + 2;
                    if (!rx_expect && n_set <= 3) {
                        dputs("SET data: ");
                        dput_bytes(rx_buf, rx_len);
                        dnl();
                    }
                    continue;
                }
                if (left >= 2 && pkt[pos] == 0 && pkt[pos + 1] == 0) {
                    n_zlp++;                            /* the status stage of a control read */
                    pos += 2;
                    continue;
                }
                n_other++;
                dputs("OUT ");
                dput_dec(left);
                dputs(" bytes: ");
                dput_bytes(pkt + pos, left);
                dnl();
                break;
            }
        }

        if (tx_active && fifo_b_empty() && chroma_idle())
            tx_next();                          /* the IN took the last packet and it is on the wire: the next one */

        if ((uint32_t)(read_cycle() - t_sum) >= 5 * RDCYCLE_HZ) {
            t_sum = read_cycle();
            dputs("stats setup="); dput_dec(n_setup);
            dputs(" zlp=");        dput_dec(n_zlp);
            dputs(" other=");      dput_dec(n_other);
            dputs(" sent=");       dput_dec(n_pkts);
            dputs(" merged=");     dput_dec(n_merged);
            dputs(" get=");        dput_dec(n_get);
            dputs(" set=");        dput_dec(n_set);
            dputs(" rxbytes=");    dput_dec(rx_total);
            dputs(" cfg=");        dput_dec(configured);
            dnl();
        }
    }
}
