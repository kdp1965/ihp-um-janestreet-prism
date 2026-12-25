(* ==================================================================================
   PRISM USB LOW-SPEED HOST Chroma (2026-12-23)

   chroma_usb_fs_host for a low-speed device (1.5 Mbit/s: a keyboard or a
   mouse on the port directly): the same pins and packet engine, with the
   line-code units in their low-speed mode (PRELOAD2[31]: the transmitter's
   J is D- high and the recoverer steps every fourth clock, its half bit
   CFG3[7:4] = 5 of those steps = 20 clocks, 40 clocks a bit at 60 MHz, no
   double-edge sampling) and the one place the chroma reads the line's
   level itself, the J after the device's EOP, on D- instead of D+.  A
   low-speed host sends no SOF: the CPU keeps the device awake with a
   keep-alive (an EOP, SE0 for two bit times) every millisecond through the
   bus-reset hook, host_in = 10 with FIFO B empty held about 2 us.

   The host end of the bus on the same pins and hardware as
   chroma_usb_fs: D+ = ui_in[4], D- = ui_in[5], the NRZI recoverer (CFG3[30])
   shifts received bits into comm, the NRZI transmitter (CFG3[31]) sends
   comm's bits on timer 2's tick while out[2] is high and appends the EOP
   when it drops.  The CPU builds every packet (token with its CRC5, DATA
   with its CRC16, the SOF each millisecond); the chroma is the packet
   engine: it sends what is queued, splits the token from the DATA packet
   that follows it, waits for the device's answer with a timeout, receives
   it into FIFO A with the CRC checked, ACKs good data, and interrupts.

   One transaction: the CPU clears host_in[0], writes FIFO B = token (3
   bytes: PID, {endp[0], addr}, {crc5, endp[3:1]}) followed, for OUT / SETUP,
   by the DATA packet (PID, payload, CRC16), writes COMPARE (0 = a DATA
   packet follows the token, 1 = token only), then sets host_in[0].  count3
   counts the popped bytes against limit3 = 3 (written once by the CPU): at
   the third the token is complete; with a DATA packet queued the
   transmitter is stopped (its EOP goes out), one timer period is left idle
   and the sync restarts with the rest of FIFO B.  When FIFO B is empty the
   last EOP goes out and, unless host_in[1] said "no answer" (SOF), the
   chroma waits for the device: count1 periods (PRELOAD = 5 bit times = 25
   clocks) counted in count3 up to limit3 = 3, so 15 bit times, the bus
   turnaround window.  No answer: interrupt with FIFO A empty.  A handshake
   (ACK / NAK / STALL): its PID into FIFO A, interrupt.  DATA0 / DATA1: PID,
   payload and CRC16 into FIFO A; a good CRC (residue CRC_EXPECTED) is ACKed
   after the turnaround (K1 = 0xD2) and the interrupt follows the ACK; a bad
   one gets no ACK, the interrupt comes at once (the CPU reads the CRC
   register: not the residue).

   Bus reset: host_in = 10 with FIFO B empty holds SE0 (out[1] = se0: the
   transmitter forces D+ = D- = 0 with OE while it is high) until the CPU
   clears host_in[1]; 10 ms is the CPU's timing.  SOF: the CPU queues the 3-byte SOF token every millisecond with
   host_in = 11 (go, no answer).  Flags: F1 = no answer expected, F0 = the
   DATA packet after the token is being sent.

   Not here: low speed (the transmitter's J polarity and the recoverer's
   half-bit field are full speed only), device attach detection, a NAK of
   received data, split transactions, isochronous.

   Host set-up: CFG3 0xC0000158 (pin 4, no double-edge sampling, 5 steps
   per half bit), PRELOAD2 = 39 | (1 << 31), COMM_PINS 0x22000 and CFG2 slots: in16 = busy (15), in19 = comm[0],
   in28 = comm[1], in29 = count3 >= limit (0), in30 = comm[3], in31 = comm[2]
   (0x7806500F); CONST = {-, -, 0xD2, 0x80}; PRELOAD = 200 (5 bit times); limit3 = 3;
   count2 = 0 and COMPARE as above; CRC_POLY 0xA001, CRC_EXPECTED 0xB001;
   shard 1 CFG0 fifo_dir = TX (FIFO B).  The device end (FIFO B as the SRAM
   FIFO for packets over 16 bytes) is unchanged.

   The Hardcaml rendering of chromas/chroma_usb_ls_host.v (24 states).
   The Verilog's four `else next_state = <the next declared state>` legs
   (TX_DEC -> TX_END, TX_END -> IGNORE, RX_WAIT -> RX_TICK, RX_PID -> RX_HS)
   are yosys-prism's INC bit and are written `inc` here, so the table keeps
   the hardware's auto-loop; every other `else` is a plain `next`.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States.  yosys-prism: a plain `else` to the next declared state is
   the INC bit and that state returns here when none of its conditions
   match, so an INC target always leaves or spells its stay out.
   The declaration order is the state numbering and equals every
   localparam's value (ST_IDLE = 0 ... ST_ACK_LAST2 = 23).
   ================================================================================== *)
module States = struct
  type t =
    | Idle           (* ST_IDLE         = 0:  wait for go (host_in[0] with FIFO B filled) or reset *)
    | Reset          (* ST_RESET        = 1:  SE0 while host_in[1] *)
    | Tx_sync        (* ST_TX_SYNC      = 2:  a byte's first bits go out *)
    | Tx_byte        (* ST_TX_BYTE      = 3:  wait for its end *)
    | Tx_dec         (* ST_TX_DEC       = 4:  token complete?  next byte?  done? *)
    | Tx_end         (* ST_TX_END       = 5:  the last EOP goes out *)
    | Ignore         (* ST_IGNORE       = 6:  wait for the line to go quiet *)
    | Tok_end        (* ST_TOK_END      = 7:  the token's EOP goes out, a DATA packet follows *)
    | Tx_gap         (* ST_TX_GAP       = 8:  the inter-packet gap *)
    | Rx_wait        (* ST_RX_WAIT      = 9:  the device's answer, with a timeout *)
    | Rx_tick        (* ST_RX_TICK      = 10: a timeout period passed *)
    | Rx_sync_bits   (* ST_RX_SYNC_BITS = 11: the answer's sync / PID byte *)
    | Rx_sync_byte   (* ST_RX_SYNC_BYTE = 12 *)
    | Rx_pid         (* ST_RX_PID       = 13: sync, DATA, or a handshake *)
    | Rx_hs          (* ST_RX_HS        = 14: handshake: push, interrupt *)
    | Data_bits      (* ST_DATA_BITS    = 15: payload and CRC bytes *)
    | Data_byte      (* ST_DATA_BYTE    = 16 *)
    | Data_end       (* ST_DATA_END     = 17: CRC good? *)
    | Ack_wait       (* ST_ACK_WAIT     = 18: the device's EOP: SE0 then J *)
    | Ack_delay      (* ST_ACK_DELAY    = 19: turnaround *)
    | Ack_sync       (* ST_ACK_SYNC     = 20: the ACK's sync *)
    | Ack_byte       (* ST_ACK_BYTE     = 21 *)
    | Ack_last       (* ST_ACK_LAST     = 22: the ACK PID *)
    | Ack_last2      (* ST_ACK_LAST2    = 23 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let dm = i.pin_in.(5)               (* in_data[5]:  D-: high = J at low speed *)
  and go = i.host_in0                 (* in_data[8]:  host_in[0]: FIFO B holds a transaction, send it *)
  and no_answer = i.host_in1          (* in_data[9]:  host_in[1]: no answer expected (SOF); with FIFO B empty and go low: bus reset *)
  and count1_zero = i.count1_term     (* in_data[10] *)
  and data_follows = i.count2_cmp     (* in_data[11]: count2 >= COMPARE: a DATA packet follows the token in FIFO B *)
  and f0 = i.latched_in0              (* in_data[12]: latched_in[0]: the DATA packet after the token is being sent *)
  and f1 = i.latched_in1              (* in_data[13]: latched_in[1]: no answer expected *)
  and shift_term = i.shift_term       (* in_data[14]: 8 bits shifted *)
  and busy = i.slot.(0)               (* in_data[16]: slot: line busy (receiving, or our transmitter on) *)
  and comm0 = i.slot.(3)              (* in_data[19]: slot: comm[0] *)
  and crc_ok = i.crc_ok               (* in_data[22] *)
  and fifob_empty = i.fifo_b_e        (* in_data[26]: FIFO B (TX) empty *)
  and comm1 = i.slot_hi.(0)           (* in_data[28]: slot: comm[1] *)
  and count3_cmp = i.slot_hi.(1)      (* in_data[29]: slot: count3 >= limit3 (3): token bytes, timeout periods *)
  and _comm3 = i.slot_hi.(2)          (* in_data[30]: slot: comm[3] (declared by the Verilog, read by no state) *)
  and _comm2 = i.slot_hi.(3) in       (* in_data[31]: slot: comm[2] (declared by the Verilog, read by no state) *)

  (* ==================================================================================
     Outputs
     ================================================================================== *)
  let se0_o = o.pin_out.(1)           (* out_data[1]:  pin_out[1]: the transmitter forces SE0 (bus reset) *)
  and tx_on = o.pin_out.(2)           (* out_data[2]:  pin_out[2]: the transmitter sends comm's bits *)
  and count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (clear) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH (flags <= {cond_out[1:0]}) *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: command bit 0 (increment) *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE (per hardware shift) *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP (1 = FIFO B) *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 *)
  and _ksel1 = o.k_sel1               (* out_data[20]: OUT_K_SEL1 (declared by the Verilog, set by no state) *)
  and cond_out0 = o.cond_out0         (* cond_out[0]: latched as F0 = the DATA packet after the token is being sent *)
  and cond_out1 = o.cond_out1 in      (* cond_out[1]: latched as F1 = no answer expected *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group: as chroma_usb_fs
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  fifo_sram = false;               (* FIFO_SRAM = 0 *)
                  comm_load_k = true;              (* COMM_LOAD_K = 1: OUT_COMM_LOAD loads constant K[{out20, out18}] *)
                  flag_latch = true;               (* FLAG_LATCH = 1: OUT_LATCH stores {cond_out[1:0]} in latched_in *)
                  shift_in_cond = false;           (* SHIFT_IN_COND = 0: CFG3[8] takes the recovered bit *)
                  crc_src = Shifter_input;         (* CRC_SRC_OUT = 0 *)
                  crc_xor_out = false;             (* CRC_XOR_OUT = 0 *)
                  crc_init_ones = true;            (* CRC_INIT_ONES = 1 *)
                  sema_set_wins = false;           (* SEMA_SET_WINS = 0 *)
                  fifo_dir = Rx;                   (* FIFO_DIR_TX = 0 *)
                  crc_reflect = true;              (* CRC_REFLECT = 1 *)
                  crc_mode = Crc16;                (* CRC_MODE = 2: CRC16 *)
                  in_sync = Two_flops;             (* IN_SYNC_SEL = 0 *)
                  comm_load_one = false;           (* COMM_LOAD_ONE = 0 *)
                  shift_load_one = false;          (* SHIFT_LOAD_ONE = 0 *)
                  wrap_preload = false;            (* WRAP_PRELOAD = 0 *)
                  count_up = false;                (* COUNT_UP = 0 *)
                  latch_en = true;                 (* LATCH_EN = 1 *)
                  count3_en = true;                (* COUNT3_EN = 1: pin_out[3] is count3's second command bit *)
                  count32 = false;                 (* COUNT32 = 0 *)
                  shift_wide = false;              (* SHIFT_24_EN = 0 *)
                  shift_dir = Lsb_first;           (* SHIFT_DIR = 1 *)
                  shift_en = true;                 (* SHIFT_EN = 1 *)
                  latch_in_out = false;            (* LATCH_IN_OUT = 0 *)
                  clr_not_load = false;            (* CLR_NOT_LOAD = 0 *)
                  shift_in_sel = 0 }               (* SHIFT_IN_SEL = 0 *)
  in
  { name = "chroma_usb_ls_host"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[2] = D+, [3] = D-, [4] = OE: the transmitter's lanes (COMM_PINS 0x22000)
     UO1_SRC = PIN_OFF, UO2_SRC = PIN_SHIFT, UO3_SRC = PIN_SHIFT, UO4_SRC = PIN_SHIFT,
     UO5_SRC = PIN_OFF, UO6_SRC = PIN_OFF, UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Shift_bit; 3, Shift_bit; 4, Shift_bit ]
  ; default_next = Idle                                            (* the default: arm *)

  (* ==================================================================================
     the defaults before the case: every output 0 except count1_dec = 1,
     the timer runs in every state; cond_out[1:0] = 0
     ================================================================================== *)
  ; globals = [ set count1_dec ]
  ; body = (function
      (* ==================================================================================
         IDLE: nothing in flight.
               go with FIFO B filled starts a transaction: comm takes the sync (K0),
               count3 is cleared for the token byte count and the flags are
               latched: F1 <= no_answer, F0 <= 0.  no_answer alone, FIFO B empty,
               is the bus reset.
         ================================================================================== *)
      | Idle ->
        [ cond_out1 <-- no_answer ]                                (* if (no_answer) cond_out[1] = 1 *)
        @ if_ (go &: ~:fifob_empty)
            [ set comm_load; set latch; set count3_hi; next Tx_sync ]
        @@ when_ (no_answer &: ~:go &: fifob_empty) [ next Reset ]

      (* ==================================================================================
         RESET: SE0 on the bus for as long as the CPU holds host_in[1].
         ================================================================================== *)
      | Reset ->
        [ set se0_o ]
        @ if_ ~:no_answer [ next Idle ]
        @@ when_ no_answer [ next Reset ]                          (* an explicit stay, not the INC *)

      (* ==================================================================================
         TX_SYNC: the transmitter sends comm's bits; once shift_term is low
         the byte is under way.
         ================================================================================== *)
      | Tx_sync ->
        [ set tx_on ]
        @ when_ ~:shift_term [ next Tx_byte ]

      (* ==================================================================================
         TX_BYTE: shift_term is the end of the byte; the next byte must be
         in comm within five clocks, TX_DEC takes one.
         ================================================================================== *)
      | Tx_byte ->
        [ set tx_on ]
        @ when_ shift_term [ next Tx_dec ]

      (* ==================================================================================
         TX_DEC: three popped bytes with a DATA packet queued and not yet in
         it: the token is complete, stop the transmitter (TOK_END).  FIFO B
         not empty: pop the next byte, count it, keep sending (TX_SYNC).
         Empty: the packet is complete (TX_END, the INC target).
         ================================================================================== *)
      | Tx_dec ->
        [ set tx_on ]
        @ if_ (count3_cmp &: data_follows &: ~:f0)
            [ clear tx_on; next Tok_end ]
        @@ elif ~:fifob_empty
             [ set fifo_op; set push_pop; set count3_lo; next Tx_sync ]
        @@ [ inc ]                                                 (* else next_state = ST_TX_END *)

      (* ==================================================================================
         TX_END: the transmitter appends the EOP; busy stays high until its
         J bit is out.  Then an answer is awaited (count1 loaded, count3
         cleared for the timeout periods) unless F1 says none is expected:
         IGNORE (the INC target) waits for the line to go quiet.
         ================================================================================== *)
      | Tx_end ->
        [ set count3_hi ]
        @ if_ busy [ next Tx_end ]                                 (* the explicit self-jump *)
        @@ elif ~:f1 [ set count1_load; next Rx_wait ]
        @@ [ inc ]                                                 (* else next_state = ST_IGNORE *)

      (* ==================================================================================
         IGNORE: wait for the line to go quiet, then IDLE.
         ================================================================================== *)
      | Ignore ->
        if_ ~:busy [ next Idle ]
        @@ when_ busy [ next Ignore ]                              (* an explicit stay (an INC target spells it out) *)

      (* ==================================================================================
         TOK_END: the token's EOP goes out; F0 <= 1 (the DATA packet is next,
         F1 kept).  When busy drops count1 times the inter-packet gap.
         ================================================================================== *)
      | Tok_end ->
        [ set cond_out0
        ; cond_out1 <-- f1                                         (* if (f1) cond_out[1] = 1 *)
        ; set latch ]
        @ when_ ~:busy [ set count1_load; next Tx_gap ]

      (* ==================================================================================
         TX_GAP: one timer period of idle, then the DATA packet's sync.
         ================================================================================== *)
      | Tx_gap ->
        when_ count1_zero [ set comm_load; next Tx_sync ]

      (* ==================================================================================
         RX_WAIT: busy rising is the device's SOP.  Each count1 period
         without it is counted in count3 (RX_TICK, the INC target).
         ================================================================================== *)
      | Rx_wait ->
        if_ busy [ next Rx_sync_bits ]
        @@ elif ~:count1_zero [ next Rx_wait ]                     (* the explicit self-jump *)
        @@ [ inc ]                                                 (* else next_state = ST_RX_TICK *)

      (* ==================================================================================
         RX_TICK: a timeout period passed: count it, reload the timer.  At
         the limit the device did not answer: interrupt with FIFO A empty.
         ================================================================================== *)
      | Rx_tick ->
        [ set count1_load; set count3_lo ]
        @ if_ count3_cmp [ set host_irq; next Idle ]
        @@ when_ ~:count3_cmp [ next Rx_wait ]

      (* ==================================================================================
         RX_SYNC_BITS: the answer's sync or PID byte under way.
         ================================================================================== *)
      | Rx_sync_bits ->
        if_ ~:busy [ next Idle ]
        @@ when_ ~:shift_term [ next Rx_sync_byte ]

      (* ==================================================================================
         RX_SYNC_BYTE: wait for its eighth bit.
         ================================================================================== *)
      | Rx_sync_byte ->
        if_ ~:busy [ next Idle ]
        @@ when_ shift_term [ next Rx_pid ]

      (* ==================================================================================
         RX_PID: pid bits 00 = the sync, the PID follows.  11 = DATA0 / DATA1:
         push the PID, preset the CRC, receive the payload.  Anything else
         is a handshake (RX_HS, the INC target).
         ================================================================================== *)
      | Rx_pid ->
        if_ (~:comm1 &: ~:comm0) [ next Rx_sync_bits ]
        @@ elif (comm1 &: comm0) [ set fifo_op; set crc_clear; next Data_bits ]
        @@ [ inc ]                                                 (* else next_state = ST_RX_HS *)

      (* ==================================================================================
         RX_HS: the handshake PID into FIFO A, interrupt, wait for the EOP.
         ================================================================================== *)
      | Rx_hs ->
        [ set fifo_op; set host_irq; next Ignore ]

      (* ==================================================================================
         DATA_BITS: a payload or CRC byte under way, the CRC running; busy
         dropping is the EOP.
         ================================================================================== *)
      | Data_bits ->
        [ set crc_update ]
        @ if_ ~:busy [ next Data_end ]
        @@ when_ ~:shift_term [ next Data_byte ]

      (* ==================================================================================
         DATA_BYTE: the eighth bit: push the byte into FIFO A.
         ================================================================================== *)
      | Data_byte ->
        [ set crc_update ]
        @ if_ ~:busy [ next Data_end ]
        @@ when_ shift_term [ set fifo_op; next Data_bits ]

      (* ==================================================================================
         DATA_END: a good CRC is ACKed after the device's EOP; a bad one is
         left unanswered and reported at once.
         ================================================================================== *)
      | Data_end ->
        if_ crc_ok [ next Ack_wait ]
        @@ when_ ~:crc_ok [ set host_irq; next Idle ]

      (* ==================================================================================
         ACK_WAIT: the J (D- high) after the device's SE0 starts the turnaround timer.
         ================================================================================== *)
      | Ack_wait ->
        when_ (~:busy &: dm) [ set count1_load; next Ack_delay ]

      (* ==================================================================================
         ACK_DELAY: at the timer's end comm takes the sync.
         ================================================================================== *)
      | Ack_delay ->
        when_ count1_zero [ set comm_load; next Ack_sync ]

      (* ==================================================================================
         ACK_SYNC: the sync goes out.
         ================================================================================== *)
      | Ack_sync ->
        [ set tx_on ]
        @ when_ ~:shift_term [ next Ack_byte ]

      (* ==================================================================================
         ACK_BYTE: at its end comm takes the ACK PID (K1).
         ================================================================================== *)
      | Ack_byte ->
        [ set tx_on ]
        @ when_ shift_term [ set comm_load; set ksel0; next Ack_last ]

      (* ==================================================================================
         ACK_LAST: the ACK PID goes out.
         ================================================================================== *)
      | Ack_last ->
        [ set tx_on ]
        @ when_ ~:shift_term [ next Ack_last2 ]

      (* ==================================================================================
         ACK_LAST2: at its end the transmitter appends the EOP; the
         interrupt tells the CPU the data in FIFO A was acknowledged.
         ================================================================================== *)
      | Ack_last2 ->
        [ set tx_on ]
        @ when_ shift_term [ clear tx_on; set host_irq; next Ignore ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"usb_ls_host.ml" chroma
