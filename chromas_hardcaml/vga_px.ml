(* ==================================================================================
   PRISM VGA pixel shard (shard 1 of the vga pair, v1, 2026-09-30)

   Plays a 160 x 120 RGB222 frame buffer on the Tiny VGA PMOD at 640 x 480
   timing with a 3-clock pixel (71.4 MHz / 3 = 23.8 MHz): every pixel byte
   is popped from the shard's FIFO (FIFO B, the TX DMA's, meant to be the
   SRAM FIFO) into comm and held for four pixels = 12 clocks, so a line is
   160 bytes, and the line shard (chroma_vga_ln, shard 0) has the TX DMA
   send each source line four times.  The six colour pins show comm[5:0]
   through the multi-bit shift window (CFG0[2], COMM_PINS: uo_out[2:0] =
   R1 G1 B1 = comm[5:3], uo_out[6:4] = R0 G0 B0 = comm[2:0]); in the
   blanking comm is loaded with K0 = 0, black.  HSync (negative) is
   pin_out[0] on uo_out[7]; VSync and the active-lines flag come from the
   line shard (uo_out[3], and its pin_out[1] = our input 26).

   Timing, in 12-clock units (count1 free-running, counting up to preload 11):
     active 160 units   count2 counts the pops, compare = 159
     front porch  4     timer 2, one-shot 48 clocks restarted on entry to FP
     hsync       24     the 32-bit counter (CFG3[10]) per unit, CRC_EXPECTED
     back porch  12     count3 per unit, limit 10, plus the ST_LINE unit
   = 200 units = 2400 clocks = 33.6 us per line (31.5 kHz nominal is 31.8).
   One semaphore per line, set on the FP -> HS transition, is the line
   shard's line clock.  Every wait is entered by an explicit jump and every
   exit is on the unit tick, so the line length is constant.

   Each source line is shown four times and fetched once: FIFO B holds
   exactly the line, and on three showings out of four the pops re-push
   the popped byte at the tail (CFG3[29]: a pop while cond_out[0] is high
   recirculates), which this shard does by raising cond_out[0] in ST_ACT
   while the line shard's "replay" flag (its pin_out[2], our input 27) is
   up.  On the fourth showing the pops consume the line; the line shard
   interrupts TinyQV as that showing starts, and TinyQV's one 160-byte TX
   DMA copy puts the next line behind it (its tap yields to a re-push).

   Host set-up (shard 1): PRELOAD 11, COMPARE 159, CRC_EXPECTED 23,
   COUNT3 limit 10, CFG3 = CNT_EN | FIFO_REPUSH, PRELOAD2 = 47 | T2_RELOAD
   | T2_STATE(FP) | T2_ONESHOT, COMM_PINS = the VGA lanes, CONST = 0 (K0
   black), CFG0 |= FIFO_SRAM for the SRAM FIFO, the first line in FIFO B;
   TinyQV routes all eight uo_out pins to the PRISM (uo_out[0] is the UART
   TX otherwise).

   The Hardcaml rendering of chromas/chroma_vga_px.v (6 states).  Every
   state has explicit legs, no bare else, so there is no inc.  The
   Verilog's pinmux_reg is 24 bits wide (uo_out[7:0], a UO0_SRC field at
   bits 23:21): Tinyqv.Pinmux covers uo_out[7:1], UO0 is ORed in below.
   The "default then if" cond_out idiom (`if (replay) cond_out[0] = 1`) is
   the expression `repush <-- replay`.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the numbering, the same as the
   Verilog localparams ST_LINE = 0 ... ST_BP = 5)
   ================================================================================== *)
module States = struct
  type t =
    | Line      (* ST_LINE 0: last unit before the active region: pixels or black? *)
    | Act       (* ST_ACT  1: 160 pixel bytes, one pop per unit *)
    | Blk       (* ST_BLK  2: a blank line: 160 units of black *)
    | Fp        (* ST_FP   3: front porch: timer 2 *)
    | Hs        (* ST_HS   4: hsync low: the counter per unit *)
    | Bp        (* ST_BP   5: back porch: count3 per unit *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let tick = i.count1_term            (* in_data[10]: count1 terminal: the 12-clock unit *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: count2 >= 159: last pixel byte popped *)
  and cnt_ge = i.crc_ok               (* in_data[22]: counter mode: hsync units done *)
  and active = i.fifo_b_e             (* in_data[26]: the line shard's pin_out[1]: this line carries pixels *)
  and replay = i.fifo_b_f             (* in_data[27]: its pin_out[2]: this showing is not the last: re-push what is popped *)
  and t2_tick = i.slot_hi.(0)         (* in_data[28]: timer 2 one-shot: front porch over *)
  and count3_ge = i.slot_hi.(1) in    (* in_data[29]: count3 >= limit: back porch over *)

  (* ==================================================================================
     Outputs
     (cond_out[1] stays 0)
     ================================================================================== *)
  let hsync_n = o.pin_out.(0)         (* out_data[0]:  pin_out[0] -> uo_out[7] *)
  and count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 *)
  and fifo_pop = o.fifo_op            (* out_data[5]:  OUT_FIFO_WR_RD: pop the next pixel byte into comm *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC: the unit timer runs always *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear) *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: count3 command bit 0 *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR: counter preset *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: counter + 1 *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: K0 = black *)
  and sema_set = o.sema_set           (* out_data[19]: OUT_SEMA_SET: one per line, at the hsync *)
  and repush = o.cond_out0 in         (* cond_out[0]: a pop while it is high re-pushes the byte (CFG3[29]) *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group; the Verilog's
     localparams that are 0 stay at the record's defaults:
       FIFO_SRAM      0   the host ORs CFG_FIFO_SRAM in for the SRAM FIFO
       FLAG_LATCH 0, SHIFT_IN_COND 0, CRC_SRC_OUT 0, CRC_XOR_OUT 0
       CRC_INIT_ONES  0   counter preset = 0
       SEMA_SET_WINS 0, CRC_REFLECT 0
       CRC_MODE       0   0: the CRC register is the hsync unit counter (CFG3[10])
       IN_SYNC_SEL 0, COMM_LOAD_ONE 0, SHIFT_LOAD_ONE 0, LATCH2 0, COUNT32 0,
       SHIFT_24_EN 0, SHIFT_DIR 0, SHIFT_EN 0, LATCH_IN_OUT 0, CLR_NOT_LOAD 0,
       SHIFT_IN_SEL 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  mshift_en = true                (* MSHIFT_EN: CFG0[2]: pins with code 6 show comm window lanes *)
                ; count3_en = true                (* COUNT3_EN: pin_out[3] is count3's second command bit *)
                ; count_up = true                 (* COUNT_UP: (counting down it would stop at 0) *)
                ; wrap_preload = true             (* WRAP_PRELOAD: count1 free-runs: up to PRELOAD, terminal count there, back to 0 *)
                ; fifo_dir = Tx                   (* FIFO_DIR_TX: the FSM pops pixel bytes into comm *)
                ; comm_load_k = true }            (* COMM_LOAD_K: OUT_COMM_LOAD loads constant K[{out20, out18}]: K0 = 0 = black *)
  in
  { name = "chroma_vga_px"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out sources, 3 bits per pin: the Tiny VGA PMOD is R1 G1 B1 VSync
     R0 G0 B0 HSync on uo_out[0..7]; the colours are comm window lanes
     (code 6, lanes per COMM_PINS), VSync belongs to the line shard
       UO0_SRC = PIN_SHIFT   R1 = comm[5]   (bits 23:21 of the 24-bit pinmux_reg)
       UO1_SRC = PIN_SHIFT   G1 = comm[4]
       UO2_SRC = PIN_SHIFT   B1 = comm[3]
       UO3_SRC = PIN_OFF     VSync: the line shard's
       UO4_SRC = PIN_SHIFT   R0 = comm[2]
       UO5_SRC = PIN_SHIFT   G0 = comm[1]
       UO6_SRC = PIN_SHIFT   B0 = comm[0]
       UO7_SRC = PIN_OUT0    HSync (negative)
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 0, Shift_bit; 1, Shift_bit; 2, Shift_bit; 4, Shift_bit; 5, Shift_bit; 6, Shift_bit
                                     ; 7, Pin_out 0 ]
  ; default_next = Line                                             (* default: next_state = ST_LINE *)
  ; globals = [ set hsync_n                                         (* hsync_n = 1: HSync idles high *)
              ; set count1_dec ]                                    (* the unit timer runs in every state *)

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         LINE: the back porch's last unit
         ================================================================================== *)
      | Line ->
        [ repush <-- replay ]                                       (* the first pop of a replayed line re-pushes too *)
        @ if_ (tick &: active)                                          (* pixels: first byte on the tick, count2 from 0 *)
            [ set fifo_pop; set count2_inc; set count2_dec; next Act ]
        @@ when_ (tick &: ~:active)                                     (* black line, same length *)
             [ set count2_inc; set count2_dec; next Blk ]

      (* ==================================================================================
         ACT: 160 pixel bytes, one pop per unit
         ================================================================================== *)
      | Act ->
        [ repush <-- replay ]                                       (* FIFO replay: every pop re-pushes its byte *)
        @ if_ (tick &: ~:count2_cmp)                                    (* next byte, every unit *)
            [ set fifo_pop; set count2_inc; next Act ]
        @@ when_ (tick &: count2_cmp)                                   (* the last byte has had its unit *)
             [ set comm_load                                        (* black *)
             ; next Fp ]

      (* ==================================================================================
         BLK: a blank line: 160 units of black
         ================================================================================== *)
      | Blk ->
        if_ (tick &: ~:count2_cmp) [ set count2_inc; next Blk ]
        @@ when_ (tick &: count2_cmp) [ set comm_load; next Fp ]

      (* ==================================================================================
         FP: timer 2 restarts on entry
         ================================================================================== *)
      | Fp ->
        [ set comm_load                                             (* black, every clock *)
        ; set crc_clear                                             (* preset the hsync unit counter *)
        ; set count3_hi ]                                           (* clear count3 ({1, 0}) *)
        @ when_ t2_tick
            [ set sema_set                                          (* the line shard's line clock *)
            ; next Hs ]

      (* ==================================================================================
         HS: hsync low: the counter per unit
         ================================================================================== *)
      | Hs ->
        [ clear hsync_n
        ; set count3_hi ]                                           (* keep count3 cleared *)
        @ if_ (tick &: ~:cnt_ge)
            [ set crc_update                                        (* one unit *)
            ; next Hs ]
        @@ when_ (tick &: cnt_ge) [ next Bp ]

      (* ==================================================================================
         BP: back porch: count3 per unit
         ================================================================================== *)
      | Bp ->
        if_ (tick &: ~:count3_ge)
          [ set count3_lo                                           (* count3 + 1 ({0, 1}) *)
          ; next Bp ]
        @@ when_ (tick &: count3_ge) [ next Line ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"vga_px.ml" chroma
