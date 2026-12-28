/*
 * i2c_slave: the PRISM I2C slave chroma (chroma_i2c_slave, 13 states on the
 * edge-clocked sampler, unfractured) as an echo device on the test board's
 * J_I2C header, driven by an external master.
 *
 * Lines, by the board's silkscreen (the slave chroma uses the board's own
 * mapping, unlike chroma_i2c_master which swaps them for a plug-in OLED):
 * J_I2C pin 3 SDA = line B (uo_out[2] = 1 pulls it low through the FET
 * behind JP_OD_B, read back on ui_in[0]), pin 4 SCL = line A (read back on
 * ui_in[2], the sampler's clock; the slave never drives it).  The master's
 * ground to pin 1; pin 2 VPU is the pull-up supply, JP_VPU at 3V3 for a
 * 3.3 V master.
 *
 * Protocol (an echo with a twist, so a loopback in the wiring cannot pass
 * for the chip): bytes the master WRITES land in FIFO A; at the STOP, or at
 * a repeated START (since 2026-12-27: a register read is "write the address,
 * repeated START, read"), the chroma interrupts, this program pops them,
 * prints them and refills FIFO B (shard 1's, TX mode, 16 bytes) with each
 * byte + 1, so the master's next READ returns the transform.  FIFO B starts out holding 0x10 .. 0x1F.  A
 * read past what FIFO B holds returns 0xFF (K1).  Another address is NAKed.
 *
 * Host set-up (the chroma's header): K3 = the address, K1 = 0xFF, K0 = 0,
 * COMPARE = 7 (the address compare after the seventh bit), CFG2 slots 1-3
 * = comm == K3 (13), flag2 (14), comm[0] (5), CFG3 = sampler on input 2,
 * rising edge, shift + count2, flag2 swaps the edge for reads.
 *
 * Master: tools/i2c_master_rp2350.py on the Tiny Tapeout demo board (GPIO 20
 * SDA, GPIO 21 SCL = its ui_in[3] / ui_in[4] pins), run with
 *   mpremote connect /dev/cu.usbmodemXXXX run tools/i2c_master_rp2350.py
 * Chip side, from fpga/arty_a7:
 *   /usr/local/bin/python3.11 board_test.py ../../test/i2c_slave.hex console 60 /dev/cu.usbserial-210319A288761
 *
 * DEB build (make DEB=1 -> test/i2c_slave_deb.hex): the 27-state
 * chroma_i2c_slave_deb instead.  On the test board the SCL / SDA read-back
 * bounces (2026-12-27: +2 % extra rising edges on SCL, +15 % on SDA, a 22 pF
 * on SCL made it +12 %), and the 13-state chroma shifts a bit on every edge
 * it sees, so 8-byte transfers failed.  The deb chroma waits QUAL_CLOCKS
 * after every SCL edge and uses it only if SCL still holds the new level,
 * and waits for the ACK-phase levels to hold that long too.  QUAL_CLOCKS
 * (default 12 = 200 ns at 60 MHz; the chroma header gives the bounds: at
 * most 30 at 400 kHz, 235 at 100 kHz) goes into COMPARE; PRELOAD = 7 counts
 * the address bits.  The banner says "DEB" and the value.  Same address,
 * same echo protocol, same master script.
 */

#include <stdint.h>
#include <stdbool.h>
#include <uart.h>
#include <gpio.h>
#include "tqv_prism.h"

#ifdef I2C_DEB
/* the qualified-edge 27-state chroma: every SCL edge is confirmed QUAL_CLOCKS later */
extern const uint32_t chroma_i2c_slave_deb[];
extern const uint32_t chroma_i2c_slave_deb_ctrlReg;
extern const uint32_t chroma_i2c_slave_deb_pinmuxReg;
#define CHROMA                  chroma_i2c_slave_deb
#define CHROMA_CTRL             chroma_i2c_slave_deb_ctrlReg
#define CHROMA_PINMUX           chroma_i2c_slave_deb_pinmuxReg
#ifndef QUAL_CLOCKS
#define QUAL_CLOCKS             8u                                     /* 133 ns at 60 MHz: longer than the board's bounce (2.2 k pull-ups), and the value
                                                                          that passes 10 / 100 / 400 kHz on the board; 12 (200 ns) passes 10 / 100 kHz but at
                                                                          400 kHz NAKs the first data byte of every write (2026-12-28, cause open) */
#endif
#else
extern const uint32_t chroma_i2c_slave[];
extern const uint32_t chroma_i2c_slave_ctrlReg;
extern const uint32_t chroma_i2c_slave_pinmuxReg;
#define CHROMA                  chroma_i2c_slave
#define CHROMA_CTRL             chroma_i2c_slave_ctrlReg
#define CHROMA_PINMUX           chroma_i2c_slave_pinmuxReg
#endif

#ifndef CLK_MHZ
#define CLK_MHZ                 60
#endif
#ifndef ADDR
#define ADDR                    0x42
#endif

#define CLK_HZ                  (CLK_MHZ * 1000000u)
#define RDCYCLE_HZ              (CLK_HZ / 8u)                          /* rdcycle counts instruction cycles */
#define MS_CYCLES               (RDCYCLE_HZ / 1000u)

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define PRISM_REG_CONST         (PRISM_SHARD_BASE(0) + PRISM_SH_CONST)
#define PRISM_REG_CFG2          (PRISM_SHARD_BASE(0) + PRISM_SH_CFG2)
#define PRISM_REG_CFG3          (PRISM_SHARD_BASE(0) + PRISM_SH_CFG3)

/* CFG3[27:16]: the edge-clocked sampler (docs/prism_interface.md section 4p) */
#define CFG3_SMP_EN             (1u << 16)
#define CFG3_SMP_SRC(n)         (((n) & 0x1fu) << 17)
#define CFG3_SMP_RISE           (0u << 22)
#define CFG3_SMP_SHIFT          (1u << 24)
#define CFG3_SMP_CNT2           (1u << 25)
#define CFG3_SMP_INV            (1u << 28)                             /* flag2 swaps the edge */
#define PRISM_REG_PRELOAD0      (PRISM_SHARD_BASE(0) + PRISM_SH_PRELOAD)

#define FIFO_DEPTH              16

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
static uint32_t state(void) { return PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)); }

static uint32_t fifo_a_count(void) { return PRISM_FIFO_COUNT(prism_read(PRISM_REG_FIFO_STATUS)); }
static uint32_t fifo_b_count(void) { return PRISM_FIFO_COUNT(prism_read(SH1(PRISM_SH_FIFO_STATUS))); }

/* FIFO B <= the bytes the next read returns */
static void load_b(const uint8_t *data, int n)
{
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                            /* flush B */
    for (int i = 0; i < n && i < FIFO_DEPTH; i++) prism_write_byte(SH1(PRISM_SH_FIFO), data[i]);
}

static uint32_t slave_setup(void)
{
    uint32_t errors;

    prism_write(PRISM_REG_CTRL, 0);
    errors = prism_load_chroma(CHROMA, PRISM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0x1FFFFF);
    prism_write(PRISM_REG_COND_MASK0, 0x3);
    prism_write(PRISM_REG_PINMUX, CHROMA_PINMUX);
    prism_write(PRISM_REG_CFG0, CHROMA_CTRL);
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX);                /* FIFO B: the bytes to be read */
#ifdef I2C_DEB
    prism_write(PRISM_REG_CFG2, (13u << 4) | (14u << 8) | (5u << 12) | (15u << 16));   /* slots 1-3 as below, slot 4 (input 28) = sampler edge pending */
    prism_write(PRISM_REG_CONST, ((uint32_t)ADDR << 24) | 0xFF00);        /* K3 = address, K1 = 0xFF, K0 = 0 */
    prism_write_byte(PRISM_REG_COMPARE, QUAL_CLOCKS);                     /* the qualifying time */
    prism_write(PRISM_REG_PRELOAD0, 7);                                   /* count1: the address bits per START */
    prism_write(PRISM_REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_RISE | CFG3_SMP_INV);   /* edges only: the FSM shifts */
#else
    prism_write(PRISM_REG_CFG2, (13u << 4) | (14u << 8) | (5u << 12));     /* slots 1-3: comm == K3, flag2, comm[0] */
    prism_write(PRISM_REG_CONST, ((uint32_t)ADDR << 24) | 0xFF00);        /* K3 = address, K1 = 0xFF, K0 = 0 */
    prism_write_byte(PRISM_REG_COMPARE, 7);
    prism_write(PRISM_REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_RISE | CFG3_SMP_SHIFT | CFG3_SMP_CNT2 | CFG3_SMP_INV);
#endif
    prism_write(PRISM_REG_FIFO_STATUS, 0);                                /* flush A */
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);                            /* flush B */
    prism_write_byte(PRISM_REG_HOST, 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins(1u << 2);                                            /* uo_out[2]: the SDA pull-low */
    return errors;
}

#ifndef EDGES
#define EDGES 0
#endif
#if EDGES
/* make DEFS=-DEDGES=1: no chroma, the sampler counts rising edges on input EDGES_SRC into
   count2 (cleared and printed every 2 s with the lines' levels) while the master toggles
   one line at a time: edges counted on a line that did not move are crosstalk */
#ifndef EDGES_SRC
#define EDGES_SRC 2
#endif
int main(void)
{
    cputs("\r\nEDGE COUNT on input "); put_dec(EDGES_SRC); cputs(" (ui0 = SDA, ui2 = SCL)\r\n");
    if (0) { slave_setup(); load_b(0, 0); fifo_a_count(); fifo_b_count(); state(); put_hex(0, 0); }   /* keep -Werror quiet */
    static const uint32_t null_chroma[PRISM_STATES * PRISM_STEW_WORDS] = { 0 };          /* every state: stay, no outputs */
    prism_write(PRISM_REG_CTRL, 0);
    prism_load_chroma(null_chroma, PRISM_STATES);                         /* the table left by the last program would clear count2 */
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(PRISM_REG_OUT_MASK0, 0);
    prism_write(PRISM_REG_COND_MASK0, 0);
    prism_write(PRISM_REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(EDGES_SRC) | CFG3_SMP_RISE | CFG3_SMP_CNT2);
    prism_write_byte(PRISM_REG_COUNT2, 0);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    for (uint32_t t = 0;; t += 2) {
        uint32_t hi = 0, n = 0;
        for (uint32_t t0 = read_cycle(); elapsed(t0) < 2000 * MS_CYCLES; n++)
            if (prism_read(PRISM_REG_IN_DATA) & (1u << EDGES_SRC)) hi++;
        uint32_t c = prism_read_byte(PRISM_REG_COUNT2);
        prism_write_byte(PRISM_REG_COUNT2, 0);
        cputs("  t="); put_dec(t); cputs("s count2 "); put_dec(c);
        cputs("  input high "); put_dec(hi * 100 / n); cputs(" % of "); put_dec(n); cputs(" polls\r\n");
    }
}
#else
int main(void)
{
    uint8_t rx[FIFO_DEPTH], tx[FIFO_DEPTH];

    cputs("\r\nI2C SLAVE START clk "); put_dec(CLK_MHZ); cputs(" MHz, address 0x"); put_hex(ADDR, 2);
#ifdef I2C_DEB
    cputs(", DEB: SCL edges qualified for "); put_dec(QUAL_CLOCKS); cputs(" clocks");
#endif
    cputs("\r\n");
    uint32_t errors = slave_setup();
    cputs(errors ? "  FAIL" : "  PASS"); cputs(" chroma loaded\r\n");
    for (uint32_t t0 = read_cycle(); elapsed(t0) < MS_CYCLES; ) ;
    uint32_t in = prism_read(PRISM_REG_IN_DATA);
    cputs("  idle lines: SDA (ui0) = "); put_dec(in & 1); cputs(", SCL (ui2) = "); put_dec((in >> 2) & 1);
    cputs("  (both should be 1: the master connected, JP_VPU set, JP_OD_B fitted)\r\n");

    for (int i = 0; i < FIFO_DEPTH; i++) tx[i] = (uint8_t)(0x10 + i);
    load_b(tx, FIFO_DEPTH);
    cputs("  FIFO B holds 10..1f; a write of N bytes makes the next read return each + 1\r\n");
    cputs("  waiting for the master\r\n");

    uint32_t writes = 0, reads = 0, bytes = 0, resets = 0, short_writes = 0;
    uint32_t last_si = 0, t_change = read_cycle();
#ifdef QUIET
    uint32_t t_poll = read_cycle(), poll_max = 0, t_last_irq = 0, pending_summary = 0;
    cputs("  QUIET: no printing while the master is active, a summary 200 ms after the last transaction\r\n");
#endif
    for (;;) {
        /* a slave derailed mid-byte (an extra or a missing SCL edge) can sit in an ACK state
           holding SDA low with the master gone: after 50 ms in one non-idle state, restart
           the chroma (FIFO B kept) and say so */
        uint32_t si = state();
        if (si != last_si) { last_si = si; t_change = read_cycle(); }
        else if (si != 0 && elapsed(t_change) > 50 * MS_CYCLES) {
            prism_write(PRISM_REG_CTRL, 0);
            prism_write(PRISM_REG_FIFO_STATUS, 0);                        /* flush A: a partial byte */
            prism_write_byte(PRISM_REG_INT_CLR, 0x80);
            prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
            resets++;
            cputs("  STUCK in state "); put_dec(si); cputs(" for 50 ms: chroma restarted (");
            put_dec(resets); cputs(")\r\n");
            last_si = 0; t_change = read_cycle();
            continue;
        }
#ifdef QUIET
        /* QUIET: nothing is printed while the master is active (a UART line costs ~1 ms, longer than
           the master's gap between a read and its next write at 400 kHz, and a late service of the
           read-end interrupt pops a write in progress); the per-transaction lines are replaced by a
           summary once the bus has been quiet for 200 ms, with the longest poll gap seen */
        uint32_t t_now = read_cycle();
        if ((uint32_t)(t_now - t_poll) > poll_max) poll_max = (uint32_t)(t_now - t_poll);
        t_poll = t_now;
        if (pending_summary && elapsed(t_last_irq) > 200 * MS_CYCLES) {
            pending_summary = 0;
            cputs("  summary: "); put_dec(writes); cputs(" writes ("); put_dec(bytes); cputs(" bytes, ");
            put_dec(short_writes); cputs(" not 8 long), "); put_dec(reads); cputs(" reads, ");
            put_dec(resets); cputs(" resets, longest poll gap "); put_dec(poll_max * 8 / (CLK_HZ / 1000000)); cputs(" us\r\n");
            poll_max = 0;
        }
#endif
        if (!(prism_read(PRISM_REG_INT_STATUS) & 1)) continue;             /* STOP, repeated START, or the master's NAK ending a read */
        uint32_t t_svc = read_cycle();
#ifdef QUIET
        t_last_irq = t_svc; pending_summary = 1;
#endif
        prism_write_byte(PRISM_REG_INT_CLR, 0x80);
        uint32_t n = fifo_a_count();
        if (n) {
            if (n > FIFO_DEPTH) n = FIFO_DEPTH;
            for (uint32_t i = 0; i < n; i++) { rx[i] = prism_read_byte(PRISM_REG_FIFO); tx[i] = (uint8_t)(rx[i] + 1); }
            load_b(tx, (int)n);                                           /* before printing: the master reads soon */
            uint32_t svc_us = elapsed(t_svc) * 8 / (CLK_HZ / 1000000);     /* rdcycle counts clk / 8 */
            writes++; bytes += n;
            if (n != 8 && n != 1) short_writes++;
#ifndef QUIET
            cputs("  write "); put_dec(n); cputs(":");
            for (uint32_t i = 0; i < n; i++) { uart_putc(' '); put_hex(rx[i], 2); }
            cputs("  -> B reloaded in "); put_dec(svc_us); cputs(" us\r\n");
#else
            (void)svc_us;
#endif
        } else {
            reads++;
#ifndef QUIET
            cputs("  read done, FIFO B left "); put_dec(fifo_b_count());
            cputs(", state "); put_dec(state()); cputs("\r\n");
#endif
        }
#ifdef QUIET
        if (0) { fifo_b_count();
#else
        if (((writes + reads) & 31) == 0) {
#endif
            cputs("  totals: "); put_dec(writes); cputs(" writes ("); put_dec(short_writes); cputs(" not 8 long), "); put_dec(bytes); cputs(" bytes, ");
            put_dec(reads); cputs(" reads, "); put_dec(resets); cputs(" resets\r\n");
        }
    }
}
#endif
