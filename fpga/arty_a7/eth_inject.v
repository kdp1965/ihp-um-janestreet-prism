// SPDX-License-Identifier: Apache-2.0
// A 10BASE-T frame generator on ui_in[3] for the board tests: the "ETH INJECT"
// step of test/test_ethring_verify.py, where the simulation bench sends
// frames of its own into the Ethernet chroma's receiver.
//
// The host loads the line bytes (preamble, SFD, frame, FCS: all its own, so
// a wrong FCS is just different bytes) into a 2048-entry memory and fires:
//   'J' 00 addr_lo addr_hi {flag, byte}...   load from addr; flag bit 0 marks
//                                            the last byte of a frame; the
//                                            end of the data is addr + count
//   'J' 01 tag half gap_lo gap_hi            play it once: `half` clocks per
//                                            half bit, `gap` clocks low after
//                                            each frame; a repeat of the last
//                                            tag (a retried packet) is ignored
// Each byte goes LSB first, Manchester coded as test/.../eth_model.py does it
// (a 1 is low then high), a frame ends with TP_IDL (two bit times high).
// The bridge's own parser answers the packet with a status.
`default_nettype none
module eth_inject
(
   input  wire       clk,
   input  wire       rst_n,
   input  wire       udp_rx_strobe,
   input  wire [7:0] udp_rx_byte,
   input  wire       udp_rx_first,
   input  wire       udp_rx_last,
   output reg        rxd,            // the line level, low when idle
   output wire       busy
);
   reg  [8:0]  mem [0:2047];
   reg  [8:0]  mem_q;
   reg  [10:0] rd;
   reg  [11:0] wr, end_ptr;

   // ---- the packet
   reg         is_j, flag;
   reg  [2:0]  n;                    // bytes seen after the 'J', saturating at 6
   reg         op, pair;
   reg  [7:0]  tag, last_tag, half;
   reg  [15:0] gap;
   reg         tag_valid, fire;

   // ---- the player
   localparam [1:0] P_IDLE = 2'd0, P_BITS = 2'd1, P_TPIDL = 2'd2, P_GAP = 2'd3;
   reg  [1:0]  st;
   reg  [15:0] cnt;
   reg  [2:0]  bitn, halves;
   reg         second;
   assign busy = st != P_IDLE;
   wire        half_end = cnt == {8'h0, half} - 16'd1;
   wire        cur_bit  = mem_q[bitn];
   wire        rd_adv   = st == P_BITS && half_end && second && bitn == 3'd7;   // mem_q follows rd with no gap

   always @(posedge clk)
   begin
      if (udp_rx_strobe && is_j && !op && n >= 3'd3 && pair && !wr[11])
         mem[wr[10:0]] <= {flag, udp_rx_byte};
      mem_q <= mem[rd_adv ? rd + 1'b1 : rd];
   end

   always @(posedge clk or negedge rst_n)
   begin
      if (!rst_n)
      begin
         is_j <= 1'b0; flag <= 1'b0; n <= 3'd0; op <= 1'b0; pair <= 1'b0;
         tag <= 8'h0; last_tag <= 8'h0; tag_valid <= 1'b0; half <= 8'd3; gap <= 16'd576;
         fire <= 1'b0; wr <= 12'h0; end_ptr <= 12'h0;
         st <= P_IDLE; cnt <= 16'h0; bitn <= 3'd0; halves <= 3'd0; second <= 1'b0; rd <= 11'h0; rxd <= 1'b0;
      end
      else
      begin
         fire <= 1'b0;
         if (udp_rx_strobe)
         begin
            if (udp_rx_first)
            begin
               is_j <= udp_rx_byte == 8'h4a;
               n    <= 3'd0;
               pair <= 1'b0;
            end
            else if (is_j)
            begin
               if (n != 3'd6)
                  n <= n + 1'b1;
               case (n)
                  3'd0: op <= udp_rx_byte[0];
                  3'd1: if (op) tag <= udp_rx_byte; else wr[7:0] <= udp_rx_byte;
                  3'd2: if (op) half <= udp_rx_byte; else wr[11:8] <= {1'b0, udp_rx_byte[2:0]};
                  3'd3: if (op) gap[7:0] <= udp_rx_byte;
                  3'd4: if (op) gap[15:8] <= udp_rx_byte;
                  default: ;
               endcase
               if (!op && n >= 3'd3)
               begin
                  pair <= ~pair;
                  if (!pair)
                     flag <= udp_rx_byte[0];
                  else if (!wr[11])
                  begin
                     wr      <= wr + 1'b1;
                     end_ptr <= wr + 1'b1;
                  end
               end
               if (udp_rx_last && op && n == 3'd4 && !busy && half != 8'h0 && !(tag_valid && tag == last_tag))
               begin
                  fire      <= 1'b1;
                  last_tag  <= tag;
                  tag_valid <= 1'b1;
               end
            end
         end

         case (st)
            P_IDLE:
            begin
               rxd <= 1'b0;
               rd  <= 11'h0;
               cnt <= 16'h0;
               if (fire && end_ptr != 12'h0)
               begin
                  st     <= P_GAP;         // one gap first: the memory's read latency, and a quiet line
                  halves <= 3'd0;
               end
            end
            P_BITS:                        // mem_q is the byte at rd
            begin
               rxd <= second ? cur_bit : ~cur_bit;
               cnt <= cnt + 1'b1;
               if (half_end)
               begin
                  cnt    <= 16'h0;
                  second <= ~second;
                  if (second)
                  begin
                     bitn <= bitn + 1'b1;
                     if (bitn == 3'd7)
                     begin
                        rd <= rd + 1'b1;
                        if (mem_q[8] || {1'b0, rd} + 12'd1 == end_ptr)
                        begin
                           st     <= P_TPIDL;
                           halves <= 3'd0;
                        end
                     end
                  end
               end
            end
            P_TPIDL:
            begin
               rxd <= 1'b1;
               cnt <= cnt + 1'b1;
               if (half_end)
               begin
                  cnt    <= 16'h0;
                  halves <= halves + 1'b1;
                  if (halves == 3'd3)
                     st <= P_GAP;
               end
            end
            P_GAP:
            begin
               rxd <= 1'b0;
               cnt <= cnt + 1'b1;
               if (cnt == gap - 16'd1)
               begin
                  cnt    <= 16'h0;
                  bitn   <= 3'd0;
                  second <= 1'b0;
                  st     <= {1'b0, rd} == end_ptr ? P_IDLE : P_BITS;
               end
            end
         endcase
      end
   end
endmodule
