// The Arty's 100 MHz oscillator to the project clock through an MMCM.
// CLK_MHZ picks the setting: 60 (info.yaml's clock, the Ethernet
// chroma's), 64 (TinyQV's default), 48 (4 clocks per USB full-speed bit; the SRAM FIFO paths
// miss 60 MHz by 2.8 ns at the slow corner), 50, 40 or 32.  clk25 is the Ethernet PHY's 25 MHz reference.
// Under Verilator (lint) a divide-by-two and a divide-by-four stand in.
module prism_arty_clk
#(
   parameter CLK_MHZ = 60
)
(
   input  wire    clk_in,
   output wire    clk_out,
   output wire    clk25,
   output wire    locked
);

`ifdef VERILATOR
   reg  [1:0]     q = 2'b00;
   always @(posedge clk_in)
      q <= q + 1'b1;
   assign clk_out = q[0];
   assign clk25   = q[1];
   assign locked  = 1'b1;
`else
   // VCO = 100 MHz x MULT (600 .. 1200 MHz), project clock = VCO / DIV
   localparam real MULT  = CLK_MHZ == 64 ? 8.0  : CLK_MHZ == 60 ? 9.0  : CLK_MHZ == 48 ? 12.0 : CLK_MHZ == 32 ? 8.0 : 10.0;
   localparam real DIV   = CLK_MHZ == 64 ? 12.5 : CLK_MHZ == 60 ? 15.0 : CLK_MHZ == 48 ? 25.0 : CLK_MHZ == 32 ? 25.0 :
                           CLK_MHZ == 50 ? 20.0 : 25.0;
   localparam      DIV25 = CLK_MHZ == 64 ? 32   : CLK_MHZ == 60 ? 36   : CLK_MHZ == 48 ? 48   : CLK_MHZ == 32 ? 32 : 40;

   wire           clkfb;
   wire           clk_mmcm;
   wire           clk25_mmcm;

   MMCME2_BASE
   #(
      .BANDWIDTH          ( "OPTIMIZED"   ),
      .CLKIN1_PERIOD      ( 10.0          ),
      .DIVCLK_DIVIDE      ( 1             ),
      .CLKFBOUT_MULT_F    ( MULT          ),
      .CLKFBOUT_PHASE     ( 0.0           ),
      .CLKOUT0_DIVIDE_F   ( DIV           ),
      .CLKOUT0_DUTY_CYCLE ( 0.5           ),
      .CLKOUT0_PHASE      ( 0.0           ),
      .CLKOUT1_DIVIDE     ( DIV25         ),
      .CLKOUT1_DUTY_CYCLE ( 0.5           ),
      .CLKOUT1_PHASE      ( 0.0           ),
      .REF_JITTER1        ( 0.01          ),
      .STARTUP_WAIT       ( "FALSE"       )
   )
   mmcm
   (
      .CLKIN1     ( clk_in   ),
      .CLKFBIN    ( clkfb    ),
      .CLKFBOUT   ( clkfb    ),
      .CLKFBOUTB  (          ),
      .CLKOUT0    ( clk_mmcm ),
      .CLKOUT0B   (          ),
      .CLKOUT1    ( clk25_mmcm ),
      .CLKOUT1B   (          ),
      .CLKOUT2    (          ),
      .CLKOUT2B   (          ),
      .CLKOUT3    (          ),
      .CLKOUT3B   (          ),
      .CLKOUT4    (          ),
      .CLKOUT5    (          ),
      .CLKOUT6    (          ),
      .LOCKED     ( locked   ),
      .RST        ( 1'b0     ),
      .PWRDWN     ( 1'b0     )
   );

   BUFG bufg   ( .I ( clk_mmcm   ), .O ( clk_out ) );
   BUFG bufg25 ( .I ( clk25_mmcm ), .O ( clk25   ) );
`endif

endmodule
