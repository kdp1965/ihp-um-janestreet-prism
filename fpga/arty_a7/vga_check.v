// A VGA signal on uo_out (the Tiny VGA PMOD's pins: R1 G1 B1 VSync on
// uo_out[3:0], R0 G0 B0 HSync on uo_out[7:4]) measured frame by frame, for
// the host to read through the bridge's status (prism_arty.v puts q in the
// spare 16 bits of the observed pins; prism_eth.py vga_check()).  Every
// value is of the last whole frame, from one vsync fall to the next:
//
//   sel 1  the shortest hsync period, in clocks       2  the longest
//       3  hsync falls in the frame (lines)
//       4  the sum of the 6-bit colour {R1,R0,G1,G0,B1,B0} over every clock
//          of the frame, bits 15:0                     5  bits 25:16
//       6  a signature of the colour at every clock of the frame
//       7  {frames whose signature differed from the frame before, frames},
//          eight bits each, wrapping
//       0  0 (nothing changes in the status while the checker is not read)
`default_nettype none
module vga_check
(
   input  wire        clk,
   input  wire [7:0]  uo,
   input  wire [2:0]  sel,
   output reg  [15:0] q
);
   reg  [7:0]  d = 8'hff, dd = 8'hff;
   wire [5:0]  rgb     = {d[0], d[4], d[1], d[5], d[2], d[6]};
   wire        hs_fall = dd[7] & ~d[7];
   wire        vs_fall = dd[3] & ~d[3];

   reg  [11:0] hcnt = 12'd0, hmin = 12'hfff, hmax = 12'd0, hmin_q = 12'd0, hmax_q = 12'd0;
   reg  [9:0]  lines = 10'd0, lines_q = 10'd0;
   reg  [25:0] sum = 26'd0, sum_q = 26'd0;
   reg  [15:0] sig = 16'hffff, sig_q = 16'd0;
   reg  [7:0]  frames = 8'd0, changed = 8'd0;
   wire [11:0] period = hcnt + 12'd1;

   always @(posedge clk)
   begin
      d  <= uo;
      dd <= d;

      hcnt <= hs_fall ? 12'd0 : hcnt == 12'hffe ? hcnt : period;
      if (hs_fall)
      begin
         if (period < hmin) hmin <= period;
         if (period > hmax) hmax <= period;
      end

      if (vs_fall)
      begin
         hmin_q  <= hmin;
         hmax_q  <= hmax;
         lines_q <= lines + {9'd0, hs_fall};
         sum_q   <= sum;
         sig_q   <= sig;
         frames  <= frames + 8'd1;
         if (sig != sig_q)
            changed <= changed + 8'd1;
         hmin    <= 12'hfff;
         hmax    <= 12'd0;
         lines   <= 10'd0;
         sum     <= {20'd0, rgb};
         sig     <= 16'hffff;
      end
      else
      begin
         lines <= lines + {9'd0, hs_fall};
         sum   <= sum + {20'd0, rgb};
         sig   <= {sig[14:0], sig[15]} ^ (sig[15] ? 16'h1021 : 16'h0) ^ {10'd0, rgb};
      end

      case (sel)
         3'd1:    q <= {4'd0, hmin_q};
         3'd2:    q <= {4'd0, hmax_q};
         3'd3:    q <= {6'd0, lines_q};
         3'd4:    q <= sum_q[15:0];
         3'd5:    q <= {6'd0, sum_q[25:16]};
         3'd6:    q <= sig_q;
         3'd7:    q <= {changed, frames};
         default: q <= 16'd0;
      endcase
   end
endmodule
`default_nettype wire
