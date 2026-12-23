// Copyright (c) 2026 Ken Pettit
// SPDX-License-Identifier: Apache-2.0
//
// Line-code bit recoverer for the PRISM, two codes on one set of flops:
//
// Manchester (10BASE-T receive; IEEE 802.3: a 1 is a low-to-high mid-bit
// transition, a 0 high-to-low).  Runs on the PRISM clock with `hb` clocks
// per half bit.  An edge on the (already synchronised) line is accepted
// when the blanking interval since the last accepted edge has passed: hb +
// hb/2 clocks, three quarters of a bit, so the transition at a bit boundary
// (half a bit after a mid-bit edge, present between two equal bits) is
// skipped and the next mid-bit edge is taken, whatever the phase of the
// line against the clock.  The level after the accepted edge is the bit.
// `valid` stays set until the FSM consumes the bit with its shift strobe,
// so a two-state receive loop never misses one; a new bit replaces an
// unconsumed one.  Everything else (preamble / SFD hunting, byte assembly,
// CRC, end of frame by timeout) is the chroma's job with the usual datapath.
//
// NRZI (`nrzi`; USB full speed, 12 Mb/s at 5 clocks per bit): the line is
// D+, `line2` is D-.  Idle (J) is D+ high; the packet starts with the
// falling edge of D+ (the first K of the sync), which arms the recoverer
// and zeroes its phase; every later edge zeroes it again, and a bit is
// sampled hb samples after the last edge, in the middle of the bit, then
// every 2 hb samples until the next edge.  The bit is a 1 when the line is
// at the level of the previous sample, a 0 when it moved (NRZI).  After six
// 1s the next bit is the transmitter's stuff bit and is dropped.  `valid`
// is a one-clock strobe here (the shifter takes the bit at once, no state
// visits it) and `active` says a packet is being received; it ends on SE0
// (both lines low for two clocks: the EOP) or after seven bit times without
// an edge, and `hold` (the shard's own transmitter is on the line) keeps
// the recoverer off.  `ls` (USB low speed, 1.5 Mb/s) swaps the polarity (J
// is D- high, so the packet starts with D+ rising) and runs the machine
// every fourth clock, `hb` then counting those steps (5 = 20 clocks, half
// of the 40-clock bit at 60 MHz).  Strobes are never closer than a clock under the bit
// time (four clocks at four per bit): a bit sampled a clock early (the two
// halves of a clock seeing alternate edges, ddr) is held a clock, so the
// FSM's byte-end work always has its four clocks.
//
// Double-edge sampling (`ddr`): the line is also sampled on the falling
// clock edge and both samples arrive here in time order, `line_h` (the
// falling-edge sample) then `line`.  The recoverer processes them one
// after the other in the same clock, and `hb` and the intervals then count
// half clocks (hb = 6 at 60 MHz for 10BASE-T, 5 at 50 MHz; 5 for USB full
// speed at 60 MHz): twice the edge resolution for the same line rate.
`default_nettype none
module prism_mrx
(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       enable,
    input  wire       ddr,          // two samples per clock: line_h then line
    input  wire       nrzi,         // NRZI (USB) instead of Manchester
    input  wire       hold,         // NRZI: the line carries our own transmission
    input  wire       ls,           // NRZI: USB low speed: J is D- high, and the machine steps every fourth clock
    input  wire       line,         // synchronised receive line (rising-edge sample)
    input  wire       line_h,       // the falling-edge sample half a clock earlier (ddr)
    input  wire       line2,        // NRZI: the other line of the pair (D-), for SE0
    input  wire [3:0] hb,           // samples per half bit: clocks, or half clocks with ddr
    input  wire       consume,      // Manchester: the FSM took the bit (shift strobe)
    output wire       valid,        // Manchester: a bit waits; NRZI: a one-clock strobe
    output reg        value,
    output reg        active        // NRZI: a packet is being received
);
    reg        line_d;
    reg  [4:0] blank;               // Manchester: samples until the next edge may be accepted; NRZI: the phase
    reg        valid_r;
    reg        prev_s;              // NRZI: the line at the previous sample point
    reg  [2:0] ones;                // NRZI: 1s in a row (6 = the next bit is a stuff bit)
    reg  [2:0] quiet;               // NRZI: bit times without an edge
    reg  [4:0] since;               // NRZI: samples since the last accepted edge (saturating)
    reg        q_v, q_bit;          // NRZI: a sampled bit held back one clock (minimum strobe spacing)
    reg  [4:0] gap;                 // NRZI: clocks since the last strobe (saturating)
    reg        se0_d;
    reg  [1:0] presc;               // NRZI low speed: the machine steps every fourth clock, hb in those steps
    wire       step   = ~(nrzi & ls) | (presc == 2'd3);
    wire       se0    = nrzi & ~line & ~line2;
    wire       se0_q  = se0 & se0_d;                       // two clocks: not a skew glitch at a transition
    // first sample of the clock: the falling-edge one (none without ddr)
    wire       sa     = ddr ? line_h : line_d;

    // ------------------------------------------------------------ Manchester
    wire [4:0] blank_ld  = {1'b0, hb} + {2'b0, hb[3:1]};    // hb + hb/2
    wire       edge_a    = enable & (line_d ^ sa);
    wire       accept_a  = edge_a & (blank == 5'd0);
    wire [4:0] blank_a   = accept_a ? blank_ld : (ddr && blank != 5'd0) ? blank - 5'd1 : blank;
    wire       edge_b    = enable & (sa ^ line);
    wire       accept_b  = edge_b & (blank_a == 5'd0);
    wire [4:0] blank_nx  = accept_b ? blank_ld : (blank_a != 5'd0) ? blank_a - 5'd1 : 5'd0;

    // ------------------------------------------------------------------ NRZI
    // One step per sample: the phase, the previous level, the run of 1s and
    // the quiet count go through step a (ddr only) and then step b.
    wire [4:0] period_1  = {hb, 1'b0} - 5'd1;               // 2 hb - 1: the last phase of a bit
    wire       run_a     = ddr;                              // step a happens only with ddr
    // step a
    // An edge is accepted (and the phase zeroed) only three quarters of a
    // bit after the last accepted one: a second threshold crossing on a slow
    // or ringing edge, one or two clocks after the first, is a glitch at the
    // receiver's pin and must not move the sample point (a USB full speed
    // bit is four clocks at 48 MHz; the margin is two).
    wire       n_edge_a  = line_d ^ sa;
    wire       arm_a     = run_a & ~active & n_edge_a & (sa == ls);      // J -> K: D+ falls (low speed: rises)
    wire       acc_a     = run_a &  active & n_edge_a & (since >= blank_ld);
    wire       smp_a     = run_a &  active & ~acc_a & (blank == {1'b0, hb});
    wire       wrap_a    = run_a &  active & ~acc_a & (blank == period_1);
    wire [4:0] ph_a      = ~run_a ? blank : (arm_a | acc_a | wrap_a) ? 5'd0 : blank + 5'd1;
    wire [4:0] since_a   = ~run_a ? since : (arm_a | acc_a) ? 5'd0 : (since == 5'd31) ? since : since + 5'd1;
    wire       bit_a     = (sa == prev_s);
    wire       stuff_a   = smp_a & (ones == 3'd6);
    wire       take_a    = smp_a & ~stuff_a;
    wire       prev_a    = smp_a ? sa : prev_s;
    wire [2:0] ones_a    = arm_a ? 3'd0 : stuff_a ? 3'd0 : smp_a ? (bit_a ? ones + 3'd1 : 3'd0) : ones;
    wire [2:0] quiet_a   = (arm_a | acc_a) ? 3'd0 : wrap_a ? quiet + 3'd1 : quiet;
    wire       active_a  = active | arm_a;
    // step b
    wire       n_edge_b  = sa ^ line;
    wire       arm_b     = ~active_a & n_edge_b & (line == ls);
    wire       acc_b     = active_a & n_edge_b & (since_a >= blank_ld);
    wire       smp_b     = active_a & ~acc_b & (ph_a == {1'b0, hb});
    wire       wrap_b    = active_a & ~acc_b & (ph_a == period_1);
    wire [4:0] ph_b      = (arm_b | acc_b | wrap_b) ? 5'd0 : ph_a + 5'd1;
    wire [4:0] since_b   = (arm_b | acc_b) ? 5'd0 : (since_a == 5'd31) ? since_a : since_a + 5'd1;
    wire       bit_b     = (line == prev_a);
    wire       stuff_b   = smp_b & (ones_a == 3'd6);
    wire       take_b    = smp_b & ~stuff_b;
    wire       prev_b    = smp_b ? line : prev_a;
    wire [2:0] ones_b    = arm_b ? 3'd0 : stuff_b ? 3'd0 : smp_b ? (bit_b ? ones_a + 3'd1 : 3'd0) : ones_a;
    wire [2:0] quiet_b   = (arm_b | acc_b) ? 3'd0 : wrap_b ? quiet_a + 3'd1 : quiet_a;
    wire       active_b  = active_a | arm_b;
    wire       drop      = se0_q | hold | (quiet_b == 3'd7);  // the packet is over
    // Minimum strobe spacing.  The two halves of a clock (ddr) see
    // alternate edges of a packet whose transitions fall near the falling
    // clock edge (the line's rise and fall times differ), and the strobes
    // then alternate a clock early and a clock late: 3 and 5 clocks apart
    // at 4 clocks per bit, where the FSM's byte-end excursion (PID, PID2,
    // TOK_PID in the USB chroma) needs 4.  A bit that would strobe early is
    // held one clock; the late one after it closes the gap.  The minimum is
    // a clock under the bit time, so a host a few percent fast (its bits a
    // clock short now and then) is never held back twice in a row, and the
    // 4 clocks the FSM needs at 4 clocks per bit.
    wire [4:0] bit_clk   = ddr ? {1'b0, hb} : {hb, 1'b0};  // clocks per bit
    wire [4:0] min_gap   = (bit_clk > 5'd4) ? bit_clk - 5'd1 : bit_clk;
    wire       take      = take_a | take_b;
    wire       take_bit  = take_b ? bit_b : bit_a;
    wire       fire      = (q_v | take) & (gap >= min_gap - 5'd1);

    assign valid = nrzi ? (valid_r & ~se0_q) : valid_r;

    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
        begin
            line_d  <= 1'b0;
            blank   <= 5'd0;
            valid_r <= 1'b0;
            value   <= 1'b0;
            active  <= 1'b0;
            prev_s  <= 1'b1;
            ones    <= 3'd0;
            quiet   <= 3'd0;
            since   <= 5'd0;
            se0_d   <= 1'b0;
            q_v     <= 1'b0;
            q_bit   <= 1'b0;
            gap     <= 5'd31;
            presc   <= 2'd0;
        end
        else
        begin
            presc  <= presc + 2'd1;
            if (step)
                line_d <= line;
            se0_d  <= se0;
            if (!enable)
            begin
                blank   <= 5'd0;
                valid_r <= 1'b0;
                active  <= 1'b0;
                q_v     <= 1'b0;
                gap     <= 5'd31;
            end
            else if (nrzi)
            begin
                valid_r <= step & fire;
                if (step)
                begin
                    if (fire)
                        value <= q_v ? q_bit : take_bit;
                    q_v     <= fire ? (q_v & take) : (q_v | take);
                    if (take & ~(fire & ~q_v))
                        q_bit <= take_bit;
                    gap     <= fire ? 5'd0 : (gap == 5'd31) ? gap : gap + 5'd1;
                    if (drop)
                    begin
                        active <= 1'b0;
                        blank  <= 5'd0;
                    end
                    else
                    begin
                        active <= active_b;
                        blank  <= ph_b;
                        if (arm_a | arm_b)
                            prev_s <= ~ls;                  // the J before the first K
                        else
                            prev_s <= prev_b;
                        ones   <= ones_b;
                        quiet  <= quiet_b;
                        since  <= since_b;
                    end
                end
            end
            else
            begin
                active <= 1'b0;
                blank  <= blank_nx;
                if (accept_b)
                begin
                    value   <= line;
                    valid_r <= 1'b1;
                end
                else if (accept_a)
                begin
                    value   <= sa;
                    valid_r <= 1'b1;
                end
                else if (consume)
                    valid_r <= 1'b0;
            end
        end
    end
endmodule

// NRZI transmitter (USB full speed): one bit per `tick` (timer 2's, 5
// clocks at 60 MHz).  While `start` is high the shifter's output bit goes
// on the line: a 0 toggles the level, a 1 holds it, and after six 1s a
// stuff 0 is inserted (no shift that bit); `shift` strobes the shifter for
// every data bit, so the chroma works on bytes (shift_term) and pops the
// next one within a bit time.  When `start` drops the packet ends with the
// EOP: SE0 for two bits, J for one, then the buffer is released.  J is D+
// high, D- low (full speed; D- high with `ls`, low speed); the three line signals go to pins with pinmux
// code 6 as lanes 0 (D+), 1 (D-) and 2 (OE) of COMM_PINS.  `se0` (a host
// chroma's bus reset) drives SE0 for as long as it is high and keeps the
// transmitter busy, which holds the receiver off.
module prism_nrzi_tx
(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       enable,
    input  wire       tick,         // bit clock
    input  wire       start,        // data bits to send (the chroma's output)
    input  wire       se0,          // force SE0 (bus reset): D+ = D- = 0 with OE
    input  wire       ls,           // low speed: J is D- high
    input  wire       data,         // the shifter's output bit
    output wire       shift,        // a data bit went out: shift the next one in
    output wire       dp,
    output wire       dm,
    output wire       oe,
    output wire       busy
);
    localparam [1:0] S_IDLE = 2'd0, S_DATA = 2'd1, S_SE0 = 2'd2, S_J = 2'd3;
    reg  [1:0] st;
    reg        level;               // 1 = J
    reg  [2:0] ones;
    reg        se0_2;               // second SE0 bit
    reg        se0_r;               // the forced SE0, registered: busy feeds the FSM's
                                    // inputs, and exec (which gates se0) depends on them
    wire       stuff = (ones == 3'd6);

    assign shift = enable & tick & (st == S_DATA) & start & ~stuff;
    assign busy  = (st != S_IDLE) | se0_r;
    assign oe    = busy;
    assign dp    = (st == S_SE0 || se0_r) ? 1'b0 : ( level ^ ls);
    assign dm    = (st == S_SE0 || se0_r) ? 1'b0 : (~level ^ ls);

    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
            se0_r <= 1'b0;
        else
            se0_r <= enable & se0;
    end

    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
        begin
            st    <= S_IDLE;
            level <= 1'b1;
            ones  <= 3'd0;
            se0_2 <= 1'b0;
        end
        else if (!enable)
        begin
            st    <= S_IDLE;
            level <= 1'b1;
            ones  <= 3'd0;
        end
        else
        begin
            case (st)
                S_IDLE:
                    if (start)
                    begin
                        st    <= S_DATA;                    // drive J until the first tick
                        level <= 1'b1;
                        ones  <= 3'd0;
                    end
                S_DATA:
                    if (tick)
                    begin
                        if (!start)
                        begin
                            st    <= S_SE0;
                            se0_2 <= 1'b0;
                        end
                        else if (stuff)
                        begin
                            level <= ~level;
                            ones  <= 3'd0;
                        end
                        else
                        begin
                            if (!data)
                                level <= ~level;
                            ones <= data ? ones + 3'd1 : 3'd0;
                        end
                    end
                S_SE0:
                    if (tick)
                    begin
                        se0_2 <= 1'b1;
                        if (se0_2)
                        begin
                            st    <= S_J;
                            level <= 1'b1;
                        end
                    end
                default:                                    // S_J
                    if (tick)
                        st <= S_IDLE;
            endcase
        end
    end
endmodule
