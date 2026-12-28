// Formal wrapper: prism_sram_fifo byte integrity across word boundaries
// (property P6).
//
// The DUT is the real prism_sram_fifo (REPLAY = 1 as built for shard 1) on
// a behavioural single-port SRAM with a registered read (f_sram_model.v, the
// timing contract of the IHP macro the RTL is written for: data one clock
// after A_REN, write and read never in the same clock).  AW is a parameter
// of the RTL; it is 9 on the chip (512 words) and 3 here (8 words, 32
// bytes) so that pointer wrap-around is reachable within the bound.  The
// lane / word arithmetic does not depend on AW.
//
// Claims:
//   P6.a tracked-value integrity: the n-th byte popped is the n-th byte
//        pushed, through the assembly register, the SRAM and the read cache
//        (a byte on either side of a word boundary included)
//   P6.b count = accepted pushes - accepted pops, never above the capacity;
//        empty is reported whenever the count is 0
//   P6.c availability: with bytes held, `empty` (the read-in-flight gap) is
//        never reported for more than two consecutive clocks
//
// Assumptions: rst_n low in cycle 0 only; load = 0 and repush = 0 (the trace
// hand-over and the VGA line replay change the pop semantics on purpose).
// push / pop / flush / data are free.
`default_nettype none
module f_sram_fifo #(parameter AW = 2)
(
    input  wire          clk,
    input  wire          rst_n,
    input  wire          flush,
    input  wire          push,
    input  wire    [7:0] push_data,
    input  wire          pop
);
    localparam BYTES = 1 << (AW + 2);

    wire    [7:0] head;
    wire [AW+2:0] count;
    wire          empty, full;
    wire [AW-1:0] sram_addr;
    wire   [31:0] sram_din, sram_dout, sram_bm;
    wire          sram_wen, sram_ren;

    prism_sram_fifo #(.AW(AW), .REPLAY(1)) dut
    (
        .clk(clk), .rst_n(rst_n), .flush(flush),
        .load(1'b0), .load_bytes({(AW+3){1'b0}}),
        .push(push), .push_data(push_data), .pop(pop), .repush(1'b0),
        .head(head), .count(count), .empty(empty), .full(full),
        .sram_addr(sram_addr), .sram_din(sram_din), .sram_bm(sram_bm),
        .sram_wen(sram_wen), .sram_ren(sram_ren), .sram_dout(sram_dout)
    );

    f_sram_model #(.AW(AW)) sram
    (
        .clk(clk), .addr(sram_addr), .din(sram_din),
        .wen(sram_wen), .ren(sram_ren), .dout(sram_dout)
    );

    reg past_valid = 1'b0;
    always @(posedge clk) past_valid <= 1'b1;

    initial assume(!rst_n);
    always @(posedge clk) if (past_valid) assume(rst_n);

    wire acc_push = push & ~full;
    wire acc_pop  = pop  & ~empty;

    // reference occupancy and the tracked byte
    reg [AW+2:0] ref_cnt;
    (* anyconst *) reg [5:0] trk_n;
    reg [5:0] npush, npop;
    reg [7:0] trk_data;
    reg       trk_valid;

    always @(posedge clk)
    begin
        if (!rst_n || flush)
        begin
            ref_cnt   <= 0;
            npush     <= 0;
            npop      <= 0;
            trk_valid <= 1'b0;
        end
        else
        begin
            ref_cnt <= ref_cnt + {{(AW+2){1'b0}}, acc_push} - {{(AW+2){1'b0}}, acc_pop};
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

    // the SRAM port is used for whole words, one direction per clock
    always @(posedge clk)
        if (past_valid && rst_n)
            assert(!(sram_wen && sram_ren));

    always @(posedge clk)
    begin
        if (past_valid && rst_n)
        begin
            // P6.b: exact count, bounded, empty whenever nothing is held
            assert(count == ref_cnt);
            assert(count <= BYTES);
            assert(full == (count == BYTES));
            if (count == 0) assert(empty);

            // P6.a: the n-th pop returns the n-th pushed byte
            if (acc_pop && npop == trk_n)
            begin
                assert(trk_valid);
                assert(head == trk_data);
            end

            // P6.c: the read-in-flight gap is at most two clocks
            if (count != 0 && empty && $past(count != 0 && empty) && $past(count != 0 && empty, 2))
                assert(0);
        end
    end

    // reachability: the tracked byte is the last lane of a word, then the
    // first lane of the next; the gap is seen; the pointers wrapped
    always @(posedge clk)
    begin
        if (past_valid && rst_n)
        begin
            cover(acc_pop && npop == trk_n && trk_n == 3);
            cover(acc_pop && npop == trk_n && trk_n == 4);
            cover(count != 0 && empty && $past(count != 0 && empty));
            cover(acc_pop && npop == trk_n && trk_n == BYTES + 1);
        end
    end
endmodule
