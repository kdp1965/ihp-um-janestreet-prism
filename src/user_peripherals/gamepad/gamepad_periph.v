/*
 * Gamepad Pmod receiver (user peripheral 5, 0x800_0140).
 *
 * The Tiny Tapeout Gamepad Pmod sends the buttons of two SNES controllers as
 * 24 bits on three wires: a clock, the data (valid at the clock's rising
 * edge) and a latch pulse after the last bit.  After the reference receiver
 * (TinyTapeout/vga-playground, gamepad_pmod.v) and TinyQV's tt_game, but
 * synchronous: the three wires come through the chip's input synchronizers
 * and are sampled on clk, so there is no second clock.  The Pmod's clock is
 * far slower than clk.
 *
 * One read-only register, at any offset of the slot:
 *   [11:0]  controller 1: b y select start up down left right a x l r
 *           (b is bit 11, r is bit 0; 1 = pressed)
 *   [23:12] controller 2, the same
 *   [31:24] 0
 * 0x00ffffff: no Pmod (the inputs are pulled high), and the value from reset
 * until the first latch pulse.
 */

`default_nettype none

module gamepad_periph (
    input  wire        clk,
    input  wire        rst_n,

    input  wire        game_latch,   // synchronized to clk
    input  wire        game_clk,
    input  wire        game_data,

    output wire [31:0] data_out
);

    reg        clk_q;
    reg        latch_q;
    reg [23:0] shift;
    reg [23:0] hold;

    always @(posedge clk) begin
        if (!rst_n) begin
            clk_q   <= 1'b0;
            latch_q <= 1'b0;
            shift   <= 24'hffffff;
            hold    <= 24'hffffff;
        end else begin
            clk_q   <= game_clk;
            latch_q <= game_latch;
            if (game_clk && !clk_q)
                shift <= {shift[22:0], game_data};
            if (game_latch && !latch_q)
                hold <= shift;
        end
    end

    assign data_out = {8'h00, hold};

endmodule
