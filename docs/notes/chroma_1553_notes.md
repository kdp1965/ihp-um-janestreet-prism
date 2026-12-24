# MIL-STD-1553B Remote Terminal chroma - notes

Started 2026-12-23 (worktree wt-cnt, branch cnt-paths). Nothing committed.

## Plan
1. Read prism_interface.md (recoverer / CFG3, shift, counts, CRC, CONST_TAB, FIFOs, fracturing), eth_rx/eth_tx, hdlc, lin_slave + lin test, the compiler traps in chroma_lin_notes / chroma_mfm_notes. Budget 90 min.
2. Design: RX half (shard 0) + TX half (shard 1), fractured 16 states each; loopback uo_out -> ui_in in the bench.
3. Write chromas/chroma_m1553_rx.v, chroma_m1553_tx.v; compile with yosys-prism.
4. m1553_model.py (BC model: encode sync+16 bits+odd parity, Manchester, error injection, decode RT TX), m1553_tests.py, append to test.py.
5. FSM diagram in the blog repo (m1553_fsm_gen.py), render with ascee.
6. Fill this file: protocol summary, design, numbers, traps, PASS lines, not implemented.

## Progress log
- 00: notes created, reading started.
- 01 (reading done, ~35 min): DECISIONS.  The Manchester recoverer (CFG3) cannot do 1553 at 60 MHz:
  its half-bit field is 4 bits (<= 15 clocks per half bit, 1553 needs 30) and its edge acceptance
  (blank hb + hb/2 after any accepted edge) locks on the sync's 1.5-bit flats and then on bit
  BOUNDARIES whenever the first data bit's first half equals the sync's second half (inverted bits
  until the next bit change).  So the RX decodes Manchester in the FSM: count1 (PRELOAD ~1.2 bit)
  is the flat timer that finds the sync's 1.5-bit halves (edge -> reload, terminal = a flat longer
  than any data flat), the sync's middle edge starts count1 again and its terminal enters GO, the
  timer-2 restart state (PRELOAD2 = 1 bit, free-running): the ticks then land at 75 % of every
  data bit and the FSM samples the pin there (bit = ~level, 1553 1 = high-then-low).
  Parity: OUT_LATCH with CFG0[29] flag_latch, cond_out[1] = latched_in[1] ^ bit at every tick =
  a 1-bit XOR accumulator for free (the CRC unit cannot: no readable linear functional, only crc_ok;
  counter mode would need an export).  Byte boundary = shift_term (comm count wraps after 8 shifts,
  COMM_LOAD_ONE = 0); word length = count2 >= 17; RT address = comm == K3 after 5 bits (count3 limit
  K2 = 5, loaded at the sync); count3 >= 5 afterwards also marks "data phase" for GO.
  Split: RX shard 0 (13 states), TX shard 1 (13 states), fractured; RX tells TX "respond" with a
  pin_out[1] pulse (input 26 on the other shard), data words received set the semaphore so the TX
  sends status only (BC-to-RT) or status + FIFO B (RT-to-BC); TX's TXEN (pin_out[2]) is RX's input
  27 = ignore the bus while we transmit.  Parity error: pin_out[2] pulse on uo_out[3] + IRQ, no status.
- 02 (~55 min): chromas/chroma_m1553_rx.v (13 states) and chroma_m1553_tx.v (13 states) compile with
  yosys-prism, no stub states.  Compiler traps hit: `assign out_data[k] = 1'b0` for unused outputs =
  "Name conflict in assign" (leave them undriven); a derived wire (`wire edge = pin ^ in_prev0`) used
  in a condition = "Unknown identifier" (inline the expression); `cond_out[0] = ~pin` = "Invalid
  assignment" (cond outputs are written as `if (expr) cond_out[k] = 1'b1`).
- 03 (~1 h 45): first sim traces.  THE loop_si TRAP (prism.v GEN_NEXT_SI): a state whose final else is
  INC sets loop_si = itself; the state entered that way, when none of ITS conditions match, jumps back
  to loop_si instead of staying (only an explicit jump clears loop_valid).  So every waiting state that
  can be entered through INC needs an explicit `else if (!tick) next_state = <self>` leg (BITC, BITW,
  PH1).  Second trap: OUT_COMM_LOAD with CFG0[30] and the count3 limit load with OUT_K_SEL1 in the same
  transition both read K[{out20, out18}] = K2 (comm got 5, not 0): the comm clear moved to WAITD's exit.
  With both fixed the RX decodes command + data word, END pulses, the TX sends the 20-bit status
  (trace: DLY 30 clk, sync 3 + 3 half bits, bits every 20 clk, DONE); the model's wait_response
  timed out waiting for TXEN to fall (fixed: timeout only for the start).
- 04 (~2 h 15): BC-to-RT 1/4/32, RT-to-BC 1/4/7, status bits, foreign RT all PASS at 20 clk/bit.
  Fixes on the way: the TX's BCHK showed the shifted-out garbage bit for one clock before the parity
  bit (a 1-clock glitch on TXD) -> the 16th bit is no longer shifted (K2 = 15), the parity bit is
  parity ^ shift_data, BH2 goes to PH1 directly; the model's decoder resyncs on the sync's MIDDLE edge
  (the sync's first edge is missing when the previous parity bit ended at the sync's first level).
  A word with a parity error has already pushed its two bytes when the 17th bit arrives (8-bit comm,
  pushes at bits 8 and 16): the host gets the bytes plus the error pulse / IRQ, no status (test
  adjusted, documented as a property).
- 05 (~2 h 30): test_m1553 PASS (12 responses, 6.15-6.30 us at 20 clk/bit), test_m1553_rate PASS
  (60 clk/bit = 1 Mb/s at 60 MHz, 3 responses, 5.78-6.03 us).  Diagram rendered.

## Protocol summary (what the chroma implements)
MIL-STD-1553B, 1 Mb/s Manchester II: a 1 is high then low, a 0 low then high; 20-bit words = a 3-bit
sync (command / status: 1.5 bits high, 1.5 low; data: the inverse; both Manchester violations), 16 bits
MSB first, one odd parity bit.  Command word = RT address [15:11], T/R [10], subaddress [9:5], word
count [4:0].  Status word = RT address + 11 status bits.  BC-to-RT: command, N data words, then the
RT's status within 4-12 us (mid-bit of the parity bit to mid-bit of the status sync).  RT-to-BC:
command, then status + N data words.  Inter-message gap >= 4 us.  The bus is seen single-ended as a
transceiver's RX output (bus polarity, idle low); TXD + TXEN drive the transceiver.

## Design
Fractured pair.  RX = shard 0 (chroma_m1553_rx.v, 13 states), TX = shard 1 (chroma_m1553_tx.v, 13
states).  A single 32-state RT was not needed: the halves share nothing but the "respond" pulse
(RX pin_out[1] -> TX input 26), the semaphore (data words received -> status only) and TXEN
(TX pin_out[2] -> RX input 27: ignore our own transmission, which a real RT also sees on the bus).

Pins: ui_in[3] RXD; uo_out[1] TXD (TX cond_out[0]); uo_out[2] TXEN (TX pin_out[2]); uo_out[3] parity
error pulse (RX pin_out[2]).

RX resources: count1 = flat timer, PRELOAD = 1.2 bits - 1 (longer than any data flat of 1 bit,
shorter than a sync half of 1.5): in IDLE an edge reloads, terminal + line high = a command sync's
first half (FLATC); the falling middle edge reloads it again and its terminal enters GO.  Timer 2 =
bit clock (PRELOAD2 = bit - 1, free-running, restart on entry to GO = state 3) -> ticks at 75 % of
every data bit (1.2 + 1.0 bits after the middle edge = 0.7 bit into the first data bit, +
latencies ~3 clocks).  At a tick cond_out[0] = !pin is the bit (shifter input, CFG0[28]) and
cond_out[1] = parity ^ bit is stored by OUT_LATCH into latched_in[1] (CFG0[29]): the running XOR
of the word; odd parity = 1 after 17 bits.  comm shifts MSB first, shift_term after 8 shifts
(COMM_LOAD_ONE = 0) = push a byte; count2 >= 17 (COMPARE) = word complete; count3 limit K2 = 5 =
the first five bits are in comm: comm == K3 (CFG2 slot, K3 = own RT address) or back to IDLE;
count3 >= 5 afterwards tells GO "data phase" (no address check).  Between words HUNTD reloads
count1 on edges; a 1.2-bit flat then its edge = a data sync (FLATD -> WAITD -> GO, semaphore set);
a second 1.2 bits without an edge (2.4 bits of silence) = END: pin_out[1] pulse + IRQ.
PCHK fails -> ERR: pin_out[2] pulse + IRQ, no response.

TX resources: count1 = response delay (PRELOAD = 1.5 bits - 1); timer 2 = half-bit clock
(PRELOAD2 = bit/2 - 1, restart on entry to SYNCH = state 2); count2 counts the three half-bit ticks
of each sync half (COMPARE = 2); FIFO B pops (TX dir) MSB first, shift_term after 8 shifts = pop;
count3 limit K2 = 15: after 15 shifts the 16th bit stays in the shifter, so the parity bit is
!(latched_in[1] ^ shift_data) (PH1) then its complement (PH2) with no stale-flag glitch.
NEXT: semaphore set (data words were received) -> clear it, DONE; else FIFO B not empty -> pop,
data sync, next word; else DONE (IRQ).  TXEN = pin_out[2] in every state but IDLE / DLY / DONE.

Host: stage the status word (2 bytes, MSB first) in FIFO B before the command, and the data words
of a transmit command behind it (the host knows the schedule; the chroma sends what is staged); read
the received command + data bytes from FIFO A (SRAM FIFO for 32-word messages: 68 bytes); the
error pulse / IRQ flags a parity error.

Numbers: response time 6.15-6.30 us at 20 clk/bit (scaled), 5.78-6.03 us at 60 clk/bit
(1 Mb/s): 2.4 bits of silence detection + 1.5 bits delay + 1.5 bits to the sync's middle
(+ FSM / synchroniser latencies).  Margin analysis: sampling at 0.7 bit (+ ~0.15 bit latency) into
each bit against a window of 0.5-1.0; sync flat threshold 1.2 against data flats <= 1.0 and sync
halves 1.5; the data sync's middle edge comes 1.5-2.0 bits after the last edge against END at 2.4.
State counts: RX 13 / 16, TX 13 / 16.

## RTL wishes
1. The Manchester recoverer's hb field (CFG3[7:4]) is 4 bits: max 15 clocks per half bit, 2 Mb/s
   at 60 MHz; 1553 needs 30.  A 5-bit field or a prescaler would let the recoverer do 1553 - but its
   edge acceptance (blank hb + hb/2 after ANY accepted edge) also locks on the sync's flats and then
   on bit boundaries when the first data bit's first half equals the sync's second half (inverted
   bits until the next bit change).  A "lock on the first edge after N quiet half bits" mode, or a
   sync-pattern qualifier, would be needed too.  The FSM-timed decode here costs nothing in RTL.
2. A 16-bit comm / push would let a bad-parity word be dropped instead of pushed (and halve the
   pushes).  Alternative: a FIFO "unpush last two bytes" command.
3. OUT_COMM_LOAD with CFG0[30] and the count3 limit load with OUT_K_SEL1 both read K[{out20,
   out18}] - they cannot pick different constants in one transition.
4. An input for "count2 == COMPARE" (not >=) or a second COMPARE would free count3 in several
   chromas (here the 5-bit address check and the 17-bit word end needed count2 + count3).

## Compiler traps hit
- `assign out_data[k] = 1'b0;` for unused outputs: "Name conflict in assign" (leave them undriven).
- A derived wire (`wire edge = pin ^ in_prev0`) in a condition: "Unknown identifier" (inline it).
- `cond_out[0] = ~pin;` : "Invalid assignment" (write `if (!pin) cond_out[0] = 1'b1;`).
- loop_si: a state entered through INC returns to the INC-ing state when none of its conditions
  match (prism.v GEN_NEXT_SI); waiting states need an explicit `else if (!tick) next_state = self`.
- Input latency: a flag latched at a tick is visible in in_data two clocks later (BCHK, one clock
  after the tick, still saw the old latched_in / shift_data).

## PASS lines
```
           BC-to-RT: 1, 4 and 32 data words
            RT-to-BC: 1, 4 and 7 data words from FIFO B
            the host decides the status bits: busy + terminal flag
            a command for another RT with two data words: ignored
            parity error in the command word: interrupt, its two bytes in FIFO A, no status, the data word ignored
            parity error in the second of three data words: interrupt, no status
            a sync with 1-bit halves is not a sync
            a second command one bit after the first message's status: lost, the next one is served
            back-to-back messages at a 4-bit gap
            scaled bit: 12 responses, response time 6.15-6.30 us (1553B: 4-12 us); bit = 20 clocks
        ** user_peripherals.prism.test.test_m1553   PASS     2056840.00          24.83      82820.26  **
       Testing MIL-STD-1553B remote terminal at 1 Mb/s (60 clocks per bit)
           BC-to-RT 2 words, RT-to-BC 2 words at 60 clocks per bit
            1 Mb/s: 3 responses, response time 5.78-6.03 us (1553B: 4-12 us); bit = 60 clocks
        ** user_peripherals.prism.test.test_m1553_rate   PASS     1035528.00          11.40      90834.01  **
```
Run: `cd test && SIM_BUILD=sim_build/m1553 TESTCASE=test_m1553 MODULE=user_peripherals.prism.test make -f test_basic.mk`
(and TESTCASE=test_m1553_rate).  M1553_TRACE=n logs the first n state changes of both shards.

## Not implemented
- Broadcast (RT address 31): the match is a single K3 compare; a second compare or a host-set K3 = 31
  mode would be needed.  Mode codes (subaddress 0 / 31), the word-count check against the command
  (host's job from the FIFO contents), the message-error / busy status bits set by the chroma itself
  (the host stages the whole status word), bus A / B redundancy, the transformer / transceiver,
  a bad-parity word is pushed (see RTL wish 2), sync polarity inside a message is not checked
  (a command sync where a data sync is expected decodes as a data word), the T/R bit is not decoded
  (the data-phase decision comes from whether data words followed: RT-to-BC = none).
- Files: chromas/chroma_m1553_rx.v, chromas/chroma_m1553_tx.v, test/user_peripherals/prism/m1553_model.py,
  m1553_tests.py (+ the two imports / tests appended to test.py), the generated chroma_m1553_*.py,
  blog assets/diagrams/m1553_fsm_gen.py + m1553_fsm.{txt,png,svg}.  Nothing committed.
