/*
 * can: the PRISM CAN node on the test board's bus, as an echo node for an
 * external partner (a candleLight USB-CAN adapter on the Mac,
 * tools/can_echo_candlelight.py).
 *
 * chroma_can_rx runs in shard 0 (bank A), chroma_can_tx in shard 1 (bank B),
 * fractured, the set-up of the cocotb CanLoopTest at the board's clock.  The
 * bus: the SN65HVD230's RXD on the ui3 row (shunt on CAN RXD), its TXD = the
 * AND of uo_out[1] (shard 0's ACK pull, JP_CAN_A) and uo_out[2] (shard 1's
 * TXD, JP_CAN_B); JP_CAN_TERM on; J_CAN 1 CANH, 2 CANL, 3 GND to the adapter.
 *
 * Behaviour: every 5 s of silence a hello frame (ID 0x7E0, "PRISM") goes out.
 * Every standard data frame received is printed and echoed back with ID + 1
 * (mod 0x800) and each data byte + 1; the node's own frame comes back through
 * the receiver (it listens to the bus it drives) and is recognised and dropped.
 *
 * Receiver FIFO image (chroma_can_rx): {SOF, ID[10:4]}, {ID[3:0], RTR, IDE,
 * r0, DLC[3]}, {ID[0], RTR, IDE, r0, DLC[3:0]}, then the data bytes; CRC = 0
 * after a good frame.  Transmitter FIFO image (chroma_can_tx): the 19 header
 * bits then the data bits, MSB first, padded with ones; LIMIT3 = bits - 1,
 * TOGGLE starts it; the interrupt ends it with FLAGS[7:6] = acked / lost.
 *
 * Build: make [KBIT=500]; run from fpga/arty_a7:
 *   /usr/local/bin/python3.11 board_test.py ../../test/can.hex console 60 /dev/cu.usbserial-210319A288761
 */

#include <stdint.h>
#include <stdbool.h>
#include <uart.h>
#include <gpio.h>
#include "tqv_prism.h"

extern const uint32_t chroma_can_rx[];
extern const uint32_t chroma_can_rx_ctrlReg;
extern const uint32_t chroma_can_rx_pinmuxReg;
extern const uint32_t chroma_can_tx[];
extern const uint32_t chroma_can_tx_ctrlReg;
extern const uint32_t chroma_can_tx_pinmuxReg;

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#ifndef KBIT
#define KBIT                    500
#endif

#define CLK_HZ                  (CLK_MHZ * 1000000u)
#define RDCYCLE_HZ              (CLK_HZ / 8u)
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)
#define BIT_CLOCKS              (CLK_MHZ * 1000u / KBIT)                /* 120 at 500 kbit/s */

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define SH0(r)                  (PRISM_SHARD_BASE(0) + (r))
#define RXD_PIN                 3
#define TD_STATE               8                                      /* chroma_can_rx's CRC-delimiter state: timer 2 restarts on entry (ACK, TXD low, is the next) */
#define HELLO_ID                0x7E0

/* CFG3 bits (docs/prism_interface.md: sampler 4p, stuff unit 4b.2) */
#define CFG3_SMP_EN             (1u << 16)
#define CFG3_SMP_SRC(n)         (((n) & 0x1fu) << 17)
#define CFG3_SMP_FALL           (1u << 22)
#define CFG3_SMP_TIMER          (1u << 27)
#define CFG3_SMP_PRESET(k)      (((k) & 3u) << 12)
#define CFG3_STUFF_EN           (1u << 14)
#define CFG3_STUFF_TX           (1u << 15)
/* PRELOAD2 (timer 2) fields */
#define T2_RELOAD               (1u << 24)
#define T2_STATE(si)            (((si) & 0x1fu) << 25)
#define T2_ONESHOT              (1u << 30)

static void cputs(const char *s) { while (*s) uart_putc(*s++); }
static void put_hex(uint32_t v, int digits)
{
    static const char hex[] = "0123456789abcdef";
    for (int i = digits - 1; i >= 0; i--) uart_putc(hex[(v >> (4 * i)) & 0xf]);
}
static void put_dec(uint32_t v)
{
    char buf[11]; int i = 10; buf[i] = 0;
    do { buf[--i] = '0' + v % 10; v /= 10; } while (v);
    cputs(buf + i);
}
static uint32_t elapsed(uint32_t since) { return (uint32_t)(read_cycle() - since); }

static uint32_t can_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_banks(chroma_can_rx + PRISM_BANK_STATES * PRISM_STEW_WORDS,
                              chroma_can_tx + PRISM_BANK_STATES * PRISM_STEW_WORDS);
    prism_write(PRISM_REG_FRAC_CFG, 1);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_OUT_MASK1, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK1, 0x3);

    for (int s = 0; s < 2; s++) {
        uint32_t b = PRISM_SHARD_BASE(s);
        prism_write(b + PRISM_SH_FIFO_STATUS, 0);
        prism_write_byte(b + PRISM_SH_HOST, 0);
        prism_write_byte(b + PRISM_SH_COMPARE, 4);                        /* stuff unit: five equal bits */
        prism_write(b + PRISM_SH_PRELOAD, BIT_CLOCKS - 1);
        prism_write(b + PRISM_SH_CRC_POLY, 0x8B32);                       /* CRC-15 0x4599 in the 16-bit mode */
        prism_write(b + PRISM_SH_CRC_EXPECTED, 0);
    }
    /* shard 0: the receiver */
    prism_write(SH0(PRISM_SH_CFG0), chroma_can_rx_ctrlReg);
    prism_write(SH0(PRISM_SH_PINMUX), chroma_can_rx_pinmuxReg);
    prism_write(SH0(PRISM_SH_CFG1), 0);
    prism_write(SH0(PRISM_SH_CFG2), 15u << 4);                            /* input 17 = sampler edge pending */
    prism_write(SH0(PRISM_SH_CFG3), CFG3_SMP_EN | CFG3_SMP_SRC(RXD_PIN) | CFG3_SMP_FALL | CFG3_SMP_TIMER |
                                    CFG3_SMP_PRESET(2) | CFG3_STUFF_EN);
    prism_write(SH0(PRISM_SH_CONST), (19u << 24) | (15u << 16));          /* K3 = header bits, K2 = CRC bits */
    prism_write(SH0(PRISM_SH_COUNT3), 0xF0u << 16);                       /* masked load of the DLC */
    prism_write(SH0(PRISM_SH_PRELOAD2), (BIT_CLOCKS * 5 / 4 - 2) | T2_RELOAD | T2_STATE(TD_STATE));
    /* shard 1: the transmitter */
    prism_write(SH1(PRISM_SH_CFG0), chroma_can_tx_ctrlReg);
    prism_write(SH1(PRISM_SH_PINMUX), chroma_can_tx_pinmuxReg);
    prism_write(SH1(PRISM_SH_CFG1), 8u << 4);                             /* in_prev1 <- host_in[0] */
    prism_write(SH1(PRISM_SH_CFG3), CFG3_STUFF_EN | CFG3_STUFF_TX);
    prism_write(SH1(PRISM_SH_CONST), (11u << 24) | (14u << 16) | (0xFFu << 8));
    prism_write_byte(SH1(PRISM_SH_COMM), 0xFF);                           /* the pin follows comm: recessive */

    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write_byte(PRISM_REG_INT_CLR1, 0x80);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins((1u << 1) | (1u << 2));                              /* ACK pull, TXD */
    return errors;
}

/* ---- transmit ------------------------------------------------------------- */

/* chroma_can_tx's FIFO image of a standard data frame; returns the bit count */
static int pack_frame(uint32_t id, const uint8_t *data, int dlc, uint8_t *out, int *nbytes)
{
    uint8_t bits[19 + 64];
    int n = 0;
    bits[n++] = 0;                                                        /* SOF */
    for (int k = 10; k >= 0; k--) bits[n++] = (id >> k) & 1;
    bits[n++] = 0; bits[n++] = 0; bits[n++] = 0;                          /* RTR, IDE, r0 */
    for (int k = 3; k >= 0; k--) bits[n++] = (dlc >> k) & 1;
    for (int i = 0; i < dlc; i++)
        for (int k = 7; k >= 0; k--) bits[n++] = (data[i] >> k) & 1;
    int m = 0;
    for (int k = 0; k < n; k += 8) {
        uint32_t v = 0;
        for (int j = 0; j < 8; j++) v = (v << 1) | (k + j < n ? bits[k + j] : 1);
        out[m++] = (uint8_t)v;
    }
    *nbytes = m;
    return n;
}

/* sends one frame; returns 1 acked, 0 lost / bit error (FIFO B flushed), -1 timeout */
static int can_send(uint32_t id, const uint8_t *data, int dlc)
{
    uint8_t img[11]; int nbytes;
    int nbits = pack_frame(id, data, dlc, img, &nbytes);
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);
    prism_write_byte(PRISM_REG_INT_CLR1, 0x80);
    for (int i = 0; i < nbytes; i++) prism_write_byte(SH1(PRISM_SH_FIFO), img[i]);
    prism_write_byte(SH1(PRISM_SH_COUNT3) + 1, (uint8_t)(nbits - 1));    /* LIMIT3 */
    prism_write_byte(SH1(PRISM_SH_TOGGLE), 0);                            /* go */
    uint32_t t0 = read_cycle();
    while (!(prism_read(PRISM_REG_INT_STATUS) & 2))
        if (elapsed(t0) > 20 * MS_CYCLES) return -1;
    uint32_t flags = prism_read(SH1(PRISM_SH_FLAGS));
    prism_write_byte(PRISM_REG_INT_CLR1, 0x80);
    if (((flags >> 6) & 3) == 1) return 1;
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                            /* lost: the rest of the frame */
    return 0;
}

/* ---- receive -------------------------------------------------------------- */

struct frame { uint32_t id; int dlc; uint8_t data[8]; bool crc_ok; int n; };

/* a received frame from FIFO A after the shard 0 interrupt; false if none pending */
static bool can_recv(struct frame *f)
{
    if (!(prism_read(PRISM_REG_INT_STATUS) & 1)) return false;
    f->crc_ok = prism_read(SH0(PRISM_SH_CRC)) == 0;
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    uint8_t raw[16]; int n = 0;
    while (!(prism_read(SH0(PRISM_SH_FIFO_STATUS)) & PRISM_FIFO_EMPTY) && n < 16)
        raw[n++] = prism_read_byte(SH0(PRISM_SH_FIFO));
    f->n = n;
    if (n < 3) { f->id = 0; f->dlc = -1; return true; }
    f->id = ((raw[0] & 0x7Fu) << 4) | (raw[1] >> 4);
    f->dlc = raw[2] & 0xF;
    if (f->dlc > 8) f->dlc = 8;
    for (int i = 0; i < f->dlc; i++) f->data[i] = i + 3 < n ? raw[i + 3] : 0;
    return true;
}

static void print_frame(const struct frame *f)
{
    cputs("id "); put_hex(f->id, 3); cputs(" dlc "); put_dec(f->dlc); cputs(":");
    for (int i = 0; i < f->dlc; i++) { uart_putc(' '); put_hex(f->data[i], 2); }
    if (!f->crc_ok) cputs("  CRC BAD");
}

int main(void)
{
    cputs("\r\nCAN START "); put_dec(KBIT); cputs(" kbit/s, "); put_dec(BIT_CLOCKS); cputs(" clocks per bit\r\n");
    uint32_t errors = can_setup();
    cputs(errors ? "  FAIL" : "  PASS"); cputs(" chromas loaded (rx bank A, tx bank B)\r\n");
    for (uint32_t t0 = read_cycle(); elapsed(t0) < MS_CYCLES; ) ;
    cputs("  bus idle level on ui3 = "); put_dec((prism_read(PRISM_REG_IN_DATA) >> RXD_PIN) & 1);
    cputs(" (1 = recessive: transceiver powered, shunt on CAN RXD)\r\n");

    static const uint8_t hello[5] = { 'P', 'R', 'I', 'S', 'M' };
    uint32_t rx_frames = 0, echoes = 0, lost = 0, timeouts = 0, bad = 0;
    uint32_t last_activity = read_cycle();
    struct frame f, own = { .id = 0xFFFF };
    for (;;) {
        if (can_recv(&f)) {
            last_activity = read_cycle();
            if (f.dlc < 0) { cputs("  short FIFO image, "); put_dec(f.n); cputs(" bytes\r\n"); continue; }
            if (f.id == own.id && f.dlc == own.dlc) {                     /* our own transmission heard back */
                bool same = true;
                for (int i = 0; i < f.dlc; i++) same &= f.data[i] == own.data[i];
                if (same) { own.id = 0xFFFF; continue; }
            }
            rx_frames++;
            if (!f.crc_ok) bad++;
            cputs("  rx "); print_frame(&f); cputs("\r\n");
            own.id = (f.id + 1) & 0x7FF; own.dlc = f.dlc;
            for (int i = 0; i < f.dlc; i++) own.data[i] = (uint8_t)(f.data[i] + 1);
            int rc = -1;
            for (int attempt = 0; attempt < 3 && rc != 1; attempt++) {
                rc = can_send(own.id, own.data, own.dlc);
                if (rc == 0) lost++;
                if (rc < 0) timeouts++;
            }
            if (rc == 1) echoes++;
            else { cputs("  echo FAILED rc "); put_dec((uint32_t)(rc + 1)); cputs("\r\n"); own.id = 0xFFFF; }
            if ((rx_frames & 15) == 0) {
                cputs("  totals: "); put_dec(rx_frames); cputs(" rx, "); put_dec(echoes); cputs(" echoed, ");
                put_dec(lost); cputs(" lost arbitration, "); put_dec(timeouts); cputs(" tx timeouts, ");
                put_dec(bad); cputs(" bad CRC\r\n");
            }
        } else if (elapsed(last_activity) > 5000 * MS_CYCLES) {
            last_activity = read_cycle();
            own.id = HELLO_ID; own.dlc = 5;
            for (int i = 0; i < 5; i++) own.data[i] = hello[i];
            int rc = can_send(HELLO_ID, hello, 5);
            cputs(rc == 1 ? "  hello sent and acknowledged\r\n" :
                  rc == 0 ? "  hello lost (bit error or arbitration): nobody acknowledging?\r\n" :
                            "  hello: transmitter timeout\r\n");
            if (rc != 1) own.id = 0xFFFF;
        }
    }
}
