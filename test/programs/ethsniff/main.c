/*
 * ethsniff: the Ethernet chromas on a real 10BASE-T line, against a switch.
 *
 * The ethloop_verify setup (eth_rx fractured on shard 0 with the Manchester
 * recoverer on ui_in[3] and the flop FIFO A into the RX DMA ring in RAM B;
 * eth_tx on shard 1 from FIFO B on SRAM[1], TXD = uo_out[1], TX_EN =
 * uo_out[2]) with timer 2 running so eth_tx sends a link pulse every 16 ms
 * and the partner brings the link up at 10 Mbit.  Then for ever:
 *
 *   - every frame the RX DMA lands is reported on the debug UART:
 *       rx len=N crc=OK|BAD dst=.. src=.. type=.. + the first payload bytes
 *     entries shorter than 64 bytes (link pulses and negotiation bursts
 *     look like tiny frames to the chroma) are only counted;
 *   - every 2 s a 60-byte broadcast frame goes out (ethwire's frame, source
 *     02:00:00:00:00:EE, EtherType 0x88B5, "PRISM" + a counter), so a
 *     capture on the LAN sees us;
 *   - every 5 s a summary: frames, good, bad, short, overflows.
 *
 * Built like ethtx_verify (make here -> test/ethsniff.hex), run with
 * fpga/arty_a7/board_test.py ../../test/ethsniff.hex debug <seconds>.
 */
#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"

extern const uint32_t chroma_eth_tx[];
extern const uint32_t chroma_eth_tx_ctrlReg;
extern const uint32_t chroma_eth_tx_pinmuxReg;
extern const uint32_t chroma_eth_rx[];
extern const uint32_t chroma_eth_rx_ctrlReg;
extern const uint32_t chroma_eth_rx_pinmuxReg;

#define TXDMA_REG               (*(volatile uint32_t *)0x8000028u)
#define TXDMA_LEN(n)            ((n) & 0xfffu)
#define TXDMA_SLOT(s)           (((s) & 0xfffu) << 12)
#define TXDMA_ACK               (1u << 30)
#define TXDMA_START             (1u << 31)
#define TXDMA_ST_DONE           (1u << 30)
#define TXDMA_ST_BUSY           (1u << 31)

#define DMA_CFG_REG             (*(volatile uint32_t *)0x8000020u)
#define DMA_STATUS_REG          (*(volatile uint32_t *)0x8000024u)
#define DMA_EN                  (1u << 0)
#define DMA_IRQ_EN              (1u << 2)
#define DMA_HW_END              (1u << 3)
#define DMA_K(k)                (((k) & 7u) << 4)
#define DMA_ST_IRQ              (1u << 16)
#define DMA_ST_OVF              (1u << 17)
#define DMA_ST_SET_TAIL         (1u << 24)
#define DMA_ST_HEAD(v)          ((v) & 0xffu)
#define DMA_HDR_LEN(h)          ((h) & 0x7ffu)
#define DMA_HDR_TRUNC           (1u << 15)
#define DMA_HDR_CRC_OK          (1u << 16)
#define RX_FRAME_START          8u

#define RAM_B                   ((volatile uint8_t *)0x1800000u)
#define RAM_B32                 ((volatile uint32_t *)0x1800000u)
#define DMA_SLOT                2048u
#define SLOT_WORDS              (DMA_SLOT / 4)
#define RING_K                  3u              /* 8 ring slots: 0..7 */
#define RING_SLOTS              (1u << RING_K)
#define TX_SLOT                 8u

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define PRISM_CFG_FIFO_SRAM     (1u << 31)

#define BIT_CLOCKS              6u
#define RXD_PIN                 3u
#define RX_AF_LEVEL             8u
#define ETH_PREAMBLE_TAIL       0xD5555555u
#define CRC32_RESIDUE           0xDEBB20E3u
#define CLK_HZ                  60000000u
#define NLP_CLOCKS              (CLK_HZ / 1000u * 16u)
#define RDCYCLE_HZ              (CLK_HZ / 8u)   /* rdcycle counts once per 8-clock instruction cycle */
#define POLL_LIMIT              400000u
#define MIN_REPORT_LEN          64u             /* frame + FCS: anything shorter is only counted */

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

static void dput_mac(volatile const uint8_t *p)
{
    for (int i = 0; i < 6; i++) {
        if (i) debug_uart_putc(':');
        dput_hex(p[i], 2);
    }
}

/* ------------------------------------------------------------------ */

/* ethwire's broadcast frame: byte i before the FCS */
static uint8_t wire_byte(uint32_t count, uint32_t i)
{
    static const char tag[5] = {'P', 'R', 'I', 'S', 'M'};
    if (i < 6)  return 0xFF;
    if (i < 12) return (i == 6) ? 0x02 : (i == 11) ? 0xEE : 0x00;
    if (i < 14) return (i == 12) ? 0x88 : 0xB5;
    if (i < 19) return (uint8_t)tag[i - 14];
    if (i < 23) return (uint8_t)(count >> (8 * (i - 19)));
    return (uint8_t)(0xEE + i * 13u + (i >> 4));
}

static void fill_wire_frame(uint32_t n, uint32_t count)
{
    volatile uint32_t *w = RAM_B32 + TX_SLOT * SLOT_WORDS;

    w[0] = ETH_PREAMBLE_TAIL;
    for (uint32_t i = 0; i < n; i += 4)
        w[1 + i / 4] = wire_byte(count, i) | ((uint32_t)wire_byte(count, i + 1) << 8) |
                       ((uint32_t)wire_byte(count, i + 2) << 16) | ((uint32_t)wire_byte(count, i + 3) << 24);
}

static uint32_t tx_wait(void)
{
    for (uint32_t spins = 0; spins < POLL_LIMIT; spins++) {
        uint32_t st = TXDMA_REG;
        if (!(st & TXDMA_ST_BUSY))
            return st;
    }
    return 0;
}

static bool tx_sent(void)
{
    for (uint32_t spins = 0; spins < POLL_LIMIT; spins++) {
        if (prism_read(PRISM_REG_CTRL) & PRISM_CTRL_IRQ1) {
            prism_write_byte(PRISM_REG_INT_CLR1, 0x80);
            return true;
        }
    }
    return false;
}

/* Both chromas as in ethloop_verify, plus the link pulses and an 8-slot ring */
static uint32_t eth_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_banks(chroma_eth_rx + PRISM_BANK_STATES * PRISM_STEW_WORDS,
                              chroma_eth_tx + PRISM_BANK_STATES * PRISM_STEW_WORDS);
    prism_write(PRISM_REG_FRAC_CFG, 1);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_OUT_MASK1, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK1, 0x3);

    /* shard 0: eth_rx on the flop FIFO A, bits from the recoverer on ui_in[3] */
    prism_write(PRISM_REG_CFG0, chroma_eth_rx_ctrlReg);
    prism_write(PRISM_REG_PINMUX, chroma_eth_rx_pinmuxReg);
    prism_write(PRISM_REG_CFG1, RX_AF_LEVEL << 20);
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CFG2, 15u | (12u << 4) | (11u << 8));
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CFG3,
                RXD_PIN | (1u << 3) | ((BIT_CLOCKS / 2) << 4) | (1u << 8));
    prism_write(PRISM_SHARD_BASE(0) + PRISM_SH_CONST, 0);
    prism_write_byte(PRISM_REG_COMPARE, 8);
    prism_write(PRISM_REG_PRELOAD, 2 * BIT_CLOCKS);
    prism_write(PRISM_REG_CRC_POLY, 0xEDB88320u);
    prism_write(PRISM_REG_CRC_EXPECTED, CRC32_RESIDUE);
    prism_write(PRISM_REG_FIFO_STATUS, 0);

    /* shard 1: eth_tx on FIFO B = SRAM[1], link pulses from timer 2 */
    prism_write(SH1(PRISM_SH_CFG0), chroma_eth_tx_ctrlReg | PRISM_CFG_FIFO_SRAM);
    prism_write(SH1(PRISM_SH_PINMUX), chroma_eth_tx_pinmuxReg);
    prism_write(SH1(PRISM_SH_CFG1), 8u | (9u << 4));
    prism_write(SH1(PRISM_SH_CONST), 0x55);
    prism_write_byte(SH1(PRISM_SH_COMPARE), 3);
    prism_write(SH1(PRISM_SH_PRELOAD), BIT_CLOCKS / 2 - 1);
    prism_write(SH1(PRISM_SH_CRC_POLY), 0xEDB88320u);
    prism_write(SH1(PRISM_SH_PRELOAD2), NLP_CLOCKS - 1);
    prism_write_byte(SH1(PRISM_SH_HOST), 0);
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);

    /* RX DMA: FIFO A into ring slots 0..7 of RAM B, frames ended by eth_rx */
    DMA_CFG_REG = DMA_EN | DMA_IRQ_EN | DMA_HW_END | DMA_K(RING_K);

    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins((1u << 1) | (1u << 2));
    return errors;
}

static uint32_t frames, good, bad, shorts, truncs, ovfs, sent, tx_timeouts;

static void report_slot(uint32_t slot)
{
    uint32_t hdr = RAM_B32[slot * SLOT_WORDS];
    uint32_t len = DMA_HDR_LEN(hdr);
    volatile const uint8_t *f = RAM_B + slot * DMA_SLOT + RX_FRAME_START;

    frames++;
    if (hdr & DMA_HDR_TRUNC) truncs++;
    if (len < MIN_REPORT_LEN) {
        shorts++;
        return;
    }
    if (hdr & DMA_HDR_CRC_OK) good++; else bad++;
    dputs("rx len=");
    dput_dec(len);
    dputs(hdr & DMA_HDR_CRC_OK ? " crc=OK  dst=" : " crc=BAD dst=");
    dput_mac(f);
    dputs(" src=");
    dput_mac(f + 6);
    dputs(" type=");
    dput_hex(f[12], 2); dput_hex(f[13], 2);
    dputs(" data=");
    for (uint32_t i = 14; i < 30 && i < len - 4; i++)
        dput_hex(f[i], 2);
    dnl();
}

static void summary(void)
{
    dputs("stats frames="); dput_dec(frames);
    dputs(" good=");        dput_dec(good);
    dputs(" bad=");         dput_dec(bad);
    dputs(" short=");       dput_dec(shorts);
    dputs(" trunc=");       dput_dec(truncs);
    dputs(" ovf=");         dput_dec(ovfs);
    dputs(" sent=");        dput_dec(sent);
    dputs(" txto=");        dput_dec(tx_timeouts);
    dnl();
}

int main(void)
{
    uint32_t v, tail = 0, t_tx, t_sum, count = 0;

    dputs("ETHSNIFF START");
    dnl();
    v = eth_setup();
    dputs(v == 0 ? "chromas loaded" : "chroma load errors");
    dnl();
    t_tx = t_sum = read_cycle();

    while (1) {
        uint32_t st = DMA_STATUS_REG;
        uint32_t head = DMA_ST_HEAD(st);
        if (st & DMA_ST_OVF) {
            ovfs++;
            DMA_STATUS_REG = DMA_ST_OVF;
        }
        if (st & DMA_ST_IRQ)
            DMA_STATUS_REG = DMA_ST_IRQ;
        while (tail != head) {
            report_slot(tail);
            tail = (tail + 1) & (RING_SLOTS - 1);
            DMA_STATUS_REG = DMA_ST_SET_TAIL | (tail << 8);
        }

        if ((uint32_t)(read_cycle() - t_tx) >= 2 * RDCYCLE_HZ) {
            t_tx = read_cycle();
            fill_wire_frame(60, count++);
            TXDMA_REG = TXDMA_START | TXDMA_SLOT(TX_SLOT) | TXDMA_LEN(4 + 60);
            v = tx_wait();
            TXDMA_REG = TXDMA_ACK;
            prism_write_byte(SH1(PRISM_SH_TOGGLE), 0);
            if ((v & TXDMA_ST_DONE) && tx_sent()) sent++; else tx_timeouts++;
        }
        if ((uint32_t)(read_cycle() - t_sum) >= 5 * RDCYCLE_HZ) {
            t_sum = read_cycle();
            summary();
        }
    }
}
