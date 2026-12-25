(* ==================================================================================
   PRISM UART transmitter Chroma

   A Chroma (personality) for the TinyQV PRISM peripheral: 8N1 UART
   transmitter fed from the shard's TX FIFO, with a CRC-8 over the data
   bits that is sent as a trailer on request.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[0]     uo_out[1]     TXD (idle high)

   Host side:
     - preload  = bit period in clocks - 2 (count1 counts it down)
     - FIFO     = bytes to send (TX mode: host writes, FSM pops into comm)
     - host_in[0] = 1: after the FIFO drains, send the CRC-8 byte, raise the
       host interrupt and wait until host_in[0] is cleared, then clear the
       CRC for the next message

   CRC: CRC-8, polynomial 0x07, init 0, computed over the bits in the order
   they leave the pin (LSB first, non-reflected LFSR, so it is a bit-order
   variant of CRC-8; use crc_reflect with polynomial 0xE0 for the reflected
   form).  The CRC covers the data bits only, not start / stop bits.

   Configuration (CFG0): comm shifts LSB first, count1 24-bit down counter,
   TX FIFO, CRC8 over the shifter output bit.

   The Hardcaml rendering of chromas/chroma_uart_tx.v (10 states).  The
   data bit on TXD is simply `txd <-- shift_data`: a conditional output is
   a LUT of the inputs, so the Verilog "default then if" idiom is not needed.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

module States = struct
  type t =
    | Idle          (* wait for a byte in the FIFO, or the host's CRC request *)
    | Start         (* start bit, one bit period *)
    | Data          (* a data bit on the pin for one bit period *)
    | Data_check    (* after the shift: 8 bits sent, or the next one *)
    | Stop          (* stop bit, then back to Idle *)
    | Start_crc     (* the CRC trailer: its start bit *)
    | Data_crc      (* a CRC bit on the pin (comm was loaded from the CRC, no CRC update) *)
    | Crc_check     (* 8 CRC bits sent, or the next one *)
    | Stop_crc      (* the trailer's stop bit, then the host interrupt *)
    | Wait_ack      (* hold until the host drops its request, then clear the CRC *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs: in_data[7] the shifter's serial-out bit, [8] host_in[0], [10]
     count1 reached zero, [14] the shift count reached the byte, [20] the
     FIFO is empty
     ================================================================================== *)
  let shift_data = i.shift_data and host0 = i.host_in0 and count1_zero = i.count1_term
  and shift_zero = i.shift_term and fifo_empty = i.fifo_e in

  (* ==================================================================================
     Outputs: out_data[5] OUT_FIFO_WR_RD (TX: pop into comm), [6]
     OUT_COUNT1_INC_DEC, [7] OUT_COUNT1_CLEAR_LOAD (loads from PRELOAD), [8]
     OUT_SHIFT, [12] OUT_CRC_CLEAR, [13] OUT_CRC_UPDATE, [14]
     OUT_HOST_INTERRUPT, [17] OUT_LOAD_CRC; cond_out[0] is TXD
     ================================================================================== *)
  let fifo_rd = o.fifo_op and count1_dec = o.count1_step and count1_load = o.count1_load
  and shift_en = o.shift and crc_clear = o.crc_clear and crc_update = o.crc_update
  and host_irq = o.host_irq and load_crc = o.load_crc and txd = o.cond_out0 in

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_en = true                 (* the comm shifter runs *)
                ; shift_dir = Lsb_first           (* UART: LSB first *)
                ; crc_mode = Crc8
                ; fifo_dir = Tx                   (* host writes, FSM pops *)
                ; crc_src = Shifter_output }      (* CRC over the transmitted bit *)
  in
  { name = "chroma_uart_tx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0 ]           (* uo_out[1] = TXD *)
  ; default_next = Idle
  ; globals = [ set txd ]                                       (* TXD idles high *)
  ; body = (function
      (* ==================================================================================
         IDLE: next byte from the FIFO, or the CRC trailer when the host asks.
         ================================================================================== *)
      | Idle ->
        if_ ~:fifo_empty [ set fifo_rd; set count1_load; next Start ]
        @@ elif host0 [ set load_crc; set count1_load; next Start_crc ]
        @@ []

      (* ==================================================================================
         START: start bit, one bit period.
         ================================================================================== *)
      | Start ->
        [ clear txd                                               (* start bit *)
        ; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Data ]

      (* ==================================================================================
         DATA: a data bit on the pin for one bit period.
         ================================================================================== *)
      | Data ->
        [ txd <-- shift_data                                        (* current data bit (LSB first) *)
        ; set count1_dec ]
        @ when_ count1_zero
            [ set shift_en                                      (* next bit; the CRC takes this one *)
            ; set crc_update
            ; set count1_load
            ; next Data_check ]

      (* ==================================================================================
         DATA_CHECK: after the shift: 8 bits sent, or the next one.
         ================================================================================== *)
      | Data_check ->
        [ txd <-- shift_data ]
        @ if_ shift_zero [ next Stop ]                              (* 8 bits sent *)
            [ next Data ]

      (* ==================================================================================
         STOP: stop bit, then back to Idle.
         ================================================================================== *)
      | Stop ->
        [ set txd                                               (* stop bit *)
        ; set count1_dec ]
        @ when_ count1_zero [ next Idle ]

      (* ==================================================================================
         START_CRC: the CRC trailer (the same frame; comm was loaded from the CRC,
         no update): its start bit.
         ================================================================================== *)
      | Start_crc ->
        [ clear txd; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Data_crc ]

      (* ==================================================================================
         DATA_CRC: a CRC bit on the pin (comm was loaded from the CRC, no CRC
         update).
         ================================================================================== *)
      | Data_crc ->
        [ txd <-- shift_data; set count1_dec ]
        @ when_ count1_zero [ set shift_en; set count1_load; next Crc_check ]

      (* ==================================================================================
         CRC_CHECK: 8 CRC bits sent, or the next one.
         ================================================================================== *)
      | Crc_check ->
        [ txd <-- shift_data ]
        @ if_ shift_zero [ next Stop_crc ] [ next Data_crc ]

      (* ==================================================================================
         STOP_CRC: the trailer's stop bit, then the host interrupt.
         ================================================================================== *)
      | Stop_crc ->
        [ set txd; set count1_dec ]
        @ when_ count1_zero
            [ set host_irq                                      (* message + CRC sent *)
            ; next Wait_ack ]

      (* ==================================================================================
         WAIT_ACK: hold until the host drops its request, then start a new CRC.
         ================================================================================== *)
      | Wait_ack ->
        when_ ~:host0 [ set crc_clear; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"uart_tx.ml" chroma
