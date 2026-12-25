(* ==================================================================================
   PRISM MIL-STD-1553B Remote Terminal, receive half (v1, 2026-12-23: 13 states)

   Shard 0 of a fractured pair with chroma_m1553_tx.  Decodes the 1 Mb/s
   Manchester II bus (single-ended RX output of a transceiver on a ui_in
   pin, bus polarity: a 1 is high then low, a command / status sync is 1.5
   bits high then 1.5 bits low, a data sync the inverse) without the CFG3
   recoverer: its half-bit field stops at 15 clocks (1553 needs 30 at
   60 MHz) and it would lock on the sync's flats.  Instead

     count1   the flat timer: reloaded on every edge, its terminal count
              (PRELOAD ~ 1.2 bits, longer than any data flat of 1 bit and
              shorter than a sync half of 1.5) says "a sync half just
              passed"; after the sync's middle edge the same timer measures
              the wait until GO
     timer 2  the bit clock: PRELOAD2 = one bit, restarted on entry to GO,
              so the ticks (input 28) fall at 75 % of every data bit; the
              level there, inverted, is the bit (cond_out[0] -> shifter)
     latch    cond_out[1] = parity ^ bit at every tick with CFG0[29]:
              latched_in[1] is the running XOR of the word (odd parity: 1)
     comm     shifts MSB first; shift_term after 8 shifts = a byte: push
     count2   bits of the word (COMPARE = 17: the parity bit was the last)
     count3   limit K2 = 5: after the first five bits comm == K3 is the RT
              address match (CONST K3 = own address, K0 = 0); count3 >= 5
              afterwards marks the data phase of the message

   Message: a command sync + word for us -> its two bytes to the FIFO; then
   data words (data syncs) follow into the FIFO, each sets the semaphore
   towards the TX shard; 2.4 bits of silence end the message: END pulses
   pin_out[1] (the TX shard's input 26: respond) and interrupts the host.
   A parity error pulses pin_out[2] (uo_out[3]) + interrupt, no response.
   Another RT's address: back to IDLE after five bits.  The bus is ignored
   while the TX shard transmits (its TXEN = our input 27).

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[3]     ui_in[3]      RXD (transceiver receive data, bus polarity)
     pin_out[2]      uo_out[3]     parity error pulse (one clock)

   Host set-up: CFG1[3:0] = 3 (in_prev0 follows ui_in[3]); CFG2 slot 17
   = 13 (comm == K3); COMPARE = 17; LIMIT via K2 = 5; CONST = K3 << 24 |
   K2 << 16, K0 = 0; PRELOAD = 1.2 bits - 1; PRELOAD2 = (bit - 1) |
   T2_RELOAD | T2_STATE(3); CFG0 |= FIFO_SRAM for long messages.

   The Hardcaml rendering of chromas/chroma_m1553_rx.v (13 states).  The
   bare "else next_state = <the next state>" of ST_GO (-> ST_BITC), ST_CHKC
   (-> ST_BITW) and ST_CHKW (-> ST_PCHK) are the dialect's inc, written
   `inc`; ST_BITC and ST_BITW spell their stay out ("else if (!tick)")
   because they are entered through an inc and the default would loop back.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog localparams,
   ST_IDLE = 0 ... ST_ERR = 12)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* ST_IDLE  = 0:  edges reload the flat timer; a 1.2-bit high flat: a command sync's first half *)
    | Flatc     (* ST_FLATC = 1:  the sync's falling middle edge: start the word *)
    | Waitd     (* ST_WAITD = 2:  1.2 bits after the middle edge (an edge here is a violation) *)
    | Go        (* ST_GO    = 3:  timer 2 restarts here: ticks at 75 % of each bit from now on *)
    | Bitc      (* ST_BITC  = 4:  command word, first five bits: tick = shift *)
    | Chkc      (* ST_CHKC  = 5:  after five bits: RT address match or not for us *)
    | Bitw      (* ST_BITW  = 6:  the rest of any word: tick = shift *)
    | Chkw      (* ST_CHKW  = 7:  eight bits = push the byte; 17 bits = the word is complete *)
    | Pchk      (* ST_PCHK  = 8:  parity *)
    | Huntd     (* ST_HUNTD = 9:  between words: edges reload, a 1.2-bit flat = a data sync's first half? *)
    | Flatd     (* ST_FLATD = 10: its rising middle edge: next data word; another 1.2 bits: message over *)
    | End       (* ST_END   = 11: respond (pin_out[1] to the TX shard), interrupt *)
    | Err       (* ST_ERR   = 12: parity error: pin_out[2] pulse, interrupt, no response *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let pin = i.pin_in.(3)              (* in_data[3]:  RXD *)
  and count1_term = i.count1_term     (* in_data[10]: flat timer expired *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: count2 >= 17: all bits of the word *)
  and parity = i.latched_in1          (* in_data[13]: latched_in[1]: running XOR of the word's bits *)
  and shift_term = i.shift_term       (* in_data[14]: eight bits shifted since the comm load *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: RXD at the last edge-reading jump *)
  and addr_match = i.slot.(1)         (* in_data[17]: slot: comm == K3 (own RT address after five bits) *)
  and tx_busy = i.fifo_b_f            (* in_data[27]: the TX shard's pin_out[2] = TXEN *)
  and tick = i.slot_hi.(0)            (* in_data[28]: timer 2: 75 % into a bit *)
  and count3_cmp = i.slot_hi.(1) in   (* in_data[29]: count3 >= 5: five bits taken / data phase *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog)
     ================================================================================== *)
  let pin_out1 = o.pin_out.(1)        (* out_data[1]:  respond *)
  and pin_out2 = o.pin_out.(2)        (* out_data[2]:  parity error *)
  and pin_out3 = o.pin_out.(3)        (* out_data[3]:  count3 command bit 1 (CFG0[12]) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: latched_in <= {cond_out[1], cond_out[0]} *)
  and fifo_push = o.fifo_op           (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear) *)
  and count3_cmd0 = o.count3          (* out_data[11]: OUT_COUNT3: {pin_out3, this}: 01 + 1, 10 clear, 11 limit <= K2 (with ksel1) *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD (K0 = 0) *)
  and sema_set = o.sema_set           (* out_data[19]: OUT_SEMA_SET: a data word was received *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1: the limit load takes K2 *)
  and bit = o.cond_out0               (* cond_out[0]: the decoded bit (the shifter's input, CFG0[28]) *)
  and par_bit = o.cond_out1 in        (* cond_out[1]: parity ^ bit, latched into latched_in[1] *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group; the Verilog's
     localparams that are 0 keep the record's defaults:
       FIFO_SRAM 0 (the host may OR CFG_FIFO_SRAM in), CRC_SRC_OUT 0,
       CRC_XOR_OUT 0, CRC_INIT_ONES 0, SEMA_SET_WINS 0, FIFO_DIR_TX 0 (RX:
       the FSM pushes), CRC_REFLECT 0, CRC_MODE 0 (CRC unit unused),
       IN_SYNC_SEL 0 (2-flop sync on the pin), COMM_LOAD_ONE 0 (comm count
       0 at a load: shift_term after 8 shifts), SHIFT_LOAD_ONE 0,
       WRAP_PRELOAD 0, COUNT_UP 0 (count1 counts down from PRELOAD),
       COUNT32 0, SHIFT_24_EN 0 (the 8-bit comm shifter), SHIFT_DIR 0 (MSB
       first: newest bit at comm[0]), LATCH_IN_OUT 0, CLR_NOT_LOAD 0
       (OUT_COUNT1_CLEAR_LOAD loads PRELOAD), SHIFT_IN_SEL 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  comm_load_k = true            (* COMM_LOAD_K: OUT_COMM_LOAD loads K[{out20, out18}]: K0 = 0 clears comm *)
                ; flag_latch = true             (* FLAG_LATCH: OUT_LATCH stores {cond_out[1:0]} in latched_in: the parity *)
                ; shift_in_cond = true          (* SHIFT_IN_COND: shifter input = cond_out[0] = the decoded bit *)
                ; fifo_dir = Rx                 (* FIFO_DIR_TX = 0: RX: the FSM pushes *)
                ; latch_en = true               (* LATCH2: OUT_LATCH enabled *)
                ; count3_en = true              (* COUNT3_EN: pin_out[3] is count3's second command bit *)
                ; shift_dir = Msb_first         (* SHIFT_DIR = 0: MSB first: newest bit at comm[0] *)
                ; shift_en = true }             (* SHIFT_EN *)
  in
  { name = "chroma_m1553_rx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: UO1_SRC = PIN_OFF (the TX shard's
     TXD), UO2_SRC = PIN_OFF (the TX shard's TXEN), UO4..UO7 = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 3, Pin_out 2 ]                (* UO3_SRC = PIN_OUT2: parity error pulse *)
  ; default_next = Idle                                               (* default: next_state = ST_IDLE *)

  (* ==================================================================================
     the defaults before the case: count1_dec = 1 (the flat timer runs in
     every state); every other output 0, cond_out = 00
     ================================================================================== *)
  ; globals = [ set count1_dec ]                                      (* the flat timer runs in every state *)

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: edges reload the flat timer; a 1.2-bit high flat: a command sync's
         first half
         ================================================================================== *)
      | Idle ->
        if_ (pin ^: in_prev0)                                         (* any edge: the flat starts again *)
          [ set count1_load; next Idle ]
        @@ when_ (count1_term &: pin &: ~:tx_busy)                    (* a high flat of 1.2 bits: a command sync's first half *)
             [ next Flatc ]

      (* ==================================================================================
         FLATC: the sync's falling middle edge: start the word
         ================================================================================== *)
      | Flatc ->
        when_ (pin ^: in_prev0)                                       (* the falling middle edge: the word starts *)
          [ set count1_load
          ; set count2_inc
          ; set count2_dec                                            (* inc + dec = clear count2 *)
          ; set pin_out3
          ; set count3_cmd0                                           (* 11: limit <= K2 (= 5), count3 <= 0 *)
          ; set ksel1
          ; set latch                                                 (* parity <= 0 (cond_out[1] = 0) *)
          ; next Waitd ]                                              (* (no comm load here: OUT_K_SEL1 would select K2) *)

      (* ==================================================================================
         WAITD: 1.2 bits after the middle edge (an edge here is a violation)
         ================================================================================== *)
      | Waitd ->
        if_ (pin ^: in_prev0)                                         (* the sync's second half has no edges *)
          [ next Idle ]
        @@ when_ count1_term
             [ set comm_load                                          (* comm <= K0 = 0 (and its shift count) *)
             ; next Go ]

      (* ==================================================================================
         GO: timer 2 restarts on entry
         ================================================================================== *)
      | Go ->
        if_ count3_cmp                                                (* data phase: no address check *)
          [ next Bitw ]
          [ inc ]                                                     (* else next_state = ST_BITC: the next row, inc *)

      (* ==================================================================================
         BITC: command word, first five bits: tick = shift
         ================================================================================== *)
      | Bitc ->
        [ bit <-- ~:pin                                               (* the bit: second-half level inverted *)
        ; par_bit <-- ~:(parity ^: pin) ]                             (* parity ^ bit *)
        @ if_ tick
            [ set shift
            ; set latch
            ; set count2_inc
            ; set count3_cmd0                                         (* 01: count3 + 1 *)
            ; next Chkc ]
        @@ elif ~:tick                                                (* an explicit stay: entered through INC, the *)
             [ next Bitc ]                                            (* default would loop back to the INC-ing state *)
        @@ []

      (* ==================================================================================
         CHKC: after five bits: RT address match or not for us
         ================================================================================== *)
      | Chkc ->
        if_ ~:count3_cmp                                              (* fewer than five bits yet *)
          [ next Bitc ]
        @@ elif ~:addr_match                                          (* another RT's command *)
             [ next Idle ]
        @@ [ inc ]                                                    (* else next_state = ST_BITW: the next row, inc *)

      (* ==================================================================================
         BITW: the rest of any word: tick = shift
         ================================================================================== *)
      | Bitw ->
        [ bit <-- ~:pin                                               (* the bit: second-half level inverted *)
        ; par_bit <-- ~:(parity ^: pin) ]                             (* parity ^ bit *)
        @ if_ tick
            [ set shift
            ; set latch
            ; set count2_inc
            ; next Chkw ]
        @@ elif ~:tick                                                (* an explicit stay: entered through INC, the *)
             [ next Bitw ]                                            (* default would loop back to the INC-ing state *)
        @@ []

      (* ==================================================================================
         CHKW: eight bits = push the byte; 17 bits = the word is complete
         ================================================================================== *)
      | Chkw ->
        if_ (~:count2_cmp &: shift_term)                              (* eight bits: a byte *)
          [ set fifo_push
          ; set comm_load                                             (* comm <= 0 (and its count) *)
          ; next Bitw ]
        @@ elif ~:count2_cmp [ next Bitw ]
        @@ [ inc ]                                                    (* 17 bits: the parity bit was the last: ST_PCHK, the next row, inc *)

      (* ==================================================================================
         PCHK: parity
         ================================================================================== *)
      | Pchk ->
        if_ parity                                                    (* odd parity: the XOR of all 17 bits is 1 *)
          [ set count1_load                                           (* the flat timer from here *)
          ; next Huntd ]
          [ next Err ]

      (* ==================================================================================
         HUNTD: between words: edges reload, a 1.2-bit flat = a data sync's first
         half?
         ================================================================================== *)
      | Huntd ->
        if_ (pin ^: in_prev0)
          [ set count1_load; next Huntd ]
        @@ when_ count1_term                                          (* a flat of 1.2 bits: a data sync's first half? *)
             [ set count1_load; next Flatd ]

      (* ==================================================================================
         FLATD: its rising middle edge: next data word; another 1.2 bits: message
         over
         ================================================================================== *)
      | Flatd ->
        if_ (pin ^: in_prev0)                                         (* its middle edge: a data word *)
          [ set count1_load
          ; set count2_inc
          ; set count2_dec
          ; set latch                                                 (* parity <= 0 *)
          ; set sema_set                                              (* tell the TX shard: data were received *)
          ; next Waitd ]
        @@ when_ count1_term                                          (* 2.4 bits of silence: the message is over *)
             [ next End ]

      (* ==================================================================================
         END: respond (pin_out[1] to the TX shard), interrupt
         ================================================================================== *)
      | End ->
        [ set pin_out1                                                (* the TX shard responds *)
        ; set host_irq
        ; next Idle ]

      (* ==================================================================================
         ERR: parity error: pin_out[2] pulse, interrupt, no response
         ================================================================================== *)
      | Err ->
        [ set pin_out2                                                (* parity error *)
        ; set host_irq
        ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"m1553_rx.ml" chroma
