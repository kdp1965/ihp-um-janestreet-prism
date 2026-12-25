(* ==================================================================================
   PRISM USB full-speed device Chroma

   A 12 Mbit/s USB device on two input pins (D+ = ui_in[4], D- = ui_in[5])
   and three output pins (D+ = uo_out[2], D- = uo_out[3], OE = uo_out[4])
   driving external tri-state buffers.  Full speed: idle J = D+ 1 / D- 0.
   At 5 clocks per bit the bit level is hardware (CFG3[31:30]): the
   recoverer (prism_mrx.v in NRZI mode) decodes, drops stuff bits and
   shifts every received bit into comm itself; the transmitter
   (prism_nrzi_tx.v) sends comm's bits on timer 2's tick while out[2] is
   high and ends the packet with the EOP when it drops.  The FSM works on
   bytes: a byte is complete when shift_term rises, and whatever it does
   with it (push, decode, pop the next) must happen within the five clocks
   before the next bit shifts.

   Receive: busy (slot 15) rises at the SOP.  Byte 1 is the sync (pid bits
   00: wait for the next), byte 2 the PID: a token (01) latches IN (F1 =
   pid3 & !pid2) and SOF (F0 = pid2 & !pid3) and reads its two bytes; data
   (11) and handshakes (10) outside a transaction of ours are ignored.
   Token byte 1 ({endp[0], addr}) must equal K3 (even endpoints) or count2
   (odd endpoints: the host writes 0x80 | addr there), which also gives
   endp[0] (F0 <= count2 match).  SETUP / OUT to us: both token bytes go to
   FIFO A, then the DATA packet that follows: its PID, payload and CRC16 go
   to FIFO A too and the CRC is checked over the hardware shifts; a good
   CRC is ACKed (host interrupt), a bad one gets no answer.  IN to us:
   endpoint 0 or 1, the packet in FIFO B complete (host_in[0] = ready: the
   host clears it before writing a packet - PID, payload, CRC16 - and sets
   it after the tag) and the tag matching (count2 >= COMPARE says "for the
   odd endpoint": the host writes COMPARE 0 for endpoint 1, 0xFF for
   endpoint 0) is sent after the EOP; otherwise NAK.  Every IN to us is
   answered: a token left unanswered is a transaction error to the host,
   and three in a row halt the pipe (the nsh stall of 2026-12-21).
   Endpoints 8-15 alias 0-7 (endp[3] is not decoded: the decision state
   has three inputs per tree and ready took endp[3]'s place).

   Transmit: after the host's EOP (SE0 seen, then J) count1 times the
   turnaround (PRELOAD = 14: one J bit plus two bit times), comm takes the
   sync (K0 = 0x80) and out[2] rises; each completed byte is followed by the
   next FIFO B byte, or the handshake byte (K1 = ACK 0xD2, K2 = NAK 0x5A),
   and out[2] drops after the last.  Response flags: F1 = data from FIFO B,
   F0 = ACK (neither = NAK).

   Not here (host or hardware): CRC5 on tokens, DATA0/1 toggle (the host
   writes the PID), retransmission on a missing ACK, endpoints above 1 for
   IN (always NAK), STALL.

   Host set-up: CFG3 = pin 4, enable, hb 5, shifter input = recovered bit,
   DDR, NRZI RX, NRZI TX (0xC0000358 with the pin); PRELOAD2 = 4 (bit
   clock); COMM_PINS lanes: uo_out[2] 0, [3] 1, [4] 2 (0x22000); CFG2 slots:
   in16 = busy (15), in19 = comm[0], in28..30 = comm[1..3], in31 = comm ==
   K3 (0xD876500F); CONST = {addr, 0x5A, 0xD2, 0x80}; count2 = 0x80 | addr;
   COMPARE as above; PRELOAD = 14; CRC_POLY 0xA001, CRC_EXPECTED 0xB001;
   shard 1 CFG0 fifo_dir = TX (FIFO B).

   The Hardcaml rendering of chromas/chroma_usb_fs.v (32 states).  The
   Verilog's bare "else next_state = <the next state>" legs (PID -> PID2,
   TOK2_DEC -> IN_DEC, IN_DEC -> NAK, TX_NEXT2 -> TX_LAST, DPID -> IGNORE)
   are yosys-prism's inc with its auto-loop: they are written `inc` here so
   the port keeps the hardware's behaviour.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States.  yosys-prism: a plain `else` to the next declared state is
   the INC bit, and the state it enters returns here when none of its
   conditions match (the automatic loop); so an INC target either always
   jumps (PID2, IN_DEC, NAK) or spells its stay out as a condition
   (TX_LAST, IGNORE).  Any other `else` is a tree jump.

   The declaration order is the state numbering, the same as the Verilog's
   case order and its localparam values (ST_IDLE = 0 ... ST_DATA_END = 31).
   ================================================================================== *)
module States = struct
  type t =
    | Idle          (* ST_IDLE        = 0:  line idle: comm realigned, flags 00 *)
    | Sync_bits     (* ST_SYNC_BITS   = 1:  a packet: bits of the sync / PID byte *)
    | Sync_byte     (* ST_SYNC_BYTE   = 2 *)
    | Pid           (* ST_PID         = 3:  data / handshake -> IGNORE *)
    | Pid2          (* ST_PID2        = 4:  token -> TOK_PID, sync -> SYNC_BITS *)
    | Tok_pid       (* ST_TOK_PID     = 5:  F1 <= IN, F0 <= SOF *)
    | Tok2_bits     (* ST_TOK2_BITS   = 6:  token byte 2 *)
    | Tok2_byte     (* ST_TOK2_BYTE   = 7 *)
    | Tok2_dec      (* ST_TOK2_DEC    = 8:  SETUP / OUT -> its data; IN -> IN_DEC *)
    | In_dec        (* ST_IN_DEC      = 9:  IN: anything queued for this endpoint? *)
    | Nak           (* ST_NAK         = 10: response flags <= NAK *)
    | Send          (* ST_SEND        = 11: response flags <= data from FIFO B *)
    | Tok1_bits     (* ST_TOK1_BITS   = 12: SETUP / OUT token byte 1 *)
    | Tok1_byte     (* ST_TOK1_BYTE   = 13 *)
    | Tok1_chk      (* ST_TOK1_CHK    = 14: our address: push it *)
    | Tok1i_bits    (* ST_TOK1I_BITS  = 15: IN token byte 1 *)
    | Tok1i_byte    (* ST_TOK1I_BYTE  = 16 *)
    | Tok1i_chk     (* ST_TOK1I_CHK   = 17: our address: F0 <= endp[0] *)
    | Wait_eop      (* ST_WAIT_EOP    = 18: the host's EOP: SE0 then J *)
    | Tx_delay      (* ST_TX_DELAY    = 19: turnaround *)
    | Tx_sync       (* ST_TX_SYNC     = 20: a byte's bits go out *)
    | Tx_byte       (* ST_TX_BYTE     = 21: a byte is out: next from FIFO B, else NEXT2 *)
    | Tx_next2      (* ST_TX_NEXT2    = 22: end of data, or the handshake byte *)
    | Tx_last       (* ST_TX_LAST     = 23: the handshake byte's bits *)
    | Tx_last2      (* ST_TX_LAST2    = 24 *)
    | Dsync_bits    (* ST_DSYNC_BITS  = 25: the DATA packet of our SETUP / OUT *)
    | Dsync_byte    (* ST_DSYNC_BYTE  = 26 *)
    | Dpid          (* ST_DPID        = 27: DATA0 / DATA1? *)
    | Ignore        (* ST_IGNORE      = 28: wait for the line to go idle *)
    | Data_bits     (* ST_DATA_BITS   = 29: payload and CRC bytes *)
    | Data_byte     (* ST_DATA_BYTE   = 30 *)
    | Data_end      (* ST_DATA_END    = 31: CRC good -> ACK *)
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
  and ready = i.host_in0              (* in_data[8]:  host_in[0]: the FIFO B packet is complete (tag set) *)
  and count1_zero = i.count1_term     (* in_data[10] *)
  and tag_odd = i.count2_cmp          (* in_data[11]: count2 >= COMPARE: the FIFO B packet is for the odd endpoint *)
  and f0 = i.latched_in0              (* in_data[12]: latched_in[0]: SOF (after the PID), endp[0] (after token byte 1), ACK (response) *)
  and f1 = i.latched_in1              (* in_data[13]: latched_in[1]: IN token, then data response *)
  and shift_term = i.shift_term       (* in_data[14]: 8 bits shifted *)
  and addr_odd = i.count2_eq_comm     (* in_data[15]: count2 == comm: token byte 1 is {1, our address} *)
  and busy = i.slot.(0)               (* in_data[16]: slot: line busy (receiving, or our transmitter on) *)
  and comm0 = i.slot.(3)              (* in_data[19]: slot: comm[0] *)
  and crc_ok = i.crc_ok               (* in_data[22] *)
  and fifob_empty = i.fifo_b_e        (* in_data[26]: FIFO B (TX) empty *)
  and comm1 = i.slot_hi.(0)           (* in_data[28]: slot: comm[1] *)
  and comm2 = i.slot_hi.(1)           (* in_data[29]: slot: comm[2] *)
  and comm3 = i.slot_hi.(2)           (* in_data[30]: slot: comm[3] *)
  and addr_even = i.slot_hi.(3) in    (* in_data[31]: slot: comm == K3: token byte 1 is {0, our address} *)

  (* ==================================================================================
     Outputs
     ================================================================================== *)
  let tx_on = o.pin_out.(2)           (* out_data[2]:  pin_out[2]: the transmitter sends comm's bits *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH (flags <= {cond_out[1:0]}) *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE (per hardware shift) *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP (1 = FIFO B) *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1 *)
  and cond0 = o.cond_out0             (* cond_out[0]: latched as F0 *)
  and cond1 = o.cond_out1 in          (* cond_out[1]: latched as F1 *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group: the Verilog's CTRL
     concatenation mapped onto the Cfg0 record's fields
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  fifo_sram = false             (* FIFO_SRAM      = 0: the flop FIFO; the host may OR CFG_FIFO_SRAM in for the SRAM FIFO *)
                ; comm_load_k = true            (* COMM_LOAD_K    = 1: OUT_COMM_LOAD loads constant K[{out20, out18}] instead of preload[7:0] *)
                ; flag_latch = true             (* FLAG_LATCH     = 1: OUT_LATCH stores {cond_out[1:0]} in latched_in and out19 in flag2 *)
                ; shift_in_cond = false         (* SHIFT_IN_COND  = 0: shifter input = cond_out[0] instead of a pin (CFG3[8] takes the recovered bit) *)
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
                ; latch_en = true               (* LATCH_EN       = 1: latch_en *)
                ; count3_en = false             (* COUNT3_EN      = 0: pin_out[3] is count3's second command bit *)
                ; count32 = false               (* COUNT32        = 0: 32-bit count1 (0 = 24-bit) *)
                ; shift_wide = false            (* SHIFT_24_EN    = 0: wide shifter (count1) instead of comm *)
                ; shift_dir = Lsb_first         (* SHIFT_DIR      = 1: shift right (LSB first, newest bit at the top) *)
                ; shift_en = true               (* SHIFT_EN       = 1: enable shift operation *)
                ; latch_in_out = false          (* LATCH_IN_OUT   = 0: read back latched outputs instead of inputs *)
                ; clr_not_load = false          (* CLR_NOT_LOAD   = 0: OUT_COUNT1_CLEAR_LOAD clears (1) or loads from preload (0) *)
                ; shift_in_sel = 0 }            (* SHIFT_IN_SEL   = 0: shifter input pin ui_in[k] *)
  in
  { name = "chroma_usb_fs"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[2] = D+, [3] = D-, [4] = OE: the transmitter's lanes 0-2 on
     pinmux code 6 (COMM_PINS 0x22000)
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     (UO1_SRC, UO5_SRC .. UO7_SRC = PIN_OFF)
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Shift_bit                  (* UO2_SRC = PIN_SHIFT: D+ (lane 0) *)
                                      ; 3, Shift_bit                  (* UO3_SRC = PIN_SHIFT: D- (lane 1) *)
                                      ; 4, Shift_bit ]                (* UO4_SRC = PIN_SHIFT: OE (lane 2) *)
  ; default_next = Idle                                               (* default: next_state = ST_IDLE *)

  (* ==================================================================================
     the defaults before the case: count1_dec = 1 (the turnaround timer
     runs in every state), every other output 0, cond_out[1:0] = 00
     ================================================================================== *)
  ; globals = [ set count1_dec ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: the line is idle (J, D+ high); comm_count 0 for the first bit,
         flags 00.  The first of the states that receive a packet from the host.
         Every clock comm_load realigns the shifter (comm_count 0, so the
         first received bit lands in bit 0) and latch stores flags 00. busy
         rising (the recoverer saw the SOP) ends both and starts the sync byte
         (SYNC_BITS). Every byte below is received by two states: the _BITS
         state leaves when shift_term is low (the previous byte's completion
         has passed, the new byte is under way), the _BYTE state when it rises
         again (the eighth bit is in). count1 (the turnaround timer) runs in
         every state.
         ================================================================================== *)
      | Idle ->
        [ set comm_load; set latch ]
        @ when_ busy [ clear comm_load; clear latch; next Sync_bits ]

      (* ==================================================================================
         SYNC_BITS: the sync or PID byte is being shifted in; bits of the sync or
         the PID.
         The hardware recoverer decodes NRZI, drops the stuff bits and shifts
         the bits into comm. busy dropping (SE0, the line going quiet) returns
         to IDLE; shift_term low means the byte is under way (SYNC_BYTE).
         ================================================================================== *)
      | Sync_bits ->
        if_ ~:busy [ next Idle ]
        @@ when_ ~:shift_term [ next Sync_byte ]

      (* ==================================================================================
         SYNC_BYTE: wait for the eighth bit of the sync or PID.
         busy dropping: IDLE. shift_term: the byte is in comm, PID decodes it.
         ================================================================================== *)
      | Sync_byte ->
        if_ ~:busy [ next Idle ]
        @@ when_ shift_term [ next Pid ]

      (* ==================================================================================
         PID: the byte in comm is the sync or a PID, first split; the byte in
         comm: sync (pid bits 00) or a PID.
         pid bit 1 (comm1) set is a data PID (11) or a handshake (10): neither
         is addressed to us at this point, so the packet is ignored until the
         line goes quiet (IGNORE). Otherwise PID2 splits token from sync (PID2
         is the INC target and always jumps).
         ================================================================================== *)
      | Pid ->
        if_ comm1 [ next Ignore ]                                     (* data or a handshake outside our transaction *)
          [ inc ]                                                     (* next_state = ST_PID2 (INC: PID2 always jumps) *)

      (* ==================================================================================
         PID2: token or sync?
         comm0 set: pid bits 01, a token (OUT, IN, SOF, SETUP): TOK_PID.
         Clear: pid bits 00, the byte was the sync (0x80) and the PID comes
         next (SYNC_BITS).
         ================================================================================== *)
      | Pid2 ->
        if_ comm0 [ next Tok_pid ]                                    (* a token *)
          [ next Sync_bits ]                                          (* the sync: the PID comes next *)

      (* ==================================================================================
         TOK_PID: latch the token kind while the PID is still in comm; F1 <= IN,
         F0 <= SOF (the PID is still in comm).
         F1 <= IN (pid3 and not pid2: IN = 1001), F0 <= SOF (pid2 and not
         pid3: SOF = 0101); OUT (0001) and SETUP (1101) leave both clear. An
         IN token's byte 1 is read by TOK1I_BITS (the address check latches
         endp[0] there), the others' by TOK1_BITS.
         ================================================================================== *)
      | Tok_pid ->
        [ cond1 <-- (comm3 &: ~:comm2)                                (* if (comm3 && !comm2) cond_out[1] = 1 *)
        ; cond0 <-- (comm2 &: ~:comm3)                                (* if (comm2 && !comm3) cond_out[0] = 1 *)
        ; set latch ]
        @ if_ (comm3 &: ~:comm2) [ next Tok1i_bits ] [ next Tok1_bits ]

      (* ==================================================================================
         TOK2_BITS: token byte 2, {crc5[4:0], endp[3:1]}, under way; token byte
         2: {crc5, endp[3:1]}.
         Reached only for a token with our address. busy dropping (a truncated
         token): IDLE. shift_term low: TOK2_BYTE.
         ================================================================================== *)
      | Tok2_bits ->
        if_ ~:busy [ next Idle ]
        @@ when_ ~:shift_term [ next Tok2_byte ]

      (* ==================================================================================
         TOK2_BYTE: wait for the eighth bit of token byte 2.
         busy dropping: IDLE. shift_term: TOK2_DEC decides by the token kind.
         ================================================================================== *)
      | Tok2_byte ->
        if_ ~:busy [ next Idle ]
        @@ when_ shift_term [ next Tok2_dec ]

      (* ==================================================================================
         TOK2_DEC: the token is complete, what follows it?
         F1 clear (SETUP or OUT): push byte 2 into FIFO A (the host reads the
         whole token) and wait for the DATA packet the host sends next
         (DSYNC_BITS). F1 set (IN): IN_DEC decides the response (the INC
         target, it always leaves).
         ================================================================================== *)
      | Tok2_dec ->
        if_ ~:f1                                                      (* SETUP / OUT: the host sees the token, its DATA follows *)
          [ set fifo_op; next Dsync_bits ]
          [ inc ]                                                     (* next_state = ST_IN_DEC (INC: IN_DEC always leaves) *)

      (* ==================================================================================
         IN_DEC: an IN token to us, is there a packet to send?  IN: endpoint 0 /
         1 with its packet queued?
         comm0 / comm1 are endp[1] / endp[2] from byte 2: set means endpoint 2
         or above, always NAK (endpoints 8-15 alias 0-7: endp[3] is not
         decoded, the tree's third input is ready). ready (host_in[0]) low
         means the host is still writing FIFO B: NAK, never silence, since an
         unanswered IN is a transaction error and three in a row halt the
         pipe. Otherwise FIFO B not empty and its tag matching the endpoint
         (tag_odd = count2 >= COMPARE, f0 = endp[0] from the address check)
         sends it (SEND); anything else NAK.
         ================================================================================== *)
      | In_dec ->
        if_ (comm0 |: comm1 |: ~:ready)                               (* endpoint 2 or above, or a packet being written *)
          [ next Nak ]
        @@ elif (~:fifob_empty &: (tag_odd ==: f0)) [ next Send ]
        @@ [ inc ]                                                    (* next_state = ST_NAK (INC) *)

      (* ==================================================================================
         NAK: the response is a NAK; response flags 00.
         Latch the response flags 00 (F1 = 0: no data, F0 = 0: not ACK), then
         wait for the host's EOP (WAIT_EOP).
         ================================================================================== *)
      | Nak ->
        [ set latch; next Wait_eop ]

      (* ==================================================================================
         SEND: the response is the packet in FIFO B; response flags 10: FIFO B.
         Latch the response flags 10 (F1 = 1: data from FIFO B follows the
         sync), then WAIT_EOP.
         ================================================================================== *)
      | Send ->
        [ set cond1; set latch; next Wait_eop ]

      (* ==================================================================================
         TOK1_BITS: byte 1 of an OUT, SETUP or SOF token, {endp[0], addr}; SETUP
         / OUT token byte 1: {endp[0], address}.
         F0 set means SOF: the frame number is nobody's address, ignore the
         packet (IGNORE); busy dropping goes there too. shift_term low:
         TOK1_BYTE.
         ================================================================================== *)
      | Tok1_bits ->
        if_ (f0 |: ~:busy) [ next Ignore ]                            (* SOF: not ours *)
        @@ when_ ~:shift_term [ next Tok1_byte ]

      (* ==================================================================================
         TOK1_BYTE: wait for the eighth bit of token byte 1.
         busy dropping: IDLE. shift_term: TOK1_CHK compares the address.
         ================================================================================== *)
      | Tok1_byte ->
        if_ ~:busy [ next Idle ]
        @@ when_ shift_term [ next Tok1_chk ]

      (* ==================================================================================
         TOK1_CHK: is the OUT / SETUP token ours?  our address?  the host sees
         the token.
         addr_even (comm == K3 = {0, addr}) or addr_odd (comm == count2 = {1,
         addr}) is our address with endp[0] = 0 or 1: push byte 1 into FIFO A
         (the host takes endp[0] from it) and read byte 2 (TOK2_BITS).
         Neither: IGNORE until the line is quiet.
         ================================================================================== *)
      | Tok1_chk ->
        if_ (~:addr_even &: ~:addr_odd) [ next Ignore ]
          [ set fifo_op; next Tok2_bits ]

      (* ==================================================================================
         TOK1I_BITS: byte 1 of an IN token under way; IN token byte 1.
         busy dropping: IDLE. shift_term low: TOK1I_BYTE.
         ================================================================================== *)
      | Tok1i_bits ->
        if_ ~:busy [ next Idle ]
        @@ when_ ~:shift_term [ next Tok1i_byte ]

      (* ==================================================================================
         TOK1I_BYTE: wait for the eighth bit of the IN token's byte 1.
         busy dropping: IDLE. shift_term: TOK1I_CHK.
         ================================================================================== *)
      | Tok1i_byte ->
        if_ ~:busy [ next Idle ]
        @@ when_ shift_term [ next Tok1i_chk ]

      (* ==================================================================================
         TOK1I_CHK: is the IN token ours?  Then F0 <= endp[0]; our address?  F0
         <= endp[0], F1 kept.
         The flags are latched with F1 kept (cond_out[1] = f1, still IN) and
         F0 <= addr_odd, which is endp[0] of the matching address. Ours
         (addr_even or addr_odd): TOK2_BITS reads byte 2 for the endpoint. Not
         ours: no latch, IGNORE.
         ================================================================================== *)
      | Tok1i_chk ->
        [ cond1 <-- f1
        ; cond0 <-- addr_odd
        ; set latch ]
        @ if_ (~:addr_even &: ~:addr_odd) [ clear latch; next Ignore ]
            [ next Tok2_bits ]

      (* ==================================================================================
         WAIT_EOP: the host's EOP, SE0 then J; SE0 ends the packet, J ends the
         EOP.
         busy drops at the SE0; dp high after that is the J that ends the EOP.
         Then count1 is loaded with the turnaround (PRELOAD = 14: the J bit
         plus two bit times) and the response starts (TX_DELAY).
         ================================================================================== *)
      | Wait_eop ->
        when_ (~:busy &: dp) [ set count1_load; next Tx_delay ]

      (* ==================================================================================
         TX_DELAY: the turnaround before our response, the first of the states
         that send it.
         At count1 zero comm takes the sync (K0 = 0x80) and the transmitter is
         turned on in TX_SYNC.
         ================================================================================== *)
      | Tx_delay ->
        when_ count1_zero
          [ set comm_load                                         (* K0 = sync *)
          ; next Tx_sync ]

      (* ==================================================================================
         TX_SYNC: the transmitter sends comm's bits; the byte's first bits go
         out.
         tx_on (out[2]) makes prism_nrzi_tx shift comm out on timer 2's tick.
         Once shift_term is low the byte is under way: TX_BYTE waits for its
         end.
         ================================================================================== *)
      | Tx_sync ->
        [ set tx_on ]
        @ when_ ~:shift_term [ next Tx_byte ]

      (* ==================================================================================
         TX_BYTE: the byte is out, the next one must be in comm within five
         clocks; a byte is out: the next data byte at once.
         shift_term with F1 (a data response) and FIFO B not empty: pop the
         next byte into comm (fifo_op with push_pop = FIFO B) and keep sending
         (TX_SYNC). shift_term otherwise: TX_NEXT2 ends the data or sends the
         handshake.
         ================================================================================== *)
      | Tx_byte ->
        [ set tx_on ]
        @ if_ (shift_term &: f1 &: ~:fifob_empty)
            [ set fifo_op; set push_pop; next Tx_sync ]
        @@ when_ shift_term [ next Tx_next2 ]

      (* ==================================================================================
         TX_NEXT2: end of the data, or the handshake byte; data done, or the
         handshake byte.
         F1 (data, and FIFO B is now empty): drop tx_on, the transmitter
         appends the EOP, and wait for the line to go quiet (IGNORE). Not F1:
         the response is a handshake; comm takes K1 = ACK (0xD2) when F0 is
         set, else K2 = NAK (0x5A), and TX_LAST sends it (the INC target).
         ================================================================================== *)
      | Tx_next2 ->
        [ set tx_on
        ; set comm_load                                           (* (the else: NAK, K2) *)
        ; set ksel1 ]
        @ if_ f1                                                      (* no more data: the EOP *)
            [ clear tx_on; clear comm_load; clear ksel1; next Ignore ]
        @@ elif f0                                                    (* ACK, K1 *)
             [ clear ksel1; set ksel0; next Tx_last ]
        @@ [ inc ]                                                    (* next_state = ST_TX_LAST (INC) *)

      (* ==================================================================================
         TX_LAST: the handshake byte's bits go out; the handshake byte's first
         bits.
         Stays while shift_term is still high from the sync (spelled out as a
         condition: an INC target's unmatched case would loop back to
         TX_NEXT2), then TX_LAST2 waits for the end of the byte.
         ================================================================================== *)
      | Tx_last ->
        [ set tx_on ]
        @ if_ ~:shift_term [ next Tx_last2 ]
        @@ when_ shift_term [ next Tx_last ]                          (* (a tree, not the loop) *)

      (* ==================================================================================
         TX_LAST2: wait for the end of the handshake byte.
         shift_term: drop tx_on, the transmitter sends the EOP, IGNORE until
         the line is quiet.
         ================================================================================== *)
      | Tx_last2 ->
        [ set tx_on ]
        @ when_ shift_term [ clear tx_on; next Ignore ]

      (* ==================================================================================
         DSYNC_BITS: the DATA packet after our SETUP / OUT token; after the
         token's EOP: its first bits.
         The line is idle between the token's EOP and the DATA packet;
         shift_term is still high from token byte 2, and drops when the first
         bit of the DATA packet's sync shifts in (the byte count stays
         aligned: the token was three bytes). Then DSYNC_BYTE.
         ================================================================================== *)
      | Dsync_bits ->
        when_ ~:shift_term [ next Dsync_byte ]

      (* ==================================================================================
         DSYNC_BYTE: wait for the eighth bit of the DATA packet's sync or PID.
         busy dropping here is a truncated packet: IDLE. shift_term: DPID.
         ================================================================================== *)
      | Dsync_byte ->
        if_ ~:busy [ next Idle ]
        @@ when_ shift_term [ next Dpid ]

      (* ==================================================================================
         DPID: sync, DATA0 / DATA1, or something else?
         pid bits 00: it was the sync, the PID follows (DSYNC_BITS). pid bits
         11: DATA0 or DATA1; push the PID into FIFO A (the host sees the
         toggle), preset the CRC (crc_clear, all ones) and receive the payload
         (DATA_BITS). Anything else (a token or a handshake where data was
         expected): IGNORE (the INC target).
         ================================================================================== *)
      | Dpid ->
        if_ (~:comm0 &: ~:comm1) [ next Dsync_bits ]
        @@ elif (comm0 &: comm1)
             [ set fifo_op                                        (* the PID: the host sees the toggle *)
             ; set crc_clear
             ; next Data_bits ]
        @@ [ inc ]                                                    (* next_state = ST_IGNORE (INC) *)

      (* ==================================================================================
         IGNORE: not for us, or our own EOP: wait for the line to go quiet; not
         for us, or our EOP: wait for the line.
         busy dropping returns to IDLE. The stay while busy is spelled out as
         a condition because IGNORE is an INC target of DPID: its unmatched
         case would otherwise loop back there.
         ================================================================================== *)
      | Ignore ->
        if_ ~:busy [ next Idle ]
        @@ when_ busy [ next Ignore ]                                 (* (a tree, not the loop) *)

      (* ==================================================================================
         DATA_BITS: a payload or CRC byte under way, the CRC running; payload and
         CRC: every byte to FIFO A.
         crc_update enables the CRC over every hardware shift. busy dropping
         is the packet's EOP: DATA_END checks the CRC. shift_term low:
         DATA_BYTE.
         ================================================================================== *)
      | Data_bits ->
        [ set crc_update ]
        @ if_ ~:busy [ next Data_end ]
        @@ when_ ~:shift_term [ next Data_byte ]

      (* ==================================================================================
         DATA_BYTE: wait for the eighth bit of a payload or CRC byte.
         crc_update stays on. busy dropping: DATA_END. shift_term: push the
         byte into FIFO A (payload and the two CRC bytes alike) and continue
         (DATA_BITS).
         ================================================================================== *)
      | Data_byte ->
        [ set crc_update ]
        @ if_ ~:busy [ next Data_end ]
        @@ when_ shift_term [ set fifo_op; next Data_bits ]

      (* ==================================================================================
         DATA_END: the DATA packet ended, was its CRC16 good?  good CRC: ACK
         (flags 01) and tell the host.
         crc_ok (the residue over payload and CRC equals CRC_EXPECTED): latch
         the response flags 01 (F0 = ACK), raise the host interrupt (a packet
         is in FIFO A) and send the ACK after the turnaround (WAIT_EOP). A bad
         CRC gets no answer: IDLE, the host retries.
         ================================================================================== *)
      | Data_end ->
        [ set cond0 ]
        @ if_ crc_ok [ set latch; set host_irq; next Wait_eop ]
            [ next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"usb_fs.ml" chroma
