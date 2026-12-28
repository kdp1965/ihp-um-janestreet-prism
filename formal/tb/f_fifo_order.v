// Formal wrapper: prism_fifo data integrity / ordering (property P2).
//
// Classic tracked-value FIFO check: a free constant trk_n picks the n-th
// accepted push since the last reset or flush; its byte is remembered, and
// the n-th accepted pop must present exactly that byte on `head`.  Because
// trk_n is unconstrained, the solver checks every position at once.
//
// Assumptions: rst_n low in cycle 0 only; tab_en = 0; accepted pushes are at
// least three clocks apart - the RTL's documented rule (the latch rows share
// one registered data bus, prism_fifo.v "Storage" comment).  Everything else
// (pop, flush, data) is free.
`default_nettype none
module f_fifo_order #(parameter DEPTH = 16, parameter AW = 4)
(
    input  wire          clk,
    input  wire          rst_n,
    input  wire          flush,
    input  wire          push,
    input  wire  [7:0]   push_data,
    input  wire          pop
);
    wire [7:0]  head;
    wire [AW:0] count;
    wire        empty, full, almost_empty, almost_full;

    prism_fifo #(.DEPTH(DEPTH), .AW(AW)) dut
    (
        .clk(clk), .rst_n(rst_n), .flush(flush),
        .push(push), .push_data(push_data), .pop(pop),
        .ae_level({AW{1'b0}}), .af_level({AW{1'b0}}),
        .tab_en(1'b0), .tab_idx({AW{1'b0}}),
        .head(head), .count(count), .empty(empty), .full(full),
        .almost_empty(almost_empty), .almost_full(almost_full)
    );

    reg past_valid = 1'b0;
    always @(posedge clk) past_valid <= 1'b1;

    initial assume(!rst_n);
    always @(posedge clk) if (past_valid) assume(rst_n);

    wire acc_push = push & ~full;
    wire acc_pop  = pop  & ~empty;

    // the documented push spacing: two accepted pushes >= 3 clocks apart
    always @(posedge clk)
        if (past_valid)
            assume(!(acc_push && ($past(acc_push) || $past(acc_push, 2))));

    // tracked push: ordinal trk_n since reset / flush
    (* anyconst *) reg [7:0] trk_n;
    reg [7:0] npush, npop;
    reg [7:0] trk_data;
    reg       trk_valid;

    always @(posedge clk)
    begin
        if (!rst_n || flush)
        begin
            npush     <= 0;
            npop      <= 0;
            trk_valid <= 1'b0;
        end
        else
        begin
            if (acc_push)
            begin
                npush <= npush + 1'b1;
                if (npush == trk_n)
                begin
                    trk_data  <= push_data;
                    trk_valid <= 1'b1;
                end
            end
            if (acc_pop)
            begin
                npop <= npop + 1'b1;
                if (npop == trk_n)
                    trk_valid <= 1'b0;
            end
        end
    end

    always @(posedge clk)
    begin
        if (past_valid && rst_n && acc_pop && npop == trk_n)
        begin
            // P2: the n-th pop returns the n-th pushed byte, and that byte
            //     was pushed before it is popped
            assert(trk_valid);
            assert(head == trk_data);
        end
    end

    // reachability: the tracked pop happens; and, where the bound allows
    // (the DEPTH 4 run), after the pointers wrapped: trk_n > DEPTH needs
    // more than DEPTH pushes, three clocks apart, before the tracked pop
    always @(posedge clk)
    begin
        if (past_valid && rst_n)
        begin
            cover(acc_pop && npop == trk_n && trk_n == 3);
        end
    end
    generate if (DEPTH <= 4) begin : WRAP
        always @(posedge clk)
            if (past_valid && rst_n)
                cover(acc_pop && npop == trk_n && trk_n == DEPTH + 1);
    end endgenerate
endmodule
