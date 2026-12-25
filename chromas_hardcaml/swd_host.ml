(* ==================================================================================
   PRISM SWD host Chroma (2026-09-29: 20 states)

   An ARM Serial Wire Debug host (ADIv5): it makes SWCLK, drives SWDIO or
   lets the target drive it, and runs a transfer from the request to the
   data with the turnarounds between them.  Unfractured (shard 0 owns both
   FIFOs); SWDIO goes through an external buffer with an output enable, as
   the lanes of the SPI master do.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_out[0]      uo_out[1]     SWCLK (idle high)
     shift_data      uo_out[2]     SWDIO out (comm bit 0: LSB first)
     pin_out[1]      uo_out[3]     SWDIO output enable: 1 = the host drives
     prism_in[2]     ui_in[2]      SWDIO level

   Two operations, started by a toggle of host_in[0], host interrupt at the
   end:

     COMPARE != 0   RAW: LIMIT3 + 1 bits from FIFO B, the host driving: the
                    line reset (56 ones), the JTAG-to-SWD sequence, idle
                    cycles.  Nothing comes back.
     COMPARE = 0    TRANSFER: LIMIT3 = 7 and the request byte in FIFO B
                    (start, APnDP, RnW, A2, A3, parity, stop, park: 0xA5
                    reads DPIDR), host_in[1] = its RnW bit, and for a write
                    five more bytes, the data and its parity in bit 0 of the
                    last.
                      request  8 bits out
                      Trn      one clock, the line released
                      ACK      3 bits in (OK = 1 0 0 on the wire)
                      read:    33 bits in (data, parity), Trn
                      write:   Trn, 33 bits out
                      no OK:   Trn, and that is all
                    FIFO A gets the ACK in the top of a byte (>> 5: 1 OK, 2
                    WAIT, 4 FAULT, 7 nobody there) and after a read the four
                    data bytes and the parity in the top of a fifth (>> 7).
                    The host checks that parity and makes the one it sends.

   Timing: the host changes SWDIO when SWCLK falls and the target takes it
   when SWCLK rises; the target changes it when SWCLK rises and the host
   takes it at the end of the low half (through the two-flop synchroniser:
   a half period of 3 clocks or more, PRELOAD >= 2).  The states that
   decide what comes next all sit in a high half, which they make longer by
   their one clock each: SWCLK never makes an edge that is not a bit.

   Bit counts: count3 against its limit, which the FSM loads from K2 (the
   ACK: 2) and K3 (the data: 32); the first part of an operation uses the
   limit the host wrote.  Bytes: the comm shift count.  Two flags remember
   where a transfer is: "data" (latched_in[0]) and "write" (latched_in[1]).

   Host side: CFG1 in_prev0 <- host_in[0] (8); CFG2 slots 17-19 = comm[5],
   comm[6], comm[7] (codes 10, 11, 12: the ACK); CONST = 0x2002FF00 (K3 32,
   K2 2, K1 0xFF the idle line, K0); COMM = 0xFF before the PRISM is
   enabled; shard 1's CFG0 = FIFO_DIR_TX; PRELOAD = half SWCLK period - 1.
   After a transfer that was not OK the host flushes FIFO B.

   The Hardcaml rendering of chromas/chroma_swd_host.v (20 states).  Every
   leg is spelled out in the Verilog (no bare else), so there is no inc.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog case order =
   the localparam values STATE_IDLE = 0 ... STATE_DONE = 19)
   ================================================================================== *)
module States = struct
  type t =
    | Idle        (* STATE_IDLE   = 0 *)
    | Tpop        (* STATE_TPOP   = 1:  the next byte to send *)
    | Tl          (* STATE_TL     = 2:  sending, SWCLK low *)
    | Th          (* STATE_TH     = 3:  sending, SWCLK high; the shift at its end *)
    | Thl         (* STATE_THL    = 4:  SWCLK high of the last bit sent *)
    | Tend        (* STATE_TEND   = 5:  sent: the end, or a transfer's turnaround *)
    | Trn_w       (* STATE_TRN_W  = 6:  the rest of a high half, the line released *)
    | Trn_l       (* STATE_TRN_L  = 7:  turnaround, SWCLK low *)
    | Trn_h       (* STATE_TRN_H  = 8:  turnaround, SWCLK high *)
    | Tdisp       (* STATE_TDISP  = 9:  after it: the ACK ... *)
    | Tdisp2      (* STATE_TDISP2 = 10: ... the data to write, or the end *)
    | Rl          (* STATE_RL     = 11: receiving, SWCLK low; the sample at its end *)
    | Rpush       (* STATE_RPUSH  = 12: a byte is in *)
    | Rh          (* STATE_RH     = 13: receiving, SWCLK high *)
    | Rll         (* STATE_RLL    = 14: SWCLK low of the last bit received *)
    | Rendp       (* STATE_RENDP  = 15: what is in comm goes to the FIFO *)
    | Rdisp       (* STATE_RDISP  = 16: received: the data, or the ACK ... *)
    | Rdisp2      (* STATE_RDISP2 = 17: ... which is OK or not ... *)
    | Rdisp3      (* STATE_RDISP3 = 18: ... for a read or a write *)
    | Done        (* STATE_DONE   = 19: host interrupt *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let host0 = i.host_in0              (* in_data[8]:  toggles: start *)
  and reading = i.host_in1            (* in_data[9]:  host_in[1]: the transfer's RnW *)
  and tick = i.count1_term            (* in_data[10]: count1_term: half a period done *)
  and transfer = i.count2_cmp         (* in_data[11]: count2 (0) >= COMPARE: COMPARE = 0 *)
  and in_data_part = i.latched_in0    (* in_data[12]: flag: past the ACK *)
  and writing = i.latched_in1         (* in_data[13]: flag: the turnaround leads to the data to write *)
  and shift_term = i.shift_term       (* in_data[14]: seven bits since the load *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: host_in[0] at the last start *)
  and ack0 = i.slot.(1)               (* in_data[17]: slot comm[5]: the first ACK bit *)
  and ack1 = i.slot.(2)               (* in_data[18]: slot comm[6] *)
  and ack2 = i.slot.(3)               (* in_data[19]: slot comm[7]: the last *)
  and fifo_b_empty = i.fifo_b_e       (* in_data[26] *)
  and last = i.slot_hi.(1) in         (* in_data[29]: count3 >= its limit: the last bit of this part *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma)
     ================================================================================== *)
  let swclk = o.pin_out.(0)           (* out_data[0]:  pin_out[0] *)
  and oe = o.pin_out.(1)              (* out_data[1]:  pin_out[1]: the host drives SWDIO *)
  and count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (alone: clear; with bit 0: limit load) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: store the flags *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: command bit 0 (alone: + 1) *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP: 1 = FIFO B (pop), 0 = FIFO A (push) *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1 *)
  and data_flag = o.cond_out0         (* cond_out[0]: the "data" flag OUT_LATCH stores *)
  and write_flag = o.cond_out1 in     (* cond_out[1]: the "write" flag *)

  (* ==================================================================================
     Configuration (ctrl_reg = CFG0), the Verilog localparams:
       SHIFT_IN_SEL   2    SWDIO level on ui_in[2]
       MSHIFT_EN      0
       CLR_NOT_LOAD   0
       LATCH_IN_OUT   0
       SHIFT_EN       1
       SHIFT_DIR      1    LSB first
       SHIFT_24_EN    0
       COUNT32        0
       COUNT3_EN      1    pin_out[3] is count3's second command bit
       LATCH2         1    OUT_LATCH enabled: the two flags
       COUNT_UP       0
       WRAP_PRELOAD   0
       SHIFT_LOAD_ONE 0
       COMM_LOAD_ONE  1    a load counts the first bit: shift_term before the eighth
       IN_SYNC_SEL    0    two flops
       CRC_MODE       0
       CRC_REFLECT    0
       FIFO_DIR_TX    0    FIFO A is RX: the ACK and the data read
       SEMA_SET_WINS  0
       CRC_INIT_ONES  0
       CRC_XOR_OUT    0
       CRC_SRC_OUT    0
       SHIFT_IN_COND  0
       FLAG_LATCH     1    OUT_LATCH stores {cond_out[1], cond_out[0]}: write, data
       COMM_LOAD_K    1    OUT_COMM_LOAD takes K[{out20, out18}]
       FIFO_SRAM      0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 2                (* SHIFT_IN_SEL = 2: SWDIO level on ui_in[2] *)
                ; shift_en = true                 (* SHIFT_EN *)
                ; shift_dir = Lsb_first           (* SHIFT_DIR = 1: LSB first *)
                ; count3_en = true                (* COUNT3_EN: pin_out[3] is count3's second command bit *)
                ; latch_en = true                 (* LATCH2: OUT_LATCH enabled: the two flags *)
                ; comm_load_one = true            (* COMM_LOAD_ONE: a load counts the first bit: shift_term before the eighth *)
                ; in_sync = Two_flops             (* IN_SYNC_SEL = 0: two flops *)
                ; fifo_dir = Rx                   (* FIFO_DIR_TX = 0: FIFO A is RX: the ACK and the data read *)
                ; flag_latch = true               (* FLAG_LATCH: OUT_LATCH stores {cond_out[1], cond_out[0]}: write, data *)
                ; comm_load_k = true }            (* COMM_LOAD_K: OUT_COMM_LOAD takes K[{out20, out18}] *)
  in
  { name = "chroma_swd_host"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0                  (* UO1_SRC = PIN_OUT0:  SWCLK *)
                                      ; 2, Shift_bit                  (* UO2_SRC = PIN_SHIFT: SWDIO out *)
                                      ; 3, Pin_out 1 ]                (* UO3_SRC = PIN_OUT1:  SWDIO output enable; UO4..UO7 = PIN_OFF *)
  ; default_next = Idle                                               (* default: next_state = STATE_IDLE *)
  ; globals = [ set swclk ]                                           (* swclk = 1: SWCLK idles high *)

  (* ==================================================================================
     the other defaults: every output 0, cond_out[0] = 0 (the "data" flag
     OUT_LATCH stores), cond_out[1] = 0 (the "write" flag)
     ================================================================================== *)
  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: SWCLK high, the line driven.
         ================================================================================== *)
      | Idle ->
        [ set oe ]
        @ when_ (host0 ^: in_prev0)                                   (* start: both flags 0, the bits counted from 0 *)
            [ set latch; set count3_hi; next Tpop ]

      (* ==================================================================================
         TPOP: sending (the first part of an operation, or the data of a write):
         the next byte to send (still the high half: no edge if there is nothing
         to send).
         ================================================================================== *)
      | Tpop ->
        [ set oe ]
        @ if_ fifo_b_empty [ next Done ]
        @@ when_ ~:fifo_b_empty
             [ set fifo_op; set push_pop; set count1_load; next Tl ]

      (* ==================================================================================
         TL: the last bit takes its own high state.
         ================================================================================== *)
      | Tl ->
        [ clear swclk; set oe; set count1_dec ]
        @ if_ (tick &: last) [ set count1_load; next Thl ]
        @@ when_ tick [ set count1_load; next Th ]

      (* ==================================================================================
         TH: the target takes the bit as this state is entered.
         ================================================================================== *)
      | Th ->
        [ set oe; set count1_dec ]
        @ if_ (tick &: shift_term)                                    (* the eighth bit of a byte *)
            [ set shift_en; set count3_lo; next Tpop ]
        @@ when_ tick
             [ set shift_en; set count3_lo; set count1_load; next Tl ]

      (* ==================================================================================
         THL: SWCLK high of the last bit sent.
         ================================================================================== *)
      | Thl ->
        [ set oe; set count1_dec ]
        @ when_ tick [ next Tend ]

      (* ==================================================================================
         TEND: a RAW operation or the data of a write: done.
         ================================================================================== *)
      | Tend ->
        [ set oe ]
        @ if_ (in_data_part |: ~:transfer) [ next Done ]
        @@ when_ (~:in_data_part &: transfer)                         (* a request: the turnaround, then the ACK *)
             [ set count1_load; next Trn_l ]

      (* ==================================================================================
         TRN_W: the turnaround (one clock with the line released): what is left
         of the high half of the last bit received.
         ================================================================================== *)
      | Trn_w ->
        [ set count1_dec ]
        @ when_ tick [ set count1_load; next Trn_l ]

      (* ==================================================================================
         TRN_L: turnaround, SWCLK low.
         ================================================================================== *)
      | Trn_l ->
        [ clear swclk; set count1_dec ]
        @ when_ tick [ set count1_load; next Trn_h ]

      (* ==================================================================================
         TRN_H: turnaround, SWCLK high.
         ================================================================================== *)
      | Trn_h ->
        [ set count1_dec ]
        @ when_ tick [ next Tdisp ]

      (* ==================================================================================
         TDISP: after it: the ACK ...
         ================================================================================== *)
      | Tdisp ->
        if_ ~:in_data_part                                            (* after the request: the ACK, 3 bits *)
          [ set count3_hi
          ; set count3_lo                                         (* limit <= K2, count3 <= 0 *)
          ; set ksel1
          ; set comm_load                                         (* (and the byte count from 1) *)
          ; set count1_load
          ; next Rl ]
        @@ when_ in_data_part [ next Tdisp2 ]

      (* ==================================================================================
         TDISP2: ... the data to write, or the end.
         ================================================================================== *)
      | Tdisp2 ->
        if_ writing                                                   (* after the ACK of a write: its data, 33 bits *)
          [ set count3_hi
          ; set count3_lo                                         (* limit <= K3, count3 <= 0 *)
          ; set ksel0
          ; set ksel1
          ; next Tpop ]
        @@ when_ ~:writing                                            (* after the data read, or an ACK that was not OK *)
             [ next Done ]

      (* ==================================================================================
         RL: receiving (the ACK, or the data of a read): the bit is taken as
         SWCLK rises.
         ================================================================================== *)
      | Rl ->
        [ clear swclk; set count1_dec ]
        @ if_ (tick &: shift_term)                                    (* the eighth bit of a byte *)
            [ set shift_en; set count3_lo; set count1_load; next Rpush ]
        @@ when_ tick
             [ set shift_en; set count3_lo; set count1_load; next Rh ]

      (* ==================================================================================
         RPUSH: a byte is in.
         ================================================================================== *)
      | Rpush ->
        [ set fifo_op
        ; set comm_load                                           (* the byte count from 1 again *)
        ; next Rh ]

      (* ==================================================================================
         RH: the last bit takes its own low state.
         ================================================================================== *)
      | Rh ->
        [ set count1_dec ]
        @ if_ (tick &: last) [ set count1_load; next Rll ]
        @@ when_ tick [ set count1_load; next Rl ]

      (* ==================================================================================
         RLL: SWCLK low of the last bit received.
         ================================================================================== *)
      | Rll ->
        [ clear swclk; set count1_dec ]
        @ when_ tick [ set shift_en; set count1_load; next Rendp ]

      (* ==================================================================================
         RENDP: the ACK, or the parity of the data read.
         ================================================================================== *)
      | Rendp ->
        [ set fifo_op; next Rdisp ]

      (* ==================================================================================
         RDISP: received: the data, or the ACK ...
         ================================================================================== *)
      | Rdisp ->
        if_ in_data_part [ next Trn_w ]                               (* the data of a read is in *)
        @@ when_ ~:in_data_part [ next Rdisp2 ]

      (* ==================================================================================
         RDISP2: the ACK: 1 0 0 is OK.
         ================================================================================== *)
      | Rdisp2 ->
        [ set data_flag ]                                         (* "data": what follows is not the ACK any more *)
        @ if_ (ack0 &: ~:ack1 &: ~:ack2) [ next Rdisp3 ]
        @@ when_ (~:ack0 |: ack1 |: ack2)                             (* WAIT, FAULT, or nobody: the turnaround and the end *)
             [ set latch; next Trn_w ]

      (* ==================================================================================
         RDISP3: ... for a read or a write.
         ================================================================================== *)
      | Rdisp3 ->
        [ set data_flag
        ; write_flag <-- ~:reading ]                                  (* "write", unless this is a read *)
        @ if_ reading                                                 (* the data follows at once, 33 bits *)
            [ set latch
            ; set count3_hi
            ; set count3_lo                                       (* limit <= K3, count3 <= 0 *)
            ; set ksel0
            ; set ksel1
            ; set comm_load
            ; next Rh ]
        @@ when_ ~:reading                                            (* the turnaround first *)
             [ set latch; next Trn_w ]

      (* ==================================================================================
         DONE: the line driven high again.
         ================================================================================== *)
      | Done ->
        [ set oe
        ; set host_irq
        ; set comm_load
        ; set ksel0                                               (* K1: 0xFF *)
        ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"swd_host.ml" chroma
