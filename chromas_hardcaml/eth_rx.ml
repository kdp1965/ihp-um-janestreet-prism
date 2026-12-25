(* ==================================================================================
   PRISM 10BASE-T receiver Chroma (evaluation, v1)

   Receives Ethernet frames from a Manchester line on a ui_in pin through
   the Manchester bit recoverer (CFG3): its "bit valid" is input 16, the
   recovered bit is the shifter input, and every accepted bit costs one
   state transition that shifts it into comm (LSB first), runs the CRC32
   over it and counts it in count2.  Preamble / SFD: the frame starts at
   the first two consecutive 1s (0x55 .. 0xD5 sent LSB first end in 1, 1),
   read back as comm[7:6] (inputs 17 / 18).  Every eight bits comm is
   pushed into the RX FIFO (meant to be the shard's SRAM FIFO).  count1 is
   the idle timer: reloaded on every bit, its terminal count (no bit for
   two bit times) ends the frame with the host interrupt, and comm is
   reloaded from K0 = 0 so a stale byte or a link pulse cannot look like
   an SFD.  The FCS is checked by the host: with CRC_EXPECTED = the CRC32
   residue 0xDEBB20E3, FLAGS crc_ok says the frame was good.

     RXD = ui_in[CFG3 pin]; no output pins.

   Host set-up: CFG3 = pin | enable | (clocks per half bit) << 4 | bit 8
   (shifter from the recoverer); CFG2 slots: input 16 <- 15 (bit valid),
   17 <- 12 (comm[7]), 18 <- 11 (comm[6]); compare = 8; preload = two bit
   times; CONST K0 = 0; CRC poly 0xEDB88320, CRC_EXPECTED 0xDEBB20E3;
   CFG0 |= FIFO_SRAM as wanted.

   Not in v1 (findings): destination address filter, a partial last byte
   is dropped, no carrier / collision sense.

   The Hardcaml rendering of chromas/chroma_eth_rx.v (4 states).  No bare
   else is an inc: CHK's goes back to WAIT (0, not 1 + 1) and DCHK's back
   to DWAIT (2, not 3 + 1), both plain jumps.  The Verilog has no default
   arm (the hardware's undefined rows fall to state 0 = WAIT, which is what
   default_next says here).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering: Wait = 0 ... Dchk = 3, the
   Verilog localparams ST_WAIT 2'd0 .. ST_DCHK 2'd3)
   ================================================================================== *)
module States = struct
  type t =
    | Wait      (* ST_WAIT  2'd0: idle / preamble: wait for a bit *)
    | Chk       (* ST_CHK   2'd1: two consecutive 1s = end of SFD? *)
    | Dwait     (* ST_DWAIT 2'd2: frame: wait for a bit, or the idle timeout *)
    | Dchk      (* ST_DCHK  2'd3: eight bits in comm: push *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let count1_zero = i.count1_term     (* in_data[10]: idle timer *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: count2 >= 8 *)
  and bit_valid = i.slot.(0)          (* in_data[16]: recoverer: a bit is waiting *)
  and comm7 = i.slot.(1)              (* in_data[17]: newest bit *)
  and comm6 = i.slot.(2) in           (* in_data[18]: the one before *)

  (* ==================================================================================
     Outputs
     (cond_out[1:0] = 0: no output pins)
     ================================================================================== *)
  let fifo_push = o.fifo_op           (* out_data[5]:  OUT_FIFO_WR_RD (RX: push comm) *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT (consumes the bit) *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear count2) *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load in      (* out_data[16]: OUT_COMM_LOAD (K0 = 0: clear comm) *)

  (* ==================================================================================
     CFG0: shift_en, shift right (LSB first, newest bit in comm[7]),
     CRC32 reflected init ones over the shifter input bit, RX FIFO,
     comm loads from CONST.
     CFG0 (ctrl_reg), one named field per bit group; the Verilog's
     localparams, the ones left at 0 as comments:
       FIFO_SRAM      = 0   0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in for the SRAM FIFO
       COMM_LOAD_K    = 1   OUT_COMM_LOAD loads constant K[{out20, out18}] instead of preload[7:0]
       FLAG_LATCH     = 0   OUT_LATCH stores {cond_out[1:0]} in latched_in and out19 in flag2
       SHIFT_IN_COND  = 0   shifter input = cond_out[0] instead of a pin
       CRC_SRC_OUT    = 0   0 = CRC over the shifter input bit, 1 = over its output bit
       CRC_XOR_OUT    = 0   complement the CRC on OUT_LOAD_CRC
       CRC_INIT_ONES  = 1   OUT_CRC_CLEAR presets all ones instead of zero
       SEMA_SET_WINS  = 0   semaphore set beats clear in the same cycle
       FIFO_DIR_TX    = 0   0 = RX (FSM pushes, host reads), 1 = TX (host writes, FSM pops)
       CRC_REFLECT    = 1   1 = LSB-first LFSR (reflected polynomial)
       CRC_MODE       = 3   0 off, 1 = CRC8, 2 = CRC16, 3 = CRC32
       IN_SYNC_SEL    = 0   0 = 2-flop sync, 1 = 1 flop, 2 = raw pins
       COMM_LOAD_ONE  = 0   OUT_COMM_LOAD also loads a 1 into the shifter
       SHIFT_LOAD_ONE = 0   OUT_SHIFT with preload loads a 1
       WRAP_PRELOAD   = 0   count1 wraps to preload
       COUNT_UP       = 0   count1 counts up (0 = down)
       LATCH2         = 0   use prism_out[2] as input latch enable (Cfg0.latch_en)
       COUNT3_EN      = 0   pin_out[3] is count3's second command bit (was the count2 decrement enable)
       COUNT32        = 0   32-bit count1 (0 = 24-bit)
       SHIFT_24_EN    = 0   wide shifter (count1) instead of comm (Cfg0.shift_wide)
       SHIFT_DIR      = 1   1 = shift right (LSB first, newest bit at the top)
       SHIFT_EN       = 1   enable shift operation
       LATCH_IN_OUT   = 0   read back latched outputs instead of inputs
       CLR_NOT_LOAD   = 0   OUT_COUNT1_CLEAR_LOAD clears (1) or loads from preload (0)
       SHIFT_IN_SEL   = 0   shifter input pin ui_in[k]
     = 32'h42700300
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 0                (* SHIFT_IN_SEL: shifter input pin ui_in[k] (the recoverer feeds it, CFG3 bit 8) *)
                ; shift_en = true                 (* SHIFT_EN: enable shift operation *)
                ; shift_dir = Lsb_first           (* SHIFT_DIR = 1: shift right (LSB first, newest bit at the top) *)
                ; crc_mode = Crc32                (* CRC_MODE = 3: CRC32 *)
                ; crc_reflect = true              (* CRC_REFLECT: LSB-first LFSR (reflected polynomial) *)
                ; fifo_dir = Rx                   (* FIFO_DIR_TX = 0: RX (FSM pushes, host reads) *)
                ; crc_init_ones = true            (* CRC_INIT_ONES: OUT_CRC_CLEAR presets all ones instead of zero *)
                ; crc_src = Shifter_input         (* CRC_SRC_OUT = 0: CRC over the shifter input bit *)
                ; comm_load_k = true              (* COMM_LOAD_K: OUT_COMM_LOAD loads constant K[{out20, out18}] instead of preload[7:0] *)
                ; fifo_sram = false }             (* FIFO_SRAM = 0: the flop FIFO; the host may OR CFG_FIFO_SRAM in for the SRAM FIFO *)
  in

  (* no output pins driven: uo_out[7:1] sources UO1_SRC .. UO7_SRC = PIN_OFF
     (7 = this chroma leaves the pin alone) *)
  { name = "chroma_eth_rx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int []                           (* PINMUX = {7 x PIN_OFF} *)
  ; default_next = Wait                                            (* no default arm in the Verilog: undefined rows fall to state 0 *)
  ; globals = [ set count1_dec ]                                   (* the idle timer runs in every state *)
  ; body = (function
      (* ==================================================================================
         WAIT: idle / preamble: wait for a bit.  A preamble (or any) bit is
         taken into comm and the idle timer reloaded (CHK); at the timer's
         terminal count comm is kept clear (K0 = 0).
         ================================================================================== *)
      | Wait ->
        if_ bit_valid                                              (* a preamble (or any) bit: take it *)
          [ set shift; set count1_load; next Chk ]
        @@ when_ count1_zero                                       (* idle: keep comm clear *)
             [ set comm_load; next Wait ]

      (* ==================================================================================
         CHK: two consecutive 1s = end of SFD?  1, 1: the SFD just ended: preset
         the CRC, clear count2, receive the frame (DWAIT); else back to WAIT.
         ================================================================================== *)
      | Chk ->
        if_ (comm7 &: comm6)                                       (* 1, 1: the SFD just ended *)
          [ set crc_clear
          ; set count2_inc
          ; set count2_dec                                         (* inc + dec = clear count2 *)
          ; next Dwait ]
          [ next Wait ]

      (* ==================================================================================
         DWAIT: frame: wait for a bit, or the idle timeout.  A frame bit: shift,
         CRC, count it, reload the timer (DCHK); no bit for two bit times: the
         frame is done, interrupt, clear comm.
         ================================================================================== *)
      | Dwait ->
        if_ bit_valid                                              (* frame bit: shift, CRC, count *)
          [ set shift; set crc_update; set count2_inc; set count1_load; next Dchk ]
        @@ when_ count1_zero                                       (* no bit for two bit times: done *)
             [ set host_irq; set comm_load; next Wait ]

      (* ==================================================================================
         DCHK: eight bits in comm: push the byte into the RX FIFO and clear
         count2; back to DWAIT either way.
         ================================================================================== *)
      | Dchk ->
        if_ count2_cmp                                             (* eight bits: push the byte *)
          [ set fifo_push
          ; set count2_inc
          ; set count2_dec                                         (* inc + dec = clear count2 *)
          ; next Dwait ]
          [ next Dwait ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"eth_rx.ml" chroma
