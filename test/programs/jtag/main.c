/*
 * jtag: the JTAG master chroma (chroma_jtag_master, 14 states, unfractured)
 * on the test board's J_JTAG header (ARM 10-pin order: TCK uo_out[1], TMS
 * uo_out[2], TDI uo_out[3], TDO back on the ui_in[2] row) against a Xilinx
 * Zynq XC7Z020 board.
 *
 * The chroma's protocol (its header): one operation is N bits, LIMIT3 =
 * N - 1, the bytes LSB first in FIFO B (shard 1's window, TX mode), host
 * bit 1 = 1 WALK (the bytes are TMS) or 0 SCAN (the bytes are TDI, TMS 1 on
 * the last bit unless COMPARE != 0), host bit 0 toggled to start; the TDO
 * bits come back in FIFO A, a partial last byte at the top, the interrupt
 * at the end.  PRELOAD = half period - 1.
 *
 * Steps, each printed on the debug UART:
 *   1. TAP reset (five TMS ones) and Run-Test/Idle
 *   2. IDCODE: 64 bits of DR with TDI = 1: the device nearest TDO first.
 *      A Zynq in its default cascaded mode has two TAPs, the PL TAP (IR 6,
 *      IDCODE x3727093) and the ARM DAP (IR 4, 4BA00477); the words tell
 *      which is nearer TDO.  All ones past the chain = its length.
 *   3. IR capture: 10 ones scanned into the IRs (both BYPASS); the bits
 *      that come out are the IR capture values (the DAP's 0001, the PL
 *      TAP's xx01) in chain order
 *   4. BYPASS: a 16-bit pattern through the chain comes back delayed by one
 *      bit per device
 *   5. The DAP: IR = DPACC (1010) with the PL TAP in BYPASS; write CTRL/STAT
 *      = 0x50000000 (CSYSPWRUPREQ | CDBGPWRUPREQ), read it back through
 *      RDBUFF: the ACK must be OK (010) and bits 31 and 29 (the ACKs) set
 *   6. IDCODE again at TCK = 1, 2, 5, 10 MHz: must match step 2
 *
 * Every scan's raw bits are printed, so a surprise chain is still readable.
 */
#include <stdint.h>
#include <stdbool.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"

extern const uint32_t chroma_jtag_master[];
extern const uint32_t chroma_jtag_master_ctrlReg;
extern const uint32_t chroma_jtag_master_pinmuxReg;

#define SH0(r)                  (PRISM_SHARD_BASE(0) + (r))
#define SH1(r)                  (PRISM_SHARD_BASE(1) + (r))
#define PRISM_SH_LIMIT3         (PRISM_SH_COUNT3 + 1)       /* byte lane 1 of COUNT3 */
#define CLK_HZ                  60000000u
#define RDCYCLE_PER_MS          (CLK_HZ / 8u / 1000u)      /* 7500 */
#define TCK_PINS                ((1u << 1) | (1u << 2) | (1u << 3))
#define MAX_BYTES               32   /* FIFO A is 16 bytes: ops over 128 bits need the SRAM FIFO */

#define MODE_WALK               2u
#define MODE_SCAN               0u

static uint32_t half = 30;                                  /* TCK half period in clocks: 1 MHz */
static uint32_t mode_now = MODE_SCAN;
static uint32_t errors, timeouts;

static void dputs(const char *s) { while (*s) debug_uart_putc(*s++); }
static void dput_dec(uint32_t v)
{
    char buf[11]; int n = 0;
    do { buf[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) debug_uart_putc(buf[--n]);
}
static void dput_hex(uint32_t v, int digits)
{
    for (int i = (digits - 1) * 4; i >= 0; i -= 4)
        debug_uart_putc("0123456789abcdef"[(v >> i) & 0xf]);
}
static void dput_bytes(const uint8_t *b, int n)             /* MSB (last byte) first */
{
    for (int i = n - 1; i >= 0; i--) dput_hex(b[i], 2);
}
static void check(bool ok, const char *what)
{
    dputs(ok ? "  PASS " : "  FAIL "); dputs(what); dputs("\n");
    if (!ok) errors++;
}

/* One operation: nbits of tx (LSB first) out, the TDO bits into rx (right-aligned) */
static void op(const uint8_t *tx, uint8_t *rx, uint32_t nbits, uint32_t mode, bool stay)
{
    uint32_t nbytes = (nbits + 7) / 8;
    if (mode != mode_now) {
        uint32_t host = prism_read_byte(SH0(PRISM_SH_HOST));
        prism_write_byte(SH0(PRISM_SH_HOST), (host & 1) | mode);
        mode_now = mode;
    }
    prism_write_byte(SH0(PRISM_SH_LIMIT3), nbits - 1);
    prism_write_byte(SH0(PRISM_SH_COMPARE), stay ? 1 : 0);
    for (uint32_t k = 0; k < nbytes; k++)
        prism_write_byte(SH1(PRISM_SH_FIFO), tx[k]);
    prism_write_byte(SH0(PRISM_SH_TOGGLE), 0);
    uint32_t start = read_cycle();
    while (!(prism_read(PRISM_REG_CTRL) & (1u << 31))) {
        if ((uint32_t)(read_cycle() - start) > 20 * RDCYCLE_PER_MS) {
            timeouts++;
            dputs("  TIMEOUT: no interrupt, si="); dput_dec(PRISM_DBGS_CURR_SI(prism_read(PRISM_REG_DBG_STATUS)));
            dputs(" count3="); dput_dec(prism_read_byte(SH0(PRISM_SH_COUNT3))); dputs("\n");
            break;
        }
    }
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    uint32_t count = (prism_read(SH0(PRISM_SH_FIFO_STATUS)) >> 8) & 0x3FFF;
    if (count != nbytes) {
        dputs("  FIFO A holds "); dput_dec(count); dputs(" bytes, "); dput_dec(nbytes); dputs(" expected\n");
        errors++;
    }
    for (uint32_t k = 0; k < nbytes; k++) {
        uint8_t b = count ? prism_read_byte(SH0(PRISM_SH_FIFO)) : 0;
        if (count) count--;
        if (k == nbytes - 1 && (nbits & 7))
            b >>= 8 - (nbits & 7);
        rx[k] = b;
    }
    while (count--) (void)prism_read_byte(SH0(PRISM_SH_FIFO));
}

static void walk(uint32_t tms, uint32_t nbits)
{
    uint8_t tx[4] = { tms & 0xff, (tms >> 8) & 0xff, 0, 0 }, rx[4];
    op(tx, rx, nbits, MODE_WALK, false);
}
static void tap_reset(void)  { walk(0x1f, 6); }             /* five ones, then Run-Test/Idle */
static void shift_dr(void)   { walk(0x1, 3); }              /* Select-DR, Capture, Shift */
static void shift_ir(void)   { walk(0x3, 4); }              /* Select-DR, Select-IR, Capture, Shift */
static void to_idle(void)    { walk(0x1, 2); }              /* Update, Run-Test/Idle */

/* Scan nbits: value in tx (LSB first), the bits out in rx; exits to Exit1 */
static void scan(const uint8_t *tx, uint8_t *rx, uint32_t nbits) { op(tx, rx, nbits, MODE_SCAN, false); }

static uint32_t word(const uint8_t *b, int k) { return b[4*k] | (b[4*k+1] << 8) | (b[4*k+2] << 16) | ((uint32_t)b[4*k+3] << 24); }

static void setup(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    uint32_t load_errors = prism_load_chroma(chroma_jtag_master, PRISM_STATES);
    prism_write(SH0(PRISM_SH_CFG1), 8);                     /* in_prev0 <- host_in[0] */
    prism_write(SH0(PRISM_SH_CFG2), 0);
    prism_write(SH0(PRISM_SH_CFG3), 0);
    prism_write(SH0(PRISM_SH_PRELOAD2), 0);
    prism_write(SH0(PRISM_SH_PINMUX), chroma_jtag_master_pinmuxReg);   /* uo1 TCK, uo2 TMS, uo3 TDI */
    prism_write(SH1(PRISM_SH_CFG0), PRISM_CFG_FIFO_DIR_TX); /* FIFO B: the bytes to shift out */
    prism_write(SH0(PRISM_SH_FIFO_STATUS), 0);              /* flush A */
    prism_write(SH1(PRISM_SH_FIFO_STATUS), 0);              /* flush B */
    prism_write_byte(SH0(PRISM_SH_HOST), 0);
    mode_now = MODE_SCAN;
    prism_write(SH0(PRISM_SH_COUNTS), 0);
    prism_write(SH0(PRISM_SH_PRELOAD), half - 1);
    prism_write(SH0(PRISM_SH_CFG0), chroma_jtag_master_ctrlReg);
    prism_write(PRISM_REG_CTRL, PRISM_CTRL_ENABLE);
    prism_write_byte(PRISM_REG_INT_CLR, 0x80);
    prism_claim_pins(TCK_PINS);
    dputs("JTAG START: chroma_jtag_master in shard 0, TCK uo1 TMS uo2 TDI uo3 TDO ui2, load errors ");
    dput_dec(load_errors); dputs(", TCK "); dput_dec(CLK_HZ / (2 * half) / 1000); dputs(" kHz, cfg0 ");
    dput_hex(chroma_jtag_master_ctrlReg, 8); dputs(" pinmux "); dput_hex(chroma_jtag_master_pinmuxReg, 6); dputs("\n");
}


/* Count ones on ui_in[2] (raw, PRISM IN_DATA bit 2) over n reads */
static uint32_t ui2_ones(uint32_t n)
{
    uint32_t ones = 0;
    for (uint32_t i = 0; i < n; i++)
        ones += (prism_read(PRISM_REG_IN_DATA) >> 2) & 1;
    return ones;
}

static void step_probe(void)
{
    uint8_t zeros[1] = { 0 }, rx[1];
    dputs("0. TDO level probe (ones in 1000 reads of ui_in[2]): ");
    tap_reset();                                            /* Test-Logic-Reset then Run-Test/Idle: TDO high-Z */
    dputs("idle "); dput_dec(ui2_ones(1000));
    walk(0x1, 3);                                           /* Select-DR, Capture-DR, Shift-DR: TDO = IDCODE bit 0 = 1 */
    dputs(", Shift-DR "); dput_dec(ui2_ones(1000));
    /* Hold Shift-DR while TDO reads 0 (TCK and TMS low, TDO should be a steady 1): a meter on J_JTAG
       pin 6 (TDO), pin 2 (TMS), pin 4 (TCK) and pin 1 (VTref) tells where the chain breaks */
    for (uint32_t sec = 0; ui2_ones(1000) == 0 && sec < 2; sec++) {
        if (sec == 0) dputs("\n  holding Shift-DR (TCK low, TMS low, TDO should be 1) ");
        delay_cycles(1000 * RDCYCLE_PER_MS);
        debug_uart_putc('.');
    }
    dputs("\n  Shift-DR now "); dput_dec(ui2_ones(1000));
    op(zeros, rx, 1, MODE_SCAN, true);                      /* one more bit, staying: TDO = IDCODE bit 1 (0 for Xilinx / ARM) */
    dputs(", after 1 bit "); dput_dec(ui2_ones(1000));
    op(zeros, rx, 3, MODE_SCAN, true);                      /* bits 1..3 out: TDO = IDCODE bit 4 (1 for x3727093 and 4ba00477) */
    dputs(", after 4 bits "); dput_dec(ui2_ones(1000));
    walk(0x3, 2);                                           /* Exit1, Update */
    walk(0x1f, 6);
    dputs(", ui_in all: "); dput_hex(prism_read(PRISM_REG_IN_DATA) & 0x7f, 2); dputs("\n");
}


/* Chain discovery: in a shift state, 80 ones then 80 zeros (staying); the delay of the 1 -> 0 edge on
   TDO is the chain's register length.  IR, then DR with the IRs as reset (IDCODE), then DR with the
   IRs all ones (BYPASS). */
static int edge_delay(uint8_t *rx1, uint8_t *rx0)
{
    /* rx1: TDO during the ones, rx0: during the zeros.  First zero bit position in the concatenation */
    for (int b = 0; b < 160; b++) {
        uint8_t *src = b < 80 ? rx1 : rx0; int i = b < 80 ? b : b - 80;
        if (b >= 80 && !((src[i >> 3] >> (i & 7)) & 1)) return b - 80;    /* the first zero after the ones */
        if (b >= 72 && b < 80 && !((src[i >> 3] >> (i & 7)) & 1)) return -1;   /* no ones came through at all */
    }
    return -1;
}
static void step_discover(void)
{
    uint8_t ones[10], zeros[10], rx1[10], rx0[10];
    for (int k = 0; k < 10; k++) { ones[k] = 0xff; zeros[k] = 0; }
    dputs("D. chain discovery (80 ones then 80 zeros, the 1->0 edge's delay on TDO)\n");
    tap_reset(); shift_ir();
    op(ones, rx1, 80, MODE_SCAN, true); op(zeros, rx0, 80, MODE_SCAN, true);
    op(zeros, rx1, 8, MODE_SCAN, false); to_idle();                        /* leave with BYPASS loaded */
    dputs("  IR chain length "); { int d = edge_delay(rx1, rx0); if (d < 0) dputs("none (TDO never 1)"); else dput_dec(d); } dputs(" (expected 10 = 6 + 4); chip's first 16 TDO bits: ");
    for (int b = 0; b < 16; b++) debug_uart_putc('0' + ((rx1[b >> 3] >> (b & 7)) & 1));
    dputs("\n");
    shift_dr();
    op(ones, rx1, 80, MODE_SCAN, true); op(zeros, rx0, 80, MODE_SCAN, true);
    op(zeros, rx1, 8, MODE_SCAN, false); to_idle();
    dputs("  DR length with BYPASS "); { int d = edge_delay(rx1, rx0); if (d < 0) dputs("none"); else dput_dec(d); } dputs(" (expected 2)\n");
    tap_reset(); shift_dr();
    op(ones, rx1, 80, MODE_SCAN, true); op(zeros, rx0, 80, MODE_SCAN, true);
    op(zeros, rx1, 8, MODE_SCAN, false); to_idle();
    dputs("  DR length after reset (IDCODE) "); { int d = edge_delay(rx1, rx0); if (d < 0) dputs("none"); else dput_dec(d); } dputs(" (expected 64)\n");
}

/* Chain as found: dev[0] nearest TDO */
static int      ndev;
static uint32_t idcode[2];
static int      irlen[2];
static int      dap;                                        /* index of the ARM DAP, -1 if none */

static void read_idcodes(uint8_t *rx)
{
    uint8_t ones[8] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    tap_reset();
    shift_dr();
    scan(ones, rx, 64);
    to_idle();
}

static void step_idcode(void)
{
    uint8_t rx[8];
    dputs("1. TAP reset, then 64 bits of DR (IDCODEs, nearest TDO first)\n");
    read_idcodes(rx);
    dputs("  raw "); dput_bytes(rx, 8); dputs("\n");
    ndev = 0; dap = -1;
    for (int k = 0; k < 2; k++) {
        uint32_t id = word(rx, k);
        if (id == 0xffffffffu) break;
        idcode[ndev] = id;
        uint32_t mfr = (id >> 1) & 0x7ff, part = (id >> 12) & 0xffff, ver = id >> 28;
        dputs("  device "); dput_dec(k); dputs(": IDCODE "); dput_hex(id, 8);
        dputs(" mfr "); dput_hex(mfr, 3); dputs(" part "); dput_hex(part, 4); dputs(" ver "); dput_dec(ver);
        if (mfr == 0x049) {
            dputs(part == 0x3727 ? " = Xilinx XC7Z020 PL TAP (IR 6)" : " = Xilinx (IR 6 assumed)");
            irlen[ndev] = 6;
        } else if (mfr == 0x23b) {
            dputs(" = ARM DAP (IR 4)");
            irlen[ndev] = 4; dap = ndev;
        } else {
            dputs(" = unknown (IR 4 assumed)");
            irlen[ndev] = 4;
        }
        dputs("\n");
        ndev++;
    }
    if (!ndev) {
        /* nothing decodable: the same scan with TDI = 0, then a pattern, raw, to see whether anything shifts */
        uint8_t z[8] = { 0 }, pat[8] = { 0xa5, 0x3c, 0x0f, 0x96, 0x55, 0xaa, 0x01, 0x80 };
        tap_reset(); shift_dr(); scan(z, rx, 64); to_idle();
        dputs("  raw with TDI = 0: "); dput_bytes(rx, 8); dputs("\n");
        tap_reset(); shift_dr(); scan(pat, rx, 64); to_idle();
        dputs("  raw with pattern 8001aa55960f3ca5: "); dput_bytes(rx, 8); dputs("\n");
        shift_ir(); scan(pat, rx, 16); to_idle();
        dputs("  16 IR bits, pattern 3ca5 in: "); dput_bytes(rx, 2); dputs("\n");
    }
    {   /* 128 bits of a pattern through the DR after a reset: the IDCODE registers (32 bits each) must
           come out first, then the pattern itself, delayed by the chain's DR length */
        uint8_t pat[16], rxl[16];
        for (int k = 0; k < 16; k++) pat[k] = (uint8_t)(0x11 * (k + 1));
        tap_reset(); shift_dr();
        op(pat, rxl, 128, MODE_SCAN, false);
        to_idle();
        dputs("  128 bits, pattern in (last byte first): "); dput_bytes(pat, 16); dputs("\n");
        dputs("  128 bits out                           : "); dput_bytes(rxl, 16); dputs("\n");
        int delay = -1;
        for (int d = 0; d <= 96 && delay < 0; d++) {
            bool ok = true;
            for (int b = d; b < 128 && ok; b++)
                ok = ((rxl[b >> 3] >> (b & 7)) & 1) == ((pat[(b - d) >> 3] >> ((b - d) & 7)) & 1);
            if (ok) delay = d;
        }
        dputs("  pattern appears delayed by "); if (delay < 0) dputs("(not found)"); else dput_dec(delay); dputs(" bits\n");
        tap_reset(); shift_dr(); op(pat, rxl, 128, MODE_SCAN, false); to_idle();
        dputs("  repeat                                 : "); dput_bytes(rxl, 16); dputs("\n");
    }
    check(ndev >= 1 && (idcode[0] & 1), "at least one IDCODE, bit 0 set");
    bool zynq = false;
    for (int k = 0; k < ndev; k++) if ((idcode[k] & 0x0fffffff) == 0x03727093) zynq = true;
    check(zynq, "an XC7Z020 PL TAP in the chain");
    check(dap >= 0, "the ARM DAP in the chain");
    if (ndev == 2) {
        dputs("  order (TDI -> TDO): "); dputs(dap == 1 ? "DAP -> PL TAP" : "PL TAP -> DAP"); dputs("\n");
    }
}


static void step_idcode_instr(void)
{
    if (ndev != 2) return;
    /* IR: PL TAP IDCODE (001001), DAP IDCODE (1110), in chain order; then 64 bits of DR */
    uint32_t ir = 0; int pos = 0;
    for (int k = 0; k < ndev; k++) { ir |= (k == dap ? 0xeu : 0x09u) << pos; pos += irlen[k]; }
    uint8_t tx[2] = { ir & 0xff, (ir >> 8) & 0xff }, rx[2], ones[8], rx8[8];
    for (int k = 0; k < 8; k++) ones[k] = 0xff;
    dputs("1b. explicit IDCODE instructions (IR "); dput_hex(ir, 3); dputs("), then 64 DR bits\n");
    shift_ir(); scan(tx, rx, pos); to_idle();
    dputs("  IR captured "); dput_hex(rx[0] | (rx[1] << 8), 3);
    shift_dr(); scan(ones, rx8, 64); to_idle();
    dputs("  DR raw "); dput_bytes(rx8, 8); dputs(" words "); dput_hex(word(rx8, 0), 8); debug_uart_putc(' '); dput_hex(word(rx8, 1), 8); dputs("\n");
}

static int total_ir(void) { int n = 0; for (int k = 0; k < ndev; k++) n += irlen[k]; return n; }

static void step_ir_capture(void)
{
    if (!ndev) return;
    int n = total_ir();
    uint8_t ones[2] = { 0xff, 0xff }, rx[2];
    dputs("2. IR capture: "); dput_dec(n); dputs(" ones into the IRs (all BYPASS)\n");
    shift_ir();
    scan(ones, rx, n);
    to_idle();
    uint32_t v = rx[0] | (rx[1] << 8);
    dputs("  captured IR bits (nearest TDO in the low bits): ");
    for (int i = n - 1; i >= 0; i--) debug_uart_putc('0' + ((v >> i) & 1));
    dputs("\n");
    /* every TAP captures xxxx01 in its IR */
    int pos = 0; bool ok = true;
    for (int k = 0; k < ndev; k++) { ok = ok && ((v >> pos) & 3) == 1; pos += irlen[k]; }
    check(ok, "every IR capture ends in 01");
}

static void step_bypass(void)
{
    if (!ndev) return;
    uint8_t tx[2] = { 0xa5, 0x3c }, rx[2];
    dputs("3. BYPASS: 0x3ca5 through the chain\n");
    shift_dr();
    scan(tx, rx, 16);
    to_idle();
    uint32_t got = rx[0] | (rx[1] << 8);
    uint32_t want = (0x3ca5u << ndev) & 0xffff;
    dputs("  got "); dput_hex(got, 4); dputs(" expected "); dput_hex(want, 4);
    dputs(" ("); dput_dec(ndev); dputs(" bypass bits)\n");
    check(got == want, "delayed by one bit per device");
}

/* DPACC scan of 35 bits with the other TAP in BYPASS; returns the 35-bit response (ACK in [2:0]) */
static uint64_t dpacc(uint32_t rnw, uint32_t a32, uint32_t data)
{
    uint64_t req = (uint64_t)data << 3 | (a32 & 3) << 1 | (rnw & 1);
    uint64_t txv; uint32_t nbits;
    if (ndev == 1)      { txv = req; nbits = 35; }
    else if (dap == 0)  { txv = req | (1ull << 35); nbits = 36; }          /* DAP nearest TDO: its bits first */
    else                { txv = 1 | req << 1; nbits = 36; }                 /* bypass bit first */
    uint8_t tx[5], rx[5];
    for (int k = 0; k < 5; k++) tx[k] = (txv >> (8 * k)) & 0xff;
    shift_dr();
    scan(tx, rx, nbits);
    to_idle();
    uint64_t rxv = 0;
    for (int k = 4; k >= 0; k--) rxv = (rxv << 8) | rx[k];
    if (ndev == 2 && dap == 1) rxv >>= 1;
    return rxv & ((1ull << 35) - 1);
}

static void step_dap(void)
{
    if (dap < 0) { dputs("4. DAP: skipped, none found\n"); return; }
    dputs("4. ARM DAP: IR = DPACC, write CTRL/STAT = 50000000, read it back\n");
    /* IR: DPACC (1010) into the DAP, BYPASS into the PL TAP, chain order */
    uint32_t ir = 0; int pos = 0;
    for (int k = 0; k < ndev; k++) { ir |= (k == dap ? 0xau : 0x3fu) << pos; pos += irlen[k]; }
    uint8_t tx[2] = { ir & 0xff, (ir >> 8) & 0xff }, rx[2];
    shift_ir();
    scan(tx, rx, pos);
    to_idle();
    dputs("  IR scan value "); dput_hex(ir, 3); dputs(" captured "); dput_hex(rx[0] | (rx[1] << 8), 3); dputs("\n");

    uint64_t r1 = dpacc(0, 1, 0x50000000u);                 /* write CTRL/STAT (A = 0x4) */
    uint64_t r2 = dpacc(1, 1, 0);                           /* read CTRL/STAT: data arrives in the next scan */
    uint64_t r3 = dpacc(1, 3, 0);                           /* read RDBUFF (A = 0xC): the CTRL/STAT value */
    uint32_t ack1 = r1 & 7, ack2 = r2 & 7, ack3 = r3 & 7;
    uint32_t stat = (uint32_t)(r3 >> 3);
    dputs("  write ack "); dput_dec(ack1); dputs(", read ack "); dput_dec(ack2); dputs(" data "); dput_hex((uint32_t)(r2 >> 3), 8);
    dputs(", rdbuff ack "); dput_dec(ack3); dputs(" CTRL/STAT "); dput_hex(stat, 8); dputs("\n");
    check(ack1 == 2 && ack2 == 2 && ack3 == 2, "all three ACKs OK/FAULT (010)");
    check((stat & 0xa0000000u) == 0xa0000000u, "CSYSPWRUPACK and CDBGPWRUPACK set");
    check((stat & 0x50000000u) == 0x50000000u, "the request bits read back");
}

static void step_speed(void)
{
    if (!ndev) return;
    static const uint32_t halves[] = { 30, 15, 6, 3 };
    uint8_t rx[8];
    dputs("5. IDCODEs again at TCK = 1, 2, 5, 10 MHz\n");
    for (unsigned i = 0; i < sizeof halves / sizeof halves[0]; i++) {
        half = halves[i];
        prism_write(SH0(PRISM_SH_PRELOAD), half - 1);
        bool ok = true;
        for (int rep = 0; rep < 10 && ok; rep++) {
            read_idcodes(rx);
            for (int k = 0; k < ndev; k++) ok = ok && word(rx, k) == idcode[k];
            if (ndev < 2) ok = ok && word(rx, ndev) == 0xffffffffu;
        }
        dputs("  "); dput_dec(CLK_HZ / (2 * half) / 1000); dputs(" kHz: "); dputs(ok ? "10/10 match" : "MISMATCH ");
        if (!ok) { dput_bytes(rx, 8); errors++; }
        dputs("\n");
    }
    half = 30;
    prism_write(SH0(PRISM_SH_PRELOAD), half - 1);
}

int main(void)
{
    setup();
    step_probe();
    step_discover();
    step_idcode();
    if (dap < 0) {                                          /* nothing recognised: assume a Zynq, PL TAP nearest TDO (the discovery's 6 + 4) */
        dputs("  assuming the chain PL TAP (IR 6) nearest TDO, ARM DAP (IR 4) behind it\n");
        ndev = 2; irlen[0] = 6; irlen[1] = 4; dap = 1;
    }
    step_ir_capture();
    step_bypass();
    step_idcode_instr();
    step_dap();
    step_speed();
    dputs("JTAG END: "); dput_dec(errors); dputs(" errors, "); dput_dec(timeouts); dputs(" timeouts\n");
    for (;;) {                                              /* repeat every 3 s (for a logic analyser) */
        delay_cycles(3000 * RDCYCLE_PER_MS);
        errors = timeouts = 0;
        dputs("--- again\n");
        step_discover(); step_idcode(); step_ir_capture(); step_bypass(); step_idcode_instr(); step_ir_capture(); step_bypass(); step_dap();
        dputs("JTAG END: "); dput_dec(errors); dputs(" errors\n");
    }
    return 0;
}
