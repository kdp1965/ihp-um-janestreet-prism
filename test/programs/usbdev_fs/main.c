/*
 * usbdev_fs: the PRISM USB full-speed device chroma (chroma_usb_fs, 32
 * states, unfractured, on the NRZI front end CFG3[31:30]) on the test
 * board's J_USB, with the control-transfer side of a USB device in this
 * program.  The chroma reports every SETUP / OUT transaction to us as a
 * record in FIFO A (shard 0's SRAM FIFO): the two token bytes, the DATA
 * PID, the payload and its CRC-16; a good CRC was ACKed on the wire.  The
 * replies to IN tokens are queued in FIFO B (PID, payload, CRC-16), one
 * packet at a time; an IN with nothing queued is NAKed.  The device
 * enumerates as a vendor-specific device with one interface and no
 * endpoints, and carries the console transport of usbdev (vendor GET /
 * SET on endpoint 0) so tools/usbterm.py works unchanged.
 *
 * Pins: D+ ui_in[4] / uo_out[2], D- ui_in[5] / uo_out[3], buffer OE
 * uo_out[4]; the 1.5 k pull-up on D+ marks full speed (J13 both jumpers
 * with R50 = 1.5 k, JP_USB_PU open, EN_QSPI open).  The debug UART on
 * uo_out[6] reports every SETUP and what was answered.
 *
 * Endpoint 0 uses 64-byte packets: FIFO B is shard 1's 2 KB SRAM FIFO, so
 * a whole packet (PID + payload + CRC) is queued before the IN sees it.
 * Not in the chroma: CRC-5 on tokens, STALL, retransmission.
 */

#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"
extern const uint32_t chroma_usb_fs[];
extern const uint32_t chroma_usb_fs_ctrlReg;
extern const uint32_t chroma_usb_fs_pinmuxReg;

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))

#define CLK_HZ                  60000000u
#define BIT_CLOCKS              (CLK_HZ / 12000000u)       /* 5 at 60 MHz */
#define RDCYCLE_HZ              (CLK_HZ / 8u)              /* rdcycle counts once per 8-clock instruction cycle */
#define QUIET_CYCLES            (RDCYCLE_HZ / 50000u)      /* 20 us with no new byte: what is in the queue is all there is */

#define PRISM_CFG_FIFO_SRAM     (1u << 31)
#define SRAM_FIFO_COUNT(v)      (((v) >> 8) & 0x3fffu)     /* the SRAM FIFO's count field is 14 bits */
#define CFG3_USB_FS             (4u | (1u << 3) | (5u << 4) | (1u << 8) | (1u << 9) | (1u << 30) | (1u << 31))
                                /* pin 4, enable, 5 half clocks per half bit, shifter <- recovered bit, DDR, NRZI RX, NRZI TX */

#define PID_DATA0               0xC3u
#define PID_DATA1               0x4Bu
#define EP0_SIZE                64u                        /* FIFO B is shard 1's 2 KB SRAM FIFO: a full-speed packet fits */
#define RX_MAX                  64u                        /* the longest payload a record may carry */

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
    0x02, 0x00,     /* idProduct 0x0002 (test, full speed) */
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
static const char *const strings[] = { "Tiny Tapeout", "PRISM USB FS device", "0002" };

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
static uint8_t  configured, address;
static int      pending_address = -1;           /* SET_ADDRESS: applied once its status stage is on the wire */
static uint32_t n_setup, n_zlp, n_other, n_pkts, n_bad, n_resync, n_get, n_set, rx_expect, rx_total;
static bool     rx_toggle;                      /* the DATA PID the next OUT data packet should carry (1 = DATA1) */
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
   refill then would run into the same packet.  Wait for the transmitter
   start (out_data[2]) to drop: the packet and its EOP are done. */
static bool chroma_idle(void)
{
    return (prism_read(PRISM_REG_OUT_DATA) & (1u << 2)) == 0;
}

/* queue one DATAx packet: PID, payload, CRC-16.  The chroma sends FIFO B
   as soon as an IN finds it non-empty and its tag matching, and a
   full-speed host retries a NAKed IN every few tens of microseconds, so
   the tag says "for the odd endpoint" (COMPARE 0) while the bytes go in
   and "for endpoint 0" (0xFF) only once the packet is complete. */
static void queue_packet(const uint8_t *p, uint32_t n, bool data1)
{
    uint16_t crc = usb_crc16(p, n);
    prism_write_byte(PRISM_REG_COMPARE, 0x00);
    prism_write_byte(SH1(PRISM_SH_FIFO), data1 ? PID_DATA1 : PID_DATA0);
    for (uint32_t i = 0; i < n; i++)
        prism_write_byte(SH1(PRISM_SH_FIFO), p[i]);
    prism_write_byte(SH1(PRISM_SH_FIFO), crc & 0xff);
    prism_write_byte(SH1(PRISM_SH_FIFO), crc >> 8);
    prism_write_byte(PRISM_REG_COMPARE, 0xFF);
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

/* the address the chroma answers to: K3 for even endpoints, count2 for odd */
static void set_address(uint8_t addr)
{
    address = addr;
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CONST,
                ((uint32_t)addr << 24) | (0x5Au << 16) | (0xD2u << 8) | 0x80u);   /* K3 address, NAK, ACK, sync */
    prism_write_byte(PRISM_REG_COUNT2, 0x80u | addr);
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
    rx_expect = 0;
    rx_toggle = true;                           /* an OUT data stage starts with DATA1 */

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
        if (request == 5)      { what = "set_address"; pending_address = (int)(w_value & 0x7f); }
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

/* one record from FIFO A: the token bytes, the DATA PID, the payload */
static void handle_record(const uint8_t *tok, uint8_t pid, const uint8_t *p, uint32_t len)
{
    uint32_t endp = (tok[0] >> 7) | ((tok[1] & 7u) << 1);

    if (endp != 0) {                            /* no other endpoints in this device */
        n_other++;
        dputs("OUT ep"); dput_dec(endp); debug_uart_putc(' ');
        dput_dec(len); dputs(" bytes"); dnl();
        return;
    }
    if (rx_expect && pid == (rx_toggle ? PID_DATA1 : PID_DATA0)) {   /* an OUT data stage packet */
        uint32_t d = rx_expect < len ? rx_expect : len;
        for (uint32_t i = 0; i < d; i++)
            if (rx_len < sizeof rx_buf) rx_buf[rx_len++] = p[i];
        rx_expect -= d;
        rx_total  += d;
        rx_toggle  = !rx_toggle;
        if (!rx_expect && n_set <= 3) {
            dputs("SET data: ");
            dput_bytes(rx_buf, rx_len);
            dnl();
        }
        return;
    }
    if (pid == PID_DATA0 && len == 8) {         /* a SETUP: DATA0, eight bytes */
        handle_setup(p);
        return;
    }
    if (len == 0) {                             /* the status stage of a control read */
        n_zlp++;
        return;
    }
    n_other++;
    dputs("OUT ");
    dput_dec(len);
    dputs(" bytes: ");
    dput_bytes(p, len);
    dnl();
}

/* ------------------------------------------------------------------ */

static uint32_t usb_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_chroma(chroma_usb_fs, PRISM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_CFG0, chroma_usb_fs_ctrlReg | PRISM_CFG_FIFO_SRAM);   /* FIFO A = the SRAM FIFO: records queue up */
    prism_write(PRISM_REG_PINMUX, chroma_usb_fs_pinmuxReg);
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CFG3, CFG3_USB_FS);
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_PRELOAD2, BIT_CLOCKS - 1);     /* the transmitter's bit clock */
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_COMM_PINS, 0x22000u);          /* uo_out[2] D+, [3] D-, [4] OE */
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CFG2, 0xD876500Fu);            /* in16 packet, in19 comm0, in28-30 comm1-3, in31 comm == K3 */
    prism_write_byte(PRISM_REG_COMPARE, 0xFF);                                /* every queued packet is for endpoint 0 */
    prism_write(PRISM_REG_PRELOAD, 14);                                       /* turnaround: one J bit plus two bit times */
    prism_write(PRISM_REG_CRC_POLY, 0xA001u);                                 /* CRC-16/USB, reflected */
    prism_write(PRISM_REG_CRC_EXPECTED, 0xB001u);                             /* its residual */
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                    /* flush A */
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX | PRISM_CFG_FIFO_SRAM);   /* FIFO B = TX (host writes), the SRAM FIFO */
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                                /* flush B */
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    set_address(0);                                                           /* count2 holds only while enabled */
    prism_claim_pins((1u << 2) | (1u << 3) | (1u << 4));
    return errors;
}

int main(void)
{
    static uint8_t q[256];                      /* FIFO A bytes not yet parsed into records */
    uint32_t qn = 0, v, t_sum, t_byte;

    dputs("USBDEV_FS START");
    dnl();
    v = usb_setup();
    dputs(v == 0 ? "chroma loaded" : "chroma load errors");
    dnl();
    t_sum = t_byte = read_cycle();

    while (1) {
        uint32_t n = SRAM_FIFO_COUNT(prism_read(PRISM_REG_FIFO_STATUS));

        if (n) {
            if (n > sizeof q - qn) n = sizeof q - qn;
            for (uint32_t i = 0; i < n; i++)
                q[qn++] = prism_read_byte(PRISM_REG_FIFO);
            t_byte = read_cycle();
        }
        bool quiet = (uint32_t)(read_cycle() - t_byte) >= QUIET_CYCLES;

        /* records: tok1 tok2 pid payload crc_lo crc_hi; the payload's
           length is where its CRC-16 checks */
        uint32_t pos = 0;
        while (qn - pos >= 5) {
            const uint8_t *r = q + pos;
            uint32_t avail = qn - pos, len, found = RX_MAX + 1;
            if (r[2] != PID_DATA0 && r[2] != PID_DATA1) {   /* not at a record start */
                n_resync++;
                pos++;
                continue;
            }
            uint16_t crc = 0xFFFF;                      /* the CRC of the payload so far, extended a byte per length tried */
            for (len = 0; len <= RX_MAX && 5 + len <= avail; len++) {
                if (r[3 + len] == ((crc ^ 0xFFFF) & 0xff) && r[4 + len] == ((crc ^ 0xFFFF) >> 8)) { found = len; break; }
                uint8_t b = r[3 + len];
                for (int k = 0; k < 8; k++) {
                    uint32_t fb = (crc ^ (b >> k)) & 1u;
                    crc >>= 1;
                    if (fb) crc ^= 0xA001;
                }
            }
            if (found <= RX_MAX) {
                handle_record(r, r[2], r + 3, found);
                pos += 5 + found;
                continue;
            }
            if (avail >= 5 + RX_MAX || quiet) {         /* a complete record with no CRC match: a packet the chroma did not ACK */
                n_bad++;
                pos++;
                continue;
            }
            break;                                      /* the record is still arriving */
        }
        if (pos) {
            for (uint32_t i = pos; i < qn; i++) q[i - pos] = q[i];
            qn -= pos;
        }

        if (tx_active && fifo_b_empty() && chroma_idle())
            tx_next();                          /* the IN took the last packet and it is on the wire: the next one */

        if (pending_address >= 0 && !tx_active && fifo_b_empty() && chroma_idle()) {
            set_address((uint8_t)pending_address);      /* the status ZLP went out at the old address */
            dputs("address "); dput_dec(address); dnl();
            pending_address = -1;
        }

        if ((uint32_t)(read_cycle() - t_sum) >= 5 * RDCYCLE_HZ) {
            t_sum = read_cycle();
            dputs("stats setup="); dput_dec(n_setup);
            dputs(" zlp=");        dput_dec(n_zlp);
            dputs(" other=");      dput_dec(n_other);
            dputs(" sent=");       dput_dec(n_pkts);
            dputs(" bad=");        dput_dec(n_bad);
            dputs(" resync=");     dput_dec(n_resync);
            dputs(" get=");        dput_dec(n_get);
            dputs(" set=");        dput_dec(n_set);
            dputs(" rxbytes=");    dput_dec(rx_total);
            dputs(" addr=");       dput_dec(address);
            dputs(" cfg=");        dput_dec(configured);
            dputs(" si=");         dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)));
            dputs(" in=");         dput_hex(prism_read(PRISM_REG_IN_DATA), 8);
            dputs(" out=");        dput_hex(prism_read(PRISM_REG_OUT_DATA), 6);
            dputs(" fb=");         dput_hex(prism_read(SH1(PRISM_SH_FIFO_STATUS)), 4);
            dnl();
        }
    }
}
