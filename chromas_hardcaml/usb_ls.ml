(* ==================================================================================
   PRISM USB low-speed device Chroma (evaluation, v1)

   A 1.5 Mbit/s USB device on two input pins (D+ = ui_in[4], D- = ui_in[5])
   and three output pins (D+ = uo_out[2] = cond_out[0], D- = uo_out[3] =
   cond_out[1], OE = uo_out[4] = pin_out[2]) driving external tri-state
   buffers; the inputs see the line, i.e. the device's own drive while OE.
   Low speed: idle J = D+ 0 / D- 1.

   Receive: from the first K the bit engine samples every bit at its
   centre (count1 = half-bit timer, two terminal counts per bit), NRZI
   decodes against in_prev1 (the D- level at the previous sample, captured
   by the sampling tree), drops stuffed zeros (count2 counts ones, compare
   = 6), shifts the decoded bit in through cond_out[0] and feeds the CRC.
   Byte boundaries come from shift_term.  Phase in the FSM flags
   (latched_in = {F1, F0}): 01 = sync / PID, 10 = IN token bytes, 11 =
   data bytes (pushed into FIFO A, CRC16 checked), 00 = anything else
   (OUT / SETUP token bytes, handshakes) until EOP.  EOP (SE0) then: DATA
   -> send ACK; IN -> send the response the CPU queued in FIFO B (PID,
   payload, CRC16), or NAK when it is empty.

   Transmit: NRZI through J / K state pairs, count1 half-bit timer,
   stuffing from count2.  Sync / ACK / NAK come from the CONST register
   (K0 = 0x80, K1 = 0xD2, K2 = 0x5A; K3 = address, unused in v1), bytes
   from FIFO B.  TX phase: F1 = handshake pending (F2: 0 = ACK, 1 = NAK),
   F1 = 0 & F2 = 1 = FIFO bytes, F1 = F2 = 0 = EOP next; F0 mirrors the
   line level (D+ is cond_out[0], which OUT_LATCH also stores).  After the
   last bit the line is held one bit from F0, then SE0 for 1.5 bits and
   release.

   Not in v1 (findings): address match, CRC5 on tokens, CRC16 on TX (CPU
   computes it), DATA0/1 toggle, edge resync during a packet.

   Host set-up: CFG1 in_prev1 <- input 5 (D-); CFG2 slots: in16 = flag2,
   in19 = comm[0], in28..30 = comm[1..3], in31 = comm == K3;
   CONST = {addr, 0x5A, 0xD2, 0x80}; compare = 6; preload = half bit - 1;
   CRC_EXPECTED = 0xB001; shard 1 CFG0 fifo_dir = TX (FIFO B).

   The Hardcaml rendering of chromas/chroma_usb_ls.v (32 states).  The
   Verilog's bare "else next_state = <the next state>" legs (TX_J_DEC ->
   TX_K_CHK, TX_K_NEXT -> TX_K_NEXT2, TX_K_DEC -> TX_J_CHK, TX_J_NEXT ->
   TX_J_NEXT2) are yosys-prism's inc with its auto-loop: they are written
   `inc` here so the port keeps the hardware's behaviour.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (INC targets must be the next state: J_DEC -> K_CHK,
   K_NEXT -> K_NEXT2, K_DEC -> J_CHK, J_NEXT -> J_NEXT2)

   The declaration order is the state numbering, the same as the Verilog's
   case order and its localparam values (ST_IDLE = 0 ... ST_TX_SE0_3 = 31).
   ================================================================================== *)
module States = struct
  type t =
    | Idle          (* ST_IDLE      = 0 *)
    | Rx_wait_a     (* ST_RX_WAIT_A = 1 *)
    | Rx_wait_b     (* ST_RX_WAIT_B = 2 *)
    | Rx_sample     (* ST_RX_SAMPLE = 3 *)
    | Rx_zero       (* ST_RX_ZERO   = 4 *)
    | Rx_check      (* ST_RX_CHECK  = 5 *)
    | Rx_byte       (* ST_RX_BYTE   = 6 *)
    | Rx_byte2      (* ST_RX_BYTE2  = 7 *)
    | Rx_pid        (* ST_RX_PID    = 8 *)
    | Rx_pid2       (* ST_RX_PID2   = 9 *)
    | Rx_token      (* ST_RX_TOKEN  = 10 *)
    | Rx_nontok     (* ST_RX_NONTOK = 11 *)
    | Rx_eop        (* ST_RX_EOP    = 12 *)
    | Rx_eop2       (* ST_RX_EOP2   = 13 *)
    | Rx_eop3       (* ST_RX_EOP3   = 14 *)
    | Tx_j_a        (* ST_TX_J_A    = 15 *)
    | Tx_j_a2       (* ST_TX_J_A2   = 16 *)
    | Tx_j_dec      (* ST_TX_J_DEC  = 17 *)
    | Tx_k_chk      (* ST_TX_K_CHK  = 18 *)
    | Tx_k_next     (* ST_TX_K_NEXT = 19 *)
    | Tx_k_next2    (* ST_TX_K_NEXT2= 20 *)
    | Tx_k_a        (* ST_TX_K_A    = 21 *)
    | Tx_k_a2       (* ST_TX_K_A2   = 22 *)
    | Tx_k_dec      (* ST_TX_K_DEC  = 23 *)
    | Tx_j_chk      (* ST_TX_J_CHK  = 24 *)
    | Tx_j_next     (* ST_TX_J_NEXT = 25 *)
    | Tx_j_next2    (* ST_TX_J_NEXT2= 26 *)
    | Tx_hold_a     (* ST_TX_HOLD_A = 27 *)
    | Tx_hold_a2    (* ST_TX_HOLD_A2= 28 *)
    | Tx_se0_1      (* ST_TX_SE0_1  = 29 *)
    | Tx_se0_2      (* ST_TX_SE0_2  = 30 *)
    | Tx_se0_3      (* ST_TX_SE0_3  = 31 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let dp = i.pin_in.(4)               (* in_data[4]:  D+ *)
  and dm = i.pin_in.(5)               (* in_data[5]:  D- *)
  and count1_zero = i.count1_term     (* in_data[10] *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: count2 >= 6: six ones in a row *)
  and f0 = i.latched_in0              (* in_data[12]: phase bit 0 (latched_in[0]) *)
  and f1 = i.latched_in1              (* in_data[13]: phase bit 1 *)
  and shift_term = i.shift_term       (* in_data[14]: 8 bits shifted *)
  and f2 = i.slot.(0)                 (* in_data[16]: slot: flag2 (TX phase) *)
  and in_prev1 = i.slot.(1)           (* in_data[17]: D- at the previous sample *)
  and comm0 = i.slot.(3)              (* in_data[19]: slot: comm[0] *)
  and fifob_empty = i.fifo_b_e        (* in_data[26]: FIFO B (TX) empty *)
  and comm1 = i.slot_hi.(0)           (* in_data[28]: slot: comm[1] *)
  and comm2 = i.slot_hi.(1)           (* in_data[29]: slot: comm[2] *)
  and comm3 = i.slot_hi.(2)           (* in_data[30]: slot: comm[3] *)
  and shift_data = i.shift_data in    (* in_data[7]:  next bit to send *)

  (* ==================================================================================
     Outputs
     ================================================================================== *)
  let oe_o = o.pin_out.(2)            (* out_data[2]:  pin_out[2]; D+ / D- are cond_out[1:0] *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH (flags <= {cond_out[1:0]}, flag2 <= flag2_v) *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear count2) *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP (1 = FIFO B) *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 *)
  and flag2_v = o.sema_set            (* out_data[19]: OUT_FLAG2 *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1 *)
  and cond0 = o.cond_out0             (* cond_out[0]: D+ (uo_out[2]), the shifter's input, latched as F0 *)
  and cond1 = o.cond_out1 in          (* cond_out[1]: D- (uo_out[3]), latched as F1 *)

  (* ==================================================================================
     CFG0: shift_en, LSB first, latch_en, CRC16 reflected init ones,
     shifter input from cond_out[0], flag latch, comm loads from CONST
     CFG0 (ctrl_reg), one named field per bit group: the Verilog's CTRL
     concatenation mapped onto the Cfg0 record's fields
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  fifo_sram = false             (* FIFO_SRAM      = 0: the flop FIFO; the host may OR CFG_FIFO_SRAM in for the SRAM FIFO *)
                ; comm_load_k = true            (* COMM_LOAD_K    = 1: OUT_COMM_LOAD loads constant K[{out20, out18}] instead of preload[7:0] *)
                ; flag_latch = true             (* FLAG_LATCH     = 1: OUT_LATCH stores {cond_out[1:0]} in latched_in and out19 in flag2 *)
                ; shift_in_cond = true          (* SHIFT_IN_COND  = 1: shifter input = cond_out[0] instead of a pin *)
                ; crc_src = Shifter_input       (* CRC_SRC_OUT    = 0: CRC over the shifter input bit (1 = over its output bit) *)
                ; crc_xor_out = false           (* CRC_XOR_OUT    = 0: complement the CRC on OUT_LOAD_CRC *)
                ; crc_init_ones = true          (* CRC_INIT_ONES  = 1: OUT_CRC_CLEAR presets all ones instead of zero *)
                ; sema_set_wins = false         (* SEMA_SET_WINS  = 0: semaphore set beats clear in the same cycle *)
                ; fifo_dir = Rx                 (* FIFO_DIR_TX    = 0: RX (FSM pushes, host reads); 1 = TX (host writes, FSM pops) *)
                ; crc_reflect = true            (* CRC_REFLECT    = 1: LSB-first LFSR (reflected polynomial) *)
                ; crc_mode = Crc16              (* CRC_MODE       = 2: 0 off, 1 = CRC8, 2 = CRC16, 3 = CRC32 *)
                ; in_sync = Two_flops           (* IN_SYNC_SEL    = 0: 2-flop sync, 1 = 1 flop, 2 = raw pins *)
                ; comm_load_one = false         (* COMM_LOAD_ONE  = 0: OUT_COMM_LOAD also loads a 1 into the shifter *)
                ; shift_load_one = false        (* SHIFT_LOAD_ONE = 0: OUT_SHIFT with preload loads a 1 *)
                ; wrap_preload = false          (* WRAP_PRELOAD   = 0: count1 wraps to preload *)
                ; count_up = false              (* COUNT_UP       = 0: count1 counts up (0 = down) *)
                ; latch_en = true               (* LATCH2         = 1: use prism_out[2] as input latch enable *)
                ; count3_en = false             (* COUNT3_EN      = 0: pin_out[3] is count3's second command bit (was the count2 decrement enable) *)
                ; count32 = false               (* COUNT32        = 0: 32-bit count1 (0 = 24-bit) *)
                ; shift_wide = false            (* SHIFT_24_EN    = 0: wide shifter (count1) instead of comm *)
                ; shift_dir = Lsb_first         (* SHIFT_DIR      = 1: shift right (LSB first, newest bit at the top) *)
                ; shift_en = true               (* SHIFT_EN       = 1: enable shift operation *)
                ; latch_in_out = false          (* LATCH_IN_OUT   = 0: read back latched outputs instead of inputs *)
                ; clr_not_load = false          (* CLR_NOT_LOAD   = 0: OUT_COUNT1_CLEAR_LOAD clears (1) or loads from preload (0) *)
                ; shift_in_sel = 0 }            (* SHIFT_IN_SEL   = 0: shifter input pin ui_in[k] *)
  in
  { name = "chroma_usb_ls"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[2] = cond_out[0] (D+), uo_out[3] = cond_out[1] (D-), uo_out[4] = pin_out[2] (OE)
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     (UO1_SRC, UO5_SRC .. UO7_SRC = PIN_OFF)
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Cond_out 0                 (* UO2_SRC = PIN_COND0: D+ *)
                                      ; 3, Cond_out 1                 (* UO3_SRC = PIN_COND1: D- *)
                                      ; 4, Pin_out 2 ]                (* UO4_SRC = PIN_OUT2:  OE *)
  ; default_next = Idle                                               (* default: next_state = ST_IDLE *)

  (* ==================================================================================
     the defaults before the case: count1_dec = 1 (the bit timer runs in
     every state), every other output 0, cond_out[1:0] = 00
     ================================================================================== *)
  ; globals = [ set count1_dec ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: the line is idle (J, D+ low); phase 01 (sync / PID), counters
         primed; a K starts a packet.  The first of the receive states.
         Holds the receive phase at 01 (sync / PID): cond_out[0] = 1 is
         latched every clock, and count2 (the ones counter) is cleared. The
         first K (D+ high) is the start of a packet: count1 is loaded with
         half a bit so the first sample lands in the centre of that bit, and
         the bit engine starts at RX_WAIT_B. The bit timer (count1_dec) runs
         in every state of this chroma.
         ================================================================================== *)
      | Idle ->
        [ set cond0
        ; set latch
        ; set count2_inc
        ; set count2_dec ]                                        (* inc + dec = clear count2 *)
        @ when_ dp
            [ set count1_load                                     (* half a bit to the first centre *)
            ; next Rx_wait_b ]

      (* ==================================================================================
         RX_WAIT_A: the first half of a received bit; first half bit.
         count1 runs down from the half-bit preload; at zero it is reloaded
         and the second half starts (RX_WAIT_B). SE0 (D+ and D- both low) at
         any time is the end of the packet: RX_EOP.
         ================================================================================== *)
      | Rx_wait_a ->
        if_ count1_zero [ set count1_load; next Rx_wait_b ]
        @@ when_ (~:dp &: ~:dm) [ next Rx_eop ]

      (* ==================================================================================
         RX_WAIT_B: the second half of a received bit; second half bit, then
         sample.
         At zero the timer is reloaded and the bit is sampled in its centre
         (RX_SAMPLE). SE0 at any time: RX_EOP.
         ================================================================================== *)
      | Rx_wait_b ->
        if_ count1_zero [ set count1_load; next Rx_sample ]
        @@ when_ (~:dp &: ~:dm) [ next Rx_eop ]

      (* ==================================================================================
         RX_SAMPLE: the centre of a bit, NRZI decoded; NRZI: no transition = 1.
         The decoded bit is cond_out[0], which is also the shifter's input
         (SHIFT_IN_COND). D- equal to the level at the previous sample
         (in_prev1, captured by the sampling tree) is a 1: shift it in, count
         it in count2, feed it to the CRC, then RX_CHECK. A transition is a 0,
         which may be a stuffed bit: RX_ZERO decides.
         ================================================================================== *)
      | Rx_sample ->
        [ cond0 <-- (dm ==: in_prev1) ]                               (* cond_out[0] = 0, then 1 if (dm == in_prev1) *)
        @ if_ (dm ==: in_prev1)
            [ set shift; set count2_inc; set crc_update; next Rx_check ]
        @@ when_ (dm <>: in_prev1) [ next Rx_zero ]

      (* ==================================================================================
         RX_ZERO: a received 0, data or a stuff bit; a 0: stuffed after six ones.
         Six ones in a row (count2_cmp: count2 >= 6) mean this 0 was stuffed
         by the host: it is dropped, count2 is cleared, and the next bit is
         awaited (RX_WAIT_A). Otherwise it is data: shift a 0 in (cond_out[0]
         = 0), clear count2, update the CRC, then RX_CHECK.
         ================================================================================== *)
      | Rx_zero ->
        [ clear cond0 ]
        @ if_ count2_cmp
            [ set count2_inc
            ; set count2_dec                                      (* inc + dec = clear count2 *)
            ; next Rx_wait_a ]
        @@ when_ ~:count2_cmp
             [ set shift
             ; set count2_inc
             ; set count2_dec                                     (* inc + dec = clear count2 *)
             ; set crc_update
             ; next Rx_check ]

      (* ==================================================================================
         RX_CHECK: after a shifted bit, is the byte complete?
         shift_term (eight bits shifted) sends the byte to RX_BYTE; otherwise
         the next bit is awaited (RX_WAIT_A).
         ================================================================================== *)
      | Rx_check ->
        if_ shift_term [ next Rx_byte ]
        @@ when_ ~:shift_term [ next Rx_wait_a ]

      (* ==================================================================================
         RX_BYTE: a byte is in comm, first decision by phase.
         Phase 11 (F1 and F0: the data bytes of a DATA packet) pushes the byte
         into FIFO A and goes back for the next bit. Any other phase needs a
         second decision state (RX_BYTE2): a tree has three inputs.
         ================================================================================== *)
      | Rx_byte ->
        if_ (f0 &: f1)                                                (* data phase: push it *)
          [ set fifo_op; next Rx_wait_a ]
        @@ when_ ~:(f0 &: f1) [ next Rx_byte2 ]

      (* ==================================================================================
         RX_BYTE2: the other phases.
         Phase 01 (sync / PID) sends the byte to RX_PID to be decoded. Phases
         00 and 10 (the token bytes after the PID, handshakes, anything
         ignored) keep nothing: back to RX_WAIT_A.
         ================================================================================== *)
      | Rx_byte2 ->
        if_ (f0 &: ~:f1) [ next Rx_pid ]                              (* sync / PID phase *)
        @@ when_ ~:f0 [ next Rx_wait_a ]                              (* token bytes or ignored *)

      (* ==================================================================================
         RX_PID: the byte is the sync or a PID; sync byte (0x80) or a PID.
         The sync (0x80) has pid bits comm[1:0] = 00: the phase stays 01 and
         the PID is the next byte (RX_WAIT_A). Anything else is a PID: RX_PID2
         classifies it.
         ================================================================================== *)
      | Rx_pid ->
        if_ (~:comm0 &: ~:comm1) [ next Rx_wait_a ]
        @@ when_ (comm0 |: comm1) [ next Rx_pid2 ]

      (* ==================================================================================
         RX_PID2: which kind of PID?
         comm[1] = 0 is a token (OUT, IN, SOF, SETUP): RX_TOKEN. comm[1] = 1
         is a data or handshake PID: RX_NONTOK.
         ================================================================================== *)
      | Rx_pid2 ->
        if_ ~:comm1 [ next Rx_token ]                                 (* token *)
        @@ when_ comm1 [ next Rx_nontok ]                             (* data or handshake *)

      (* ==================================================================================
         RX_TOKEN: latch the phase from a token PID; IN -> phase 10, OUT / SETUP
         -> 00.
         IN (comm3 and not comm2) sets phase 10: a response is owed after the
         EOP. OUT, SETUP and SOF set phase 00: their bytes are not kept (v1
         has no address match or CRC5). Then RX_WAIT_A for the token's own
         bytes.
         ================================================================================== *)
      | Rx_token ->
        [ clear cond0
        ; cond1 <-- (comm3 &: ~:comm2)                                (* cond_out[1] = 0, then 1 if (comm3 && !comm2) *)
        ; set latch
        ; next Rx_wait_a ]

      (* ==================================================================================
         RX_NONTOK: a data or handshake PID; data -> phase 11 + CRC start, else
         00.
         comm0 = 1 is DATA0 / DATA1: phase 11 so the bytes that follow are
         pushed into FIFO A, and the CRC is preset (crc_clear, all ones) for
         the CRC16 check over them. comm0 = 0 is a handshake: phase 00. Then
         RX_WAIT_A.
         ================================================================================== *)
      | Rx_nontok ->
        [ cond0 <-- comm0                                             (* cond_out[1:0] = 00, then 11 if comm0 *)
        ; cond1 <-- comm0 ]
        @ if_ comm0 [ set latch; set crc_clear; next Rx_wait_a ]
        @@ when_ ~:comm0 [ set latch; next Rx_wait_a ]

      (* ==================================================================================
         RX_EOP: SE0 was seen, wait for the J after it; SE0 seen: wait for J.
         D- high again is the end of the EOP: RX_EOP2.
         ================================================================================== *)
      | Rx_eop ->
        when_ dm [ next Rx_eop2 ]

      (* ==================================================================================
         RX_EOP2: is a response owed?  anything to send?  (phase 1x).
         F1 set (phase 10 after an IN token, 11 after a DATA packet) means
         yes: RX_EOP3 starts it. Otherwise back to IDLE.
         ================================================================================== *)
      | Rx_eop2 ->
        if_ f1 [ next Rx_eop3 ]
        @@ when_ ~:f1 [ next Idle ]

      (* ==================================================================================
         RX_EOP3: start the response on the J after the EOP; DATA -> ACK (F1, F2
         = 0); IN -> FIFO bytes (F2 = 1, F1 = 0) or NAK (F2 = 1, F1 = 1).
         comm takes the sync (K0 = 0x80 by comm_load), count1 the half-bit
         time, count2 is cleared, and the transmit flags are latched: F0 <= 0
         (the line is J), F1 <= cond_out[1] = f0 or fifob_empty, flag2 <=
         flag2_v. After a DATA packet (f0): F1 = 1, F2 = 0, a handshake ACK is
         pending. After an IN token (not f0): F2 = 1 and F1 = FIFO B empty, so
         F1 = 0 sends the bytes the CPU queued in FIFO B and F1 = 1 sends a
         NAK. The first bit (the sync's 0) is sent from TX_J_A.
         ================================================================================== *)
      | Rx_eop3 ->
        [ clear cond0                                                 (* entering on J *)
        ; cond1 <-- (f0 |: fifob_empty) ]                             (* cond_out[1] = 0, then 1 if (f0 || fifob_empty) *)
        @ if_ f0
            [ set comm_load                                       (* K0 = sync *)
            ; set latch
            ; clear flag2_v
            ; set count1_load
            ; set count2_inc
            ; set count2_dec                                      (* inc + dec = clear count2 *)
            ; next Tx_j_a ]
        @@ when_ ~:f0
             [ set comm_load
             ; set latch
             ; set flag2_v
             ; set count1_load
             ; set count2_inc
             ; set count2_dec                                     (* inc + dec = clear count2 *)
             ; next Tx_j_a ]

      (* ==================================================================================
         TX_J_A: transmit, line J (cond = 01): the first half of a bit.
         cond = 01 drives D-, OE is on. At count1 zero the timer is reloaded
         and the second half starts (TX_J_A2).
         ================================================================================== *)
      | Tx_j_a ->
        [ set cond1; set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_j_a2 ]

      (* ==================================================================================
         TX_J_A2: line J for the second half of a bit.
         At count1 zero the timer is reloaded and the next bit is chosen
         (TX_J_DEC).
         ================================================================================== *)
      | Tx_j_a2 ->
        [ set cond1; set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_j_dec ]

      (* ==================================================================================
         TX_J_DEC: on J, choose the next bit (NRZI: a 1 stays, a 0 toggles); next
         bit: stuff / one (stay J) / zero (to K).
         Six ones sent (count2_cmp): a stuff bit, a 0 that consumes no shifter
         bit, so the line toggles to K (TX_K_A) and count2 is cleared. Next
         bit (shift_data) = 1: shift it out, count it, stay on J (TX_J_CHK).
         Next bit = 0: shift it out, clear count2, toggle to K (TX_K_CHK, the
         INC target).
         ================================================================================== *)
      | Tx_j_dec ->
        [ set cond1; set oe_o
        ; set shift                                               (* default path: a 0 -> K_CHK *)
        ; set count2_inc
        ; set count2_dec ]                                        (* inc + dec = clear count2 *)
        @ if_ count2_cmp
            [ clear shift
            ; set count2_inc
            ; set count2_dec                                      (* inc + dec = clear count2 *)
            ; next Tx_k_a ]
        @@ elif (~:count2_cmp &: shift_data)
             [ set shift
             ; clear count2_inc
             ; clear count2_dec
             ; set count2_inc
             ; next Tx_j_chk ]
        @@ [ inc ]                                                    (* next_state = ST_TX_K_CHK (INC) *)

      (* ==================================================================================
         TX_K_CHK: on K after a shifted bit, is the byte out?
         shift_term (the byte's last bit was just taken) goes to TX_K_NEXT for
         the next byte; otherwise the bit is timed (TX_K_A).
         ================================================================================== *)
      | Tx_k_chk ->
        [ set cond0; set oe_o ]
        @ if_ shift_term [ next Tx_k_next ]
        @@ when_ ~:shift_term [ next Tx_k_a ]

      (* ==================================================================================
         TX_K_NEXT: the byte is out (on K), is a handshake byte owed?  byte done:
         handshake byte, else NEXT2.
         F1 set: load the handshake into comm, K1 = ACK (0xD2) when F2 = 0 or
         K2 = NAK (0x5A) when F2 = 1, and latch F1 <= 0, F2 <= 0 (the EOP
         follows it) and F0 <= 1 (K, the level HOLD will keep). Then TX_K_A.
         F1 clear: TX_K_NEXT2 looks at the data case.
         ================================================================================== *)
      | Tx_k_next ->
        [ set cond0; set oe_o ]                                   (* LATCH keeps F0 = K *)
        @ if_ (f1 &: ~:f2)                                            (* ACK *)
            [ set comm_load; set ksel0; set latch; next Tx_k_a ]
        @@ elif (f1 &: f2)                                            (* NAK *)
             [ set comm_load; set ksel1; set latch; next Tx_k_a ]
        @@ [ inc ]                                                    (* next_state = ST_TX_K_NEXT2 (INC) *)

      (* ==================================================================================
         TX_K_NEXT2: the next data byte, or the end of the packet; FIFO byte, or
         hold the last bit then EOP.
         F1 = 0, F2 = 1 and FIFO B not empty: pop the next byte into comm
         (fifo_op with push_pop = FIFO B) and send it (TX_K_A). F2 = 0 (the
         handshake byte was the last) or FIFO B empty: the packet is done;
         latch F0 <= K so the last bit's level is held for its full bit time
         (TX_HOLD_A).
         ================================================================================== *)
      | Tx_k_next2 ->
        [ set cond0; set oe_o ]
        @ if_ (~:f1 &: f2 &: ~:fifob_empty)
            [ set fifo_op; set push_pop; next Tx_k_a ]
        @@ when_ (~:f1 &: (~:f2 |: fifob_empty))
             [ set latch                                          (* F0 <= K: the level HOLD keeps *)
             ; next Tx_hold_a ]

      (* ==================================================================================
         TX_K_A: transmit, line K (cond = 10): the first half of a bit.
         cond = 10 drives D+, OE is on. At count1 zero the timer is reloaded
         and the second half starts (TX_K_A2).
         ================================================================================== *)
      | Tx_k_a ->
        [ set cond0; set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_k_a2 ]

      (* ==================================================================================
         TX_K_A2: line K for the second half of a bit.
         At count1 zero the timer is reloaded and the next bit is chosen
         (TX_K_DEC).
         ================================================================================== *)
      | Tx_k_a2 ->
        [ set cond0; set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_k_dec ]

      (* ==================================================================================
         TX_K_DEC: on K, choose the next bit (mirror of TX_J_DEC).
         Stuff bit: toggle to J (TX_J_A), count2 cleared. Next bit = 1: shift,
         count, stay on K (TX_K_CHK). Next bit = 0: shift, clear count2,
         toggle to J (TX_J_CHK, the INC target).
         ================================================================================== *)
      | Tx_k_dec ->
        [ set cond0; set oe_o
        ; set shift                                               (* default path: a 0 -> J_CHK *)
        ; set count2_inc
        ; set count2_dec ]                                        (* inc + dec = clear count2 *)
        @ if_ count2_cmp
            [ clear shift
            ; set count2_inc
            ; set count2_dec                                      (* inc + dec = clear count2 *)
            ; next Tx_j_a ]
        @@ elif (~:count2_cmp &: shift_data)
             [ set shift
             ; clear count2_inc
             ; clear count2_dec
             ; set count2_inc
             ; next Tx_k_chk ]
        @@ [ inc ]                                                    (* next_state = ST_TX_J_CHK (INC) *)

      (* ==================================================================================
         TX_J_CHK: on J after a shifted bit, is the byte out?
         shift_term goes to TX_J_NEXT; otherwise the bit is timed (TX_J_A).
         ================================================================================== *)
      | Tx_j_chk ->
        [ set cond1; set oe_o ]
        @ if_ shift_term [ next Tx_j_next ]
        @@ when_ ~:shift_term [ next Tx_j_a ]

      (* ==================================================================================
         TX_J_NEXT: the byte is out (on J), is a handshake byte owed?
         Mirror of TX_K_NEXT: F1 set loads K1 (ACK) or K2 (NAK) into comm and
         latches F1 <= 0, F2 <= 0, F0 <= 0 (J); then TX_J_A. F1 clear:
         TX_J_NEXT2.
         ================================================================================== *)
      | Tx_j_next ->
        [ set cond1; set oe_o ]                                   (* LATCH keeps F0 = J; F1 <- 0 *)
        @ if_ (f1 &: ~:f2)
            [ set comm_load; set ksel0; set latch; next Tx_j_a ]
        @@ elif (f1 &: f2)
             [ set comm_load; set ksel1; set latch; next Tx_j_a ]
        @@ [ inc ]                                                    (* next_state = ST_TX_J_NEXT2 (INC) *)

      (* ==================================================================================
         TX_J_NEXT2: the next data byte, or the end of the packet (on J).
         Mirror of TX_K_NEXT2: pop the next FIFO B byte and send it (TX_J_A),
         or latch F0 <= J and hold the last bit (TX_HOLD_A).
         ================================================================================== *)
      | Tx_j_next2 ->
        [ set cond1; set oe_o ]
        @ if_ (~:f1 &: f2 &: ~:fifob_empty)
            [ set fifo_op; set push_pop; next Tx_j_a ]
        @@ when_ (~:f1 &: (~:f2 |: fifob_empty))
             [ set latch                                          (* F0 <= J *)
             ; next Tx_hold_a ]

      (* ==================================================================================
         TX_HOLD_A: the last bit held (its level from F0), then the EOP: the
         first half bit.
         The decision states took the last bit at the start of its bit time,
         so its level, F0 (1 = K drives D+, 0 = J drives D-), is held here for
         a full bit time. At count1 zero: TX_HOLD_A2.
         ================================================================================== *)
      | Tx_hold_a ->
        [ cond0 <-- f0                                                (* cond_out[0] = 0, then 1 if f0 *)
        ; cond1 <-- ~:f0                                              (* cond_out[1] = 0, then 1 if !f0 *)
        ; set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_hold_a2 ]

      (* ==================================================================================
         TX_HOLD_A2: the last bit's level for its second half bit.
         Same level from F0; at count1 zero the EOP starts (TX_SE0_1).
         ================================================================================== *)
      | Tx_hold_a2 ->
        [ cond0 <-- f0
        ; cond1 <-- ~:f0
        ; set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_se0_1 ]

      (* ==================================================================================
         TX_SE0_1: the EOP, first half bit of SE0; SE0 for 1.5 bits, then
         release.
         Both cond bits low with OE on drive D+ and D- low. The SE0 lasts
         three half-bit periods (SE0_1, SE0_2, SE0_3), 1.5 bit times.
         ================================================================================== *)
      | Tx_se0_1 ->
        [ set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_se0_2 ]

      (* ==================================================================================
         TX_SE0_2: the EOP, second half bit of SE0.
         At count1 zero: TX_SE0_3.
         ================================================================================== *)
      | Tx_se0_2 ->
        [ set oe_o ]
        @ when_ count1_zero [ set count1_load; next Tx_se0_3 ]

      (* ==================================================================================
         TX_SE0_3: the EOP, third half bit of SE0, then release.
         At count1 zero OE drops: the pull-up returns the line to J and the
         chroma is back in IDLE for the next packet.
         ================================================================================== *)
      | Tx_se0_3 ->
        [ set oe_o ]
        @ when_ count1_zero [ set count1_load; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"usb_ls.ml" chroma
