(* ==================================================================================
   PRISM VGA line shard (shard 0 of the vga pair, v1, 2026-09-30)

   The vertical half of the VGA timing: it counts the lines the pixel shard
   (chroma_vga_px, shard 1) clocks over the semaphore, one set per line at
   the hsync, and drives VSync (negative, pin_out[0] on uo_out[3]) and the
   "active" flag (pin_out[1], the pixel shard's input 26) that tells it
   whether the next line carries pixels or black.

   The 480 active lines are counted in the 32-bit counter (CFG3[10],
   CRC_EXPECTED = 479); the 45 blanking lines in count2 against comm, which
   each blanking state loads with its constant: K1 = the front porch end
   (10 lines), K2 = the end of the sync pulse (12), K3 = the end of the
   frame (45).  The line shard reads the semaphore two clocks after the
   pixel shard sets it and clears it at once, so VSync moves with the
   hsync edge.  count3 counts the showings of a source line (limit 2):
   the "replay" flag (pin_out[2], the pixel shard's input 27) is up for
   three of the four, so its pops re-push the line (4b.12); entering the
   fourth the host interrupt asks TinyQV for the next line, one 160-byte
   TX DMA copy, which lands behind the line being consumed.

   Host set-up (shard 0): CFG3 = CNT_EN, CRC (preset) = 0, CRC_EXPECTED =
   479, COUNT3 limit 2, CONST = K3 42 | K2 10 | K1 9 (the test uses shorter
   frames); shard 0's interrupt enabled in TinyQV.

   The Hardcaml rendering of chromas/chroma_vga_ln.v (5 states).  Every
   state has two explicit legs (`if (sema && !x) ... else if (sema && x)`),
   no bare else, so there is no inc; the self-jumps (`next_state = <this
   state>`) are explicit moves that carry their own output word.  The
   Verilog's pinmux_reg is 24 bits wide (uo_out[7:0], a UO0_SRC field at
   bits 23:21): Tinyqv.Pinmux covers uo_out[7:1], UO0 is ORed in below.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the numbering, the same as the
   Verilog localparams ST_VACT_R = 0 ... ST_VBP = 4)
   ================================================================================== *)
module States = struct
  type t =
    | Vact_r    (* ST_VACT_R 0: active lines shown again next (three of four): count3 per line *)
    | Vact_a    (* ST_VACT_A 1: the fourth showing: the line is consumed, the next one requested *)
    | Vfp       (* ST_VFP    2: vertical front porch: count2 to K1 *)
    | Vs        (* ST_VS     3: vsync low: count2 to K2 *)
    | Vbp       (* ST_VBP    4: vertical back porch: count2 to K3 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let eq_comm = i.count2_eq_comm      (* in_data[15]: count2 == comm (the blanking constant) *)
  and cnt_ge = i.crc_ok               (* in_data[22]: counter mode: the last active line *)
  and sema = i.sema_in                (* in_data[24]: the pixel shard's line clock *)
  and count3_ge = i.slot_hi.(1) in    (* in_data[29]: count3 >= limit (2): the fourth showing is next *)

  (* ==================================================================================
     Outputs
     (cond_out[0] and cond_out[1] stay 0)
     ================================================================================== *)
  let vsync_n = o.pin_out.(0)         (* out_data[0]:  pin_out[0] -> uo_out[3] *)
  and active = o.pin_out.(1)          (* out_data[1]:  pin_out[1] -> the pixel shard's input 26 *)
  and replay = o.pin_out.(2)          (* out_data[2]:  pin_out[2] -> its input 27: this showing re-pushes *)
  and count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (clear = {1, 0}) *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear) *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: count3 command bit 0 (+ 1 = {0, 1}) *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR: counter preset (0) *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: counter + 1 *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT: the next line, please *)
  and sema_clear = o.sema_clear       (* out_data[15]: OUT_SEMA_CLEAR *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: K[{k_sel1, k_sel0}] *)
  and k_sel0 = o.k_sel0               (* out_data[18]: OUT_K_SEL0 *)
  and k_sel1 = o.k_sel1 in            (* out_data[20]: OUT_K_SEL1 *)

  (* ==================================================================================
     CFG0: comm loads from the constants (the blanking line counts); the
     CRC register is the active line counter (crc_mode 0, CFG3[10]); count3
     is commanded by pin_out[3] + OUT_COUNT3 (bit 12); the semaphore clear
     wins a same-cycle set (never happens: one set per line)
       CTRL = 32'h4000_1000
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count3_en = true                (* bit 12: count3 is commanded by pin_out[3] + OUT_COUNT3 *)
                ; comm_load_k = true }            (* bit 30: comm loads from the constants (the blanking line counts) *)
  in
  { name = "chroma_vga_ln"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[3] = VSync; every other pin is the pixel shard's
       UO0_SRC = PIN_OFF (bits 23:21 of the 24-bit pinmux_reg)
       UO1_SRC = PIN_OFF, UO2_SRC = PIN_OFF
       UO3_SRC = PIN_OUT0   VSync (negative)
       UO4_SRC .. UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 0, Off; 3, Pin_out 0 ]
  ; default_next = Vact_r                                           (* default: next_state = ST_VACT_R *)
  ; globals = [ set vsync_n ]                                       (* vsync_n = 1 before the case: VSync idles high *)

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         VACT_R: this showing is replayed: the pops re-push
         ================================================================================== *)
      | Vact_r ->
        [ set active; set replay ]
        @ if_ (sema &: ~:count3_ge)                                     (* the first or second showing is over *)
            [ set sema_clear
            ; set crc_update
            ; set count3_lo                                         (* count3 + 1 *)
            ; next Vact_r ]
        @@ when_ (sema &: count3_ge)                                    (* the third: the fourth consumes, ask for the next line *)
             [ set sema_clear
             ; set crc_update
             ; set count3_hi                                        (* count3 clear *)
             ; set host_irq
             ; next Vact_a ]

      (* ==================================================================================
         VACT_A: the fourth showing: the line is consumed
         ================================================================================== *)
      | Vact_a ->
        [ set active ]
        @ if_ (sema &: ~:cnt_ge)                                        (* more active lines *)
            [ set sema_clear; set crc_update; next Vact_r ]
        @@ when_ (sema &: cnt_ge)                                       (* the last one: blanking, count2 from 0 *)
             [ set sema_clear; set count2_inc; set count2_dec; next Vfp ]

      (* ==================================================================================
         VFP: vertical front porch: count2 to K1
         ================================================================================== *)
      | Vfp ->
        [ set comm_load                                             (* comm = K1 *)
        ; set k_sel0 ]
        @ if_ (sema &: ~:eq_comm) [ set sema_clear; set count2_inc; next Vfp ]
        @@ when_ (sema &: eq_comm) [ set sema_clear; next Vs ]

      (* ==================================================================================
         VS: vsync low: count2 to K2
         ================================================================================== *)
      | Vs ->
        [ clear vsync_n
        ; set comm_load                                             (* comm = K2 *)
        ; set k_sel1 ]
        @ if_ (sema &: ~:eq_comm) [ set sema_clear; set count2_inc; next Vs ]
        @@ when_ (sema &: eq_comm) [ set sema_clear; next Vbp ]

      (* ==================================================================================
         VBP: vertical back porch: count2 to K3
         ================================================================================== *)
      | Vbp ->
        [ set comm_load                                             (* comm = K3 *)
        ; set k_sel0
        ; set k_sel1 ]
        @ if_ (sema &: ~:eq_comm) [ set sema_clear; set count2_inc; next Vbp ]
        @@ when_ (sema &: eq_comm)                                      (* frame: counter and count2 from 0 *)
             [ set sema_clear; set crc_clear; set count2_inc; set count2_dec; next Vact_r ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"vga_ln.ml" chroma
