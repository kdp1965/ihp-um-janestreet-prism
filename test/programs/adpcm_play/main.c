/*
 * adpcm_play: the IMA ADPCM decoder chroma and the sigma-delta PDM DAC
 * chroma on the board (the 2026-12-23 counter paths RTL).
 *
 * Two chromas, one after the other, both unfractured in shard 0 (the
 * ADPCM decoder has 30 states, so it cannot share the machine with the
 * DAC in a fractured 16 + 16 split; the counter paths it needs - the CRC
 * register as the predictor, count1 as the step - are the DAC's
 * accumulator and sample as well):
 *
 *   1. chroma_adpcm decodes an IMA nibble stream read from the flash (XIP,
 *      a clip written at CLIP address by prism_eth.py flash write) into
 *      PSRAM A: the host pushes one nibble into FIFO B, waits for the
 *      sample interrupt, reads the 16-bit sample at CRC (offset binary,
 *      pred + 32768) and keeps its top byte, which is exactly the 8-bit
 *      offset-binary sample the DAC wants.  A rotate-xor hash of the
 *      samples is compared with the one the Python encoder put in the
 *      clip's header: the chroma's output on the board is bit-exact to the
 *      model or it is not.  rdcycle times the loop (rdcycle = clk / 8).
 *   2. chroma_sddac2 plays the PSRAM buffer at the clip's sample rate
 *      (timer 2 = PRELOAD2 + 1 clocks per sample) as a 60 Mbit/s PDM
 *      stream on uo_out[7] (the chroma's PINMUX word is overridden: its
 *      cond_out[0] on uo_out[7] instead of uo_out[2]; the Tiny Tapeout
 *      audio Pmod and the Saleae are on uo_out[7]).  The host keeps the
 *      16-byte flop FIFO topped up by polling its count; interrupts (the
 *      FIFO emptied by a pop, or an underrun) and visits to the underrun
 *      states are counted.  The clip repeats with half a second of
 *      silence (mid-scale) between repeats.
 *
 * Tones: the same DAC fed from a 256-entry sine table (80 % of full scale
 * around 128) through a 32-bit phase accumulator, 1 kHz / 440 Hz / 100 Hz
 * at 8 kS/s, a few seconds each.
 *
 * Control block at flash CTRL_BLOCK (written separately, so no rebuild per
 * run): magic "PCTL", mode (0 tones then idle, 1 the clip in a loop,
 * 2 tones then the clip in a loop, 3 decode only), clip address, seconds
 * per tone.  No valid block: mode 0, 4 s per tone.
 *
 * Clip (make_clips.py): "PADP", u32 sample rate, u32 sample count, u32
 * hash, then the nibbles two per byte, the earlier sample in the low
 * nibble.
 *
 * Output on the debug UART (uo_out[6], board_test.py / board_run.py in
 * debug mode) and the same status lines on the console UART (uo_out[0]).
 * "CAPTURE <tag>" lines tell board_run.py when to start the Saleae.
 */

#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"
#include "sine256.h"
#include "interp.h"

extern const uint32_t chroma_adpcm[];
extern const uint32_t chroma_adpcm_ctrlReg;
extern const uint32_t chroma_adpcm_pinmuxReg;
extern const uint32_t chroma_sddac2[];
extern const uint32_t chroma_sddac2_ctrlReg;
extern const uint32_t chroma_sddac2_pinmuxReg;

#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define SH0(r)                  (PRISM_SHARD_BASE(0) + (r))

#define CLK_HZ                  60000000u
#define RDCYCLE_PER_CLK         8u                          /* rdcycle counts once per 8-clock instruction cycle */
#define RDCYCLE_HZ_K            (CLK_HZ / RDCYCLE_PER_CLK / 1000u)   /* rdcycle ticks per ms */

#define CTRL_BLOCK              0xF0000u                    /* flash: "PCTL", mode, clip address, seconds per tone */
#define CTRL_MAGIC              0x4C544350u                 /* "PCTL" little-endian */
#define CLIP_MAGIC              0x50444150u                 /* "PADP" */
#define DEFAULT_CLIP            0x100000u
#define PSRAM_BUF16             ((uint16_t *)0x1100000u)    /* PSRAM A + 1 MB: the decoded 16-bit samples (pred + 32768), PSRAM_PAD before and after */
#define PSRAM_PAD               16u                         /* copies of the first / last sample around the 16-bit buffer (the interpolator's taps) */
#define PSRAM_BUF               ((uint8_t *)0x1300000u)     /* PSRAM A + 3 MB: the samples requantised to 8 bits (native-rate playback) */
#define PSRAM_BUF_MAX           0x100000u                   /* 1 M samples (2 MB of 16-bit): 21 s at 48 kS/s */
#define PSRAM_BUF48             ((uint8_t *)0x1400000u)     /* PSRAM A + 4 MB: the clip up-sampled to 48 kS/s (6x / 3x), up to 3 MB */
#define PSRAM_BUF48_MAX         0x300000u
#define PSRAM_DIV6              ((uint8_t *)0x1700000u)     /* n / 6 for n = 0 .. 1275 (the linear interpolation, no divider) */
#define DSP_SINC                1u                          /* ctrl block dsp word: windowed-sinc interpolation of the 16-bit samples (else linear on 8-bit) */
#define DSP_SHAPE               2u                          /* first-order error-feedback noise shaping of the 16 -> 8 bit rounding */
#define DSP_DITHER              4u                          /* TPDF dither (+- 1 LSB) before the rounding */
#define RATE_HI                 48000u                      /* the high playback rate: PRELOAD2 = 1249 */
#define CFG3_FIFO32             (1u << 11)
#ifndef USE_FIFO32
#define USE_FIFO32              0                           /* 1: FIFO32 word pushes at 48 kS/s.  On the board (2026-12-23) the
                                                               words never reached the FIFO (count stayed 0, the DAC idled at
                                                               K0): byte pushes until that is understood */
#endif

#define CFG3_CNT_EN             (1u << 10)
#define CFG1_AE_LEVEL(n)        ((uint32_t)(n) << 16)
#define CFG1_IN21_AE            (3u << 26)
#define CRC_OFFSET              32768u
#define DAC_IDLE                0x80u
#define PINMUX_OFF_ALL          0x001FFFFFu                 /* 7 in every uo_out[7:1] field */
#define PINMUX_PDM_UO7          ((PINMUX_OFF_ALL & ~(7u << 18)) | (4u << 18) | (7u << 21))   /* cond_out[0] on uo_out[7], uo_out[0] left alone */
#define PDM_PIN                 7u
#define PINMUX_PDM_BOTH         ((PINMUX_PDM_UO7 & ~(7u << 3)) | (4u << 3))   /* mode 4: uo_out[2] as well */
static uint32_t pinmux_word = PINMUX_PDM_UO7;
static uint32_t claim_mask  = 1u << PDM_PIN;

#define CFGMEM_STATES           PRISM_STATES                /* both .c tables carry the full 32 rows */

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

/* a status line on both UARTs: the debug UART (board_run.py) and the console */
static void status(const char *s)
{
    dputs(s);
    dnl();
    uart_puts(s);
    uart_puts("\r\n");
}

static void status_dec(const char *s, uint32_t v)
{
    char buf[11];
    int  n = 0;
    dputs(s); dput_dec(v); dnl();
    uart_puts(s);
    do {
        uint32_t q = 0, r = v;
        while (r >= 10) { r -= 10; q++; }
        buf[n++] = '0' + r;
        v = q;
    } while (v);
    while (n)
        uart_putc(buf[--n]);
    uart_puts("\r\n");
}

/* ------------------------------------------------------------------ */

static inline uint32_t rotl5(uint32_t h)
{
    return (h << 5) | (h >> 27);
}

/* rv32e has no divider: restoring division */
static uint32_t udiv(uint32_t a, uint32_t b, uint32_t *rem)
{
    uint32_t q = 0, r = 0;
    for (int i = 31; i >= 0; i--) {
        r = (r << 1) | ((a >> i) & 1);
        if (r >= b) { r -= b; q |= 1u << i; }
    }
    if (rem) *rem = r;
    return q;
}

/* The registers both chromas touch, back to their reset values */
static void prism_clear_regs(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    prism_write(SH0(PRISM_SH_CFG0), 0);
    prism_write(SH0(PRISM_SH_PINMUX), PINMUX_OFF_ALL);
    prism_write(SH0(PRISM_SH_CFG1), 0);
    prism_write(SH0(PRISM_SH_CFG2), 0);
    prism_write(SH0(PRISM_SH_CFG3), 0);
    prism_write(SH0(PRISM_SH_CONST), 0);
    prism_write(SH0(PRISM_SH_CRC_EXPECTED), 0);
    prism_write(SH0(PRISM_SH_PRELOAD2), 0);
    prism_write(SH0(PRISM_SH_COUNTS), 0);                   /* count2, compare, comm */
    prism_write(SH0(PRISM_SH_COUNT3), 0);                   /* count3, limit, mask */
    prism_write(SH0(PRISM_SH_FIFO_STATUS), 0);              /* flush A */
    prism_write(SH1(PRISM_SH_CFG0), 0);
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);              /* flush B */
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
}

/* ------------------------------------------------------------------ */
/* 1. the ADPCM decoder                                                */

struct decode_result {
    uint32_t samples, hash, cycles, max_cycles, index, errors;
    int32_t  first[4];
};

static void adpcm_decode(const uint8_t *nib, uint32_t n, uint16_t *out, struct decode_result *r)
{
    prism_clear_regs();
    r->errors = prism_load_chroma(chroma_adpcm, CFGMEM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    prism_write(SH0(PRISM_SH_CFG2), 0x876E);                /* input 16 = flag2 (sign), 17-19 = comm[1..3] */
    prism_write(SH0(PRISM_SH_CFG3), CFG3_CNT_EN);           /* the CRC register is the predictor */
    prism_write(SH0(PRISM_SH_CRC_EXPECTED), 0x10000);       /* both clamps on one compare */
    prism_write(SH0(PRISM_SH_CONST), 0xFF58);               /* K0 = 88 (the index stop), K1 = 0xFF */
    prism_write_byte(SH0(PRISM_SH_COMPARE), 1);             /* count2 >= 1: a decrement is allowed */
    prism_write_byte(SH0(PRISM_SH_COUNT3) + 2, 0xFE);       /* MASK3: the limit load keeps nibble bit 0 */
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX); /* FIFO B: the nibble stream */
    prism_write(SH0(PRISM_SH_CFG0), chroma_adpcm_ctrlReg);
    prism_write(SH0(PRISM_SH_PINMUX), chroma_adpcm_pinmuxReg);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_write(SH0(PRISM_SH_CRC), CRC_OFFSET);             /* predictor 0, after the enable */
    prism_write_byte(SH0(PRISM_SH_COUNT2), 0);              /* index 0 */
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);

    uint32_t hash = 0, maxc = 0;
    uint32_t t0 = read_cycle();
    uint32_t tp = t0;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t b = nib[i >> 1];
        uint32_t nibble = (i & 1) ? (b >> 4) : (b & 15);
        prism_write_byte(SH1(PRISM_SH_FIFO), (uint8_t)nibble);
        while (!(prism_read(PRISM_REG_CTRL) & (1u << 31)))
            ;
        uint32_t v = prism_read(SH0(PRISM_SH_CRC));         /* pred + 32768, 0..65535 */
        prism_write_byte(PRISM_REG_INT_CLR, 0x80);
        out[i] = (uint16_t)v;
        hash = rotl5(hash) ^ (v & 0xFFFF);
        if (i < 4)
            r->first[i] = (int32_t)v - (int32_t)CRC_OFFSET;
        if ((i & 0x3FF) == 0x3FF) {                         /* the worst 1024-sample block, not the worst sample */
            uint32_t t = read_cycle();
            if (t - tp > maxc) maxc = t - tp;
            tp = t;
        }
    }
    r->cycles = read_cycle() - t0;
    r->max_cycles = maxc;
    r->samples = n;
    r->hash = hash;
    r->index = prism_read_byte(SH0(PRISM_SH_COUNT2));
    prism_write(PRISM_REG_CTRL, 0);
}

/* ------------------------------------------------------------------ */
/* 2. the sigma-delta DAC                                              */

static uint32_t dac_irqs, dac_underruns, dac_pushed;
static uint32_t dac_started;      /* RUN seen once: URUN from now on is an underrun */

static uint32_t dac_words;        /* samples pushed as FIFO32 words (CFG3[11]) instead of bytes */
static uint32_t dac_min_fill;     /* the lowest FIFO count seen by the refill loop: the host's margin */
static uint32_t dac_passes;       /* refill loop passes (each: status read, maybe a push, two polls): passes per sample = the idle ratio */
static uint32_t diag;             /* mode 4: the register dump while playing */

static void dac_start(uint32_t period_clocks, const uint8_t *prefill, uint32_t n_prefill, int words)
{
    prism_clear_regs();
    prism_load_chroma(chroma_sddac2, CFGMEM_STATES);
    prism_write(PRISM_REG_FRAC_CFG, 0);
    dac_words = words & USE_FIFO32;
    prism_write(SH0(PRISM_SH_CFG3), CFG3_CNT_EN | (dac_words ? CFG3_FIFO32 : 0));   /* the CRC register is the 8-bit accumulator (acc8 in CFG0) */
    prism_write(SH0(PRISM_SH_CFG1), CFG1_AE_LEVEL(0) | CFG1_IN21_AE);   /* input 21 = almost empty, i.e. empty after the pop */
    prism_write(SH0(PRISM_SH_CONST), DAC_IDLE);             /* K0: the idle level */
    prism_write(SH0(PRISM_SH_PRELOAD2), period_clocks - 1); /* the sample period */
    prism_write(SH0(PRISM_SH_CFG0), chroma_sddac2_ctrlReg); /* TX FIFO (fill it before the FSM starts), count1_comm, acc8, comm_load_k */
    prism_write(SH0(PRISM_SH_PINMUX), pinmux_word);         /* cond_out[0] -> uo_out[7] */
    prism_write(SH0(PRISM_SH_FIFO_STATUS), 0);
    for (uint32_t i = 0; i < n_prefill && i < 16; i++)
        prism_write_byte(SH0(PRISM_SH_FIFO), prefill[i]);
    prism_claim_pins(claim_mask);                          /* gpio_out_func_sel[7] = PRISM */
    set_debug_sel(get_debug_sel() | (1u << PDM_PIN));      /* uo_out[7] = the peripheral, not TinyQV's debug signal */
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    dac_irqs = dac_underruns = dac_started = 0;
    dac_min_fill = 16;
}

static void dac_stop(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    prism_write(SH0(PRISM_SH_PRELOAD2), 0);
}

/* the housekeeping of one poll: the interrupt (FIFO emptied by a pop, or an
   underrun) and the underrun states (URUN = row 2, entered from RUN on a
   tick with the FIFO empty) */
static inline void dac_poll_flags(void)
{
    static uint32_t in_urun;
    if (prism_read(PRISM_REG_CTRL) & (1u << 31)) {
        prism_write_byte(PRISM_REG_INT_CLR, 0x80);
        dac_irqs++;
    }
    uint32_t si = PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS));
    if (si == 2) {
        if (!in_urun && dac_started) dac_underruns++;
        in_urun = 1;
    } else if (si == 4) {
        in_urun = 0;
        dac_started = 1;
    }
}

/* what the DAC looks like from the bus, for the debug UART */
static void dac_dump(const char *when)
{
    dputs("  dac "); dputs(when);
    dputs(": ctrl "); dput_hex(prism_read(PRISM_REG_CTRL), 8);
    dputs(" si "); dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)));
    dputs(" cfg0 "); dput_hex(prism_read(SH0(PRISM_SH_CFG0)), 8);
    dputs(" pinmux "); dput_hex(prism_read(SH0(PRISM_SH_PINMUX)), 6);
    dputs(" cfg3 "); dput_hex(prism_read(SH0(PRISM_SH_CFG3)), 4);
    dputs(" fifo "); dput_hex(prism_read(SH0(PRISM_SH_FIFO_STATUS)), 4);
    dputs(" count1 "); dput_dec(prism_read(SH0(PRISM_SH_COUNT1)));
    dputs(" acc "); dput_hex(prism_read(SH0(PRISM_SH_CRC)), 8);
    dputs(" acc' "); dput_hex(prism_read(SH0(PRISM_SH_CRC)), 8);
    dputs(" flags "); dput_hex(prism_read(SH0(PRISM_SH_FLAGS)), 4);
    dputs(" out "); dput_hex(prism_read(PRISM_REG_OUT_DATA), 6);
    dputs(" in "); dput_hex(prism_read(PRISM_REG_IN_DATA), 8);
    dputs(" gpio7 "); dput_dec(get_gpio_func(7));
    dputs(" dbgsel "); dput_hex(get_debug_sel(), 2);
    dputs(" dbgst "); dput_hex(prism_read(PRISM_REG_DBG_STATUS), 8);
    dputs(" frac "); dput_hex(prism_read(PRISM_REG_FRAC_CFG), 2);
    dputs(" cmask0 "); dput_hex(prism_read(PRISM_REG_COND_MASK0), 2);
    dputs(" omask0 "); dput_hex(prism_read(PRISM_REG_OUT_MASK0), 6);
    dputs(" pinmux1 "); dput_hex(prism_read(SH1(PRISM_SH_PINMUX)), 6);
    dnl();
}

/* keep the FIFO above 8: push four whenever it is at 12 or below */
static inline bool dac_room(void)
{
    uint32_t n = PRISM_FIFO_COUNT(prism_read(SH0(PRISM_SH_FIFO_STATUS)));
    dac_passes++;
    if (n < dac_min_fill) dac_min_fill = n;
    return n <= 12;
}

/* four samples into the FIFO: one FIFO32 word (13 clocks of pushes inside the PRISM, never busy again
   by the time this loop comes back) or four byte stores */
static inline void dac_push4(uint32_t w)
{
    if (dac_words)
        prism_write(SH0(PRISM_SH_FIFO32), w);
    else {
        prism_write_byte(SH0(PRISM_SH_FIFO), (uint8_t)w);
        prism_write_byte(SH0(PRISM_SH_FIFO), (uint8_t)(w >> 8));
        prism_write_byte(SH0(PRISM_SH_FIFO), (uint8_t)(w >> 16));
        prism_write_byte(SH0(PRISM_SH_FIFO), (uint8_t)(w >> 24));
    }
}

/* buf must be word aligned and n a multiple of 4 (make_clips / the up-sampler pad it) */
static void dac_play_buffer(const uint8_t *buf, uint32_t n, uint32_t first)
{
    const uint32_t *w = (const uint32_t *)buf;
    uint32_t i = first >> 2, end = n >> 2;
    while (i < end) {
        if (dac_room()) {
            dac_push4(w[i++]);
            dac_pushed += 4;
        }
        dac_poll_flags();
    }
}

static void dac_play_const(uint8_t level, uint32_t n)
{
    uint32_t i = 0, w = level * 0x01010101u;
    while (i < n) {
        if (dac_room()) {
            dac_push4(w);
            i += 4;
        }
        dac_poll_flags();
    }
}

/* a tone from the table through a phase accumulator: inc = f * 2^32 / fs */
static void dac_play_tone(uint32_t inc, uint32_t n)
{
    static uint32_t phase;
    uint32_t i = 0;
    while (i < n) {
        if (dac_room()) {
            uint32_t w = sine256[phase >> 24]; phase += inc;
            w |= (uint32_t)sine256[phase >> 24] << 8; phase += inc;
            w |= (uint32_t)sine256[phase >> 24] << 16; phase += inc;
            w |= (uint32_t)sine256[phase >> 24] << 24; phase += inc;
            dac_push4(w);
            i += 4;
        }
        dac_poll_flags();
    }
}

/* ------------------------------------------------------------------ */
/* the up-sampler: linear interpolation by U = 48000 / rate (6 or 3) of the decoded 8-bit samples into
   PSRAM_BUF48, exact (floor) through a table of n / 6; returns the output length (a multiple of 4) */

static void div6_table(void)
{
    uint32_t q = 0, r = 0;
    for (uint32_t n = 0; n < 1276; n++) {
        PSRAM_DIV6[n] = (uint8_t)q;
        if (++r == 6) { r = 0; q++; }
    }
}

static uint32_t upsample(const uint8_t *in, uint32_t n, uint32_t U)
{
    uint8_t *out = PSRAM_BUF48;
    uint32_t o = 0;
    uint32_t mul = 6 / U;                                  /* n / U = (n * 6 / U) / 6 */
    div6_table();
    for (uint32_t i = 0; i + 1 < n; i++) {
        int32_t a = in[i], d = (int32_t)in[i + 1] - a;
        uint32_t m = (uint32_t)(d < 0 ? -d : d) * mul;
        uint32_t acc = 0;
        out[o++] = (uint8_t)a;
        for (uint32_t k = 1; k < U; k++) {
            acc += m;
            int32_t v = d < 0 ? a - (int32_t)PSRAM_DIV6[acc] : a + (int32_t)PSRAM_DIV6[acc];
            out[o++] = (uint8_t)v;
        }
    }
    uint8_t last = in[n - 1];
    out[o++] = last;
    while (o & 3)
        out[o++] = last;
    return o;
}

/* 16 -> 8 bit: y is the sample in units of 2^-shift of an 8-bit LSB (shift 8 for a 16-bit sample, 8 + INTERP_SHIFT
   for an interpolator output).  Round to nearest; with DSP_SHAPE the rounding error is fed back into the next sample
   (first-order noise shaping, the error zero at DC and rising 6 dB per octave); with DSP_DITHER a triangular
   +- 1 LSB dither is added first (a 32-bit xorshift). */
static uint32_t dsp_flags;
static int32_t  q_err;
static uint32_t q_rng = 0x2545F491u;

static inline uint32_t quant8(int32_t y, uint32_t shift)
{
    int32_t v = y + q_err;
    if (dsp_flags & DSP_DITHER) {
        uint32_t r = q_rng;
        r ^= r << 13; r ^= r >> 17; r ^= r << 5;
        q_rng = r;
        uint32_t mask = (1u << shift) - 1;
        v += (int32_t)((r & mask) + ((r >> 16) & mask)) - (int32_t)(1u << shift);
    }
    int32_t q = (v + (int32_t)(1u << (shift - 1))) >> shift;
    if (q < 0) q = 0;
    else if (q > 255) q = 255;
    if (dsp_flags & DSP_SHAPE) {
        int32_t e = y + q_err - (q << shift);
        int32_t lim = (int32_t)(1u << shift);
        q_err = e > lim ? lim : e < -lim ? -lim : e;
    }
    return (uint32_t)q;
}

/* the 16-bit buffer's pads and its 8-bit copy for native-rate playback: the 16 -> 8 bit requantisation of
   quant8 (rounded, or noise-shaped / dithered per the dsp word) */
static void samples_to_8bit(uint32_t n)
{
    uint16_t *s = PSRAM_BUF16 + PSRAM_PAD;
    uint16_t *base = PSRAM_BUF16;
    for (uint32_t i = 0; i < PSRAM_PAD; i++) {
        base[i] = s[0];
        s[n + i] = s[n - 1];
    }
    q_err = 0;
    for (uint32_t i = 0; i < n; i++)
        PSRAM_BUF[i] = (uint8_t)quant8((int32_t)s[i], 8);
}

/* the up-sampler of the dsp word: polyphase windowed sinc (INTERP_TAPS taps, interp.h) on the 16-bit samples,
   rounded / shaped / dithered to 8 bits by quant8; returns the output length (a multiple of 4) */
static uint32_t upsample_sinc(uint32_t n, uint32_t U)
{
    const uint16_t *s = PSRAM_BUF16 + PSRAM_PAD;
    uint8_t *out = PSRAM_BUF48;
    uint32_t o = 0;
    uint16_t win[INTERP_TAPS];                              /* the taps' window in RAM: one PSRAM read per input sample */
    q_err = 0;
    const uint16_t *s0 = PSRAM_BUF16 + PSRAM_PAD - (INTERP_TAPS - 1);
    for (uint32_t j = 0; j < INTERP_TAPS - 1; j++)
        win[j + 1] = s0[j];
    for (uint32_t i = 0; i < n; i++) {
        for (uint32_t j = 0; j < INTERP_TAPS - 1; j++)
            win[j] = win[j + 1];
        win[INTERP_TAPS - 1] = s[i];
        for (uint32_t k = 0; k < U; k++)
            out[o++] = (uint8_t)quant8(U == 6 ? interp6(win, k) : interp3(win, k), 8 + INTERP_SHIFT);
    }
    uint8_t last = out[o - 1];
    while (o & 3)
        out[o++] = last;
    return o;
}

/* wait until the FIFO has played out (plus a little) */
static void dac_drain(uint32_t period_clocks)
{
    delay_cycles(20 * period_clocks / RDCYCLE_PER_CLK);
}

/* ------------------------------------------------------------------ */

struct ctrl_block {
    uint32_t magic, mode, clip, tone_secs, rate;            /* rate: 8000 (default, the samples as they are) or 48000 */
    uint32_t dsp;                                           /* DSP_SINC | DSP_SHAPE | DSP_DITHER for the 48 kS/s up-sampling */
};

struct clip_header {
    uint32_t magic, rate, samples, hash;
};

static const uint32_t tone_hz[3]     = { 1000, 440, 100 };
static const uint32_t tone_inc8k[3]  = { 536870912u, 236223201u, 53687091u };   /* f * 2^32 / 8000 */
static const uint32_t tone_inc48k[3] = { 89478485u, 39370533u, 8947849u };      /* f * 2^32 / 48000 */
static const char    *tone_tag[2][3] = { { "CAPTURE tone1000", "CAPTURE tone440", "CAPTURE tone100" },
                                         { "CAPTURE tone1000_48k", "CAPTURE tone440_48k", "CAPTURE tone100_48k" } };

static void play_tones(uint32_t secs, uint32_t fs)
{
    const uint32_t period = CLK_HZ / fs;
    const int hi = fs == RATE_HI;
    uint8_t pre[16];
    for (int t = 0; t < 3; t++) {
        for (int i = 0; i < 16; i++)
            pre[i] = DAC_IDLE;
        status(tone_tag[hi][t]);                            /* the UART lines before the DAC starts: a 115 kbaud line
                                                               takes 3 ms, the 16-byte FIFO 333 us at 48 kS/s */
        status_dec("TONE Hz ", tone_hz[t]);
        status_dec("TONE rate ", fs);
        dac_start(period, pre, 16, hi);
        dac_play_const(DAC_IDLE, 64);
        uint32_t inc = hi ? tone_inc48k[t] : tone_inc8k[t];
        dac_play_tone(inc, fs / 4);
        if (diag)
            dac_dump("running");                            /* 600 us of UART: empties the FIFO at 48 kS/s, diagnostics only */
        dac_min_fill = 16; dac_passes = 0;
        uint32_t c0 = read_cycle();
        dac_play_tone(inc, secs * fs);
        uint32_t cyc = read_cycle() - c0;
        dac_play_const(DAC_IDLE, 64);
        dac_drain(period);
        dac_stop();
        dputs("tone done: irqs "); dput_dec(dac_irqs); dputs(" underruns "); dput_dec(dac_underruns);
        dputs(" min FIFO fill "); dput_dec(dac_min_fill);
        dputs(" wall instructions per sample "); dput_dec(udiv(cyc, secs * fs, 0));
        dputs(" loop passes per sample "); dput_dec(udiv(dac_passes * 10, secs * fs, 0)); dputs("/10"); dnl();
        delay_cycles(CLK_HZ / 4 / RDCYCLE_PER_CLK);          /* a quarter second between tones */
    }
}

static bool decode_clip(uint32_t addr, struct clip_header *h, struct decode_result *r)
{
    const struct clip_header *ch = (const struct clip_header *)addr;
    *h = *ch;
    dputs("clip at 0x"); dput_hex(addr, 6); dputs(": magic "); dput_hex(h->magic, 8);
    dputs(" rate "); dput_dec(h->rate); dputs(" samples "); dput_dec(h->samples); dnl();
    if (h->magic != CLIP_MAGIC || h->samples == 0 || h->samples > PSRAM_BUF_MAX || h->rate < 4000 || h->rate > 48000) {
        status("ERROR bad clip header");
        return false;
    }
    status("DECODE start (chroma_adpcm, nibbles from flash, samples into PSRAM A)");
    adpcm_decode((const uint8_t *)(addr + sizeof *ch), h->samples, PSRAM_BUF16 + PSRAM_PAD, r);
    samples_to_8bit(h->samples);
    dputs("  chroma load errors "); dput_dec(r->errors); dnl();
    dputs("  first samples ");
    for (int i = 0; i < 4; i++) {
        if (r->first[i] < 0) { debug_uart_putc('-'); dput_dec((uint32_t)-r->first[i]); }
        else dput_dec((uint32_t)r->first[i]);
        debug_uart_putc(' ');
    }
    dnl();
    dputs("  index after "); dput_dec(r->index); dnl();
    dputs("  hash "); dput_hex(r->hash, 8); dputs(" expected "); dput_hex(h->hash, 8); dnl();
    /* rdcycle ticks are instruction cycles (8 clocks each): per sample, the mean */
    uint32_t rem, per = udiv(r->cycles, h->samples, &rem);
    status_dec("DECODE instructions per sample (mean) ", per);
    status_dec("DECODE clocks per sample (mean) ", per * RDCYCLE_PER_CLK);
    dputs("  total rdcycle "); dput_dec(r->cycles); dputs(" remainder "); dput_dec(rem);
    dputs(" worst 1024-sample block (rdcycle) "); dput_dec(r->max_cycles); dnl();
    status_dec("DECODE sample period in clocks ", CLK_HZ / h->rate);
    if (r->hash == h->hash && r->errors == 0) {
        status("DECODE PASS: bit-exact to the model");
        return true;
    }
    status("DECODE FAIL: hash mismatch");
    return false;
}

static void play_clip_forever(const struct clip_header *h, const char *tag, uint32_t rate)
{
    const uint8_t *buf = PSRAM_BUF;
    uint32_t n = h->samples & ~3u, fs = h->rate;
    /* up-sample to 48 kS/s when asked and the clip is slower than 32 kS/s; otherwise the clip plays at its own rate */
    int hi = rate == RATE_HI && h->rate < 32000 && RATE_HI % h->rate == 0 && h->samples * (RATE_HI / h->rate) <= PSRAM_BUF48_MAX;
    if (hi) {
        uint32_t U = RATE_HI / h->rate;
        uint32_t c0 = read_cycle();
        n = (dsp_flags & DSP_SINC) ? upsample_sinc(h->samples, U) : upsample(PSRAM_BUF, h->samples, U);
        dputs("  up-sampled x"); dput_dec(U); dputs((dsp_flags & DSP_SINC) ? " (windowed sinc, 16 taps" : " (linear on 8-bit");
        dputs((dsp_flags & DSP_SHAPE) ? ", noise-shaped" : ", rounded"); dputs((dsp_flags & DSP_DITHER) ? ", dithered)" : ")");
        dputs(" to "); dput_dec(n); dputs(" samples at 48 kS/s in ");
        dput_dec(udiv(read_cycle() - c0, RDCYCLE_HZ_K, 0)); dputs(" ms"); dnl();
        buf = PSRAM_BUF48;
        fs = RATE_HI;
    }
    uint32_t period = CLK_HZ / fs;
    uint32_t loops = 0;
    for (;;) {
        status(tag);
        status_dec("PLAY loop ", ++loops);
        status_dec("PLAY rate ", fs);
        dac_start(period, buf, 16, hi);
        dac_pushed = 16;
        dac_play_buffer(buf, fs / 4, 16);
        if (loops == 1 && diag)
            dac_dump("running");
        dac_min_fill = 16; dac_passes = 0;
        uint32_t c0 = read_cycle();
        dac_play_buffer(buf, n, fs / 4);
        uint32_t cyc = read_cycle() - c0;
        dac_play_const(DAC_IDLE, fs / 2);                   /* half a second of silence */
        dac_drain(period);
        dac_stop();
        dputs("  played "); dput_dec(dac_pushed); dputs(" samples, irqs "); dput_dec(dac_irqs);
        dputs(" underruns "); dput_dec(dac_underruns); dputs(" min FIFO fill "); dput_dec(dac_min_fill);
        dputs(" wall instructions per sample "); dput_dec(udiv(cyc, n - fs / 4, 0));
        dputs(" loop passes per sample "); dput_dec(udiv(dac_passes * 10, n - fs / 4, 0)); dputs("/10"); dnl();
        if (dac_underruns)
            status_dec("UNDERRUNS ", dac_underruns);
    }
}

int main(void)
{
    struct ctrl_block cb = *(const struct ctrl_block *)CTRL_BLOCK;
    if (cb.magic != CTRL_MAGIC) {
        cb.mode = 0;
        cb.clip = DEFAULT_CLIP;
        cb.tone_secs = 4;
        cb.dsp = DSP_SINC;
    }
    dsp_flags = cb.dsp & 7;
    if (cb.tone_secs == 0 || cb.tone_secs > 60)
        cb.tone_secs = 4;
    if (cb.rate != RATE_HI)
        cb.rate = 8000;

    status("adpcm_play: IMA ADPCM decoder + sigma-delta PDM DAC chromas, PDM on uo_out[7]");
    dputs("ctrl block: mode "); dput_dec(cb.mode); dputs(" clip 0x"); dput_hex(cb.clip, 6);
    dputs(" tone secs "); dput_dec(cb.tone_secs); dputs(" rate "); dput_dec(cb.rate); dputs(" dsp "); dput_dec(dsp_flags); dnl();

    if (cb.mode == 4) {                                     /* diagnostic: the PDM on uo_out[2] and uo_out[7] */
        diag = 1;
        pinmux_word = PINMUX_PDM_BOTH;
        claim_mask  = (1u << 2) | (1u << PDM_PIN);
        play_tones(cb.tone_secs, cb.rate);
    }
    if (cb.mode == 0 || cb.mode == 2)
        play_tones(cb.tone_secs, cb.rate);

    if (cb.mode == 1 || cb.mode == 2 || cb.mode == 3) {
        struct clip_header h;
        struct decode_result r;
        bool ok = decode_clip(cb.clip, &h, &r);
        if (!ok && h.magic != CLIP_MAGIC) {
            status("IDLE END");
            for (;;) ;
        }
        if (cb.mode == 3) {
            status("DECODE ONLY END");
            for (;;) ;
        }
        dputs("  requantised 16 -> 8 bit: "); dputs((dsp_flags & DSP_SHAPE) ? "noise-shaped" : "rounded");
        dputs((dsp_flags & DSP_DITHER) ? ", dithered" : ""); dnl();
        if (h.rate >= 32000 || cb.rate != RATE_HI) {
            status_dec("PLAYING SpaceLove2 in a loop: IMA ADPCM decoded by chroma_adpcm and played at its own rate by chroma_sddac2 (PDM on uo_out[7]), S/s ", h.rate);
        } else if (cb.clip == DEFAULT_CLIP)
            status(cb.rate != RATE_HI ? "PLAYING SpaceLove2 in a loop (decoded by chroma_adpcm, 8 kS/s, chroma_sddac2 PDM on uo_out[7])"
                 : !(dsp_flags & DSP_SINC) ? "PLAYING SpaceLove2 in a loop (decoded by chroma_adpcm, linear x6 to 48 kS/s, chroma_sddac2 PDM on uo_out[7])"
                 : (dsp_flags & DSP_SHAPE) ? "PLAYING SpaceLove2 in a loop (decoded by chroma_adpcm, 16-bit sinc x6 to 48 kS/s, noise-shaped to 8 bits, chroma_sddac2 PDM on uo_out[7])"
                 : "PLAYING SpaceLove2 in a loop (decoded by chroma_adpcm, 16-bit sinc x6 to 48 kS/s, rounded to 8 bits, chroma_sddac2 PDM on uo_out[7])"
                                      );
        else
            status_dec("PLAYING the clip in a loop (chroma_adpcm, 16-bit sinc to 48 kS/s, chroma_sddac2 PDM on uo_out[7]), clip S/s ", h.rate);
        play_clip_forever(&h, (h.rate >= 32000 || cb.rate != RATE_HI) ? "CAPTURE clip" : "CAPTURE clip_48k", cb.rate);
    }

    status("TONES END");
    for (;;) ;
    return 0;
}
