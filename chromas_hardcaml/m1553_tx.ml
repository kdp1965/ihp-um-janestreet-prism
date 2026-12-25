(* ==================================================================================
   PRISM MIL-STD-1553B Remote Terminal, transmit half (v1, 2026-12-23: 13 states)

   Shard 1 of a fractured pair with chroma_m1553_rx.  When the RX shard
   pulses its pin_out[1] (our input 26: a valid message for us has ended),
   this shard waits the response delay (count1 from PRELOAD, ~1.5 bits),
   then sends the status word staged by the host in FIFO B (two bytes, MSB
   first: RT address, message error, ..., terminal flag) with a command /
   status sync, and - when the RX shard's semaphore is clear, i.e. no data
   words came with the command (RT-to-BC) - the data words that follow in
   FIFO B, each with a data sync, until FIFO B is empty.  The semaphore
   set by received data words (BC-to-RT) is cleared after the status word.

     timer 2  the half-bit clock: PRELOAD2 = half a bit, restarted on entry
              to SYNCH so the sync starts on its grid; count2 counts its
              ticks through the 1.5-bit sync halves (COMPARE = 2)
     comm     pops from FIFO B, shifts MSB first (shift_data = comm[7]);
              shift_term after 8 shifts = pop the next byte
     count3   limit K2 = 15: after 15 shifts the 16th bit is on the pin and
              stays in the shifter, so the parity bit is parity ^ shift_data
     latch    cond_out[1] = parity ^ bit at every bit (CFG0[29]): the odd
              parity bit is the complement of latched_in[1]
     TXD      cond_out[0] on uo_out[1]: a 1 is high then low (bus polarity)
     TXEN     pin_out[2] on uo_out[2], high from the sync to the parity bit;
              also the RX shard's input 27 (ignore our own transmission)

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[0]     uo_out[1]     TXD (transceiver transmit data)
     pin_out[2]      uo_out[2]     TXEN (transmitter enable)

   Host set-up (shard 1): COMPARE = 2; CONST K2 = 15; PRELOAD = response
   delay - 1; PRELOAD2 = (half bit - 1) | T2_RELOAD | T2_STATE(2); the
   status word's two bytes in FIFO B before the command arrives (refresh
   after every message), plus the data words of a transmit command.

   The Hardcaml rendering of chromas/chroma_m1553_tx.v (13 states).  The
   Verilog's ST_NEXT is Nextw here (Next is the DSL's own constructor); its
   bare "else next_state = ST_DONE" (ST_DONE = ST_NEXT + 1) is the
   dialect's inc, written `inc`.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog localparams,
   ST_IDLE = 0 ... ST_DSYNCH = 12)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* ST_IDLE   = 0:  wait for the RX shard's "respond" pulse *)
    | Dly       (* ST_DLY    = 1:  the response delay (count1); pop the status word's first byte *)
    | Synch     (* ST_SYNCH  = 2:  status sync, 1.5 bits high (timer 2 restarts on entry) *)
    | Syncl     (* ST_SYNCL  = 3:  1.5 bits low *)
    | Bh1       (* ST_BH1    = 4:  a data bit's first half: the bit *)
    | Bh2       (* ST_BH2    = 5:  second half: its complement; at the tick shift and count *)
    | Bchk      (* ST_BCHK   = 6:  after a shift: 8 bits = pop the next byte *)
    | Ph1       (* ST_PH1    = 7:  parity bit, first half *)
    | Ph2       (* ST_PH2    = 8:  second half *)
    | Nextw     (* ST_NEXT   = 9:  another data word from FIFO B, or done *)
    | Done      (* ST_DONE   = 10: interrupt *)
    | Dsyncl    (* ST_DSYNCL = 11: data sync, 1.5 bits low *)
    | Dsynch    (* ST_DSYNCH = 12: 1.5 bits high *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let shift_data = i.shift_data       (* in_data[7]:  comm[7]: the bit to send *)
  and count1_term = i.count1_term     (* in_data[10]: response delay over *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: count2 >= 2: the third half-bit tick of a sync half *)
  and parity = i.latched_in1          (* in_data[13]: latched_in[1]: XOR of the data bits sent *)
  and shift_term = i.shift_term       (* in_data[14]: eight bits shifted since the pop *)
  and fifo_empty = i.fifo_e           (* in_data[20]: FIFO B empty *)
  and sema_in = i.sema_in             (* in_data[24]: the RX shard received data words: status only *)
  and respond = i.fifo_b_e            (* in_data[26]: the RX shard's pin_out[1] *)
  and tick = i.slot_hi.(0)            (* in_data[28]: timer 2: half a bit *)
  and count3_cmp = i.slot_hi.(1) in   (* in_data[29]: count3 >= 15: the 16th bit is on the pin *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog)
     ================================================================================== *)
  let pin_out2 = o.pin_out.(2)        (* out_data[2]:  TXEN *)
  and pin_out3 = o.pin_out.(3)        (* out_data[3]:  count3 command bit 1 *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH *)
  and fifo_pop = o.fifo_op            (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC *)
  and count3_cmd0 = o.count3          (* out_data[11]: OUT_COUNT3 *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and sema_clear = o.sema_clear       (* out_data[15]: OUT_SEMA_CLEAR *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1: the limit load takes K2 *)
  and txd = o.cond_out0               (* cond_out[0]: TXD *)
  and par_bit = o.cond_out1 in        (* cond_out[1]: parity ^ bit, latched into latched_in[1] *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group; the Verilog's
     localparams that are 0 keep the record's defaults:
       FIFO_SRAM 0, COMM_LOAD_K 0, SHIFT_IN_COND 0, CRC_SRC_OUT 0,
       CRC_XOR_OUT 0, CRC_INIT_ONES 0, SEMA_SET_WINS 0, CRC_REFLECT 0,
       CRC_MODE 0, IN_SYNC_SEL 0, COMM_LOAD_ONE 0 (comm count 0 at a pop:
       shift_term after 8 shifts), SHIFT_LOAD_ONE 0, WRAP_PRELOAD 0,
       COUNT_UP 0 (count1 counts down: the response delay), COUNT32 0,
       SHIFT_24_EN 0, SHIFT_DIR 0 (MSB first: shift_data = comm[7]),
       LATCH_IN_OUT 0, CLR_NOT_LOAD 0 (OUT_COUNT1_CLEAR_LOAD loads PRELOAD),
       SHIFT_IN_SEL 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  flag_latch = true             (* FLAG_LATCH: OUT_LATCH stores {cond_out[1:0]} in latched_in: the parity *)
                ; fifo_dir = Tx                 (* FIFO_DIR_TX: TX: the FSM pops *)
                ; latch_en = true               (* LATCH2: OUT_LATCH enabled *)
                ; count3_en = true              (* COUNT3_EN: pin_out[3] is count3's second command bit *)
                ; shift_dir = Msb_first         (* SHIFT_DIR = 0: MSB first: shift_data = comm[7] *)
                ; shift_en = true }             (* SHIFT_EN *)
  in
  { name = "chroma_m1553_tx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin; the unlisted pins are PIN_OFF:
     UO3_SRC = PIN_OFF (the RX shard's parity error pulse), UO4..UO7 =
     PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0                 (* UO1_SRC = PIN_COND0: TXD *)
                                      ; 2, Pin_out 2 ]                (* UO2_SRC = PIN_OUT2:  TXEN *)
  ; default_next = Idle                                               (* default: next_state = ST_IDLE *)

  (* ==================================================================================
     the defaults before the case: pin_out2 (TXEN) = 1 in every state but
     IDLE / DLY / DONE, count1_dec = 1; every other output 0, cond_out = 00
     ================================================================================== *)
  ; globals = [ set pin_out2                                          (* TXEN in every state but IDLE / DLY / DONE *)
              ; set count1_dec ]
  ; body = (function
      (* ==================================================================================
         IDLE: wait for the RX shard's "respond" pulse
         ================================================================================== *)
      | Idle ->
        [ clear pin_out2 ]
        @ when_ respond [ set count1_load; next Dly ]

      (* ==================================================================================
         DLY: the response delay (count1); pop the status word's first byte
         ================================================================================== *)
      | Dly ->
        [ clear pin_out2 ]
        @ when_ count1_term
            [ set fifo_pop                                            (* the status word's first byte *)
            ; next Synch ]

      (* ==================================================================================
         SYNCH: timer 2 restarts on entry
         ================================================================================== *)
      | Synch ->
        [ set txd ]
        @ if_ (tick &: count2_cmp)
            [ set count2_inc
            ; set count2_dec                                          (* clear count2 *)
            ; next Syncl ]
        @@ when_ tick [ set count2_inc; next Synch ]

      (* ==================================================================================
         SYNCL: 1.5 bits low
         ================================================================================== *)
      | Syncl ->
        if_ (tick &: count2_cmp)
          [ set count2_inc
          ; set count2_dec
          ; set pin_out3
          ; set count3_cmd0                                           (* 11: limit <= K2 (15), count3 <= 0 *)
          ; set ksel1
          ; set latch                                                 (* parity <= 0 *)
          ; next Bh1 ]
        @@ when_ tick [ set count2_inc; next Syncl ]

      (* ==================================================================================
         BH1: a data bit's first half: the bit
         ================================================================================== *)
      | Bh1 ->
        [ txd <-- shift_data ]                                        (* if (shift_data) cond_out[0] = 1 *)
        @ when_ tick [ next Bh2 ]

      (* ==================================================================================
         BH2: second half: its complement; at the tick shift and count
         ================================================================================== *)
      | Bh2 ->
        [ txd <-- ~:shift_data                                        (* if (!shift_data) cond_out[0] = 1 *)
        ; par_bit <-- parity ^: shift_data ]                          (* if (parity ^ shift_data) cond_out[1] = 1 *)
        @ if_ (tick &: count3_cmp)                                    (* the 16th bit stays in the shifter: the parity *)
            [ next Ph1 ]                                              (* bit is parity ^ shift_data, no stale flag *)
        @@ when_ tick
             [ set shift
             ; set latch
             ; set count3_cmd0                                        (* 01: count3 + 1 *)
             ; next Bchk ]

      (* ==================================================================================
         BCHK: one clock; the pin already shows the next bit
         ================================================================================== *)
      | Bchk ->
        [ txd <-- shift_data ]
        @ if_ shift_term                                              (* a byte went out: the next one *)
            [ set fifo_pop; next Bh1 ]
            [ next Bh1 ]

      (* ==================================================================================
         PH1: odd parity: the complement of the XOR of 16 bits
         ================================================================================== *)
      | Ph1 ->
        [ txd <-- ~:(parity ^: shift_data) ]
        @ if_ tick [ next Ph2 ]
        @@ elif ~:tick [ next Ph1 ]                                   (* explicit stay *)
        @@ []

      (* ==================================================================================
         PH2: second half
         ================================================================================== *)
      | Ph2 ->
        [ txd <-- parity ^: shift_data ]
        @ when_ tick [ next Nextw ]

      (* ==================================================================================
         NEXT: another data word from FIFO B, or done
         ================================================================================== *)
      | Nextw ->
        if_ (~:sema_in &: ~:fifo_empty)                               (* a transmit command: data words follow *)
          [ set fifo_pop; next Dsyncl ]
        @@ elif sema_in                                               (* data were received: status only *)
             [ set sema_clear; next Done ]
        @@ [ inc ]                                                    (* else next_state = ST_DONE: the next row, inc *)

      (* ==================================================================================
         DONE: interrupt
         ================================================================================== *)
      | Done ->
        [ clear pin_out2; set host_irq; next Idle ]

      (* ==================================================================================
         DSYNCL: data sync, 1.5 bits low
         ================================================================================== *)
      | Dsyncl ->
        if_ (tick &: count2_cmp)
          [ set count2_inc; set count2_dec; next Dsynch ]
        @@ when_ tick [ set count2_inc; next Dsyncl ]

      (* ==================================================================================
         DSYNCH: 1.5 bits high
         ================================================================================== *)
      | Dsynch ->
        [ set txd ]
        @ if_ (tick &: count2_cmp)
            [ set count2_inc
            ; set count2_dec
            ; set pin_out3
            ; set count3_cmd0                                         (* limit <= K2, count3 <= 0 *)
            ; set ksel1
            ; set latch                                               (* parity <= 0 *)
            ; next Bh1 ]
        @@ when_ tick [ set count2_inc; next Dsynch ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"m1553_tx.ml" chroma
