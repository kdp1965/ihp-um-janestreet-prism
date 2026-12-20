/*
 * ethwire: the eth_tx chroma on a real 10BASE-T line.  The same setup as
 * ethtx_verify (TX DMA from a PSRAM B slot into FIFO B, eth_tx fractured on
 * shard 1, TXD = uo_out[1], TX_EN = uo_out[2]) but with timer 2 running so
 * the chroma sends a link pulse every 16 ms, and then one broadcast frame a
 * second for ever: destination FF:FF:FF:FF:FF:FF, source 02:00:00:00:00:EE,
 * EtherType 0x88B5, payload "PRISM" + a 32-bit little-endian frame counter
 * + the ethtx_verify pattern, 60 bytes before the FCS.  A link partner
 * (a switch, a PC's NIC) should show link and a capture should see the
 * frames with good FCS.  "wire N" on the debug UART per frame sent, "wire N
 * TIMEOUT" when the end-of-frame interrupt did not come.
 *
 * Built like ethtx_verify (make in this directory -> test/ethwire.hex), run
 * on the board with fpga/arty_a7/board_test.py ../../test/ethwire.hex debug.
 */
#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
/* csr.h (no include guard) comes in via tqv_prism.h */
#include "tqv_prism.h"

extern const uint32_t chroma_eth_tx[];
extern const uint32_t chroma_eth_tx_ctrlReg;
extern const uint32_t chroma_eth_tx_pinmuxReg;

/* TX DMA: TinyQV internal peripheral space (see txdma_verify) */
#define TXDMA_REG               (*(volatile uint32_t *)0x8000028u)
#define TXDMA_LEN(n)            ((n) & 0xfffu)
#define TXDMA_SLOT(s)           (((s) & 0xfffu) << 12)
#define TXDMA_ACK               (1u << 30)
#define TXDMA_START             (1u << 31)
#define TXDMA_ST_DONE           (1u << 30)
#define TXDMA_ST_BUSY           (1u << 31)
#define TXDMA_ST_LEFT(v)        ((v) & 0xfffu)

#define RAM_B32                 ((volatile uint32_t *)0x1800000u)
#define DMA_SLOT                2048u

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define PRISM_CFG_FIFO_SRAM     (1u << 31)
#define FIFO_COUNT(v)           (((v) >> 8) & 0x3fffu)
#define ALL_PINS_OFF            0x1FFFFFu       /* PINMUX: 7 = not driven, every pin */

#define BIT_CLOCKS              6u              /* preload 2: a half bit every 3 clocks */
#define IFG_CLOCKS              (96u * BIT_CLOCKS)
#define ETH_PREAMBLE_TAIL       0xD5555555u     /* slot bytes 0-3: 55 55 55 D5 */
#define STREAM_START            64u             /* bytes in FIFO B before a streamed frame starts */
#define SLOT_A                  0u
#define SLOT_B                  1u

#define POLL_LIMIT              400000u
#define CLK_HZ                  60000000u
#define NLP_CLOCKS              (CLK_HZ / 1000u * 16u)   /* 16 ms */
#define RDCYCLE_HZ              (CLK_HZ / 8u)           /* rdcycle counts once per 8-clock instruction cycle */

static uint32_t pass_count;
static uint32_t fail_count;

/* ------------------------------------------------------------------ */
/* Debug UART output helpers (no printf: keeps the image and sim small) */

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
    static const char hex[] = "0123456789ABCDEF";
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

static void check(const char *name, bool ok, uint32_t value)
{
    dputs(name);
    dputs(ok ? ": PASS " : ": FAIL ");
    dput_hex(value, 8);
    dnl();
    if (ok) pass_count++; else fail_count++;
}

/* ------------------------------------------------------------------ */

/* Frame byte i, the FCS not included: broadcast destination, source
   02:00:00:00:00:seed, EtherType 0x88B5 (local experimental), then a
   pattern.  test_ethtx_verify.py builds the same bytes. */
static uint8_t eth_byte(uint32_t seed, uint32_t i)
{
    if (i < 6)
        return 0xFF;
    if (i < 12)
        return (i == 6) ? 0x02 : (i == 11) ? (uint8_t)seed : 0x00;
    if (i < 14)
        return (i == 12) ? 0x88 : 0xB5;
    return (uint8_t)(seed + i * 13u + (i >> 4));
}



/* Copy a slot's preamble tail and frame into FIFO B */
static void tx_copy(uint32_t slot, uint32_t n)
{
    TXDMA_REG = TXDMA_START | TXDMA_SLOT(slot) | TXDMA_LEN(4 + n);
}

/* Wait for the copy to finish; the status, 0 on a timeout */
static uint32_t tx_wait(void)
{
    for (uint32_t spins = 0; spins < POLL_LIMIT; spins++) {
        uint32_t st = TXDMA_REG;
        if (!(st & TXDMA_ST_BUSY))
            return st;
    }
    return 0;
}



/* Start the frame in FIFO B: a toggle of shard 1's host_in[0] (the byte
   write also clears shard 1's interrupt) */
static void eth_send(void)
{
    prism_write_byte(SH1(PRISM_SH_TOGGLE), 0);
}

/* Wait for the chroma's end-of-frame interrupt (after TP_IDL, as TX_EN
   drops) and clear it; false on a timeout */
static bool eth_wait_sent(void)
{
    for (uint32_t spins = 0; spins < POLL_LIMIT; spins++) {
        if (prism_read(PRISM_REG_CTRL) & PRISM_CTRL_IRQ1) {
            prism_write_byte(PRISM_REG_INT_CLR1, 0x80);
            return true;
        }
    }
    return false;
}

/* Fractured: the eth_tx states in bank B for shard 1; bank A gets the
   table's unused rows and shard 0's outputs stay masked */
static uint32_t eth_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_banks(chroma_eth_tx, chroma_eth_tx + PRISM_BANK_STATES * PRISM_STEW_WORDS);
    prism_write(PRISM_REG_FRAC_CFG, 1);
    prism_write(PRISM_REG_OUT_MASK0, 0);
    prism_write(PRISM_REG_COND_MASK0, 0);
    prism_write(PRISM_REG_OUT_MASK1, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK1, 0x3);
    prism_write(PRISM_REG_PINMUX, ALL_PINS_OFF);                              /* shard 0 claims no pin */
    prism_write(SH1(PRISM_SH_CFG0), chroma_eth_tx_ctrlReg | PRISM_CFG_FIFO_SRAM);  /* TX FIFO on SRAM[1] */
    prism_write(SH1(PRISM_SH_PINMUX), chroma_eth_tx_pinmuxReg);
    prism_write(SH1(PRISM_SH_CFG1), 8u | (9u << 4));                          /* in_prev0/1 <- host_in[0]/[1] */
    prism_write(SH1(PRISM_SH_CONST), 0x55);                                   /* K0 = preamble byte */
    prism_write_byte(SH1(PRISM_SH_COMPARE), 3);                               /* count2 phases of four */
    prism_write(SH1(PRISM_SH_PRELOAD), BIT_CLOCKS / 2 - 1);                   /* half-bit timer */
    prism_write(SH1(PRISM_SH_CRC_POLY), 0xEDB88320u);                         /* CRC32, reflected */
    prism_write(SH1(PRISM_SH_PRELOAD2), NLP_CLOCKS - 1);                      /* link pulses every 16 ms */
    prism_write_byte(SH1(PRISM_SH_HOST), 0);
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                                /* flush FIFO B */
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins((1u << 1) | (1u << 2));                                  /* TXD, TX_EN */
    return errors;
}


/* Frame byte i for the wire test: the ethtx_verify header with source
   ...:EE, then "PRISM", the counter, then the pattern */
static uint8_t wire_byte(uint32_t count, uint32_t i)
{
    static const char tag[5] = {'P', 'R', 'I', 'S', 'M'};
    if (i < 14)
        return eth_byte(0xEE, i);
    if (i < 19)
        return (uint8_t)tag[i - 14];
    if (i < 23)
        return (uint8_t)(count >> (8 * (i - 19)));
    return eth_byte(0xEE, i);
}

static void fill_wire_frame(uint32_t slot, uint32_t n, uint32_t count)
{
    volatile uint32_t *w = RAM_B32 + slot * (DMA_SLOT / 4);

    w[0] = ETH_PREAMBLE_TAIL;
    for (uint32_t i = 0; i < n; i += 4)
        w[1 + i / 4] = wire_byte(count, i) | ((uint32_t)wire_byte(count, i + 1) << 8) |
                       ((uint32_t)wire_byte(count, i + 2) << 16) | ((uint32_t)wire_byte(count, i + 3) << 24);
}

int main(void)
{
    uint32_t v, count = 0, t0;

    dputs("ETHWIRE START");
    dnl();
    v = eth_setup();
    check("eth_tx loaded into bank B", v == 0, v);
    dputs("link pulses every 16 ms, one 60-byte broadcast frame a second");
    dnl();

    while (1) {
        t0 = read_cycle();
        fill_wire_frame(SLOT_A, 60, count);
        tx_copy(SLOT_A, 60);
        v = tx_wait();
        TXDMA_REG = TXDMA_ACK;
        eth_send();
        dputs("wire ");
        dput_dec(count);
        if (!(v & TXDMA_ST_DONE) || !eth_wait_sent())
            dputs(" TIMEOUT");
        dnl();
        count++;
        while ((uint32_t)(read_cycle() - t0) < RDCYCLE_HZ)
            ;
    }
}
