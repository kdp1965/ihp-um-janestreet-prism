# LIN 2.x slave chroma tests (chroma_lin_slave, 2026-12-23).  LinTest runs
# the protocol cases at a scaled bit of 320 clocks (187.5 kb/s; the slave's
# timing is all relative to PRELOAD, which must be >= 255), LinRateTest the
# real rates 9.6 / 19.2 / 20 kb/s with one subscribe and one publish frame
# each.  Run one with
#   SIM_BUILD=sim_build/lin TESTCASE=test_lin MODULE=user_peripherals.prism.test make -f test_basic.mk

import cocotb
from cocotb.triggers import RisingEdge

from user_peripherals.prism.regs import *
from user_peripherals.prism.bench import PrismTest
from user_peripherals.prism.chroma_lin_slave import *
from user_peripherals.prism import lin_model as lin

LIN_TXS = 21            # chroma_lin_slave.v ST_TXS: timer 2 restarts on entry (the transmit start bit)
LIN_LIMIT3 = 10         # break: dominant at the 10.5-bit tick; frame end: 10 ticks of silence; wake-up pulse: 10 bits
# CFG2 input slots: 16 = comm == K3 (13), 17 = sampler pending (15), 18 = comm[5] (10), 19 = comm[4] (9),
# 28 / 29 defaults (timer 2 tick, count3 >= limit), 30 = comm[3] (8), 31 = flag2 (14)
LIN_CFG2 = 13 | (15 << 4) | (10 << 8) | (9 << 12) | (8 << 24) | (14 << 28)
LIN_CFG3 = CFG3_CNT_EN | CFG3_SMP_EN | CFG3_SMP_SRC(0) | CFG3_SMP_FALL | CFG3_SMP_TIMER | CFG3_SMP_PRESET(1)


class LinSlaveSetup(PrismTest):
    ''' The host side of chroma_lin_slave: registers, the frame helpers and
        the measurements shared by the two tests '''
    BIT = 320

    async def configure(self, bit, sub_id, pub_id):
        tqv, bench = self.tqv, self.bench
        self.bit = bit
        self.master = lin.LinMaster(self.dut, bit).start()
        self.tasks.append(self.master)
        self.frames = 0
        self.spaces, self.devs, self.gaps = [], [], []
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG1, 0)                      # input 26 = FIFO B empty (default)
        await tqv.write_word_reg(REG_CFG2, LIN_CFG2)
        await tqv.write_word_reg(REG_CFG3, LIN_CFG3)
        await tqv.write_word_reg(REG_CONST, (lin.pid(sub_id) << 24) | (0xAB << 8))   # K3 = subscribe PID, K1 = 0xAB, K0 = 0
        await tqv.write_byte_reg(REG_LIMIT3, LIN_LIMIT3)
        await tqv.write_word_reg(REG_PRELOAD, bit - 1)
        await tqv.write_word_reg(REG_PRELOAD2, (bit - 1) | T2_RELOAD | T2_STATE(LIN_TXS))
        await bench.load_chroma(chroma_lin_slave, chroma_lin_slave_ctrlReg, chroma_lin_slave_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)   # FIFO B: the publish response
        await tqv.write_byte_reg(REG_COUNT2, lin.pid(pub_id))         # the publish PID (count2 clears while disabled)
        await self.clocks(4 * bit)
        assert await bench.curr_state() == 0

    async def set_subscribe(self, ident):
        await self.tqv.write_word_reg(REG_CONST, (lin.pid(ident) << 24) | (0xAB << 8))

    async def set_publish(self, ident):
        await self.tqv.write_byte_reg(REG_COUNT2, lin.pid(ident))

    async def fifo_a(self):
        n = fifo_count(await self.tqv.read_word_reg(REG_FIFO_ST))
        return [await self.tqv.read_byte_reg(REG_FIFO) for _ in range(n)]

    async def fifo_b_count(self):
        return fifo_count(await self.tqv.read_word_reg(REG_FIFO_ST + SHARD1))

    async def clear_irq(self):
        await self.tqv.write_byte_reg(REG_INT_CLR0, 0x80)

    async def settle(self, bits):
        await self.clocks(int(bits * self.bit))

    # ---- frames -------------------------------------------------------------
    async def subscribe(self, ident, data, bad_checksum=False, expect=True, **kw):
        ''' A frame the slave should take (expect) or ignore: the master sends
            header and response, the slave's FIFO A and interrupt are checked '''
        m = self.master
        await self.clear_irq()
        pulls = m.slave_pulls
        chk = await m.send_frame(ident, data, bad_checksum=bad_checksum, **kw)
        await self.settle(LIN_LIMIT3 + 3)                 # the frame end: LIMIT3 ticks of silence
        self.frames += 1
        got = await self.fifo_a()
        irq = await self.bench.irq()
        flags = await self.tqv.read_word_reg(REG_FLAGS)
        assert m.slave_pulls == pulls, f"ID {ident:#x}: the slave drove the bus during a subscribe frame"
        if expect:
            exp = [lin.pid(ident) if kw.get("pid_byte") is None else kw["pid_byte"]] + list(data) + [chk]
            assert got == exp, f"ID {ident:#x}: FIFO A {[hex(b) for b in got]} expected {[hex(b) for b in exp]}"
            assert irq, f"ID {ident:#x}: no frame interrupt"
            ok = bool(flags & FLAG_CRC_OK)
            assert ok == (not bad_checksum), f"ID {ident:#x}: FLAGS {flags:#x}: checksum ok {ok}, expected {not bad_checksum}"
        else:
            assert got == [], f"ID {ident:#x}: FIFO A {[hex(b) for b in got]} for a frame to ignore"
            assert not irq, f"ID {ident:#x}: an interrupt for a frame to ignore"
        await self.clear_irq()
        return got

    async def publish(self, ident, data, break_bits=13, expect=True):
        ''' The host queues the response in FIFO B, the master sends the
            header and reads the response; returns the bytes read '''
        m, tqv = self.master, self.tqv
        await self.clear_irq()
        for b in data:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        assert await self.fifo_b_count() == len(data)
        end = await m.send_header(ident, break_bits=break_bits)
        got, info = await m.receive_bytes(len(data) + 1 if expect else 1, timeout_bits=16)
        await self.settle(3)
        self.frames += 1
        irq = await self.bench.irq()
        if not expect:
            assert got == [], f"ID {ident:#x}: the slave answered {[hex(b) for b in got]} a header it should ignore"
            assert not irq
            await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)      # the response stays queued: flush it
            return got
        p = lin.pid(ident)
        exp = list(data) + [lin.checksum(data, p if lin.enhanced(ident) else None)]
        assert got == exp, f"ID {ident:#x}: response {[hex(b) for b in got]} expected {[hex(b) for b in exp]}"
        assert all(i["frame_ok"] for i in info), f"ID {ident:#x}: framing {[i['frame_ok'] for i in info]}"
        assert irq, f"ID {ident:#x}: no transmit-done interrupt"
        assert await self.fifo_b_count() == 0
        space = (info[0]["start"] - end) / self.bit
        self.spaces.append(space)
        self.devs += [i["dev"] for i in info]
        self.gaps += [(b["start"] - a["start"]) / self.bit - 10 for a, b in zip(info, info[1:])]
        assert 0.4 < space < 1.6, f"response space {space:.2f} bits"
        assert max(i["dev"] for i in info) < 0.1, f"bit timing deviation {max(i['dev'] for i in info):.3f} bits"
        await self.clear_irq()
        return got

    def report(self, what):
        if self.spaces:
            self.log(f"{what}: {self.frames} frames; response space {min(self.spaces):.3f}-{max(self.spaces):.3f} bits, "
                     f"inter-byte space {min(self.gaps):.4f}-{max(self.gaps):.4f} bits, "
                     f"bit-grid deviation of the slave's edges <= {max(self.devs):.4f} bits")
        else:
            self.log(f"{what}: {self.frames} frames")


class LinTest(LinSlaveSetup):
    ''' LIN 2.x slave (chroma_lin_slave) against the LinMaster model at a
        scaled bit of 320 clocks: subscribe frames of 2 / 4 / 8 bytes with
        the enhanced checksum (ID 0x10) and 4 / 8 bytes classic (ID 60, the
        go-to-sleep request 0x3C 00..), publish frames of 2 and 8 bytes
        enhanced (ID 0x21) and 8 bytes classic (ID 61, the slave response
        frame), a PID with a corrupted parity bit (both IDs), a corrupted
        checksum (flagged, data in the FIFO), foreign IDs with responses
        from another node, breaks of 10 (ignored), 11, 13 and 26 bits,
        inter-byte spaces, back-to-back frames, a header 5 % fast and 5 %
        slow, and the wake-up pulse. '''
    name = "LIN 2.x slave chroma (chroma_lin_slave)"
    SUB, PUB = 0x10, 0x21

    async def run(self):
        bench, m = self.bench, None
        await self.configure(self.BIT, self.SUB, self.PUB)
        m = self.master

        self.log("subscribe 2 / 4 / 8 bytes, enhanced checksum (ID 0x10)")
        await self.subscribe(self.SUB, [0x12, 0x34])
        await self.subscribe(self.SUB, [0x00, 0xFF, 0x80, 0x7F])
        await self.subscribe(self.SUB, [0xFF] * 8)                      # sum folds eight times
        await self.subscribe(self.SUB, list(range(1, 9)))

        self.log("publish 2 and 8 bytes, enhanced (ID 0x21)")
        await self.publish(self.PUB, [0xA5, 0x3C])
        await self.publish(self.PUB, [0x00, 0xFF, 0x55, 0xAA, 0x01, 0x80, 0x7E, 0xE7])
        await self.publish(self.PUB, [0x00] * 8)
        await self.publish(self.PUB, [0xFF] * 8)

        self.log("classic checksum: subscribe ID 60 (go-to-sleep 0x3C 00 x 8) and publish ID 61 (slave response)")
        await self.set_subscribe(lin.SLEEP_ID)
        await self.subscribe(lin.SLEEP_ID, [0x00] * 8)
        await self.subscribe(lin.SLEEP_ID, [0x3C, 0x01, 0x02, 0x03])
        await self.set_publish(lin.SLAVE_RESP_ID)
        await self.publish(lin.SLAVE_RESP_ID, [0x01, 0xF2, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
        await self.set_subscribe(self.SUB)
        await self.set_publish(self.PUB)

        self.log("a PID with a corrupted parity bit is ignored, for both IDs; the next frame is served")
        await self.subscribe(self.SUB, [0x11, 0x22], pid_byte=lin.pid(self.SUB) ^ 0x80, expect=False)
        await self.subscribe(self.SUB, [0x11, 0x22], pid_byte=lin.pid(self.SUB) ^ 0x40, expect=False)
        await self.subscribe(self.SUB, [0x11, 0x22])
        await self.clear_irq()
        for b in (0x77, 0x88):
            await self.tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await m.send_header(self.PUB, pid_byte=lin.pid(self.PUB) ^ 0x80)
        got, _ = await m.receive_bytes(1, timeout_bits=16)
        assert got == [] and not await bench.irq(), f"answered a PID with bad parity: {got}"
        self.frames += 1
        end = await m.send_header(self.PUB)                               # the queued response goes out on the good header
        got, info = await m.receive_bytes(3, timeout_bits=16)
        assert got == [0x77, 0x88, lin.checksum([0x77, 0x88], lin.pid(self.PUB))], [hex(b) for b in got]
        await self.settle(3)
        assert await bench.irq()
        self.frames += 1
        await self.clear_irq()

        self.log("a corrupted checksum: interrupt with FLAGS crc_ok = 0, the bytes in FIFO A for the host to discard")
        await self.subscribe(self.SUB, [0xDE, 0xAD, 0xBE, 0xEF], bad_checksum=True)
        await self.subscribe(self.SUB, [0xDE, 0xAD, 0xBE, 0xEF])

        self.log("foreign IDs with responses from another node are ignored (data bytes equal to our PIDs included)")
        await self.subscribe(0x05, [lin.pid(self.SUB), lin.pid(self.PUB), 0x55], expect=False)
        await self.subscribe(0x3F, [0x01], expect=False)
        await self.subscribe(0x00, [0x00] * 8, expect=False)
        await self.subscribe(self.SUB, [0x99])

        self.log("a wrong sync byte is ignored")
        await self.subscribe(self.SUB, [0x12, 0x34], sync=0x54, expect=False)
        await self.subscribe(self.SUB, [0x12, 0x34], sync=0xFF, expect=False)
        await self.subscribe(self.SUB, [0x12, 0x34], sync=0x00, expect=False)
        await self.subscribe(self.SUB, [0x12, 0x34])

        self.log("breaks of 10 (too short: ignored), 11, 13 and 26 bits; delimiters of 1 and 4 bits")
        await self.subscribe(self.SUB, [0x42], break_bits=10, expect=False)
        await self.subscribe(self.SUB, [0x42], break_bits=11)
        await self.subscribe(self.SUB, [0x43], break_bits=26, delimiter=4)
        await self.publish(self.PUB, [0x44, 0x45], break_bits=26)
        await self.publish(self.PUB, [0x46], break_bits=11)

        self.log("inter-byte spaces of 2 and 6 bits and a response space of 4 bits in a subscribe frame")
        await self.subscribe(self.SUB, [0x01, 0x02, 0x03], gaps=2, space=4)
        await self.subscribe(self.SUB, [0x01, 0x02, 0x03], gaps=6)

        self.log("back-to-back frames: the next header right after the frame-end silence (12 bits)")
        await self.clear_irq()
        chk1 = await m.send_frame(self.SUB, [0xA1, 0xA2])
        await m.bits(12)
        assert await bench.irq(), "no interrupt before the next header"
        await self.clear_irq()
        for b in (0xB1, 0xB2, 0xB3):
            await self.tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await m.send_header(self.PUB)
        got, info = await m.receive_bytes(4, timeout_bits=16)
        assert got == [0xB1, 0xB2, 0xB3, lin.checksum([0xB1, 0xB2, 0xB3], lin.pid(self.PUB))], [hex(b) for b in got]
        await m.bits(2)
        chk3 = await m.send_frame(self.SUB, [0xC1])
        await self.settle(LIN_LIMIT3 + 3)
        got = await self.fifo_a()
        assert got == [lin.pid(self.SUB), 0xA1, 0xA2, chk1, lin.pid(self.SUB), 0xC1, chk3], [hex(b) for b in got]
        assert await bench.irq() and (await self.tqv.read_word_reg(REG_FLAGS) & FLAG_CRC_OK)
        await self.clear_irq()
        self.frames += 3

        self.log("the master 5 % fast and 5 % slow")
        nominal = m.bit
        m.bit = nominal * 0.95
        await self.subscribe(self.SUB, [0x5A, 0xA5, 0x0F])
        await self.publish(self.PUB, [0x5A, 0xA5, 0x0F])
        m.bit = nominal * 1.05
        await self.subscribe(self.SUB, [0x5B, 0xA6, 0x0E])
        await self.publish(self.PUB, [0x5B, 0xA6, 0x0E])
        m.bit = nominal

        self.log("the wake-up pulse on host_in[1]")
        await self.clear_irq()
        await self.tqv.write_byte_reg(REG_HOST, 0x02)
        await self.tqv.write_byte_reg(REG_HOST, 0x00)
        pulse = await m.measure_pulse(timeout_bits=30)
        assert pulse is not None and LIN_LIMIT3 - 1 < pulse < LIN_LIMIT3 + 1.5, f"wake-up pulse {pulse} bits"
        await self.settle(2)
        assert await bench.irq()
        await self.clear_irq()
        self.log(f"wake-up pulse {pulse:.2f} bits = {pulse * self.bit / 60:.0f} us at 60 MHz with this bit")
        await self.subscribe(self.SUB, [0x01, 0x02])
        await self.publish(self.PUB, [0x03, 0x04])

        self.report(f"bit {self.BIT} clocks")
        await bench.disable()


class LinRateTest(LinSlaveSetup):
    ''' The real LIN rates at 60 MHz: 19.2 kb/s (3125 clocks per bit), 9.6
        kb/s (6250) and 20 kb/s (3000): one 2-byte subscribe and one 2-byte
        publish frame each, with the response space and the slave's bit
        timing measured; the 19.2 kb/s pair also with 8 bytes '''
    name = "LIN slave at 19.2 / 9.6 / 20 kb/s"
    SUB, PUB = 0x10, 0x21

    async def run(self):
        for rate, bit, long in ((19200, 3125, True), (9600, 6250, False), (20000, 3000, False)):
            self.log(f"{rate} b/s: {bit} clocks per bit")
            await self.configure(bit, self.SUB, self.PUB)
            await self.subscribe(self.SUB, [0x12, 0x34])
            await self.publish(self.PUB, [0xA5, 0x3C])
            if long:
                await self.subscribe(self.SUB, list(range(0xF0, 0xF8)))
                await self.publish(self.PUB, [0x00, 0xFF, 0x55, 0xAA, 0x01, 0x80, 0x7E, 0xE7])
            self.report(f"{rate} b/s")
            self.master.stop()
            self.tasks.remove(self.master)
            await self.bench.disable()
            await self.clocks(100)
