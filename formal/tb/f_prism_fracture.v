// Formal wrapper: fracture isolation and bank-B addressing (property P5).
//
// The DUT is the real prism core (default parameters), STEWs and inputs
// free (every state table).  The wrapper shadows the three registers the
// host programs through the debug bus - FRAC_CFG (0x40), OUT_MASK0 (0x44),
// OUT_MASK1 (0x4c) - exactly as the register map documents them (reset 0),
// so the claims are about the programmed configuration, not the RTL's copy.
//
// Claims:
//   P5.a unfractured: shard 1 drives nothing (out_data_1, cond_out_1 = 0)
//        and its SI register tracks the low 4 bits of shard 0's, so bank B
//        is always addressed for states 16..31 (sit_addr_b == sit_addr_a)
//   P5.b fractured: a shard's outputs never include a bit outside its
//        OUT_MASK, so the two shards cannot drive each other's datapath bits
//   P5.c disabled: every output is 0
//
// Assumptions: rst_n low in cycle 0 only; FRAC_CFG is written only while the
// PRISM is disabled (fsm_enable low; this is how the host must do it, the
// SIs reset while disabled).  Everything else is free, including fsm_enable.
`default_nettype none
module f_prism_fracture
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
    always @(posedge clk) past_valid <= 1'b1;

    initial assume(!rst_n);
    always @(posedge clk) if (past_valid) assume(rst_n);

    // the register map, as the host sees it
    localparam [8:0] REG_FRAC_CFG  = 9'h40;
    localparam [8:0] REG_OUT_MASK0 = 9'h44;
    localparam [8:0] REG_OUT_MASK1 = 9'h4c;

    // FRAC_CFG is programmed with the PRISM disabled
    always @(posedge clk)
        assume(!(debug_wr && debug_addr == REG_FRAC_CFG && fsm_enable));

    // shadow copies of the programmed configuration
    reg        sh_fractured;
    reg [20:0] sh_mask0, sh_mask1;
    always @(posedge clk)
    begin
        if (!rst_n)
        begin
            sh_fractured <= 1'b0;
            sh_mask0     <= 21'h0;
            sh_mask1     <= 21'h0;
        end
        else if (debug_wr)
        begin
            if (debug_addr == REG_FRAC_CFG)  sh_fractured <= debug_wdata[0];
            if (debug_addr == REG_OUT_MASK0) sh_mask0     <= debug_wdata[20:0];
            if (debug_addr == REG_OUT_MASK1) sh_mask1     <= debug_wdata[20:0];
        end
    end

    always @(posedge clk)
    begin
        if (past_valid && rst_n)
        begin
            // the RTL reports the programmed fracture mode
            assert(fractured_out == sh_fractured);

            if (!fsm_enable)
            begin
                // P5.c: disabled, nothing is driven
                assert(out_data == 21'h0 && out_data_1 == 21'h0);
                assert(cond_out == 2'b00 && cond_out_1 == 2'b00);
            end
            else if (!sh_fractured)
            begin
                // P5.a: one machine - shard 1 silent, bank B addressed in step
                assert(out_data_1 == 21'h0 && cond_out_1 == 2'b00);
                assert(sit_addr_b == sit_addr_a);
                assert(trace_si_1 == {1'b0, trace_si[3:0]});
            end
            else
            begin
                // P5.b: two machines - each confined to its own output mask
                assert((out_data   & ~sh_mask0) == 21'h0);
                assert((out_data_1 & ~sh_mask1) == 21'h0);
            end
        end
    end

    // reachability: the whole machine in a bank-B state; fractured with both
    // shards driving disjoint bits; fractured, halted shard 1 driving
    always @(posedge clk)
    begin
        if (past_valid && rst_n && fsm_enable)
        begin
            cover(!sh_fractured && trace_si[4] && sit_addr_b == 4'd5);
            cover(sh_fractured && out_data != 0 && out_data_1 != 0 && (out_data & out_data_1) == 0);
            cover(sh_fractured && debug_halt_shard[1] && out_data_1 != 0);
        end
    end
endmodule
