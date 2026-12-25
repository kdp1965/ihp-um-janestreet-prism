(* ==================================================================================
   PRISM counter paths Chroma (unit test of the 2026-12-23 counter additions)

   Exercises the four data paths added for arithmetic chromas, all in the
   CRC register's counter mode (CFG3[10]):

     count1 <= comm            CFG0[4]: OUT_COUNT1_CLEAR_LOAD loads count1 from
                               comm, zero-extended, or shifted in as the low
                               byte with OUT_K_SEL0 (two loads = 16 bits)
     count += / -= count1      OUT_CRC_CLEAR with OUT_CRC_UPDATE / OUT_LOAD_CRC
     comm <= count byte        OUT_LOAD_CRC with OUT_CRC_UPDATE, the byte by
                               {OUT_K_SEL1, OUT_K_SEL0}; pushed into FIFO A
     comm <= step ROM byte     CFG0[3]: OUT_COMM_LOAD with OUT_K_SEL1 reads the
                               IMA step table at count2 (OUT_K_SEL0 = high byte)

   One round per host_in[0] toggle (unfractured, FIFO B TX, FIFO A RX):
     pop B -> comm, count1 <= comm; pop B -> comm, count1 <= {count1, comm};
     count += count1 (host_in[1] = 0) or -= count1 (1);
     push the four bytes of the count; push ROM[count2] low, high; count2 + 1
   uo_out[1] = crc_ok (count >= CRC_EXPECTED, or the carry with CFG0[5]).

   Host: CFG3 = CFG3_CNT_EN, CFG1 in_prev1 <- host_in[0] (source 8), shard 1
   CFG0 fifo_dir TX; push two bytes at 0x1A0 (high first), toggle host_in[0],
   read six bytes at 0x120.  CFG0[5] (acc8) is the host's to set after the load.

   The Hardcaml rendering of chromas/chroma_cnt_paths.v (24 states).  Every
   state but IDLE and OP moves unconditionally; OP's "if (host1) load_crc
   else crc_update" is an output choice on the way to EMIT0, not a
   transition, so it is written as a plain if_ (the compiler lays its two
   behaviours out as it likes: yosys-prism used a tree and the inc bit).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering, the same as the Verilog
   localparams: STATE_IDLE = 5'd0 ... STATE_INC = 5'd23)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE   = 5'd0:  a host_in[0] toggle starts a round *)
    | Pop_hi    (* STATE_POP_HI = 5'd1:  pop B into comm (the high byte) *)
    | Ld_hi     (* STATE_LD_HI  = 5'd2:  count1 <= comm *)
    | Pop_lo    (* STATE_POP_LO = 5'd3:  pop B into comm (the low byte) *)
    | Ld_lo     (* STATE_LD_LO  = 5'd4:  count1 <= {count1, comm} *)
    | Op        (* STATE_OP     = 5'd5:  count += count1 / -= count1 *)
    | Emit0     (* STATE_EMIT0  = 5'd6:  comm <= count[7:0] *)
    | Push0     (* STATE_PUSH0  = 5'd7:  push comm into A *)
    | Gap0      (* STATE_GAP0   = 5'd8:  a clock between the push and the next load *)
    | Emit1     (* STATE_EMIT1  = 5'd9:  comm <= count[15:8] *)
    | Push1     (* STATE_PUSH1  = 5'd10 *)
    | Gap1      (* STATE_GAP1   = 5'd11 *)
    | Emit2     (* STATE_EMIT2  = 5'd12: comm <= count[23:16] *)
    | Push2     (* STATE_PUSH2  = 5'd13 *)
    | Gap2      (* STATE_GAP2   = 5'd14 *)
    | Emit3     (* STATE_EMIT3  = 5'd15: comm <= count[31:24] *)
    | Push3     (* STATE_PUSH3  = 5'd16 *)
    | Gap3      (* STATE_GAP3   = 5'd17 *)
    | Romlo     (* STATE_ROMLO  = 5'd18: comm <= ROM[count2][7:0] *)
    | Pushr0    (* STATE_PUSHR0 = 5'd19 *)
    | Gapr0     (* STATE_GAPR0  = 5'd20 *)
    | Romhi     (* STATE_ROMHI  = 5'd21: comm <= ROM[count2][14:8] *)
    | Pushr1    (* STATE_PUSHR1 = 5'd22 *)
    | Incr      (* STATE_INC    = 5'd23: count2 + 1, back to IDLE *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let host0 = i.host_in0              (* host0    = in_data[8] *)
  and host1 = i.host_in1              (* host1    = in_data[9]: 1 = count -= count1 *)
  and in_prev1 = i.slot.(1)           (* in_prev1 = in_data[17]: host_in[0] at the last start (CFG1 source 8) *)
  and cnt_ge = i.crc_ok in            (* cnt_ge   = in_data[22]: crc_ok: count >= compare, or the acc8 carry *)

  (* ==================================================================================
     Outputs
     ================================================================================== *)
  let fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP (1 = FIFO B) *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC *)
  and k_sel0 = o.k_sel0               (* out_data[18]: OUT_K_SEL0 *)
  and k_sel1 = o.k_sel1               (* out_data[20]: OUT_K_SEL1 *)
  and cond0 = o.cond_out0 in          (* cond_out[0]: uo_out[1] = crc_ok in every state *)

  (* ==================================================================================
     CFG0 = (32'h1 << 3) | (32'h1 << 4): comm_rom, count1_comm; FIFO A RX
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  comm_rom = true                 (* bit 3: OUT_COMM_LOAD with OUT_K_SEL1 reads the IMA step table at count2 *)
                ; count1_comm = true }            (* bit 4: OUT_COUNT1_CLEAR_LOAD loads count1 from comm *)
  in
  { name = "chroma_cnt_paths"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: UO1_SRC = PIN_COND0 (crc_ok),
     UO2_SRC .. UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0 ]           (* uo_out[1] = crc_ok *)
  ; default_next = Idle                                         (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: every output 0, cond_out[1] = 0, and
     cond_out[0] = cnt_ge: uo_out[1] = crc_ok in every state
     ================================================================================== *)
  ; globals = [ cond0 <-- cnt_ge ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: a host_in[0] toggle starts a round.
         ================================================================================== *)
      | Idle ->
        when_ (host0 ^: in_prev1) [ next Pop_hi ]

      (* ==================================================================================
         POP_HI: pop B into comm (the high byte).
         ================================================================================== *)
      | Pop_hi ->
        [ set fifo_op                                           (* pop B into comm *)
        ; set push_pop
        ; next Ld_hi ]

      (* ==================================================================================
         LD_HI: count1 <= comm.
         ================================================================================== *)
      | Ld_hi ->
        [ set count1_load                                       (* count1 <= comm *)
        ; next Pop_lo ]

      (* ==================================================================================
         POP_LO: pop B into comm (the low byte).
         ================================================================================== *)
      | Pop_lo ->
        [ set fifo_op
        ; set push_pop
        ; next Ld_lo ]

      (* ==================================================================================
         LD_LO: count1 <= {count1, comm}.
         ================================================================================== *)
      | Ld_lo ->
        [ set count1_load                                       (* count1 <= {count1, comm} *)
        ; set k_sel0
        ; next Op ]

      (* ==================================================================================
         OP: count += count1 (host_in[1] = 0) / -= count1 (1): an output choice on
         the way to EMIT0.
         ================================================================================== *)
      | Op ->
        [ set crc_clear ]                                       (* count += count1 / -= count1 *)
        @ if_ host1 [ set load_crc ] [ set crc_update ]
        @ [ next Emit0 ]

      (* ==================================================================================
         EMIT0: comm <= count[7:0].
         ================================================================================== *)
      | Emit0 ->
        [ set load_crc                                          (* comm <= count[7:0] *)
        ; set crc_update
        ; next Push0 ]

      (* ==================================================================================
         PUSH0: push comm into A.
         ================================================================================== *)
      | Push0 ->
        [ set fifo_op                                           (* push comm into A *)
        ; next Gap0 ]

      (* ==================================================================================
         GAP0: a clock between the push and the next load.
         ================================================================================== *)
      | Gap0 -> [ next Emit1 ]

      (* ==================================================================================
         EMIT1: comm <= count[15:8].
         ================================================================================== *)
      | Emit1 ->
        [ set load_crc                                          (* comm <= count[15:8] *)
        ; set crc_update
        ; set k_sel0
        ; next Push1 ]

      (* ==================================================================================
         PUSH1: push comm into A.
         ================================================================================== *)
      | Push1 ->
        [ set fifo_op; next Gap1 ]

      (* ==================================================================================
         GAP1: a clock between the push and the next load.
         ================================================================================== *)
      | Gap1 -> [ next Emit2 ]

      (* ==================================================================================
         EMIT2: comm <= count[23:16].
         ================================================================================== *)
      | Emit2 ->
        [ set load_crc                                          (* comm <= count[23:16] *)
        ; set crc_update
        ; set k_sel1
        ; next Push2 ]

      (* ==================================================================================
         PUSH2: push comm into A.
         ================================================================================== *)
      | Push2 ->
        [ set fifo_op; next Gap2 ]

      (* ==================================================================================
         GAP2: a clock between the push and the next load.
         ================================================================================== *)
      | Gap2 -> [ next Emit3 ]

      (* ==================================================================================
         EMIT3: comm <= count[31:24].
         ================================================================================== *)
      | Emit3 ->
        [ set load_crc                                          (* comm <= count[31:24] *)
        ; set crc_update
        ; set k_sel1
        ; set k_sel0
        ; next Push3 ]

      (* ==================================================================================
         PUSH3: push comm into A.
         ================================================================================== *)
      | Push3 ->
        [ set fifo_op; next Gap3 ]

      (* ==================================================================================
         GAP3: a clock between the push and the next load.
         ================================================================================== *)
      | Gap3 -> [ next Romlo ]

      (* ==================================================================================
         ROMLO: comm <= ROM[count2][7:0].
         ================================================================================== *)
      | Romlo ->
        [ set comm_load                                         (* comm <= ROM[count2][7:0] *)
        ; set k_sel1
        ; next Pushr0 ]

      (* ==================================================================================
         PUSHR0: push comm into A.
         ================================================================================== *)
      | Pushr0 ->
        [ set fifo_op; next Gapr0 ]

      (* ==================================================================================
         GAPR0: a clock between the push and the next load.
         ================================================================================== *)
      | Gapr0 -> [ next Romhi ]

      (* ==================================================================================
         ROMHI: comm <= ROM[count2][14:8].
         ================================================================================== *)
      | Romhi ->
        [ set comm_load                                         (* comm <= ROM[count2][14:8] *)
        ; set k_sel1
        ; set k_sel0
        ; next Pushr1 ]

      (* ==================================================================================
         PUSHR1: push comm into A.
         ================================================================================== *)
      | Pushr1 ->
        [ set fifo_op; next Incr ]

      (* ==================================================================================
         INC: count2 + 1, back to IDLE.
         ================================================================================== *)
      | Incr ->
        [ set count2_inc
        ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"cnt_paths.ml" chroma
