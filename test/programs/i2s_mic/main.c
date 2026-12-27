/*
 * i2s_mic: the I2S microphone chroma (chroma_i2s_mic, 10 states, one
 * shard, loaded unfractured into shard 0) clocking a MEMS microphone
 * (MSM261S4030H0) on the Arty: CK uo_out[1], WS uo_out[2], L/R uo_out[3]
 * (held low: left channel), DA ui_in[1].  CK = 60 MHz / (2 (PRELOAD + 1))
 * = 3.0 MHz, WS = CK / 64 = 46.875 kS/s; 24-bit two's complement samples
 * arrive in the RX FIFO as byte triples, MSB first.  The shard's 2 KB
 * SRAM FIFO (CFG0[31]) is put under the chroma so a UART print never
 * costs a sample.
 *
 * Each pass: the FIFO is read in triples for RECORD_MS into PSRAM B (one
 * word per sample, nothing else in the loop: TinyQV's code and data live
 * in QSPI memories); then the statistics (sample rate from rdcycle, min,
 * max, mean = the DC offset, RMS about the mean over the first RMS_N,
 * FIFO overflow count, idle polls = the loop's headroom, stray bytes)
 * and, on the first pass only (every pass with DUMP_EVERY_PASS), the DUMP_N samples as 6-digit hex lines
 * between "DUMP" and "END" for the host to plot (about 0.6 s at 19 us a
 * character).  The microphone's first START_MS of samples after enable
 * are discarded (its start-up).  Everything on the debug UART.
 */
#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"

extern const uint32_t chroma_i2s_mic[];
extern const uint32_t chroma_i2s_mic_ctrlReg;
extern const uint32_t chroma_i2s_mic_pinmuxReg;

#define SH0(r)                  (PRISM_SHARD_BASE(0) + (r))
#define PRISM_SH_LIMIT3         (PRISM_SH_COUNT3 + 1)       /* byte lane 1 of COUNT3 */
#define PRISM_CFG_FIFO_SRAM     (1u << 31)
#define CLK_HZ                  60000000u
#define RDCYCLE_PER_MS          (CLK_HZ / 8u / 1000u)      /* 7500: rdcycle counts once per 8-clock instruction cycle */
#define RDCYCLE_HZ              (CLK_HZ / 8u)
#define MIC_PINS                ((1u << 1) | (1u << 2) | (1u << 3))
#define PRELOAD                 9u                          /* CK half period 10 clocks: 3.0 MHz */
#define START_MS                300u                        /* microphone start-up, discarded */
#define RECORD_MS               1000u
#define DUMP_N                  4096u                       /* samples dumped as hex */
#define DUMP_EVERY_PASS         1u                          /* 0: dump on the first pass only; 1: every pass (tone tests: ~0.6 s of UART per pass) */
#define MAX_N                   50000u                      /* samples kept in PSRAM B per pass (200 KB) */
#define RMS_N                   8192u                       /* samples in the RMS */
#define RAM_B                   0x1800000u                  /* PSRAM B: the kept samples, one word each */

static void dputs(const char *s) { while (*s) debug_uart_putc(*s++); }
static void dput_dec(uint32_t v)
{
    char buf[11]; int n = 0;
    do { buf[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) debug_uart_putc(buf[--n]);
}
static void dput_sdec(int32_t v)
{
    if (v < 0) { debug_uart_putc('-'); v = -v; }
    dput_dec((uint32_t)v);
}
static void dput_hex(uint32_t v, int digits)
{
    for (int i = (digits - 1) * 4; i >= 0; i -= 4)
        debug_uart_putc("0123456789abcdef"[(v >> i) & 0xf]);
}

/* Count ones on ui_in[1] (DA, raw PRISM IN_DATA bit 1) over n reads */
static uint32_t da_ones(uint32_t n)
{
    uint32_t ones = 0;
    for (uint32_t i = 0; i < n; i++)
        ones += (prism_read(PRISM_REG_IN_DATA) >> 1) & 1;
    return ones;
}

static uint32_t setup(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    uint32_t load_errors = prism_load_chroma(chroma_i2s_mic, PRISM_STATES);
    prism_write(SH0(PRISM_SH_CFG1), (4u << 20) | (1u << 26));   /* input 21 = FIFO almost full (unused: polled) */
    prism_write(SH0(PRISM_SH_CFG2), 0);
    prism_write(SH0(PRISM_SH_CFG3), 0);
    prism_write(SH0(PRISM_SH_PRELOAD2), 0);
    prism_write(SH0(PRISM_SH_PINMUX), chroma_i2s_mic_pinmuxReg);    /* uo1 CK, uo2 WS, uo3 L/R */
    prism_write(SH0(PRISM_SH_COUNTS), 0);
    prism_write_byte(SH0(PRISM_SH_COMPARE), 31);            /* CK periods per WS half - 1 */
    prism_write_byte(SH0(PRISM_SH_LIMIT3), 3);              /* bytes per sample */
    prism_write(SH0(PRISM_SH_PRELOAD), PRELOAD);
    prism_write(SH0(PRISM_SH_CFG0), chroma_i2s_mic_ctrlReg | PRISM_CFG_FIFO_SRAM);
    prism_write(SH0(PRISM_SH_FIFO_STATUS), 0);              /* flush: the first push is a sample's first byte */
    prism_write_byte(SH0(PRISM_SH_HOST), 0);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_claim_pins(MIC_PINS);
    return load_errors;
}

/* Restart the chroma: the FIFO's byte framing is only known from a fresh enable */
static void resync(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    prism_write(SH0(PRISM_SH_FIFO_STATUS), 0);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
}

static uint32_t fifo_level(void)
{
    return (prism_read(SH0(PRISM_SH_FIFO_STATUS)) >> 8) & 0x3FFF;
}

/* Pop one sample (three bytes, MSB first) as a signed 24-bit value */
static int32_t pop_sample(void)
{
    uint32_t b0 = prism_read_byte(SH0(PRISM_SH_FIFO));
    uint32_t b1 = prism_read_byte(SH0(PRISM_SH_FIFO));
    uint32_t b2 = prism_read_byte(SH0(PRISM_SH_FIFO));
    uint32_t v = (b0 << 16) | (b1 << 8) | b2;
    return (int32_t)(v << 8) >> 8;
}

/* Read samples for `ms`, discarding them; returns the number read */
static uint32_t discard_ms(uint32_t ms)
{
    uint32_t n = 0, start = read_cycle();
    while ((uint32_t)(read_cycle() - start) < ms * RDCYCLE_PER_MS)
        while (fifo_level() >= 3) { (void)pop_sample(); n++; }
    return n;
}

static uint64_t isqrt64(uint64_t v)
{
    uint64_t r = 0, bit = (uint64_t)1 << 62;
    while (bit > v) bit >>= 2;
    while (bit) {
        if (v >= r + bit) { v -= r + bit; r = (r >> 1) + bit; }
        else r >>= 1;
        bit >>= 2;
    }
    return r;
}

struct stats {
    uint32_t n, idle, overflows, cycles;
    int32_t  min, max, mean;
    uint32_t rms;
};

/*
 * The capture loop.  TinyQV runs from QSPI flash and its RAM is QSPI PSRAM,
 * so every memory access costs tens of clocks: the loop keeps everything in
 * registers and only stores each sample's raw 24 bits into PSRAM B; the
 * statistics come afterwards from the stored words.  `idle` counts the
 * status reads that found no complete sample: the loop's headroom.
 */
static void record(struct stats *s, uint32_t ms)
{
    volatile uint32_t *fst  = (volatile uint32_t *)(PRISM_BASE_ADDRESS + SH0(PRISM_SH_FIFO_STATUS));
    volatile uint8_t  *fifo = (volatile uint8_t *)(PRISM_BASE_ADDRESS + SH0(PRISM_SH_FIFO));
    volatile uint32_t *buf  = (volatile uint32_t *)RAM_B;
    uint32_t n = 0, idle = 0, ovf = 0;
    uint32_t limit = ms * RDCYCLE_PER_MS;
    uint32_t start = read_cycle(), now;
    do {
        uint32_t st = *fst;
        uint32_t level = (st >> 8) & 0x3FFF;
        if (st & PRISM_FIFO_FULL)
            ovf++;
        if (level >= 3) {
            do {
                uint32_t b0 = *fifo;
                uint32_t b1 = *fifo;
                uint32_t b2 = *fifo;
                buf[n++] = (b0 << 16) | (b1 << 8) | b2;
                level -= 3;
            } while (level >= 3);
        } else
            idle++;
        now = read_cycle();
    } while ((uint32_t)(now - start) < limit && n < MAX_N);
    s->cycles = now - start;
    s->n = n; s->idle = idle; s->overflows = ovf;

    int32_t mn = 0x7FFFFFFF, mx = -0x7FFFFFFF;
    int64_t sum = 0;
    for (uint32_t i = 0; i < n; i++) {
        int32_t v = (int32_t)(buf[i] << 8) >> 8;
        if (v < mn) mn = v;
        if (v > mx) mx = v;
        sum += v;
    }
    s->min = mn; s->max = mx;
    s->mean = n ? (int32_t)(sum / (int64_t)n) : 0;
    uint32_t m = n < RMS_N ? n : RMS_N;                     /* RMS about the mean over the first RMS_N (software 64-bit multiplies) */
    uint64_t sq = 0;
    for (uint32_t i = 0; i < m; i++) {
        int64_t d = (int64_t)((int32_t)(buf[i] << 8) >> 8) - s->mean;
        sq += (uint64_t)(d * d);
    }
    s->rms = m ? (uint32_t)isqrt64(sq / m) : 0;
}

static void print_stats(const struct stats *s, uint32_t pass)
{
    uint32_t rate = (uint32_t)(((uint64_t)s->n * RDCYCLE_HZ) / (s->cycles ? s->cycles : 1));
    dputs("STATS pass="); dput_dec(pass);
    dputs(" n="); dput_dec(s->n);
    dputs(" ms="); dput_dec(s->cycles / RDCYCLE_PER_MS);
    dputs(" rate="); dput_dec(rate);
    dputs(" min="); dput_sdec(s->min);
    dputs(" max="); dput_sdec(s->max);
    dputs(" mean="); dput_sdec(s->mean);
    dputs(" rms="); dput_dec(s->rms);
    dputs(" overflows="); dput_dec(s->overflows);
    dputs(" idle="); dput_dec(s->idle);
    dputs("\n");
}

static void dump(const struct stats *s)
{
    volatile uint32_t *buf = (volatile uint32_t *)RAM_B;
    uint32_t m = s->n < DUMP_N ? s->n : DUMP_N;
    dputs("DUMP "); dput_dec(m); dputs(" rate=46875 bits=24\n");
    for (uint32_t i = 0; i < m; i++) {
        dput_hex(buf[i] & 0xFFFFFF, 6);
        debug_uart_putc('\n');
    }
    dputs("END\n");
}

int main(void)
{
    struct stats s;
    uint32_t load_errors = setup();

    dputs("I2S MIC START: chroma_i2s_mic in shard 0, CK uo1 WS uo2 L/R uo3 (low) DA ui1, load errors ");
    dput_dec(load_errors);
    dputs(", CK "); dput_dec(CLK_HZ / (2 * (PRELOAD + 1)) / 1000); dputs(" kHz, WS ");
    dput_dec(CLK_HZ / (2 * (PRELOAD + 1)) / 64); dputs(" Hz, cfg0 ");
    dput_hex(chroma_i2s_mic_ctrlReg | PRISM_CFG_FIFO_SRAM, 8); dputs(" pinmux ");
    dput_hex(chroma_i2s_mic_pinmuxReg, 6); dputs("\n");
    dputs("DA ones in 1000 reads: "); dput_dec(da_ones(1000));
    dputs(", si="); dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)));
    dputs(", fifo level "); dput_dec(fifo_level()); dputs("\n");

    uint32_t skipped = discard_ms(START_MS);
    dputs("start-up: "); dput_dec(skipped); dputs(" samples discarded in "); dput_dec(START_MS); dputs(" ms\n");

    for (uint32_t pass = 0; ; pass++) {
        if (pass) {                                         /* the prints took longer than the FIFO holds: start the framing afresh */
            resync();
            discard_ms(20);
        }
        record(&s, RECORD_MS);
        /* the first eight raw samples of the pass, for the byte alignment */
        dputs("first: ");
        for (uint32_t i = 0; i < 8 && i < s.n; i++) { dput_hex(((volatile uint32_t *)RAM_B)[i] & 0xFFFFFF, 6); debug_uart_putc(' '); }
        dputs("\n");
        print_stats(&s, pass);
        if (pass == 0 || DUMP_EVERY_PASS)
            dump(&s);
        if (s.overflows)
            dputs("OVERFLOW: the framing of this pass is suspect\n");
    }
}
