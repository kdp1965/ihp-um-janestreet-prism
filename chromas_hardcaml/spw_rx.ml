(* ==================================================================================
   PRISM SpaceWire receiver Chroma (2026-09-29: 15 states)

   The receive half of a SpaceWire link (ECSS-E-ST-50-12C) on one shard:
   the bits of a Data-Strobe pair, the characters and their parity, data
   into the FIFO, an FCT as a semaphore for the transmitting shard, the
   ends of packets, the link errors.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[1]     ui_in[1]      D
     prism_in[2]     ui_in[2]      S

   Bits: the sampler is clocked by D xor S (CFG3 edge code 3: input 1 xor
   input 2, either edge); on every bit it sets "edge pending", clears
   count1 and adds one to count2.  The FSM shifts D in, which clears the
   flag.  count1 counts up and wraps at PRELOAD: its terminal count is "no
   bit for PRELOAD + 1 clocks", the disconnect time-out (850 ns: PRELOAD =
   50 at 60 MHz).  count2 counts the bits of a data character (COMPARE = 8).

   The link (the passive end of it): a link starts on a quiet line, so its
   first bit is the first bit of a NULL.  QUIET waits for the time-out
   whatever the line does, FIRST for that first bit; from then on
   pin_out[1] is up, which the transmitting shard reads as its input 26 and
   starts to send.  Any error takes the receiver back to QUIET: the
   transmitter stops, the other end sees the silence and restarts, and the
   link forms again without the host.

   Characters (LSB first, the newest bit is comm[7]):
     P 0 d0 .. d7   data: the byte goes to the FIFO
     P 1 0 0        FCT: the semaphore for the other shard (its credit)
     P 1 0 1 / 1 0  EOP / EEP: a mark in the FIFO, host interrupt
     P 1 1 1        ESC: the next character must be an FCT (a NULL)
   Parity: the CRC unit with the polynomial 0x80 is a parity accumulator
   (chroma_spw_tx.v); it takes every bit, is checked after the flag (odd:
   CRC_EXPECTED = 0x80) and cleared there.

   The FIFO is 8 bits wide and a packet's end is a ninth value, so the
   stream is escaped with K3 (0xF0 here):
     data other than K3   the byte
     data equal to K3     K3, K3
     EOP                  K3, K0 (0x00)
     EEP                  K3, K2 (0x01)
   The latch FIFO has one write bus: two pushes of different values must be
   three clocks apart (prism_fifo.v).  Both bytes of an escape go the same
   way, the first push, two clocks in MARK and MARK2, the second in PUSH2.

   Errors: wrong parity, anything but an FCT after an ESC (time-codes are
   not taken), no bit for the time-out.  Each one interrupts the host and
   adds one to count3, the number of links lost.

   Host side: CFG2 = 15 | 12 << 4 | 11 << 8 | 13 << 12 (inputs 16-19: edge
   pending, comm[7], comm[6], comm == K3); CFG3 = SMP_EN | SMP_SRC(1) | edge
   code 3 | SMP_TIMER | SMP_CNT2; CONST = 0xF0010000 (K3 escape, K2 EEP, K0
   EOP); CRC_POLY = 0x80, CRC_EXPECTED = 0x80; PRELOAD = 50; COMPARE = 8.
   The bit period must be 4 clocks or more.

   The Hardcaml rendering of chromas/chroma_spw_rx.v (15 states).  The
   bare "else next_state = <the next state>" legs of CHK, DCHK, CDEC and
   CDEC2 are the hardware's inc (`inc` below), as yosys-prism lays them
   out: the state's default outputs, and the successor returns here when
   it matches nothing (which none of these successors can do).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog case order =
   the localparam values STATE_QUIET = 0 ... STATE_CDEC3 = 14)
   ================================================================================== *)
module States = struct
  type t =
    | Quiet       (* STATE_QUIET = 0:  no link: wait until the line has been quiet *)
    | First       (* STATE_FIRST = 1:  the first bit of a link *)
    | P           (* STATE_P     = 2:  bit 0: the parity bit *)
    | F           (* STATE_F     = 3:  bit 1: the flag *)
    | Chk         (* STATE_CHK   = 4:  parity, and which kind *)
    | Dchk        (* STATE_DCHK  = 5:  data: eight bits? *)
    | Mark        (* STATE_MARK  = 6:  an escape's first byte is in: two clocks ... *)
    | Mark2       (* STATE_MARK2 = 7 *)
    | Push2       (* STATE_PUSH2 = 8:  ... then its second byte *)
    | D           (* STATE_D     = 9:  a data bit *)
    | C0          (* STATE_C0    = 10: control bit 0 *)
    | C1          (* STATE_C1    = 11: control bit 1 *)
    | Cdec        (* STATE_CDEC  = 12: an FCT? *)
    | Cdec2       (* STATE_CDEC2 = 13: an ESC?  after one, an error *)
    | Cdec3       (* STATE_CDEC3 = 14: the end of a packet: the escape value *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let timeout = i.count1_term         (* in_data[10]: count1_term: no bit for PRELOAD + 1 clocks *)
  and after_esc = i.latched_in1       (* in_data[13]: flag (cond_out[1]): the character before was an ESC *)
  and is_eep = i.latched_in0          (* in_data[12]: flag (cond_out[0]): the mark is an EEP *)
  and byte_in = i.count2_cmp          (* in_data[11]: count2 >= COMPARE (8): the bits of a data character *)
  and pending = i.slot.(0)            (* in_data[16]: slot: the sampler saw a bit *)
  and c1 = i.slot.(1)                 (* in_data[17]: slot comm[7]: the newest bit (the flag, control bit 1) *)
  and c0 = i.slot.(2)                 (* in_data[18]: slot comm[6]: the one before (control bit 0) *)
  and is_escape = i.slot.(3)          (* in_data[19]: slot: comm == K3 *)
  and parity_odd = i.crc_ok in        (* in_data[22]: crc_ok (CRC_EXPECTED = 0x80) *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma)
     ================================================================================== *)
  let link = o.pin_out.(1)            (* out_data[1]:  pin_out[1]: a link is coming in (the other shard's input 26) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: store the flags *)
  and fifo_push = o.fifo_op           (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_step = o.count1_step     (* out_data[6]:  OUT_COUNT1_INC_DEC: the time-out counts in every state *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT (it clears "edge pending") *)
  and count2_inc = o.count2_inc       (* out_data[9]:  with the decrement: clear count2 *)
  and count2_dec = o.count2_dec       (* out_data[10] *)
  and count3_inc = o.count3           (* out_data[11]: OUT_COUNT3: one more link lost *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: the bit shifted in *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 *)
  and sema_set = o.sema_set           (* out_data[19]: OUT_SEMA_SET: an FCT for the transmitter *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1 *)
  and eep_flag = o.cond_out0          (* cond_out[0]: the "EEP" flag OUT_LATCH stores *)
  and esc_flag = o.cond_out1 in       (* cond_out[1]: the "after an ESC" flag *)

  (* ==================================================================================
     Configuration (ctrl_reg = CFG0), the Verilog localparams:
       SHIFT_IN_SEL   1    D on ui_in[1]
       MSHIFT_EN      0
       CLR_NOT_LOAD   1    the sampler's timer action clears count1
       LATCH_IN_OUT   0
       SHIFT_EN       1
       SHIFT_DIR      1    LSB first: the newest bit enters at comm[7]
       SHIFT_24_EN    0
       COUNT32        0
       COUNT3_EN      0
       LATCH2         1    OUT_LATCH enabled: the two flags
       COUNT_UP       1    count1 counts up from the last bit ...
       WRAP_PRELOAD   1    ... to PRELOAD: the time-out
       SHIFT_LOAD_ONE 0
       COMM_LOAD_ONE  0    a comm load sets its shift count to 0
       IN_SYNC_SEL    0
       CRC_MODE       1    CRC8: with the polynomial 0x80, the parity
       CRC_REFLECT    0
       FIFO_DIR_TX    0    the FSM pushes
       SEMA_SET_WINS  0
       CRC_INIT_ONES  0
       CRC_XOR_OUT    0
       CRC_SRC_OUT    0    the parity is over the bits shifted in
       SHIFT_IN_COND  0
       FLAG_LATCH     1    OUT_LATCH stores {cond_out[1], cond_out[0]}: after an ESC, EEP
       COMM_LOAD_K    1    OUT_COMM_LOAD takes K[{out20, out18}]
       FIFO_SRAM      0    the host may OR CFG_FIFO_SRAM in
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 1                (* SHIFT_IN_SEL = 1: D on ui_in[1] *)
                ; clr_not_load = true             (* CLR_NOT_LOAD: the sampler's timer action clears count1 *)
                ; shift_en = true                 (* SHIFT_EN *)
                ; shift_dir = Lsb_first           (* SHIFT_DIR = 1: LSB first: the newest bit enters at comm[7] *)
                ; latch_en = true                 (* LATCH2: OUT_LATCH enabled: the two flags *)
                ; count_up = true                 (* COUNT_UP: count1 counts up from the last bit ... *)
                ; wrap_preload = true             (* WRAP_PRELOAD: ... to PRELOAD: the time-out *)
                ; crc_mode = Crc8                 (* CRC_MODE = 1: CRC8: with the polynomial 0x80, the parity *)
                ; fifo_dir = Rx                   (* FIFO_DIR_TX = 0: the FSM pushes *)
                ; crc_src = Shifter_input         (* CRC_SRC_OUT = 0: the parity is over the bits shifted in *)
                ; flag_latch = true               (* FLAG_LATCH: OUT_LATCH stores {cond_out[1], cond_out[0]}: after an ESC, EEP *)
                ; comm_load_k = true }            (* COMM_LOAD_K: OUT_COMM_LOAD takes K[{out20, out18}] *)
  in
  { name = "chroma_spw_rx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int []                              (* PINMUX = {7{PIN_OFF}}: no pin driven *)
  ; default_next = Quiet                                              (* default: next_state = STATE_QUIET *)
  ; globals = [ set link                                              (* link = 1 in every state but the error ones *)
              ; set count1_step ]                                     (* the time-out counts in every state *)

  (* ==================================================================================
     the other defaults: every output 0, cond_out[0] = 0 (the "EEP" flag
     OUT_LATCH stores), cond_out[1] = 0 (the "after an ESC" flag)
     ================================================================================== *)
  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         QUIET: whatever is on the line is not ours: wait for silence.
         ================================================================================== *)
      | Quiet ->
        [ clear link ]
        @ if_ pending                                                 (* (the latch clears the flag, and the two flags of the FSM) *)
            [ set latch; next Quiet ]
        @@ when_ timeout [ next First ]

      (* ==================================================================================
         FIRST: both lines quiet: the first bit of a NULL; parity and flags from
         zero, whatever the link before left in them.
         ================================================================================== *)
      | First ->
        [ clear link; set crc_clear; set latch ]
        @ when_ pending
            [ clear crc_clear
            ; clear latch
            ; set shift_en
            ; set crc_update
            ; next F ]

      (* ==================================================================================
         P: bit 0: the parity bit, the first of the two bits every character
         starts with.
         ================================================================================== *)
      | P ->
        if_ pending [ set shift_en; set crc_update; next F ]
        @@ when_ timeout                                              (* the link is gone *)
             [ clear link; set host_irq; set count3_inc; next Quiet ]

      (* ==================================================================================
         F: bit 1: the flag.
         ================================================================================== *)
      | F ->
        if_ pending [ set shift_en; set crc_update; next Chk ]
        @@ when_ timeout                                              (* the link is gone *)
             [ clear link; set host_irq; set count3_inc; next Quiet ]

      (* ==================================================================================
         CHK: the flag is c1; the parity up to it must be odd.
         ================================================================================== *)
      | Chk ->
        [ set crc_clear                                           (* (else: a data character, its bits counted from zero) *)
        ; set count2_inc
        ; set count2_dec ]
        @ if_ (~:parity_odd |: (after_esc &: ~:c1))                   (* parity, or data after an ESC *)
            [ clear crc_clear
            ; clear count2_inc
            ; clear count2_dec
            ; clear link
            ; set host_irq
            ; set count3_inc
            ; next Quiet ]
        @@ elif c1                                                    (* a control character *)
             [ set crc_clear
             ; clear count2_inc
             ; clear count2_dec
             ; next C0 ]
        @@ [ inc ]                                                    (* else: next_state = STATE_DCHK (the inc) *)

      (* ==================================================================================
         DCHK: data: eight bits?
         ================================================================================== *)
      | Dchk ->
        [ set fifo_push ]                                         (* (else: the escape value itself, the first of two) *)
        @ if_ ~:byte_in
            [ clear fifo_push; next D ]
        @@ elif (byte_in &: ~:is_escape)                              (* the byte *)
             [ set fifo_push; next P ]
        @@ [ inc ]                                                    (* else: next_state = STATE_MARK (the inc) *)

      (* ==================================================================================
         MARK: the FIFO's write bus holds still.
         ================================================================================== *)
      | Mark ->
        [ next Mark2 ]

      (* ==================================================================================
         MARK2: the second of the two clocks the write bus holds still; then PUSH2.
         ================================================================================== *)
      | Mark2 ->
        [ next Push2 ]

      (* ==================================================================================
         PUSH2: the second byte.
         ================================================================================== *)
      | Push2 ->
        [ set fifo_push; next P ]

      (* ==================================================================================
         D: a data bit.
         ================================================================================== *)
      | D ->
        if_ pending [ set shift_en; set crc_update; next Dchk ]
        @@ when_ timeout                                              (* the link is gone *)
             [ clear link; set host_irq; set count3_inc; next Quiet ]

      (* ==================================================================================
         C0: control bit 0, the first of the control-character states.
         ================================================================================== *)
      | C0 ->
        if_ pending [ set shift_en; set crc_update; next C1 ]
        @@ when_ timeout                                              (* the link is gone *)
             [ clear link; set host_irq; set count3_inc; next Quiet ]

      (* ==================================================================================
         C1: control bit 1.
         ================================================================================== *)
      | C1 ->
        if_ pending [ set shift_en; set crc_update; next Cdec ]
        @@ when_ timeout                                              (* the link is gone *)
             [ clear link; set host_irq; set count3_inc; next Quiet ]

      (* ==================================================================================
         CDEC: c0 c1: 00 FCT, 01 EOP, 10 EEP, 11 ESC.
         ================================================================================== *)
      | Cdec ->
        if_ (~:after_esc &: ~:c0 &: ~:c1)                             (* an FCT: credit for the transmitter *)
          [ set sema_set; set latch; next P ]
        @@ elif (~:c0 &: ~:c1)                                        (* the FCT of a NULL (the flags: both 0) *)
             [ set latch; next P ]
        @@ [ inc ]                                                    (* else: next_state = STATE_CDEC2 (the inc) *)

      (* ==================================================================================
         CDEC2: an ESC?  after one, an error.
         ================================================================================== *)
      | Cdec2 ->
        [ esc_flag <-- (c0 &: c1)                                     (* "after an ESC" for the next character *)
        ; eep_flag <-- c0                                             (* "EEP" for the mark *)
        ; set latch                                               (* (else: the end of a packet, the escape value first) *)
        ; set comm_load
        ; set ksel0
        ; set ksel1 ]                                             (* K3 *)
        @ if_ after_esc                                               (* after an ESC only the FCT is legal *)
            [ clear latch
            ; clear comm_load
            ; clear ksel0
            ; clear ksel1
            ; clear link
            ; set host_irq
            ; set count3_inc
            ; next Quiet ]
        @@ elif (c0 &: c1)                                            (* an ESC *)
             [ set latch
             ; clear comm_load
             ; clear ksel0
             ; clear ksel1
             ; next P ]
        @@ [ inc ]                                                    (* else: next_state = STATE_CDEC3 (the inc) *)

      (* ==================================================================================
         CDEC3: the escape value goes in; which end it is comes after it.
         ================================================================================== *)
      | Cdec3 ->
        if_ is_eep
          [ set fifo_push
          ; set comm_load
          ; set ksel1                                             (* K2: EEP *)
          ; set host_irq
          ; next Mark ]
        @@ when_ ~:is_eep
             [ set fifo_push
             ; set comm_load                                      (* K0: EOP *)
             ; set host_irq
             ; next Mark ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"spw_rx.ml" chroma
