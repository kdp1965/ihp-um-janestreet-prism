# MIL-STD-1553B remote terminal tests (chroma_m1553_rx in shard 0,
# chroma_m1553_tx in shard 1, fractured; 2026-12-23).  M1553Test runs the
# protocol cases at a scaled bit of 20 clocks, M1553RateTest the real
# 60 clocks per bit (1 Mb/s at 60 MHz).  The BusController model drives
# ui_in[3] and decodes the RT's TXD / TXEN on uo_out[1] / uo_out[2].
#   SIM_BUILD=sim_build/m1553 TESTCASE=test_m1553 MODULE=user_peripherals.prism.test make -f test_basic.mk

import os
import cocotb
from cocotb.triggers import RisingEdge

from user_peripherals.prism.regs import *
from user_peripherals.prism.bench import PrismTest
from user_peripherals.prism.chroma_m1553_rx import *
from user_peripherals.prism.chroma_m1553_tx import *
from user_peripherals.prism import m1553_model as m

RX_GO = 3               # chroma_m1553_rx.v ST_GO: timer 2 (the bit clock) restarts on entry
TX_SYNCH = 2            # chroma_m1553_tx.v ST_SYNCH: timer 2 (the half-bit clock) restarts on entry
RX_PIN = 3
RTA = 0x0B              # our RT address


class RtSetup(PrismTest):
    ''' Registers, the host side of the RT and the checks shared by the tests '''
    BIT = 20

    async def configure(self, bit, rta=RTA, status_bits=0):
        tqv, bench = self.tqv, self.bench
        self.bit, self.rta = bit, rta
        self.status_bits = status_bits
        self.bus = m.BusController(self.dut, bit, rx_pin=RX_PIN).start()
        self.tasks.append(self.bus)
        self.responses = []
        # shard 0: the receiver
        await tqv.write_word_reg(REG_CFG1, RX_PIN)                      # in_prev0 follows ui_in[3]
        await tqv.write_word_reg(REG_CFG2, 13 << 4)                     # input 17 = comm == K3
        await tqv.write_byte_reg(REG_COMPARE, 17)                       # bits per word
        await tqv.write_word_reg(REG_CONST, (rta << 24) | (5 << 16))   # K3 = own address, K2 = 5 (limit), K0 = 0
        await tqv.write_word_reg(REG_PRELOAD, int(1.2 * bit) - 1)      # the flat timer
        await tqv.write_word_reg(REG_PRELOAD2, (bit - 1) | T2_RELOAD | T2_STATE(RX_GO))
        # shard 1: the transmitter
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 0)
        await tqv.write_byte_reg(REG_COMPARE + SHARD1, 2)               # half-bit ticks per sync half - 1
        await tqv.write_word_reg(REG_CONST + SHARD1, 15 << 16)          # K2 = 15: the 16th bit stays in the shifter
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, int(1.5 * bit) - 1)   # the response delay
        await tqv.write_word_reg(REG_PRELOAD2 + SHARD1, (bit // 2 - 1) | T2_RELOAD | T2_STATE(TX_SYNCH))
        await bench.load_fractured(chroma_m1553_rx, chroma_m1553_rx_ctrlReg | CFG_FIFO_SRAM, chroma_m1553_rx_pinmuxReg,
                                   chroma_m1553_tx, chroma_m1553_tx_ctrlReg, chroma_m1553_tx_pinmuxReg)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await self.clear_irqs()
        await self.bus.gap(6)
        assert await bench.curr_state() == 0 and await bench.curr_state(1) == 0
        if os.environ.get("M1553_TRACE"):
            cocotb.start_soon(self.trace(int(os.environ["M1553_TRACE"])))

    async def trace(self, limit):
        ''' M1553_TRACE=n: log the first n state changes of both shards (debug) '''
        core = self.dut.user_project.i_peripherals.i_prism.i_prism
        last = [None, None]; n = 0; cyc = 0
        while n < limit:
            await RisingEdge(self.dut.clk)
            cyc += 1
            for sh in (0, 1):
                try: cur = int(core.curr_si[sh].value)
                except ValueError: cur = -1
                if cur != last[sh]:
                    ui = int(self.dut.ui_in.value); uo = int(self.dut.uo_out.value)
                    self.dut._log.info(f"M1553 @{cyc:6d} shard {sh} si {last[sh]}->{cur} in={int(core.in_data.value):08x} ui={ui:02x} uo={uo:02x}")
                    last[sh] = cur; n += 1

    async def clear_irqs(self):
        await self.tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await self.tqv.write_byte_reg(REG_INT_CLR1, 0x80)

    async def stage(self, data=()):
        ''' The host's response: the status word, then the data words of a transmit command '''
        words = [m.status_word(self.rta, self.status_bits)] + list(data)
        for w in words:
            await self.tqv.write_byte_reg(REG_FIFO + SHARD1, w >> 8)
            await self.tqv.write_byte_reg(REG_FIFO + SHARD1, w & 0xFF)
        assert fifo_count(await self.tqv.read_word_reg(REG_FIFO_ST + SHARD1)) == 2 * len(words)

    async def fifo_a(self):
        n = fifo_count(await self.tqv.read_word_reg(REG_FIFO_ST))
        return [await self.tqv.read_byte_reg(REG_FIFO) for _ in range(n)]

    @staticmethod
    def as_bytes(words):
        out = []
        for w in words:
            out += [w >> 8, w & 0xFF]
        return out

    def hx(self, xs):
        return [hex(x) for x in xs]

    # ---- messages -----------------------------------------------------------
    async def bc_to_rt(self, data, sa=1, rta=None, expect=True, gap=6, **err):
        ''' Command + data words from the BC; the RT answers with its status '''
        bus, tqv = self.bus, self.tqv
        rta = self.rta if rta is None else rta
        await self.clear_irqs()
        await self.stage()
        cmd = m.command_word(rta, 0, sa, len(data) & 0x1F)
        await bus.send_command(rta, 0, sa, len(data) & 0x1F, **({k: v for k, v in err.items() if k != "data_parity_error"}))
        for i, w in enumerate(data):
            await bus.send_data(w, parity_error=(err.get("data_parity_error") == i))
        words, info = await bus.wait_response(16)
        await bus.gap(gap)
        got = await self.fifo_a()
        irq0, irq1 = await self.bench.irq(IRQ0_MASK), await self.bench.irq(IRQ1_MASK)
        if expect:
            assert words == [(m.CMD, m.status_word(self.rta, self.status_bits), True)], \
                f"response {words} to a {len(data)}-word receive command"
            assert got == self.as_bytes([cmd] + list(data)), f"FIFO A {self.hx(got)} expected {self.hx(self.as_bytes([cmd] + list(data)))}"
            assert irq0 and irq1, f"interrupts {irq0} {irq1}"
            assert 4.0 <= info["response_bits"] <= 12.0, f"response time {info['response_bits']:.2f} us"
            self.responses.append(info["response_bits"])
            assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST + SHARD1)) == 0, "the status word stayed in FIFO B"
        else:
            assert words == [], f"the RT answered {words} a message it must not"
            await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)          # the unused status word
        await self.clear_irqs()
        return got, irq0

    async def rt_to_bc(self, data, sa=2):
        ''' Transmit command; the RT answers with status + the staged data words '''
        bus, tqv = self.bus, self.tqv
        await self.clear_irqs()
        await self.stage(data)
        cmd = m.command_word(self.rta, 1, sa, len(data) & 0x1F)
        await bus.send_command(self.rta, 1, sa, len(data) & 0x1F)
        words, info = await bus.wait_response(16 + 20 * len(data))
        await bus.gap(6)
        exp = [(m.CMD, m.status_word(self.rta, self.status_bits), True)] + [(m.DATA, w, True) for w in data]
        if words != exp:
            rel = [(round((t - info["start"]) / bus.bit, 2), l) for t, l in bus.txd_edges if info["start"] - 2 <= t <= info["end"] + 2]
            self.log(f"TXD edges (bits from TXEN rise, level): {rel}")
            self.log(f"TXEN low after {info['length_bits']:.2f} bits; FIFO B count {fifo_count(await tqv.read_word_reg(REG_FIFO_ST + SHARD1))}")
        assert words == exp, f"response {words}\n expected {exp}"
        got = await self.fifo_a()
        assert got == self.as_bytes([cmd]), f"FIFO A {self.hx(got)} expected the command {self.hx(self.as_bytes([cmd]))}"
        assert 4.0 <= info["response_bits"] <= 12.0, f"response time {info['response_bits']:.2f} us"
        self.responses.append(info["response_bits"])
        assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST + SHARD1)) == 0, "FIFO B not drained"
        assert await self.bench.irq(IRQ1_MASK)
        await self.clear_irqs()
        return words

    def report(self, what):
        if self.responses:
            self.log(f"{what}: {len(self.responses)} responses, response time {min(self.responses):.2f}-{max(self.responses):.2f} us "
                     f"(1553B: 4-12 us); bit = {self.bit} clocks")


class M1553Test(RtSetup):
    ''' MIL-STD-1553B remote terminal (chroma_m1553_rx + chroma_m1553_tx,
        fractured) against a bus controller model at a scaled bit of 20
        clocks: BC-to-RT 1 / 4 / 32 data words with the status answer timed,
        RT-to-BC 1 / 4 / 7 words from FIFO B, host-chosen status bits, a
        command for another RT (ignored), parity errors in the command and
        in a data word (interrupt, no status), a sync with 1-bit halves
        (not a sync), a short gap between two messages, back-to-back
        messages at the minimum gap '''
    name = "MIL-STD-1553B remote terminal (chroma_m1553_rx + chroma_m1553_tx)"

    async def run(self):
        await self.configure(self.BIT)
        self.log("BC-to-RT: 1, 4 and 32 data words")
        await self.bc_to_rt([0x1234])
        await self.bc_to_rt([0x0000, 0xFFFF, 0xAAAA, 0x5555])
        await self.bc_to_rt([(i * 0x1357 + 0x2468) & 0xFFFF for i in range(32)])

        self.log("RT-to-BC: 1, 4 and 7 data words from FIFO B")
        await self.rt_to_bc([0xBEEF])
        await self.rt_to_bc([0x8000, 0x0001, 0x7FFF, 0xFFFE])
        await self.rt_to_bc([(i * 0x3131 + 7) & 0xFFFF for i in range(7)])

        self.log("the host decides the status bits: busy + terminal flag")
        self.status_bits = (1 << 3) | 1
        await self.bc_to_rt([0x0F0F, 0xF0F0])
        await self.rt_to_bc([0x1111, 0x2222])
        self.status_bits = 0

        self.log("a command for another RT with two data words: ignored")
        got, irq = await self.bc_to_rt([0x1111, 0x2222], rta=(RTA + 1) & 0x1F, expect=False)
        assert got == [] and not irq, f"FIFO A {self.hx(got)}, interrupt {irq}"

        self.log("parity error in the command word: interrupt, its two bytes in FIFO A, no status, the data word ignored")
        got, irq = await self.bc_to_rt([0x1111], expect=False, parity_error=True)
        assert got == self.as_bytes([m.command_word(RTA, 0, 1, 1)]) and irq, f"FIFO A {self.hx(got)}, interrupt {irq}"
        self.log("parity error in the second of three data words: interrupt, no status")
        got, irq = await self.bc_to_rt([0x1111, 0x2222, 0x3333], expect=False, data_parity_error=1)
        assert irq and len(got) == 6, f"FIFO A {self.hx(got)} (command + two words expected), interrupt {irq}"

        self.log("a sync with 1-bit halves is not a sync")
        got, irq = await self.bc_to_rt([0x4444], expect=False, sync_error=True)
        assert got == [] and not irq, f"FIFO A {self.hx(got)}, interrupt {irq}"

        self.log("a second command one bit after the first message's status: lost, the next one is served")
        await self.clear_irqs()
        await self.stage()
        await self.bus.send_command(RTA, 0, 1, 1)
        await self.bus.send_data(0x5A5A)
        await self.bus.gap(1)
        await self.bus.send_command(RTA, 0, 1, 1)                 # collides with the response
        await self.bus.send_data(0xA5A5)
        words, info = await self.bus.wait_response(16)
        await self.bus.gap(8)
        assert len(words) == 1 and words[0][1] == m.status_word(RTA), f"response {words}"
        await self.fifo_a()
        await self.tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await self.bc_to_rt([0x7777, 0x8888])

        self.log("back-to-back messages at a 4-bit gap")
        for k in range(3):
            await self.bc_to_rt([k, k + 1], gap=4)
        self.report("scaled bit")


class M1553RateTest(RtSetup):
    ''' The real rate: 60 clocks per bit (1 Mb/s at 60 MHz): BC-to-RT 2 words
        and RT-to-BC 2 words, response time in microseconds '''
    name = "MIL-STD-1553B remote terminal at 1 Mb/s (60 clocks per bit)"

    async def run(self):
        await self.configure(60)
        self.log("BC-to-RT 2 words, RT-to-BC 2 words at 60 clocks per bit")
        await self.bc_to_rt([0xC0DE, 0xCAFE])
        await self.rt_to_bc([0xD00D, 0xF00D])
        await self.bc_to_rt([0x0001])
        self.report("1 Mb/s")
