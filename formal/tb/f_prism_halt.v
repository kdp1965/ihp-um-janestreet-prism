// Formal wrapper: the PRISM core's debugger halt freezes a shard (property P4).
//
// The DUT is the real prism core (default parameters: 32 states, 32 inputs,
// 21 outputs, fracturable, with the debugger).  The two STEW words are free
// inputs, so the property holds for EVERY state table, and so are the
// inputs, the debug bus and the latch programming bus.
//
// Claim: while shard 0 is halted (STATUS[10] = debug_halt[0]) in two
// consecutive cycles, and the host did not write the debug bus (debug_wr,
// latch_wr) in this cycle or the two before, then
//   P4.a its state index (trace_si) did not move
//   P4.b its outputs (out_data) did not change (the other shard's halt
//        state unchanged over the window; see F1 / F2 below)
//
// Assumptions: rst_n low in cycle 0 only; fsm_enable high from cycle 1
// (fsm_enable low is the PRISM's reset); the host reads STATUS (0x0c)
// whenever it is not writing - reads have no side effect in prism.v, this
// only makes debug_halt observable at the ports (debug_halt_shard also
// includes the break cycle, in which the outputs are live by design).  The
// exclusions in the property are part of the claim: a DBG_CTRL write may
// load a new SI or step, a DEBUG_DOUT / mask write changes the halted
// outputs by design.
//
// FINDINGS (2026-12-27, p4x_halt_outputs_finding.sby keeps the unqualified
// run as an expected FAIL with its trace; README.md F1 / F2).  P4.b does not
// hold unqualified, for two reasons that are both in the debugger RTL:
//   F1  a shard halted by halt_req (which clears debug_break_active) while
//       an ENTRY breakpoint (bp_cond 0) is armed on the very state it sits
//       in re-enters the halt every clock (debug_entry stays true), and each
//       re-entry re-captures debug_dout from the live out_data_fsm - so the
//       halted pins follow the live decision trees instead of freezing;
//   F2  debug_dout is ONE register shared by the two shards' debuggers, so
//       any halt entry of the other shard (its breakpoint, its own F1 case;
//       unfractured, shard 1's debugger still runs on the mirrored SI)
//       re-samples it and changes the halted shard's outputs;
//   F3  fractured, the snapshot taken at a halt is out_data_fsm = the OR of
//       both shards' masked outputs, so a halted shard 0 shows shard 1's
//       output bits of that cycle (masked by OUT_MASK0, which normally
//       covers every bit) for as long as it is halted (seen in an earlier
//       form of this property that started at the break cycle).
// The SI itself never moves in any case (P4.a needs no qualification).
// NO_ENTRY_BP_ON_HALTED = 1 adds the assumption that excludes F1 for both
// shards, by shadowing the DBG_CTRL0 / DBG_CTRL1 latches the host writes;
// the P4.b premise excludes F2 by requiring shard 1's halt state to be
// unchanged over the window; F3 is outside the claim (the break cycle and
// the snapshot it takes come before "halted for two cycles").  All three
// are reported in README.md.
`default_nettype none
module f_prism_halt #(parameter NO_ENTRY_BP_ON_HALTED = 1)
(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        fsm_enable,
    input  wire [31:0] in_data,
    input  wire [31:0] in_data_1,
    input  wire [31:0] latch_data,
    input  wire        latch_wr,
    input  wire  [8:0] debug_addr,
    input  wire        debug_wr,
    input  wire [31:0] debug_wdata,
    input  wire [19:0] in_prev_src,
    input  wire [19:0] in_prev_src_1,
    input  wire [127:0] stew_a,
    input  wire [127:0] stew_b
);
    wire [20:0] out_data, out_data_1;
    wire  [1:0] cond_out, cond_out_1;
    wire        fractured_out;
    wire [31:0] debug_rdata;
    wire        debug_halt_either;
    wire  [1:0] debug_halt_shard;
    wire  [3:0] in_prev_cap, in_prev_cap_1;
    wire  [4:0] trace_si, trace_si_1, trace_nsi, trace_nsi_1;
    wire  [5:0] trace_mux, trace_mux_1;
    wire  [1:0] trace_match, trace_match_1;
    wire  [3:0] sit_addr_a, sit_addr_b;

    prism dut
    (
        .clk(clk), .rst_n(rst_n), .fsm_enable(fsm_enable),
        .in_data(in_data), .in_data_1(in_data_1),
        .out_data(out_data), .cond_out(cond_out),
        .out_data_1(out_data_1), .cond_out_1(cond_out_1),
        .fractured_out(fractured_out),
        .latch_data(latch_data), .latch_wr(latch_wr),
        .debug_addr(debug_addr), .debug_wr(debug_wr), .debug_wdata(debug_wdata),
        .debug_rdata(debug_rdata),
        .debug_halt_either(debug_halt_either), .debug_halt_shard(debug_halt_shard),
        .in_prev_src(in_prev_src), .in_prev_src_1(in_prev_src_1),
        .in_prev_cap(in_prev_cap), .in_prev_cap_1(in_prev_cap_1),
        .trace_si(trace_si), .trace_si_1(trace_si_1),
        .trace_nsi(trace_nsi), .trace_nsi_1(trace_nsi_1),
        .trace_mux(trace_mux), .trace_mux_1(trace_mux_1),
        .trace_match(trace_match), .trace_match_1(trace_match_1),
        .sit_addr_a(sit_addr_a), .sit_addr_b(sit_addr_b),
        .stew_a(stew_a), .stew_b(stew_b)
    );

    reg past_valid = 1'b0;
    reg past_valid2 = 1'b0;
    always @(posedge clk) begin past_valid <= 1'b1; past_valid2 <= past_valid; end

    initial assume(!rst_n);
    always @(posedge clk) if (past_valid) assume(rst_n);
    always @(posedge clk) if (past_valid) assume(fsm_enable);

    // a host access that may legitimately move the halted shard
    wire dbg_touch = debug_wr | latch_wr;
    // STATUS is on debug_rdata whenever the host is not writing
    always @(posedge clk)
        if (!dbg_touch) assume(debug_addr == 9'h0c);
    // STATUS: [4:0] curr_si0 [9:5] next_si0 [10] halt0 [12:11] break_active0,
    //         [17:13] curr_si1 [22:18] next_si1 [23] halt1 [25:24] break_active1
    wire dh0 = !dbg_touch && debug_rdata[10];      // debug_halt[0], when visible
    wire dh1 = !dbg_touch && debug_rdata[23];      // debug_halt[1]
    wire halted0 = debug_halt_shard[0];            // halt or break cycle
    wire halted1 = debug_halt_shard[1];

    // Shadows of the DBG_CTRL0 / DBG_CTRL1 latch registers (0x04 / 0x08,
    // written through the latch programming bus; a latch is transparent
    // while written): {bp_cond1[17:16], bp_cond0[15:14], bp_si1[13:9],
    // bp_si0[8:4], bp_en1, bp_en0, step, halt_req}
    reg  [17:0] sh_ctrl0_q, sh_ctrl1_q;
    wire [17:0] sh_ctrl0 = (latch_wr && debug_addr == 9'h04) ? latch_data[17:0] : sh_ctrl0_q;
    wire [17:0] sh_ctrl1 = (latch_wr && debug_addr == 9'h08) ? latch_data[17:0] : sh_ctrl1_q;
    always @(posedge clk)
        if (!rst_n) begin sh_ctrl0_q <= 18'h0;   sh_ctrl1_q <= 18'h0;   end
        else        begin sh_ctrl0_q <= sh_ctrl0; sh_ctrl1_q <= sh_ctrl1; end
    // an entry breakpoint armed on the state a shard is in
    wire entry_bp_here0 = (sh_ctrl0[2] && sh_ctrl0[15:14] == 2'd0 && sh_ctrl0[8:4]  == trace_si) ||
                          (sh_ctrl0[3] && sh_ctrl0[17:16] == 2'd0 && sh_ctrl0[13:9] == trace_si);
    wire entry_bp_here1 = (sh_ctrl1[2] && sh_ctrl1[15:14] == 2'd0 && sh_ctrl1[8:4]  == trace_si_1) ||
                          (sh_ctrl1[3] && sh_ctrl1[17:16] == 2'd0 && sh_ctrl1[13:9] == trace_si_1);
    // the qualifying assumption (F1): no entry breakpoint is armed on the
    // state a halted shard sits in
    always @(posedge clk)
        if (NO_ENTRY_BP_ON_HALTED && past_valid)
        begin
            if (halted0) assume(!entry_bp_here0);
            if (halted1) assume(!entry_bp_here1);
        end

    // history, as explicit registers
    reg        dh0_p1, dh1_p1, dh1_p2;
    reg  [2:1] touch_h;                 // dbg_touch at t-1, t-2
    always @(posedge clk)
    begin
        dh0_p1  <= dh0;
        dh1_p1  <= dh1;
        dh1_p2  <= dh1_p1;
        touch_h <= {touch_h[1], dbg_touch};
    end
    // shard 1's halt state unchanged over the window (F2)
    wire h1_stable = (dh1 == dh1_p1) && (dh1 == dh1_p2);
    // the premise: halted now and one cycle ago, no write at t, t-1, t-2
    wire premise = dh0 && dh0_p1 && !dbg_touch && touch_h == 2'b00;

    always @(posedge clk)
    begin
        if (past_valid2 && rst_n && fsm_enable && premise)
        begin
            // P4.a: the state index of a halted shard does not move (a
            //       DBG_CTRL write at t-2 loads a new SI, at t-1 steps: both
            //       excluded; nothing else may move it)
            assert(trace_si == $past(trace_si));
            // P4.b: nor do its outputs, the other shard not entering or
            //       leaving a halt meanwhile (F2) and no entry breakpoint on
            //       the halted state (F1, the assumption above)
            if (h1_stable || !NO_ENTRY_BP_ON_HALTED)
                assert(out_data == $past(out_data));
        end
    end

    // reachability: a lasting halt in a non-zero state with a non-zero
    // output pattern (the premise of P4.b met), and a resume afterwards
    always @(posedge clk)
    begin
        if (past_valid2 && rst_n && fsm_enable)
        begin
            cover(premise && h1_stable && trace_si != 0);
            cover(premise && h1_stable && out_data != 0);
            cover(premise && h1_stable && dh1);
            cover(!dh0 && !dbg_touch && $past(dh0, 3) && trace_si != $past(trace_si, 3));
        end
    end
endmodule
