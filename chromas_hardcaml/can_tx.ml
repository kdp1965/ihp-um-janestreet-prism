(* ==================================================================================
   PRISM CAN 2.0A transmitter Chroma (v1, 2026-09-28: 13 states)

   Sends one standard data frame from the TX FIFO, with bit-level
   arbitration, hardware bit stuffing, the CRC-15 from the CRC unit and
   the ACK check.  TXD is uo_out[2] = the shifter's output bit through the
   stuff unit (pinmux code 6): 1 = recessive, 0 = dominant, straight to a
   transceiver's TXD.  RXD (the bus) is ui_in[3], shared with chroma_can_rx
   when both run fractured (the board ANDs the two TXDs).

   The host packs the frame as a bit stream into the FIFO: {SOF = 0,
   ID[10:4]}, {ID[3:0], RTR, IDE, r0, DLC3}, {DLC[2:0], data...}, i.e. the
   19 header bits followed by the data bits, MSB first, the last byte
   padded; and writes LIMIT3 = 19 + 8 * DLC - 1 (the bits before the CRC,
   less one: the count is checked before the last bit's step).  A host_in[0]
   toggle (REG_TOGGLE) starts the frame.

   Bit clock: count1 counts up and wraps at PRELOAD (= one bit time - 1);
   it is cleared at the start so the first tick ends the SOF, and never
   resynchronised (the transmitter is the bus's clock while it sends).  At
   every tick Txw checks arbitration / bit errors (we sent recessive, the
   bus is dominant -> Done with F1 = lost) and Txa moves the shifter: a
   plain shift, or at a byte boundary (shift_term) or the end of a field
   (count3 at its limit) the next byte from the FIFO / the CRC / the tail.
   The bit-stuff unit (CFG3[14] | [15], COMPARE = 4) inserts stuff bits in
   hardware: input 31 says one is due at the next move, and Txa then just
   shifts (the unit holds the shifter and sends the complement instead);
   input 30 (holding) lets Delim / Done redo a comm load the unit held.

   CRC: count3 counts the frame bits against the host's limit; at the
   limit the CRC unit's high byte is loaded into comm (OUT_LOAD_CRC), then
   its low byte at the byte boundary, and count3 counts the CRC bits (limit
   K2 = 14, checked before the last bit's step); the CRC unit is not fed
   while its bits go out.  Then comm <= K1 = 0xFF (recessive), the
   delimiter, the ACK slot (sampled: F0 = acknowledged), and K3 = 11
   recessive ticks (ACK delimiter, EOF, IFS); the host interrupt ends the
   frame and FLAGS shows F0 (acked) and F1 (lost arbitration or bit error;
   the FIFO still holds the rest of the frame: flush and retry).

   Host set-up (see test_can_tx): CFG1 = in_prev1 <- host_in[0] (8 << 4);
   CFG3 = STUFF_EN | STUFF_TX; CONST = {11, 14, 0xFF, 0}; COMPARE = 4;
   PRELOAD = bit - 1; COMM = 0xFF before enabling (the pin follows comm, and
   an idle bus is recessive); LIMIT3 = 19 + 8 * DLC - 1 per frame;
   CRC_POLY = 0x8B32.

   Not in v1: bus-idle detection before starting (the host starts it),
   retransmission, error frames, extended / remote frames.

   The Hardcaml rendering of chromas/chroma_can_tx.v.  Txa, Txs and Pop
   each have three legs: the compiler lays the "else" onto the inc bit
   (the next declared state follows, and the chain is sound).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

module States = struct
  type t =
    | Idle      (* a host_in[0] toggle: pop the first byte, start the bit clock *)
    | Txw       (* one bit: at the tick check the bus against what we sent *)
    | Txa       (* stuff bit due / a boundary / (inc) a plain shift *)
    | Txs       (* CRC field: its boundaries and plain bits; else (inc) a data bit *)
    | Txs2      (* a data bit: shift, CRC, count *)
    | Pop       (* a boundary: end of the frame bits / (inc) next byte *)
    | Popb      (* the next byte from the FIFO *)
    | Popc      (* CRC field boundary: its low byte, or the delimiter *)
    | Delim     (* the CRC delimiter (comm = 0xFF) *)
    | Acks      (* the ACK slot: sample the bus *)
    | Tail      (* ACK delimiter, EOF, IFS: 11 ticks *)
    | Tailc     (* count the tail ticks against K3 *)
    | Done      (* frame over (or lost): interrupt *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (by their meaning in this chroma)
     ================================================================================== *)
  let rxd = i.pin_in.(3)              (* in_data[3]: the bus (1 = recessive) *)
  and shift_data = i.shift_data       (* in_data[7]: the bit on the pin (a stuff bit while the unit holds) *)
  and host0 = i.host_in0              (* in_data[8]: the start toggle *)
  and tick = i.count1_term            (* in_data[10]: the bit clock's tick *)
  and f1 = i.latched_in1              (* in_data[13]: flag 1 = CRC field (or lost, at the end) *)
  and shift_term = i.shift_term       (* in_data[14]: a byte boundary *)
  and in_prev1 = i.slot.(1)           (* in_data[17]: host_in[0] at the last start *)
  and count3_cmp = i.slot_hi.(1)      (* in_data[29]: count3 >= limit *)
  and hold = i.slot_hi.(2)            (* in_data[30]: the stuff unit is holding a comm load *)
  and due = i.slot_hi.(3) in          (* in_data[31]: the next move would be a stuff bit *)

  (* ==================================================================================
     Outputs (by their meaning)
     ================================================================================== *)
  let count3_hi = o.pin_out.(3)       (* out_data[3]: count3 command bit 1 (CFG0 count3_en) *)
  and latch = o.latch                 (* out_data[4]: OUT_LATCH, flags <= {cond_out[1:0]} *)
  and fifo_pop = o.fifo_op            (* out_data[5]: OUT_FIFO_WR_RD (TX: pop into comm) *)
  and count1_step = o.count1_step     (* out_data[6]: OUT_COUNT1_INC_DEC, the bit clock runs in every state *)
  and count1_clear = o.count1_load    (* out_data[7]: OUT_COUNT1_CLEAR_LOAD clears (clr_not_load) *)
  and shift = o.shift                 (* out_data[8]: OUT_SHIFT *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3, command bit 0 *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR (also restarts the stuff unit's run) *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD (K[{ksel1, ksel0}]) *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC, comm <= the next CRC byte *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1 *)
  and acked = o.cond_out0             (* cond_out[0]: latched as F0 = acknowledged *)
  and crc_or_lost = o.cond_out1 in    (* cond_out[1]: latched as F1 = CRC field / lost *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 3                (* unused: nothing is shifted in *)
                ; clr_not_load = true             (* OUT_COUNT1_CLEAR_LOAD clears: the SOF starts the bit clock *)
                ; shift_en = true
                ; shift_dir = Msb_first           (* CAN: MSB first *)
                ; count3_en = true                (* pin_out[3] is count3's second command bit *)
                ; latch_en = true                 (* OUT_LATCH enabled *)
                ; count_up = true
                ; wrap_preload = true             (* count1 wraps at PRELOAD: a periodic tick *)
                ; comm_load_one = true            (* a loaded byte's first bit is on the pin at once *)
                ; crc_mode = Crc16                (* 16 bits: the 15-bit polynomial shifted up one *)
                ; fifo_dir = Tx                   (* TX: the host writes, the FSM pops *)
                ; crc_src = Shifter_output        (* CRC over the bit leaving the shifter *)
                ; flag_latch = true               (* OUT_LATCH stores {cond_out[1:0]}: F1 = CRC field / lost, F0 = acked *)
                ; comm_load_k = true }            (* OUT_COMM_LOAD loads constant K[{out20, out18}] *)
  in
  { name = "chroma_can_tx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Shift_bit ]            (* uo_out[2] = TXD, the shifter's bit through the stuff unit *)
  ; default_next = Idle
  ; globals = [ set count1_step ]                              (* the bit clock runs in every state *)
  ; body = (function
      (* ==================================================================================
         IDLE: start: the first byte (SOF on the pin), bit clock from 0
         ================================================================================== *)
      | Idle ->
        when_ (host0 ^: in_prev1)
          [ set fifo_pop
          ; set count1_clear
          ; set count3_hi                                      (* count3 <= 0 (the tail count of the last frame) *)
          ; set crc_clear
          ; set latch                                          (* flags <= 00 *)
          ; next Txw ]

      (* ==================================================================================
         TXW: the tick: lost arbitration / bit error, or move on
         ================================================================================== *)
      | Txw ->
        [ set crc_or_lost ]                                    (* latched only on the way to Done: lost *)
        @ if_ (tick &: shift_data &: ~:rxd)                        (* we sent recessive, the bus is dominant *)
            [ set comm_load
            ; set ksel0                                        (* K1 = 0xFF: release the bus *)
            ; set latch                                        (* F1 = lost *)
            ; next Done ]
        @@ when_ tick [ next Txa ]

      (* ==================================================================================
         TXA: what the shifter does for the next bit
         ================================================================================== *)
      | Txa ->
        if_ due                                                    (* a stuff bit: the unit holds the shifter for this shift *)
          [ set shift; next Txw ]
        @@ elif ((shift_term |: count3_cmp) &: ~:f1)               (* a frame-bit boundary: no shift, the CRC takes the bit *)
             [ set crc_update                                  (* the bit that just ended *)
             ; next Pop ]
        @@ [ next Txs ]                                            (* (inc) a plain bit *)

      (* ==================================================================================
         TXS: the CRC field's bits keep the CRC unit still
         ================================================================================== *)
      | Txs ->
        if_ (f1 &: (shift_term |: count3_cmp))                     (* its low byte, or the delimiter *)
          [ next Popc ]
        @@ elif f1 [ set shift; set count3_lo; next Txw ]
        @@ [ next Txs2 ]                                           (* (inc) a data bit *)

      (* ==================================================================================
         TXS2: a plain frame bit
         ================================================================================== *)
      | Txs2 ->
        [ set shift; set crc_update; set count3_lo; next Txw ]

      (* ==================================================================================
         POP: a frame-bit boundary: the end of the frame bits, or the next byte
         ================================================================================== *)
      | Pop ->
        [ set crc_or_lost ]                                    (* latched only below: F1 = CRC field *)
        @ if_ count3_cmp                                           (* all frame bits sent: the CRC's high byte, 14 more bits to count *)
            [ set load_crc
            ; set count3_hi
            ; set count3_lo
            ; set ksel1                                        (* limit <= K2 = 14 *)
            ; set latch
            ; next Txw ]
            [ next Popb ]                                          (* (inc) the next byte *)

      (* ==================================================================================
         POPB: the next byte of the frame
         ================================================================================== *)
      | Popb ->
        [ set fifo_pop; set count3_lo; next Txw ]

      (* ==================================================================================
         POPC: CRC field: its low byte after 8 bits, the delimiter after 15 (count3
         = 7 at the first, 14 at the second: K2 = 14).
         ================================================================================== *)
      | Popc ->
        (* CRC field: its low byte after 8 bits, the delimiter after 15 *)
        if_ count3_cmp
          [ set comm_load
          ; set ksel0                                          (* K1 = 0xFF *)
          ; set latch                                          (* flags <= 00 *)
          ; next Delim ]
          [ set load_crc; set count3_lo; next Txw ]

      (* ==================================================================================
         DELIM: the delimiter bit; a held comm load is redone at the tick
         ================================================================================== *)
      | Delim ->
        if_ (tick &: hold) [ set comm_load; set ksel0; next Delim ]
        @@ when_ (tick &: ~:hold)
             [ set count3_hi
             ; set count3_lo
             ; set ksel1
             ; set ksel0                                       (* limit <= K3 = 11 tail ticks *)
             ; next Acks ]

      (* ==================================================================================
         ACKS: the ACK slot: dominant = acknowledged
         ================================================================================== *)
      | Acks ->
        [ acked <-- ~:rxd ]
        @ when_ tick
            [ set latch                                        (* F0 = acked *)
            ; next Tail ]

      (* ==================================================================================
         TAIL: ACK delimiter, EOF, IFS
         ================================================================================== *)
      | Tail ->
        when_ tick [ set count3_lo; next Tailc ]

      (* ==================================================================================
         TAILC: count the tail ticks against K3: at the limit DONE, else another
         tick (TAIL).
         ================================================================================== *)
      | Tailc ->
        if_ count3_cmp [ next Done ] [ next Tail ]

      (* ==================================================================================
         DONE: frame over (or lost); a held release is redone first
         ================================================================================== *)
      | Done ->
        if_ (tick &: hold) [ set comm_load; set ksel0; next Done ]
        @@ when_ ~:hold [ set host_irq; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"can_tx.ml" chroma
