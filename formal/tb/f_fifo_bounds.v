// Formal wrapper: prism_fifo occupancy / flag contract (property P1).
//
// The DUT is the real prism_fifo (DEPTH 16, as instantiated per shard in
// prism_periph.v).  Only its ports are used here; the internal invariants
// that let induction close live in the `ifdef FORMAL block of prism_fifo.v.
//
// Reference model: the writer's occupancy is "pushes the DUT accepted minus
// pops the DUT accepted"; the reader's count is documented to lag an
// accepted push by one clock (the latch row is written two clocks after the
// push and counted on that clock).  Every flag is derived from that.
//
// Assumptions: rst_n low in cycle 0 only; tab_en = 0 (constant-table mode
// re-points the head and is a different contract).  push / pop / flush /
// data / levels are unconstrained every cycle.
`default_nettype none
module f_fifo_bounds #(parameter DEPTH = 16, parameter AW = 4)
(
    input  wire          clk,
    input  wire          rst_n,
    input  wire          flush,
    input  wire          push,
    input  wire  [7:0]   push_data,
    input  wire          pop,
    input  wire [AW-1:0] ae_level,
    input  wire [AW-1:0] af_level
);
    wire [7:0]  head;
    wire [AW:0] count;
    wire        empty, full, almost_empty, almost_full;

    prism_fifo #(.DEPTH(DEPTH), .AW(AW)) dut
    (
        .clk(clk), .rst_n(rst_n), .flush(flush),
        .push(push), .push_data(push_data), .pop(pop),
        .ae_level(ae_level), .af_level(af_level),
        .tab_en(1'b0), .tab_idx({AW{1'b0}}),
        .head(head), .count(count), .empty(empty), .full(full),
        .almost_empty(almost_empty), .almost_full(almost_full)
    );

    reg past_valid = 1'b0;
    always @(posedge clk) past_valid <= 1'b1;

    // reset in cycle 0 only
    initial assume(!rst_n);
    always @(posedge clk) if (past_valid) assume(rst_n);

    // the pushes and pops the DUT accepts by its own flags
    wire acc_push = push & ~full;
    wire acc_pop  = pop  & ~empty;

    // reference occupancy (writer's view) and the push in flight
    reg [AW:0] ref_cnt;
    reg        ref_push_d;
    always @(posedge clk)
    begin
        if (!rst_n || flush)
        begin
            ref_cnt    <= 0;
            ref_push_d <= 1'b0;
        end
        else
        begin
            ref_cnt    <= ref_cnt + {{AW{1'b0}}, acc_push} - {{AW{1'b0}}, acc_pop};
            ref_push_d <= acc_push;
        end
    end

    always @(posedge clk)
    begin
        if (past_valid && rst_n)
        begin
            // P1.a: the occupancy never exceeds the depth, never underflows
            //       (ref_cnt is unsigned and only decremented on an accepted
            //       pop, so an underflow would show as a huge value)
            assert(ref_cnt <= DEPTH);
            assert(count   <= DEPTH);
            // P1.b: the reader's count is the writer's minus the push in flight
            assert(count == ref_cnt - {{AW{1'b0}}, ref_push_d});
            // P1.c: the flags are exact
            assert(full  == (ref_cnt == DEPTH));
            assert(empty == (count == 0));
            assert(almost_empty == (count   <= {1'b0, ae_level}));
            assert(almost_full  == (ref_cnt >= DEPTH - {1'b0, af_level}));
            // P1.d: a push on full is ignored (no pop, no flush: the count holds)
            if ($past(push && full && !pop && !flush))
                assert(count == $past(count) + {{AW{1'b0}}, $past(ref_push_d)});
            // P1.e: a pop on empty is ignored (nothing landing: the count holds)
            if ($past(pop && empty && !flush) && !$past(ref_push_d))
                assert(count == $past(count));
        end
    end

    // reachability: full, then back to empty; both ignored operations happen
    always @(posedge clk)
    begin
        if (past_valid && rst_n)
        begin
            cover(full);
            cover(empty && $past(full, 2));
            cover(push && full);
            cover(pop && empty && $past(full, 4));
        end
    end
endmodule
