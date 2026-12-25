(* ==================================================================================
   PRISM HDLC transmitter Chroma (v1, 2026-10-01: 11 states)

   A synchronous bit-oriented HDLC / SDLC transmitter: it drives the
   transmit clock and data, idles with flags (0x7E), and on a host start
   sends one frame from the TX FIFO with zero insertion after five ones,
   the 16-bit FCS (CRC-16 / X.25: reflected 0x1021, preset 0xFFFF,
   complemented, low byte first) and a closing flag, then interrupts.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_out.(0)     uo_out[3]     TXC: transmit clock (data changes on its falling edge)
     cond_out0       uo_out[2]     TXD: transmit data

   No RTL support beyond the generic datapath.  The hardware bit-stuff unit
   (CFG3[14]) stuffs after a run of equal bits of either value (CAN); HDLC
   stuffs only after ones, so count2 counts the ones sent (COMPARE = 4: the
   fifth one in a row) and the FSM sends the stuff bit itself.  TXD is
   cond_out[0]: the shifter's output bit in the bit states, 0 in the stuff
   bit's states (the shifter holds meanwhile).  Bits go LSB first.

   Bit clock: count1 counts up and wraps at PRELOAD (= half a bit - 1), a
   free-running tick that alternates the clock's low and high halves.

     St_lo / St_hi:  one bit, TXC low then high; at the falling edge a 1 goes to
                     St_one, a 0 clears count2 and goes to St_adv.  The CRC takes
                     the bit in St_lo, except in the FCS (F1)
     St_one:         the fifth one in a row outside the flags -> a stuff bit
                     (St_slo / St_shi, TXD = 0, count2 <= 0); else count2 + 1
     St_adv:         the next bit of the byte (shift), or at the byte's end St_byte
     St_byte:        by phase: St_data, St_fcs, else (INC) St_flagb
     St_flagb:       a flag went out: a host start with a frame in the FIFO pops
                     its first byte (CRC preset, count2 <= 0, phase = data), else
                     the next flag
     St_data:        the next byte, or at an empty FIFO the FCS's low byte
     St_fcs:         its high byte, then the closing flag and the interrupt

   Phases in the flags (OUT_LATCH, CFG0[29]): {F1, F0} = 00 flags, 01 data,
   10 first FCS byte, 11 second FCS byte.  The frame ends where the FIFO
   runs empty, so the host writes the whole frame before it starts it: up
   to 16 bytes in the flop FIFO, longer frames in the shard's SRAM FIFO
   (CFG0 bit 31, 2 KB).

   Host set-up (see HdlcTxTest): CFG1 = in_prev1 <- host_in[0] (8 << 4);
   COMPARE = 4; PRELOAD = half a bit - 1; CONST K0 = 0x7E; CRC_POLY =
   0x8408.  Per frame: write the bytes (address, control, information) into
   the FIFO, then toggle host_in[0] (REG_TOGGLE); the interrupt comes with
   the closing flag.

   Not in v1: aborts on an underrun (the host fills the FIFO first), the
   32-bit FCS, NRZI, mark idle, an external transmit clock.

   The Hardcaml rendering of chromas/chroma_hdlc_tx.v.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the state numbering;
   INC leg: St_byte -> St_flagb, which always exits)
   ================================================================================== *)
module States = struct
  type t =
    | St_init     (* ST_INIT  = 0:  the first flag, the bit clock from 0, phase = flags *)
    | St_lo       (* ST_LO    = 1:  TXC low (the CRC takes the bit) *)
    | St_hi       (* ST_HI    = 2:  TXC high; at the falling edge: a 1 or a 0 *)
    | St_one      (* ST_ONE   = 3:  a 1 went out: the fifth one in a row is followed by a stuff bit *)
    | St_slo      (* ST_SLO   = 4:  the stuff bit, TXC low *)
    | St_shi      (* ST_SHI   = 5:  the stuff bit, TXC high *)
    | St_adv      (* ST_ADV   = 6:  the next bit of the byte, or the byte's end *)
    | St_byte     (* ST_BYTE  = 7:  the byte's end, by phase *)
    | St_flagb    (* ST_FLAGB = 8:  (INC) a flag went out: start a frame or send another flag *)
    | St_data     (* ST_DATA  = 9:  a data byte went out: the next one, or the FCS *)
    | St_fcs      (* ST_FCS   = 10: an FCS byte went out: the second one, or the closing flag *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let shift_data = i.shift_data       (* in_data[7]:  the bit on the pin (comm[0]) *)
  and host0 = i.host_in0              (* in_data[8]:  start toggle *)
  and tick = i.count1_term            (* in_data[10]: count1_term: the half-bit tick *)
  and ones4 = i.count2_cmp            (* in_data[11]: count2 >= COMPARE (4 ones before this one) *)
  and f0 = i.latched_in0              (* in_data[12]: phase bit 0 *)
  and f1 = i.latched_in1              (* in_data[13]: phase bit 1 (the FCS) *)
  and shift_term = i.shift_term       (* in_data[14]: the byte's last bit is on the pin *)
  and in_prev1 = i.slot.(1)           (* in_data[17]: host_in[0] at the last start *)
  and fifo_empty = i.fifo_e in        (* in_data[20] *)

  (* ==================================================================================
     Outputs (the out_data bits this chroma drives)
       txc           out_data[0]   pin_out[0]: TXC
       o.latch       out_data[4]   OUT_LATCH: phase <= {cond_out[1:0]}
       o.fifo_op     out_data[5]   OUT_FIFO_WR_RD (TX: pop into comm)
       o.count1_step out_data[6]   OUT_COUNT1_INC_DEC (the bit clock runs in every state)
       count1_clear  out_data[7]   OUT_COUNT1_CLEAR_LOAD
       o.shift       out_data[8]   OUT_SHIFT
       o.count2_inc  out_data[9]   OUT_COUNT2_INC
       o.count2_dec  out_data[10]  OUT_COUNT2_DEC (with inc: clear)
       o.crc_clear   out_data[12]  OUT_CRC_CLEAR
       o.crc_update  out_data[13]  OUT_CRC_UPDATE
       o.host_irq    out_data[14]  OUT_HOST_INTERRUPT
       o.comm_load   out_data[16]  OUT_COMM_LOAD (K0 = the flag)
       o.load_crc    out_data[17]  OUT_LOAD_CRC: comm <= the next FCS byte
     ================================================================================== *)
  let txc = o.pin_out.(0)             (* pin_out[0]: TXC *)
  and count1_clear = o.count1_load in (* OUT_COUNT1_CLEAR_LOAD (CLR_NOT_LOAD: it clears) *)

  (* ==================================================================================
     Configuration (CFG0), one named field per bit group
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  (* FIFO_SRAM = 0 *)
                  comm_load_k = true;                             (* COMM_LOAD_K: OUT_COMM_LOAD loads constant K0 = 0x7E (the flag) *)
                  flag_latch = true;                              (* FLAG_LATCH: OUT_LATCH stores {cond_out[1:0]}: the phase *)
                  (* SHIFT_IN_COND = 0 *)
                  crc_src = Shifter_output;                       (* CRC_SRC_OUT: CRC over the bit on the pin (the shifter's output) *)
                  crc_xor_out = true;                             (* CRC_XOR_OUT: the FCS goes out complemented *)
                  crc_init_ones = true;                           (* CRC_INIT_ONES: preset 0xFFFF *)
                  (* SEMA_SET_WINS = 0 *)
                  fifo_dir = Tx;                                  (* FIFO_DIR_TX: TX: the host writes, the FSM pops *)
                  crc_reflect = true;                             (* CRC_REFLECT: LSB first, low byte first *)
                  crc_mode = Crc16;                               (* CRC_MODE = 2: 16 bits *)
                  (* IN_SYNC_SEL = 0 (Two_flops) *)
                  comm_load_one = true;                           (* COMM_LOAD_ONE: a loaded byte's first bit is on the pin at once *)
                  (* SHIFT_LOAD_ONE = 0 *)
                  wrap_preload = true;                            (* WRAP_PRELOAD: count1 wraps at PRELOAD: a periodic half-bit tick *)
                  count_up = true;                                (* COUNT_UP *)
                  latch_en = true;                                (* LATCH2: OUT_LATCH enabled *)
                  (* COUNT3_EN = 0, COUNT32 = 0 *)
                  (* SHIFT_24_EN = 0: comm shifts *)
                  shift_dir = Lsb_first;                          (* SHIFT_DIR = 1: LSB first *)
                  shift_en = true;                                (* SHIFT_EN *)
                  (* LATCH_IN_OUT = 0 *)
                  clr_not_load = true;                            (* CLR_NOT_LOAD: OUT_COUNT1_CLEAR_LOAD clears: the bit clock starts at enable *)
                  shift_in_sel = 3                                (* SHIFT_IN_SEL = 3 (unused: nothing is shifted in) *) }
  in
  { name = "chroma_hdlc_tx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Cond_out 0;            (* UO2_SRC = PIN_COND0: TXD *)
                                        3, Pin_out 0 ]            (* UO3_SRC = PIN_OUT0:  TXC; the other UOk_SRC = PIN_OFF *)
  ; default_next = St_init                                         (* the default: arm *)

  (* ==================================================================================
     the defaults at the top of the Verilog always block: every output 0 except
     count1_step, cond_out 00
     ================================================================================== *)
  ; globals = [ set o.count1_step ]                            (* the bit clock runs in every state *)
  ; body = (function
      (* ==================================================================================
         INIT: the first flag, phase = flags, the bit clock from 0.
         ================================================================================== *)
      | St_init ->
        [ set o.comm_load;                                     (* K0 = 0x7E: the first flag *)
          set count1_clear;                                    (* the bit clock from 0 *)
          set o.latch;                                         (* phase 00 *)
          next St_lo ]                                             (* the Verilog's tick and !tick legs are identical: one unconditional leg *)

      (* ==================================================================================
         LO: TXC low: the CRC takes the bit (not in the FCS).
         ================================================================================== *)
      | St_lo ->
        [ o.cond_out0 <-- shift_data ]                             (* if (shift_data) cond_out[0] = 1: TXD = the bit *)
        @ if_ (tick &: ~:f1) [ set o.crc_update; next St_hi ]  (* a data / flag bit: into the CRC *)
        @@ when_ (tick &: f1) [ next St_hi ]                       (* an FCS bit: not into the CRC *)

      (* ==================================================================================
         HI: TXC high; the falling edge ends the bit: a 1 goes to ONE, a 0 clears
         count2 and goes to ADV.
         ================================================================================== *)
      | St_hi ->
        [ set txc;
          o.cond_out0 <-- shift_data ]                             (* if (shift_data) cond_out[0] = 1 *)
        @ if_ (tick &: shift_data) [ next St_one ]                 (* a 1 *)
        @@ when_ (tick &: ~:shift_data)
             [ set o.count2_inc; set o.count2_dec;         (* a 0: the run of ones ends *)
               next St_adv ]

      (* ==================================================================================
         ONE: a 1 went out.  The fifth one in a row outside the flags is followed
         by a stuff bit (SLO / SHI, TXD = 0, count2 <= 0); else count2 + 1.
         ================================================================================== *)
      | St_one ->
        [ set o.cond_out0 ]                                    (* (it is still on the pin) *)
        @ if_ (ones4 &: (f0 |: f1))                                (* the fifth one in a row, outside the flags: a stuff bit *)
            [ set o.count2_inc; set o.count2_dec;          (* count2 <= 0 *)
              next St_slo ]
            [ set o.count2_inc;                                (* !(ones4 && (f0 || f1)): count2 + 1 *)
              next St_adv ]

      (* ==================================================================================
         SLO: the stuff bit: TXD = 0, the shifter holds; TXC low.
         ================================================================================== *)
      | St_slo ->
        when_ tick [ next St_shi ]

      (* ==================================================================================
         SHI: the stuff bit, TXC high.
         ================================================================================== *)
      | St_shi ->
        [ set txc ]
        @ when_ tick [ next St_adv ]

      (* ==================================================================================
         ADV: the next bit of the byte (shift), or at the byte's end BYTE.
         ================================================================================== *)
      | St_adv ->
        [ o.cond_out0 <-- shift_data ]                             (* if (shift_data) cond_out[0] = 1 *)
        @ if_ ~:shift_term [ set o.shift; next St_lo ]         (* the next bit of the byte *)
          [ next St_byte ]                                         (* shift_term: the byte's end *)

      (* ==================================================================================
         BYTE: the byte's end: what comes next depends on the phase: DATA, FCS,
         else (INC) FLAGB.
         ================================================================================== *)
      | St_byte ->
        [ o.cond_out0 <-- shift_data ]                             (* if (shift_data) cond_out[0] = 1 *)
        @ if_ (f0 &: ~:f1) [ next St_data ]                        (* data *)
        @@ elif f1 [ next St_fcs ]                                 (* FCS *)
        @@ [ next St_flagb ]                                       (* (INC) flags *)

      (* ==================================================================================
         FLAGB: a flag went out: a host start with a frame in the FIFO pops its
         first byte (CRC preset, count2 <= 0, phase = data), else the next flag.
         ================================================================================== *)
      | St_flagb ->
        [ clear o.cond_out1;
          set o.cond_out0 ]                                    (* phase 01 (latched on a start) *)
        @ if_ ((host0 ^: in_prev1) &: ~:fifo_empty)                (* a host start with a frame in the FIFO *)
            [ set o.fifo_op;                                   (* pop its first byte *)
              set o.crc_clear;                                 (* CRC preset *)
              set o.count2_inc; set o.count2_dec;          (* count2 <= 0 *)
              set o.latch;                                     (* phase = data *)
              next St_lo ]
            [ set o.comm_load;                                 (* !((host0 ^ in_prev1) && !fifo_empty): K0 = 0x7E, the next flag *)
              next St_lo ]

      (* ==================================================================================
         DATA: a data byte went out: the next byte, or at an empty FIFO the FCS's
         low byte.
         ================================================================================== *)
      | St_data ->
        [ set o.cond_out1;
          clear o.cond_out0 ]                                    (* phase 10 (latched at the FCS) *)
        @ if_ ~:fifo_empty [ set o.fifo_op; next St_lo ]       (* the next byte *)
          [ set o.load_crc; set o.latch; next St_lo ]      (* fifo_empty: the frame's end: the FCS's low byte *)

      (* ==================================================================================
         FCS: an FCS byte went out: its high byte, then the closing flag and the
         interrupt.
         ================================================================================== *)
      | St_fcs ->
        [ o.cond_out1 <-- ~:f0;                                    (* if (!f0) cond_out = 11: phase 10 -> 11, 11 -> 00 *)
          o.cond_out0 <-- ~:f0 ]
        @ if_ ~:f0 [ set o.load_crc; set o.latch; next St_lo ]                   (* the high byte *)
          [ set o.comm_load; set o.latch; set o.host_irq; next St_lo ]        (* f0: the closing flag *))
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"hdlc_tx.ml" chroma
