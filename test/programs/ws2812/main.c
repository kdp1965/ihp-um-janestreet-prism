/*
 * ws2812: the WS2812 ("NeoPixel") chroma on the board, running the prism-tui
 * "flashy" animation (leddemo.c) on a 7-LED Adafruit NeoPixel Jewel.
 *
 * The chroma runs unfractured in shard 0 with the data line on uo_out[1].
 * One LED is one 24-bit GRB word: the host writes it to PRELOAD and toggles
 * host bit 0 (the TOGGLE register, which also clears the interrupt); the
 * chroma, back in IDLE, sees the toggle against its latched copy, loads
 * count1 from PRELOAD, raises the interrupt (meaning "PRELOAD is free") and
 * shifts the 24 bits out MSB first.  Pulse timing from count2 counting
 * clocks: COMM = the short pulse (26 clocks = 0.43 us), COMPARE = the long
 * one (51 clocks = 0.85 us); a bit is 1.28 us.  The 7 words of a frame go
 * out back to back (about 215 us); the pause between frames (>= 15 ms here)
 * is the LEDs' reset latch.
 *
 * The patterns are leddemo.c's unchanged except that set_color packs the
 * word in the WS2812's GRB order (leddemo's packing put red first) and the
 * ms delays come from rdcycle.  Progress is printed on the debug UART.
 */
#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"

extern const uint32_t chroma_ws2812[];
extern const uint32_t chroma_ws2812_ctrlReg;
extern const uint32_t chroma_ws2812_pinmuxReg;

#define SH0(r)                  (PRISM_SHARD_BASE(0) + (r))
#define CLK_HZ                  60000000u
#define RDCYCLE_PER_MS          (CLK_HZ / 8u / 1000u)      /* 7500: rdcycle counts once per 8-clock instruction cycle */
#define T_SHORT_CLOCKS          26u                         /* 0.43 us: T0H and T1L */
#define T_LONG_CLOCKS           51u                         /* 0.85 us: T1H and T0L */
#define DATA_PIN                1u                          /* uo_out[1] */
#define LED_COUNT               7
#define BRIGHTNESS_FULL         256                         /* 8.8 fixed point */
#define IRQ_TIMEOUT_CYCLES      (RDCYCLE_PER_MS)            /* 1 ms: a 24-bit word takes 31 us */

static uint16_t gBrightness = 64;                           /* 25 % */
static uint32_t led_regs[LED_COUNT];
static uint32_t frames, irq_timeouts, irq_wait_max;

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
        buf[n++] = '0' + v % 10;
        v /= 10;
    } while (v);
    while (n)
        debug_uart_putc(buf[--n]);
}

static void dput_hex6(uint32_t v)
{
    for (int i = 20; i >= 0; i -= 4)
        debug_uart_putc("0123456789abcdef"[(v >> i) & 0xf]);
}

static void delay_ms(uint32_t ms)
{
    delay_cycles(ms * RDCYCLE_PER_MS);
}

/* Wait for the chroma to take PRELOAD (its interrupt); count the time */
static void wait_irq(void)
{
    uint32_t start = read_cycle();
    for (;;) {
        if (prism_read(PRISM_REG_CTRL) & (1u << 31)) {
            uint32_t t = read_cycle() - start;
            if (t > irq_wait_max) irq_wait_max = t;
            return;
        }
        if ((uint32_t)(read_cycle() - start) > IRQ_TIMEOUT_CYCLES) {
            irq_timeouts++;
            return;
        }
    }
}

static void flush_leds(int time_ms)
{
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);              /* the last word's "taken" interrupt */
    prism_write(SH0(PRISM_SH_PRELOAD), led_regs[0]);
    prism_write_byte(SH0(PRISM_SH_TOGGLE), 0);
    for (int i = 1; i < LED_COUNT; i++) {
        wait_irq();                                         /* PRELOAD free again */
        prism_write(SH0(PRISM_SH_PRELOAD), led_regs[i]);
        prism_write_byte(SH0(PRISM_SH_TOGGLE), 0);          /* toggles host bit 0 and clears the IRQ */
    }
    frames++;
    delay_ms(time_ms);
}

/* HSV (h 0-359, s and v 0-255) to 8-bit RGB */
static void hsv2rgb(uint16_t h, uint8_t s, uint8_t v, uint8_t *out_r, uint8_t *out_g, uint8_t *out_b)
{
    uint8_t r, g, b;
    if (s == 0) {
        r = g = b = v;
    } else {
        h %= 360;
        uint32_t i = h / 60;
        uint32_t f = ((h % 60) * 255) / 60;
        uint8_t p = (v * (255 - s)) / 255;
        uint8_t q = (v * (255 - (s * f) / 255)) / 255;
        uint8_t t = (v * (255 - (s * (255 - f)) / 255)) / 255;
        switch (i) {
            case 0: r = v; g = t; b = p; break;
            case 1: r = q; g = v; b = p; break;
            case 2: r = p; g = v; b = t; break;
            case 3: r = p; g = q; b = v; break;
            case 4: r = t; g = p; b = v; break;
            default: r = v; g = p; b = q; break;
        }
    }
    *out_r = r; *out_g = g; *out_b = b;
}

/* LED colour scaled by gBrightness, packed GRB (green is the first byte on the wire) */
static inline void set_color(int idx, uint8_t r, uint8_t g, uint8_t b)
{
    uint32_t rb = (uint32_t)((r * gBrightness) >> 8);
    uint32_t gb = (uint32_t)((g * gBrightness) >> 8);
    uint32_t bb = (uint32_t)((b * gBrightness) >> 8);
    led_regs[idx] = (gb << 16) | (rb << 8) | bb;
}

static void all_off(void)
{
    for (int l = 0; l < LED_COUNT; l++)
        set_color(l, 0, 0, 0);
}

static const uint8_t palette[][3] = {
    {255,   0,   0},  /* red */
    {255, 128,   0},  /* yellow */
    {  0,   0, 255},  /* blue */
    {  0, 255,   0},  /* green */
    {255,   0, 128},  /* purple */
    {  0,   0,   0},  /* black */
};

/* Pattern 1: colour-wipe fade through R -> G -> B */
static void pattern_wipe(void)
{
    static const uint8_t colors[][3] = { {255, 0, 0}, {0, 255, 0}, {0, 0, 255} };
    for (int stage = 0; stage < 3; stage++) {
        const uint8_t *c1 = colors[stage];
        const uint8_t *c2 = colors[(stage + 1) % 3];
        for (int t = 0; t <= 100; t++) {
            uint8_t r = ((100 - t) * c1[0] + t * c2[0]) / 100;
            uint8_t g = ((100 - t) * c1[1] + t * c2[1]) / 100;
            uint8_t b = ((100 - t) * c1[2] + t * c2[2]) / 100;
            for (int i = 0; i < LED_COUNT; i++)
                set_color(i, r, g, b);
            flush_leds(20);
        }
    }
}

/* Pattern 2: walking rainbow */
static void pattern_rainbow(void)
{
    for (int cycle = 0; cycle < 360; cycle += 2) {
        for (int i = 0; i < LED_COUNT; i++) {
            uint16_t hue = (cycle + (360 * i) / LED_COUNT) % 360;
            uint8_t r, g, b;
            hsv2rgb(hue, 255, 128, &r, &g, &b);
            set_color(i, r, g, b);
        }
        flush_leds(30);
    }
}

/* Pattern 3: fade between two colours */
static void pattern_fade_two(const uint8_t c1[3], const uint8_t c2[3])
{
    for (int t = 0; t <= 200; t++) {
        uint8_t r = ((200 - t) * c1[0] + t * c2[0]) / 200;
        uint8_t g = ((200 - t) * c1[1] + t * c2[1]) / 200;
        uint8_t b = ((200 - t) * c1[2] + t * c2[2]) / 200;
        for (int i = 0; i < LED_COUNT; i++)
            set_color(i, r, g, b);
        flush_leds(15);
    }
}

/* Pattern 4: circle the moon (the six outer LEDs, a fading tail) */
static void pattern_circle(int direction)
{
    for (int color = 0; color < 5; color++) {
        all_off();
        for (int x = 0; x < 3; x++) {
            for (int i = 1; i < LED_COUNT; i++) {
                int led = direction ? LED_COUNT - i : i;
                int led_prev = direction ? led + 1 : led - 1;
                if (led_prev < 1) led_prev = 6;
                if (led_prev > 6) led_prev = 1;
                int led_prev2 = direction ? led_prev + 1 : led_prev - 1;
                if (led_prev2 < 1) led_prev2 = 6;
                if (led_prev2 > 6) led_prev2 = 1;
                set_color(led, palette[color][0], palette[color][1], palette[color][2]);
                flush_leds(80);
                set_color(led, palette[color][0] / 3, palette[color][1] / 3, palette[color][2] / 3);
                set_color(led_prev, palette[color][0] / 6, palette[color][1] / 6, palette[color][2] / 6);
                set_color(led_prev2, 0, 0, 0);
            }
        }
    }
}

/* Pattern 5: star crossed */
static void pattern_star_crossed(void)
{
    all_off();
    int led = 0;
    for (int color = 0; color < 5; color++) {
        for (int i = 0; i < LED_COUNT + 2; i++) {
            set_color(led % 6 + 1, 0, 0, 0);
            led += 3;
            set_color(led % 6 + 1, palette[color][0], palette[color][1], palette[color][2]);
            flush_leds(100);
            set_color(led % 6 + 1, 0, 0, 0);
            led -= 2;
            set_color(led % 6 + 1, palette[color][0], palette[color][1], palette[color][2]);
            flush_leds(100);
        }
    }
}

/* Pattern 6: zip (fill the ring, then flash the centre at full brightness) */
static void pattern_zip(void)
{
    all_off();
    uint16_t save = gBrightness;
    for (int color = 0; color < 6; color++) {
        for (int i = 1; i < LED_COUNT; i++) {
            set_color(i, palette[color][0], palette[color][1], palette[color][2]);
            flush_leds(120);
        }
        gBrightness = BRIGHTNESS_FULL;
        set_color(1, palette[color][0], palette[color][1], palette[color][2]);
        flush_leds(40);
        gBrightness = save;
    }
}

static void status(const char *what)
{
    dputs(what); dputs(": frames="); dput_dec(frames);
    dputs(" irq_timeouts="); dput_dec(irq_timeouts);
    dputs(" irq_wait_max="); dput_dec(irq_wait_max * 8u / (CLK_HZ / 1000000u)); dputs(" us");
    dputs(" si="); dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)));
    dputs("\n");
}

int main(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    uint32_t errors = prism_load_chroma(chroma_ws2812, PRISM_STATES);
    prism_write(SH0(PRISM_SH_CFG1), 0);
    prism_write(SH0(PRISM_SH_CFG2), 0);
    prism_write(SH0(PRISM_SH_CFG3), 0);
    prism_write(SH0(PRISM_SH_PRELOAD2), 0);
    prism_write(SH0(PRISM_SH_PINMUX), chroma_ws2812_pinmuxReg);    /* uo_out[1] = pin_out[0] */
    prism_write_byte(SH0(PRISM_SH_HOST), 0);
    prism_write(SH0(PRISM_SH_COUNTS), 0);
    prism_write_byte(SH0(PRISM_SH_COMPARE), T_LONG_CLOCKS);
    prism_write_byte(SH0(PRISM_SH_COMM), T_SHORT_CLOCKS);
    prism_write(SH0(PRISM_SH_PRELOAD), 0);
    prism_write(SH0(PRISM_SH_CFG0), chroma_ws2812_ctrlReg);        /* 0x2500: 24-bit shift, LATCH2 */
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_claim_pins(1u << DATA_PIN);

    dputs("WS2812 START: chroma_ws2812 in shard 0, data = uo_out[1], load errors ");
    dput_dec(errors); dputs(", short "); dput_dec(T_SHORT_CLOCKS); dputs(" long "); dput_dec(T_LONG_CLOCKS);
    dputs(" clocks, brightness "); dput_dec(gBrightness); dputs("/256, first words:");
    all_off();
    set_color(1, 255, 0, 0);
    for (int i = 0; i < LED_COUNT; i++) { debug_uart_putc(' '); dput_hex6(led_regs[i]); }
    dputs("\n");

    static const uint8_t magenta[3] = {255, 0, 255};
    static const uint8_t cyan[3]    = {0, 255, 255};
    for (;;) {
        pattern_zip();          status("zip");
        pattern_star_crossed(); status("star_crossed");
        pattern_wipe();         status("wipe");
        pattern_circle(1);      status("circle cw");
        pattern_rainbow();      status("rainbow");
        pattern_fade_two(magenta, cyan); status("fade magenta-cyan");
        pattern_circle(0);      status("circle ccw");
    }
    return 0;
}
