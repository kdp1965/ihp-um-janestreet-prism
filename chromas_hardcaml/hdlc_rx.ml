(* ==================================================================================
   PRISM HDLC receiver Chroma (v1, 2026-10-01: 10 states)

   A synchronous bit-oriented HDLC / SDLC receiver: flags (0x7E), zero
   deletion after five ones, aborts (seven ones), the 16-bit FCS (CRC-16 /
   X.25, ITU-T V.42), bytes LSB first.  Every frame's bytes, FCS included,
   go into the shard's RX FIFO; at the closing flag the host interrupt
   fires and FLAGS F0 says whether the FCS was good.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_in.(2)      ui_in[2]      RXC: receive clock (data sampled on its rising edge)
     pin_in.(3)      ui_in[3]      RXD: receive data

   No RTL support beyond the generic datapath: count2 counts the ones in a
   row (COMPARE = 5), the FSM follows RXC itself (wait low, wait high), and
   the bit enters the shifter through cond_out[0] (CFG0[28]), so the shift
   never depends on when RXD is looked at again.

     St_low / St_high:  one RXC period; at the rising edge RXD picks St_one or St_zero
     St_one:   the sixth one in a row is not data (a flag or an abort): St_f6l;
               else shift a 1, feed the CRC, count2 + 1
     St_zero:  after five ones it is a stuff bit: dropped (count2 <= 0);
               else shift a 0, feed the CRC, count2 <= 0
     St_push:  (after a shift) at RXC low, eight bits in a frame = a byte:
               push it, count3 + 1
     St_f6l / St_f6h: the bit after six ones: 0 = a flag, 1 = an abort
     St_flag:  a frame with bytes ends (St_end); else a frame starts here
     St_end:   F0 <= FCS good, host interrupt; then as St_flag's start
     St_abort: seven ones: a frame with bytes reports F0 = 0 and an interrupt
               and the receiver hunts for the next flag (F1 = 0)

   Bits are committed as they arrive, so a closing flag has already put its
   leading 0 and five of its ones into the shifter and the CRC when the
   sixth one shows it is a flag.  Frames are whole bytes, so those six bits
   never complete a byte; and the CRC register of a good frame ends at a
   fixed value: the X.25 residue 0xF0B8 run on through 0,1,1,1,1,1 = 0x9F0B
   (CRC_EXPECTED).  The flag that closes a frame opens the next one (shared
   flags), idle flags make empty frames that are ignored (count3 = 0), and
   a line idling at 1 (mark idle) is a run of aborts with nothing to report.

   F1 = inside a frame (a flag was seen since the last abort): bytes are
   pushed only then, so the bits before the first flag are never stored.

   Host set-up (see HdlcRxTest): COMPARE = 5; LIMIT3 = 1 (a frame reports
   when it holds at least one byte); CRC_POLY = 0x8408 (reflected 0x1021);
   CRC_EXPECTED = 0x9F0B.  At each interrupt the FIFO holds the frame's
   bytes and its two FCS bytes (the host drops them); FLAGS F0 = FCS good.
   The host must take the bytes before the next frame's first byte lands
   (idle flags or mark idle between frames give it the time).  The flop
   FIFO holds 16 bytes, a 14-byte frame with its FCS; longer frames need
   the shard's SRAM FIFO (CFG0 bit 31, 2 KB).

   Not in v1: residue bits (frames that are not whole bytes are reported
   with a bad FCS), address filtering, the 32-bit FCS, NRZI.

   The Hardcaml rendering of chromas/chroma_hdlc_rx.v.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the state numbering)
   ================================================================================== *)
module States = struct
  type t =
    | St_low      (* ST_LOW   = 0: wait for RXC low (no byte to push) *)
    | St_high     (* ST_HIGH  = 1: wait for RXC high: the bit *)
    | St_one      (* ST_ONE   = 2: a 1: data, or the sixth in a row *)
    | St_zero     (* ST_ZERO  = 3: a 0: data, or a stuff bit *)
    | St_push     (* ST_PUSH  = 4: after a shift: wait for RXC low, push a full byte *)
    | St_f6l      (* ST_F6L   = 5: six ones: wait for RXC low *)
    | St_f6h      (* ST_F6H   = 6: ... and high: flag or abort *)
    | St_flag     (* ST_FLAG  = 7: a flag: end of a frame with bytes, or a start *)
    | St_end      (* ST_END   = 8: a frame ends: FCS result, interrupt, restart *)
    | St_abort    (* ST_ABORT = 9: seven ones *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let rxc = i.pin_in.(2)              (* in_data[2]:  receive clock *)
  and rxd = i.pin_in.(3)              (* in_data[3]:  receive data *)
  and ones5 = i.count2_cmp            (* in_data[11]: count2 >= COMPARE (5 ones in a row) *)
  and f0 = i.latched_in0              (* in_data[12]: FCS good (last frame) *)
  and f1 = i.latched_in1              (* in_data[13]: inside a frame *)
  and shift_term = i.shift_term       (* in_data[14]: comm has taken 8 bits since its count restarted *)
  and crc_ok = i.crc_ok               (* in_data[22]: CRC register == CRC_EXPECTED *)
  and has_bytes = i.slot_hi.(1) in    (* in_data[29]: count3 >= limit (1): the frame pushed a byte *)

  (* ==================================================================================
     Outputs (the out_data bits this chroma drives)
       count3_hi     out_data[3]   pin_out[3]: count3 command bit 1 (clear = {1, 0})
       o.latch       out_data[4]   OUT_LATCH: flags <= {cond_out[1:0]}
       o.fifo_op     out_data[5]   OUT_FIFO_WR_RD (RX: push comm)
       o.shift       out_data[8]   OUT_SHIFT (the bit is cond_out[0])
       o.count2_inc  out_data[9]   OUT_COUNT2_INC
       o.count2_dec  out_data[10]  OUT_COUNT2_DEC (with inc: clear)
       count3_lo     out_data[11]  OUT_COUNT3: command bit 0 (+ 1 = {0, 1})
       o.crc_clear   out_data[12]  OUT_CRC_CLEAR
       o.crc_update  out_data[13]  OUT_CRC_UPDATE
       o.host_irq    out_data[14]  OUT_HOST_INTERRUPT
       o.comm_load   out_data[16]  OUT_COMM_LOAD: the shift count restarts at 0
     ================================================================================== *)
  let count3_hi = o.pin_out.(3)       (* pin_out[3]: count3 command bit 1 (clear = {1, 0}) *)
  and count3_lo = o.count3 in         (* OUT_COUNT3: command bit 0 (+ 1 = {0, 1}) *)

  (* ==================================================================================
     Configuration (CFG0), one named field per bit group
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  (* FIFO_SRAM = 0 *)
                  (* COMM_LOAD_K = 0: OUT_COMM_LOAD only restarts the shift count here *)
                  flag_latch = true;                              (* FLAG_LATCH: OUT_LATCH stores {cond_out[1:0]}: F1 = in a frame, F0 = FCS good *)
                  shift_in_cond = true;                           (* SHIFT_IN_COND: the shifter takes cond_out[0]: the bit the FSM decided on *)
                  (* CRC_SRC_OUT = 0 (Shifter_input): CRC over the bit entering the shifter *)
                  (* CRC_XOR_OUT = 0 *)
                  crc_init_ones = true;                           (* CRC_INIT_ONES: the FCS starts from 0xFFFF *)
                  (* SEMA_SET_WINS = 0 *)
                  (* FIFO_DIR_TX = 0 (Rx): the FSM pushes comm, the host reads *)
                  crc_reflect = true;                             (* CRC_REFLECT: LSB first *)
                  crc_mode = Crc16;                               (* CRC_MODE = 2: 16 bits *)
                  (* IN_SYNC_SEL = 0 (Two_flops): RXC and RXD through the same two flops *)
                  (* COMM_LOAD_ONE = 0: a comm load sets the shift count to 0 *)
                  (* SHIFT_LOAD_ONE = 0, WRAP_PRELOAD = 0, COUNT_UP = 0 *)
                  latch_en = true;                                (* LATCH2: OUT_LATCH enabled *)
                  count3_en = true;                               (* COUNT3_EN: pin_out[3] is count3's second command bit (clear) *)
                  (* COUNT32 = 0 *)
                  (* SHIFT_24_EN = 0: comm shifts *)
                  shift_dir = Lsb_first;                          (* SHIFT_DIR = 1: LSB first: the newest bit enters at comm[7] *)
                  shift_en = true;                                (* SHIFT_EN *)
                  (* LATCH_IN_OUT = 0, CLR_NOT_LOAD = 0 *)
                  shift_in_sel = 3                                (* SHIFT_IN_SEL = 3 (unused: the input is cond_out[0]) *) }
  in

  (* The common tail of a frame start: St_flag's start leg and St_end both
     clear the CRC (the FCS starts from 0xFFFF again), count2 (the run of
     ones), count3 (the frame's byte count) and the shift count, so the
     next frame's first bit lands in a fresh shifter.  Written once here;
     each state keeps its own comments and adds its own outputs (latch,
     host_irq) around it. *)
  let restart =
    [ set o.crc_clear;
      set o.count2_inc; set o.count2_dec;                 (* count2 <= 0 *)
      set count3_hi;                                          (* count3 <= 0 *)
      set o.comm_load ]                                       (* shift count <= 0 *)
  in
  { name = "chroma_hdlc_rx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int []                           (* the receiver drives no pin: every UOk_SRC = PIN_OFF *)
  ; default_next = St_low                                          (* the default: arm *)

  (* ==================================================================================
     the defaults at the top of the Verilog always block: every output 0, cond_out 00
     ================================================================================== *)
  ; globals = []
  ; body = (function
      (* ==================================================================================
         LOW: the rest of RXC high: wait for RXC low (no byte to push).
         ================================================================================== *)
      | St_low ->
        when_ ~:rxc [ next St_high ]

      (* ==================================================================================
         HIGH: wait for RXC high, the rising edge: the bit; RXD picks ONE or ZERO.
         ================================================================================== *)
      | St_high ->
        if_ (rxc &: rxd) [ next St_one ]
        @@ when_ (rxc &: ~:rxd) [ next St_zero ]

      (* ==================================================================================
         ONE: a 1.  The sixth one in a row is not data (a flag or an abort): F6L;
         else shift a 1, feed the CRC, count2 + 1.
         ================================================================================== *)
      | St_one ->
        [ set o.cond_out0 ]                                    (* the bit shifted in *)
        @ if_ ones5 [ next St_f6l ]                                (* the sixth in a row: not data *)
          [ set o.shift; set o.crc_update; set o.count2_inc; next St_push ]   (* !ones5: shift a 1, feed the CRC, count2 + 1 *)

      (* ==================================================================================
         ZERO: a 0.  After five ones it is a stuff bit: dropped (count2 <= 0); else
         shift a 0, feed the CRC, count2 <= 0.
         ================================================================================== *)
      | St_zero ->
        [ clear o.cond_out0 ]
        @ if_ ones5                                                (* after five ones: a stuff bit, dropped *)
            [ set o.count2_inc; set o.count2_dec;          (* count2 <= 0 *)
              next St_low ]
          [ set o.shift; set o.crc_update;                 (* !ones5: shift a 0, feed the CRC ... *)
            set o.count2_inc; set o.count2_dec;            (* ... count2 <= 0 *)
            next St_push ]

      (* ==================================================================================
         PUSH: after a shift: at RXC low, a whole byte (eight bits) in a frame goes
         to the FIFO: push it, count3 + 1.
         ================================================================================== *)
      | St_push ->
        if_ (~:rxc &: shift_term &: f1)
          [ set o.fifo_op;                                     (* push it *)
            set count3_lo;                                     (* count3 + 1 *)
            next St_high ]
        @@ when_ (~:rxc &: ~:(shift_term &: f1)) [ next St_high ]  (* RXC low, not a byte: the next bit *)

      (* ==================================================================================
         F6L: six ones: the next bit decides; wait for RXC low.
         ================================================================================== *)
      | St_f6l ->
        when_ ~:rxc [ next St_f6h ]

      (* ==================================================================================
         F6H: ... and RXC high: the bit after six ones, 0 = a flag, 1 = an abort.
         ================================================================================== *)
      | St_f6h ->
        if_ (rxc &: ~:rxd) [ next St_flag ]                        (* 01111110: a flag *)
        @@ when_ (rxc &: rxd) [ next St_abort ]                    (* seven ones: an abort (or a line idling at 1) *)

      (* ==================================================================================
         FLAG: a flag ends a frame that holds bytes (END); else a frame starts
         here.
         ================================================================================== *)
      | St_flag ->
        [ set o.cond_out1;                                     (* F1 = in a frame *)
          o.cond_out0 <-- f0 ]                                     (* if (f0) cond_out[0] = 1: F0 kept *)
        @ if_ (f1 &: has_bytes) [ next St_end ]                    (* a frame with bytes ends *)
          ([ set o.latch ]                                     (* !(f1 && has_bytes): a frame starts here; flags <= {1, F0} *)
           @ restart                                               (* crc_clear, count2 <= 0, count3 <= 0, shift count <= 0 *)
           @ [ next St_low ])

      (* ==================================================================================
         END: the frame's FCS result (F0 <= FCS good), the host interrupt, and the
         next frame starts as FLAG's start leg.
         ================================================================================== *)
      | St_end ->
        [ set o.cond_out1;                                     (* F1 = in a frame (the closing flag opens the next one) *)
          o.cond_out0 <-- crc_ok;                                  (* if (crc_ok) cond_out[0] = 1: F0 = FCS good *)
          set o.latch; set o.host_irq ]
        @ restart                                                  (* crc_clear, count2 <= 0, count3 <= 0, shift count <= 0 *)
        @ [ next St_low ]                                          (* the Verilog's rxc and !rxc legs are identical: one unconditional leg *)

      (* ==================================================================================
         ABORT: seven ones: a frame with bytes reports F0 = 0 and an interrupt, and
         the receiver hunts for the next flag (F1 = 0).
         ================================================================================== *)
      | St_abort ->
        [ clear o.cond_out1;                                     (* F1 = 0: hunt for a flag *)
          clear o.cond_out0 ]                                    (* F0 = 0: the frame is bad *)
        @ if_ (f1 &: has_bytes)                                    (* an aborted frame: report it *)
            [ set o.latch; set o.host_irq; next St_low ]
            [ set count3_hi; set o.comm_load; next St_low ]  (* !(f1 && has_bytes): idle ones: no stray byte may build up *))
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"hdlc_rx.ml" chroma
