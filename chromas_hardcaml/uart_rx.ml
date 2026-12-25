(* ==================================================================================
   PRISM UART receiver Chroma (2026-09-28: 5 states)

   An 8N1 receiver on ui_in[0] that pushes every byte into the shard's RX
   FIFO and runs a CRC-8 over the data bits (the mirror of chroma_uart_tx).

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_in.(0)      ui_in[0]      RXD (idle high)

   Bit clock: count1 counts up and wraps at PRELOAD (= bit period - 1), so
   count1_term is a periodic tick; the sampler (CFG3: input 0, falling
   edge, timer action with preset k = 1) sets count1 to PRELOAD >> 1 on
   every falling edge, which puts the next tick half a bit later: the
   start bit is sampled at its middle and so is every data bit, with every
   1 -> 0 data edge re-centring the clock (a 5 % baud-rate error costs
   nothing).  The FSM never touches count1.

     Idle:  a falling edge (the sampler's pending flag) -> Start
     Start: at the tick RXD must still be low (else a glitch: back to Idle);
            comm <= K0 = 0 (its shift count restarts) and the pending flag is
            consumed (OUT_LATCH)
     Data:  at the tick shift RXD in (LSB first) and feed the CRC
     Dchk:  eight bits -> Stop, else Data
     Stop:  at the tick RXD high = a byte: push it, host interrupt; low = a
            framing error: the byte is dropped

   Host side: PRELOAD = bit period - 1; CFG2 slot 1 (input 17) = 15 (the
   sampler's pending flag); CFG3 = SMP_EN | SMP_SRC(0) | SMP_FALL |
   SMP_TIMER | SMP_PRESET(1); CONST K0 = 0; CRC_POLY = 0x07.  The CRC
   register accumulates over every received data bit in wire order (LSB
   first into a non-reflected LFSR, as chroma_uart_tx computes it); the host
   clears it (a CRC write) between messages and compares it with the
   transmitter's trailer.  The FIFO may be the SRAM FIFO (CFG0 bit 31).

   The Hardcaml rendering of chromas/chroma_uart_rx.v.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the state numbering)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE  = 0: a falling edge (the sampler's pending flag) -> Start *)
    | Start     (* STATE_START = 1: at the tick RXD must still be low (else a glitch: back to Idle);
                   comm <= K0 = 0 (its shift count restarts) and the pending flag is
                   consumed (OUT_LATCH) *)
    | Data      (* STATE_DATA  = 2: at the tick shift RXD in (LSB first) and feed the CRC *)
    | Dchk      (* STATE_DCHK  = 3: eight bits -> Stop, else Data *)
    | Stop      (* STATE_STOP  = 4: at the tick RXD high = a byte: push it, host interrupt;
                   low = a framing error: the byte is dropped *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let rxd = i.pin_in.(0)              (* in_data[0]:  RXD (idle high) *)
  and count1_term = i.count1_term     (* in_data[10]: the bit clock's tick (mid-bit) *)
  and shift_term = i.shift_term       (* in_data[14]: 8 shifts since the comm load *)
  and pending = i.slot.(1) in         (* in_data[17]: slot: a falling edge (the start bit) *)

  (* ==================================================================================
     Outputs (the out_data bits this chroma drives)
       o.latch       out_data[4]   OUT_LATCH: consumes the pending flag
       o.fifo_op     out_data[5]   OUT_FIFO_WR_RD: push comm
       o.count1_step out_data[6]   OUT_COUNT1_INC_DEC: the bit clock runs in every state
       o.shift       out_data[8]   OUT_SHIFT
       o.crc_update  out_data[13]  OUT_CRC_UPDATE
       o.host_irq    out_data[14]  OUT_HOST_INTERRUPT
       o.comm_load   out_data[16]  OUT_COMM_LOAD: comm <= K0
     other out_data bits unused by this chroma
     ================================================================================== *)
  (* ==================================================================================
     Configuration (CFG0)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  (* SHIFT_IN_SEL = 0 (the default): RXD = ui_in[0] feeds the shifter *)
                  shift_en = true;                              (* SHIFT_EN *)
                  shift_dir = Lsb_first;                        (* SHIFT_DIR = 1: LSB first: the newest bit enters at comm[7] *)
                  (* SHIFT_24_EN = 0: comm (8-bit) shifts *)
                  latch_en = true;                              (* LATCH2: OUT_LATCH enabled (it consumes the sampler's pending flag) *)
                  count_up = true;                              (* COUNT_UP: count1 counts up ... *)
                  wrap_preload = true;                          (* WRAP_PRELOAD: ... and wraps at PRELOAD: a periodic tick *)
                  (* COMM_LOAD_ONE = 0: a comm load sets its shift count to 0 *)
                  crc_mode = Crc8;                              (* CRC_MODE = 1: CRC8 *)
                  (* FIFO_DIR_TX = 0 (Rx): RX FIFO: the FSM pushes, the host reads *)
                  (* CRC_SRC_OUT = 0 (Shifter_input): CRC over the shifter input bit *)
                  comm_load_k = true                            (* COMM_LOAD_K: OUT_COMM_LOAD takes K0 *)
                  (* FIFO_SRAM = 0: the host may OR CFG_FIFO_SRAM in *) }
  in
  { name = "chroma_uart_rx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int []                           (* no output pins: every UOk_SRC = PIN_OFF *)
  ; default_next = Idle                                            (* the default: arm *)

  (* ==================================================================================
     the defaults at the top of the Verilog always block: everything 0 except
     count1_step
     ================================================================================== *)
  ; globals = [ set o.count1_step ]                            (* the bit clock runs in every state *)
  ; body = (function
      (* ==================================================================================
         IDLE: a falling edge: the start bit (count1 already re-centred).
         ================================================================================== *)
      | Idle ->
        when_ pending [ next Start ]

      (* ==================================================================================
         START: mid start bit: still low?
         ================================================================================== *)
      | Start ->
        if_ (count1_term &: ~:rxd)
          [ set o.comm_load;                                   (* comm <= 0, eight shifts to go *)
            set o.latch;                                       (* the edge is consumed *)
            next Data ]
        @@ when_ (count1_term &: rxd)                              (* a glitch *)
             [ set o.latch; next Idle ]

      (* ==================================================================================
         DATA: mid data bit: take it.
         ================================================================================== *)
      | Data ->
        when_ count1_term [ set o.shift; set o.crc_update; next Dchk ]

      (* ==================================================================================
         DCHK: shift_term -> Stop, !shift_term -> Data.
         ================================================================================== *)
      | Dchk ->
        if_ shift_term [ next Stop ] [ next Data ]

      (* ==================================================================================
         STOP: mid stop bit: a byte, or a framing error.
         ================================================================================== *)
      | Stop ->
        if_ (count1_term &: rxd) [ set o.fifo_op; set o.host_irq; next Idle ]   (* a byte: push it, interrupt *)
        @@ when_ (count1_term &: ~:rxd) [ next Idle ])                                  (* a framing error: the byte is dropped *)
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"uart_rx.ml" chroma
