/*
 * encoder: the quadrature encoder chroma (chroma_encoder) on the board.
 *
 * The chroma runs unfractured in shard 0: phase A on ui_in[0], phase B on
 * ui_in[1]; every edge of A (after the debounce, count1 loaded from
 * PRELOAD and counted down) steps count2 up or down by the state of B,
 * so one detent of an EC11 (one A pulse) is two counts.  The host reads
 * count2 (8-bit, wraps) and prints it on the debug UART only when it
 * changes, as "pos=<signed delta from start> raw=<count2> t=<ms>", with
 * "ENCODER READY" once and a heartbeat every 10 s.  Time from rdcycle
 * (clk / 8).  The chroma never raises the host interrupt (no state sets
 * host_irq); CTRL[31] is still counted so the heartbeat shows it.
 */
#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"

extern const uint32_t chroma_encoder[];
extern const uint32_t chroma_encoder_ctrlReg;
extern const uint32_t chroma_encoder_pinmuxReg;

#define SH0(r)                  (PRISM_SHARD_BASE(0) + (r))
#define CLK_HZ                  60000000u
#define RDCYCLE_PER_MS          (CLK_HZ / 8u / 1000u)      /* 7500: rdcycle counts once per 8-clock instruction cycle */
#define DEBOUNCE_US             300u                        /* a mechanical EC11: contact bounce is 1-10 ms per the datasheet
                                                               worst case but < 100 us in practice; an edge is accepted when
                                                               A has held its new level for this long.  Fast turning (5 rev/s =
                                                               180 edges/s) still leaves 5 ms between edges. */
#define DEBOUNCE_CLOCKS         (DEBOUNCE_US * (CLK_HZ / 1000000u))   /* 18000 */
#define HEARTBEAT_MS            10000u
#define PINMUX_OFF_ALL          0x001FFFFFu

static void dputs(const char *s)
{
    while (*s)
        debug_uart_putc(*s++);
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

int main(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    uint32_t errors = prism_load_chroma(chroma_encoder, PRISM_STATES);
    prism_write(SH0(PRISM_SH_CFG1), 0);                     /* in_prev slot 12 = input 0 (A), the latched copy */
    prism_write(SH0(PRISM_SH_CFG2), 0);
    prism_write(SH0(PRISM_SH_CFG3), 0);
    prism_write(SH0(PRISM_SH_PRELOAD2), 0);
    prism_write(SH0(PRISM_SH_PINMUX), chroma_encoder_pinmuxReg);   /* 0x1FFFFF: no output pins */
    prism_write(SH0(PRISM_SH_PRELOAD), DEBOUNCE_CLOCKS);    /* the debounce count (the sim test: 128) */
    prism_write_byte(SH0(PRISM_SH_HOST), 0);
    prism_write(SH0(PRISM_SH_COUNTS), 0);                   /* count2 = 0 */
    prism_write(SH0(PRISM_SH_CFG0), chroma_encoder_ctrlReg);       /* 0x2000: LATCH2 */
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);

    /* The chroma's latched copy of A starts at 0: if A rests high, the first debounce period steps
       count2 once (seen on the board: raw 0 -> 255 within 1 ms).  Let that settle before taking
       the baseline. */
    uint32_t raw0 = prism_read_byte(SH0(PRISM_SH_COUNT2));
    delay_cycles(2 * RDCYCLE_PER_MS);
    uint32_t start = prism_read_byte(SH0(PRISM_SH_COUNT2));
    uint32_t last  = start;
    int32_t  pos   = 0;
    uint32_t irqs  = 0, changes = 0;
    uint32_t t_ms = 0, next_beat = HEARTBEAT_MS;
    uint32_t cyc  = read_cycle();

    dputs("ENCODER READY: chroma_encoder in shard 0, A = ui_in[0], B = ui_in[1], debounce ");
    dput_dec(DEBOUNCE_US); dputs(" us ("); dput_dec(DEBOUNCE_CLOCKS); dputs(" clocks), chroma load errors ");
    dput_dec(errors); dputs(", raw at enable="); dput_dec(raw0); dputs(" after 2 ms="); dput_dec(start); dputs(" si=");
    dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS))); dputs("\n");

    for (;;) {
        uint32_t now = read_cycle();
        while ((uint32_t)(now - cyc) >= RDCYCLE_PER_MS) {   /* wrap-safe ms clock */
            cyc += RDCYCLE_PER_MS;
            t_ms++;
        }
        if (prism_read(PRISM_REG_CTRL) & (1u << 31)) {
            irqs++;
            prism_write_byte(PRISM_REG_INT_CLR, 0x80);
        }
        uint32_t raw = prism_read_byte(SH0(PRISM_SH_COUNT2));
        if (raw != last) {
            pos += (int32_t)(int8_t)(uint8_t)(raw - last);  /* the shortest way round the 8-bit wrap */
            last = raw;
            changes++;
            dputs("pos="); dput_sdec(pos); dputs(" raw="); dput_dec(raw); dputs(" t="); dput_dec(t_ms); dputs("\n");
        }
        if (t_ms >= next_beat) {
            next_beat += HEARTBEAT_MS;
            dputs("alive t="); dput_dec(t_ms / 1000u); dputs("s irqs="); dput_dec(irqs); dputs(" changes="); dput_dec(changes);
            dputs(" pos="); dput_sdec(pos); dputs(" raw="); dput_dec(raw); dputs(" si=");
            dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS))); dputs("\n");
        }
    }
    return 0;
}
