(* ==================================================================================
   PRISM CAN 2.0A receiver Chroma (v2, 2026-09-28: 12 states)

   Receives standard (11-bit ID) data frames and acknowledges the good
   ones.  RXD (1 = recessive, 0 = dominant) is ui_in[3]; TXD is uo_out[1] =
   pin_out[0]
   meaning "drive dominant" (1 only in the ACK slot; the board inverts it
   for a transceiver's TXD and ANDs it with a transmitter's).

   Bit clock: count1 counts up and wraps at PRELOAD (= one bit time - 1),
   so count1_term is a periodic tick; the sampler (CFG3: input 3, falling
   edge, timer action with preset k = 2) sets count1 to PRELOAD >> 2 on
   every recessive-to-dominant edge, which puts the tick 75 % into the bit
   after each edge.  One wait state per bit; the FSM never reloads count1.

   Bits: at every tick the FSM shifts RXD into comm (MSB first) and feeds
   the CRC (CRC-15 0x4599 in the unit's 16-bit mode: polynomial 0x8B32,
   init 0, expected 0 after the 15 CRC bits).  The bit-stuff unit (CFG3[14],
   count2 = run length - 1, COMPARE = 4) drops a stuff bit in hardware:
   that tick's shift, CRC update and count3 step are cancelled and input 30
   (dropped) says so until the next shift, which keeps the byte push off.

   Fields: count3 counts bits in the header (limit K3 = 19 = SOF + 18) and
   the CRC (limit K2 = 15), and bytes in the data field (limit = the DLC
   from a masked load of comm, mask 0xF0, when the header ends: comm then
   holds {ID0, RTR, IDE, r0, DLC}).  Every 8th bit of the header and every
   data byte is pushed into the RX FIFO: the host gets {SOF, ID[10:4]},
   {ID[3:0], RTR, IDE, r0, DLC3}, {ID0, RTR, IDE, r0, DLC[3:0]} and the data
   bytes.  The phase lives in the FSM flags (OUT_LATCH + FLAG_LATCH): F0 =
   data field, F1 = CRC field.  The tail (ACK delimiter + EOF) is 8 shifts
   of a freshly loaded comm, ended by shift_term.

   Frame end: with the CRC register at 0 after the CRC field the ACK slot
   is driven dominant from the delimiter's tick for 1.25 bit times (timer 2,
   PRELOAD2 restart on entry into the ACK state, one-shot); the host
   interrupt follows the EOF and the CRC register (0 = good) stays readable
   until the next SOF.

   Host set-up (see test_can_rx): CFG1 = 0; CFG2 = slot 1 (input 17) = 15;
   CFG3 = SMP_EN | SMP_SRC(3) | SMP_FALL | SMP_TIMER | SMP_PRESET(2) |
   STUFF_EN; CONST = {19, 15, 0, 0}; COUNT3 mask byte = 0xF0; COMPARE = 4;
   PRELOAD = bit - 1; PRELOAD2 = 1.25 bit - 2, restart on entry into the
   ACK state, one-shot; CRC_POLY = 0x8B32, CRC_EXPECTED = 0.

   Not in v2: extended / remote frames, a DLC above 8 (counted as that many
   bytes), error signalling, late-edge resynchronisation.

   The Hardcaml rendering of chromas/chroma_can_rx.v (12 states).  The
   INC legs are DISP -> CHK and EVENT -> CAP (their bare "else" goes to
   the next state, value + 1; the targets always exit): `inc` below, as
   yosys-prism compiles them.  CHK, CAP3 and TAILC spell both of their
   legs out ("if (c) ... else if (!c) ..."), so they are two trees.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (INC legs: DISP -> CHK, EVENT -> CAP; their targets always exit)
   The order is the state numbering, the same as the Verilog localparams:
   ST_IDLE = 0 ... ST_END = 11.
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* ST_IDLE  = 4'd0:  bus idle: a falling edge is the SOF *)
    | Wait      (* ST_WAIT  = 4'd1:  one bit: shift and CRC at the tick *)
    | Disp      (* ST_DISP  = 4'd2:  count the bit (header / CRC) or the byte (data), push bytes *)
    | Chk       (* ST_CHK   = 4'd3:  count3 at its limit? *)
    | Event     (* ST_EVENT = 4'd4:  end of the CRC, the data (-> CRC) or the header (INC -> CAP) *)
    | Cap       (* ST_CAP   = 4'd5:  limit <= the DLC, comm cleared, phase = data *)
    | Cap3      (* ST_CAP3  = 4'd6:  DLC = 0: straight to the CRC field *)
    | Td        (* ST_TD    = 4'd7:  the CRC delimiter's tick: ACK or not *)
    | Ack       (* ST_ACK   = 4'd8:  ACK slot: dominant until timer 2 ticks (1.25 bits) *)
    | Tail      (* ST_TAIL  = 4'd9:  ACK delimiter + EOF: 8 shifts *)
    | Tailc     (* ST_TAILC = 4'd10 *)
    | End       (* ST_END   = 4'd11: interrupt *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let rxd = i.pin_in.(3)              (* rxd         = in_data[3]:  RXD (1 = recessive) *)
  and count1_term = i.count1_term     (* count1_term = in_data[10]: the bit clock's tick *)
  and f0 = i.latched_in0              (* f0          = in_data[12]: phase: data field *)
  and f1 = i.latched_in1              (* f1          = in_data[13]: phase: CRC field *)
  and shift_term = i.shift_term       (* shift_term  = in_data[14]: 8 bits since the last comm load *)
  and pending = i.slot.(1)            (* pending     = in_data[17]: slot: sampler edge not yet consumed (the SOF) *)
  and crc_ok = i.crc_ok               (* crc_ok      = in_data[22]: CRC register == 0 *)
  and tick2 = i.slot_hi.(0)           (* tick2       = in_data[28]: timer 2 (the ACK slot's length) *)
  and count3_cmp = i.slot_hi.(1)      (* count3_cmp  = in_data[29]: count3 >= limit *)
  and dropped = i.slot_hi.(2) in      (* dropped     = in_data[30]: the last tick's bit was a stuff bit *)

  (* ==================================================================================
     Outputs
     ================================================================================== *)
  let txd_dom = o.pin_out.(0)         (* out_data[0]:  pin_out[0]: drive the bus dominant *)
  and count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: phase <= {cond_out[1:0]} *)
  and fifo_push = o.fifo_op           (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_step = o.count1_step     (* out_data[6]:  OUT_COUNT1_INC_DEC (the bit clock runs in every state) *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: command bit 0 *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR (also restarts the stuff unit's run) *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD (K[{ksel1, ksel0}]) *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0: with the limit command, the masked comm load *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1: with the limit command, the constant K[{1, ksel0}] *)
  and cond0 = o.cond_out0             (* cond_out[0]: latched as F0 = data field *)
  and cond1 = o.cond_out1 in          (* cond_out[1]: latched as F1 = CRC field *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group: the Verilog localparams
       FIFO_SRAM      1'd0   0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in
       COMM_LOAD_K    1'd1   OUT_COMM_LOAD loads constant K[{out20, out18}]
       FLAG_LATCH     1'd1   OUT_LATCH stores {cond_out[1:0]} in latched_in (the phase)
       SHIFT_IN_COND  1'd0   shifter input = the pin
       CRC_SRC_OUT    1'd0   CRC over the shifter input bit
       CRC_XOR_OUT    1'd0
       CRC_INIT_ONES  1'd0   CRC-15 starts from 0
       SEMA_SET_WINS  1'd0
       FIFO_DIR_TX    1'd0   RX: the FSM pushes, the host reads
       CRC_REFLECT    1'd0   MSB first
       CRC_MODE       2'd2   16 bits (the 15-bit polynomial shifted up one)
       IN_SYNC_SEL    2'd0   2-flop sync
       COMM_LOAD_ONE  1'd0
       SHIFT_LOAD_ONE 1'd0
       WRAP_PRELOAD   1'd1   count1 wraps at PRELOAD: a periodic tick
       COUNT_UP       1'd1   count1 counts up
       LATCH2         1'd1   OUT_LATCH enabled
       COUNT3_EN      1'd1   pin_out[3] is count3's second command bit
       COUNT32        1'd0
       SHIFT_24_EN    1'd0   comm shifts
       SHIFT_DIR      1'd0   MSB first
       SHIFT_EN       1'd1
       LATCH_IN_OUT   1'd0
       CLR_NOT_LOAD   1'd0
       SHIFT_IN_SEL   2'd3   RXD = ui_in[3]
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 3                (* SHIFT_IN_SEL = 3: RXD = ui_in[3] *)
                ; shift_en = true                 (* SHIFT_EN *)
                ; shift_dir = Msb_first           (* SHIFT_DIR = 0: MSB first *)
                ; count3_en = true                (* COUNT3_EN: pin_out[3] is count3's second command bit *)
                ; latch_en = true                 (* LATCH2: OUT_LATCH enabled *)
                ; count_up = true                 (* COUNT_UP: count1 counts up *)
                ; wrap_preload = true             (* WRAP_PRELOAD: count1 wraps at PRELOAD: a periodic tick *)
                ; in_sync = Two_flops             (* IN_SYNC_SEL = 0: 2-flop sync *)
                ; crc_mode = Crc16                (* CRC_MODE = 2: 16 bits (the 15-bit polynomial shifted up one) *)
                ; crc_reflect = false             (* CRC_REFLECT = 0: MSB first *)
                ; fifo_dir = Rx                   (* FIFO_DIR_TX = 0: RX: the FSM pushes, the host reads *)
                ; crc_init_ones = false           (* CRC_INIT_ONES = 0: CRC-15 starts from 0 *)
                ; crc_src = Shifter_input         (* CRC_SRC_OUT = 0: CRC over the shifter input bit *)
                ; shift_in_cond = false           (* SHIFT_IN_COND = 0: shifter input = the pin *)
                ; flag_latch = true               (* FLAG_LATCH: OUT_LATCH stores {cond_out[1:0]} in latched_in (the phase) *)
                ; comm_load_k = true              (* COMM_LOAD_K: OUT_COMM_LOAD loads constant K[{out20, out18}] *)
                ; fifo_sram = false }             (* FIFO_SRAM = 0: the flop FIFO; the host may OR CFG_FIFO_SRAM in *)
  in
  { name = "chroma_can_rx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0 ]            (* UO1_SRC = PIN_OUT0: TXD: drive dominant (the ACK slot); UO2..UO7 = PIN_OFF *)
  ; default_next = Idle                                         (* default: next_state = ST_IDLE *)

  (* ==================================================================================
     the defaults before the case: count1_step = 1, every other output
     0, cond_out[1:0] = 0
     ================================================================================== *)
  ; globals = [ set count1_step ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: the SOF edge: header limit 19, CRC (and the stuff run) cleared
         ================================================================================== *)
      | Idle ->
        if_ pending
          [ set count3_hi
          ; set count3_lo                                       (* limit <= K3 = 19 (and count3 <= 0) *)
          ; set ksel1
          ; set ksel0
          ; set crc_clear
          ; set latch                                           (* phase <= 00 (header) *)
          ; next Wait ]
        @@ when_ rxd                                                  (* idle: keep comm empty and its count at 0 *)
             [ set comm_load                                    (* K0 = 0 *)
             ; next Idle ]

      (* ==================================================================================
         WAIT: the tick: take the bit (the stuff unit may cancel it)
         ================================================================================== *)
      | Wait ->
        when_ count1_term
          [ set shift
          ; set crc_update
          ; next Disp ]

      (* ==================================================================================
         DISP: a stuff bit, or a data-field bit inside a byte: nothing to count
         ================================================================================== *)
      | Disp ->
        [ set count3_lo ]                                       (* INC leg (header / CRC bit): count it *)
        @ if_ (dropped |: (f0 &: ~:shift_term))
            [ clear count3_lo
            ; next Wait ]
        @@ elif (shift_term &: ~:f1)                                  (* a byte of the header or the data *)
             [ set fifo_push
             ; next Chk ]
        @@ [ inc ]                                                    (* else next_state = ST_CHK *)

      (* ==================================================================================
         CHK: count3 at its limit?  EVENT; else the next bit (WAIT).
         ================================================================================== *)
      | Chk ->
        if_ count3_cmp [ next Event ]
        @@ when_ ~:count3_cmp [ next Wait ]

      (* ==================================================================================
         EVENT: a field ended: CRC -> tail, data -> CRC, header -> (INC) CAP
         ================================================================================== *)
      | Event ->
        [ set cond1                                             (* (latched only in the data-done leg: phase = CRC) *)
        ; set fifo_push ]                                       (* INC leg: the header's last byte {ID0, RTR, IDE, r0, DLC} *)
        @ if_ f1                                                      (* CRC done: the delimiter is the next tick *)
            [ clear fifo_push
            ; next Td ]
        @@ elif f0                                                    (* data done: 15 CRC bits (K2), phase = CRC *)
             [ clear fifo_push
             ; set count3_hi
             ; set count3_lo
             ; set ksel1                                        (* limit <= K2 = 15 *)
             ; set latch
             ; next Wait ]
        @@ [ inc ]                                                    (* else next_state = ST_CAP *)

      (* ==================================================================================
         CAP: limit <= comm & ~mask (the DLC), comm <= K1 = 0, phase = data
         ================================================================================== *)
      | Cap ->
        [ set cond0
        ; set count3_hi
        ; set count3_lo
        ; set ksel0                                             (* the masked load (and K1 for the comm load) *)
        ; set comm_load
        ; set latch
        ; next Cap3 ]

      (* ==================================================================================
         CAP3: no data at all?
         ================================================================================== *)
      | Cap3 ->
        [ set cond1 ]                                           (* (latched only below: phase = CRC) *)
        @ if_ count3_cmp                                              (* DLC = 0: the CRC field starts now *)
            [ set count3_hi
            ; set count3_lo
            ; set ksel1                                         (* limit <= K2 = 15 *)
            ; set latch
            ; next Wait ]
        @@ when_ ~:count3_cmp [ next Wait ]

      (* ==================================================================================
         TD: the delimiter's tick: ACK a good CRC.  The first of the tail states:
         delimiter, ACK, EOF.
         ================================================================================== *)
      | Td ->
        if_ (count1_term &: crc_ok) [ next Ack ]
        @@ when_ (count1_term &: ~:crc_ok)                            (* no ACK: comm reloaded for the 8 tail shifts *)
             [ set comm_load                                    (* K0 *)
             ; next Tail ]

      (* ==================================================================================
         ACK: dominant until timer 2 says the slot is over
         ================================================================================== *)
      | Ack ->
        [ set txd_dom ]
        @ when_ tick2
            [ set comm_load                                     (* K0: 8 tail shifts from here *)
            ; next Tail ]

      (* ==================================================================================
         TAIL: ACK delimiter + EOF (the no-ACK path: ACK slot + 7)
         ================================================================================== *)
      | Tail ->
        when_ count1_term
          [ set shift
          ; next Tailc ]

      (* ==================================================================================
         TAILC: the eighth tail shift (shift_term) ends the frame (END); else
         another shift (TAIL).
         ================================================================================== *)
      | Tailc ->
        if_ shift_term [ next End ]
        @@ when_ ~:shift_term [ next Tail ]

      (* ==================================================================================
         END: frame received (the CRC register says whether it was good)
         ================================================================================== *)
      | End ->
        [ set host_irq
        ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"can_rx.ml" chroma
