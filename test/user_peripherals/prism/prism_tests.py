# The PRISM unit tests, one class per subject.  Each runs on the shared
# PrismBench (bench.py) after a reset; test.py wraps them as cocotb tests.

import os

import cocotb
from cocotb.triggers import ClockCycles, RisingEdge, FallingEdge

from user_peripherals.prism.regs import *
from user_peripherals.prism.bench import PrismTest
from user_peripherals.prism.models import Shift74165, Shift74595, SpiMaster, UartRx, UartTx, Ws2812Slave, I2cSlave, I2cMaster, QspiSlave, OneWireSlave, JtagTap, SwdTarget, Ps2Device, I2sMic
from user_peripherals.prism.encoder import Encoder
from user_peripherals.prism import usb_model as usb
from user_peripherals.prism import eth_model as eth
from user_peripherals.prism.chroma_ws2812 import *
from user_peripherals.prism.chroma_spislave import *
from user_peripherals.prism.chroma_encoder import *
from user_peripherals.prism.chroma_gpio24 import *
from user_peripherals.prism.chroma_uart_tx import *
from user_peripherals.prism.chroma_fifo_loop import *
from user_peripherals.prism.chroma_edge import *
from user_peripherals.prism.chroma_const_tab import *
from user_peripherals.prism.chroma_i2c_master import *
from user_peripherals.prism.chroma_i2c_slave import *
from user_peripherals.prism.chroma_i2c_slave_deb import *
from user_peripherals.prism.chroma_pio import *
from user_peripherals.prism.chroma_spi_master import *
from user_peripherals.prism.chroma_onewire import *
from user_peripherals.prism.chroma_usb_ls import *
from user_peripherals.prism.chroma_usb_fs import *
from user_peripherals.prism.chroma_usb_ls_host import *
from user_peripherals.prism.chroma_usb_fs_host import *
from user_peripherals.prism.chroma_eth_tx import *
from user_peripherals.prism.chroma_eth_rx import *
from user_peripherals.prism.chroma_counter import *
from user_peripherals.prism.chroma_cnt_paths import *
from user_peripherals.prism.chroma_count3 import *
from user_peripherals.prism.chroma_can_rx import *
from user_peripherals.prism.chroma_can_tx import *
from user_peripherals.prism.chroma_uart_rx import *
from user_peripherals.prism.chroma_jtag_master import *
from user_peripherals.prism.chroma_spw_tx import *
from user_peripherals.prism.chroma_spw_fct_stub import *
from user_peripherals.prism.chroma_spw_rx import *
from user_peripherals.prism.chroma_swd_host import *
from user_peripherals.prism.chroma_ps2_host import *
from user_peripherals.prism.chroma_ps2_host_deb import *
from user_peripherals.prism.chroma_vga_px import *
from user_peripherals.prism.chroma_prbs_gen import *
from user_peripherals.prism.chroma_prbs_chk import *
from user_peripherals.prism import prbs_model as prbs
from user_peripherals.prism.chroma_sdadc import *
from user_peripherals.prism.chroma_sddac import *
from user_peripherals.prism.chroma_vga_ln import *
from user_peripherals.prism.chroma_hdlc_rx import *
from user_peripherals.prism.chroma_hdlc_tx import *
from user_peripherals.prism.chroma_i2s_mic import *
from user_peripherals.prism import can_model as can
from user_peripherals.prism import spw_model as spw
from user_peripherals.prism import hdlc_model as hdlc


# =============================================================================
# Registers
# =============================================================================
class RegisterTest(PrismTest):
    ''' Register access with the PRISM disabled: the per-shard windows, the
        FIFO and CRC registers, and the FIFO flag input slots '''
    name = "registers"

    async def run(self):
        tqv = self.tqv
        # PRISM disabled: the state table is still uninitialised, and an
        # enabled PRISM would drive X into the latched output bits of CTRL
        await self.bench.disable()
        await self.clocks(8)
        await tqv.write_word_reg(REG_PRELOAD, 0x0000FA12)
        await tqv.write_byte_reg(REG_COMPARE, 0x34)
        await self.clocks(8)

        self.log("basic control and latch register access")
        assert await tqv.read_byte_reg(REG_COMPARE) == 0x34
        assert await tqv.read_word_reg(REG_PRELOAD) == 0x0000FA12

        self.log("shard 1 register window")
        assert await tqv.read_word_reg(REG_PRELOAD + SHARD1) == 0
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, 0x12345678)
        await tqv.write_byte_reg(REG_COMPARE + SHARD1, 0x56)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, 0x00040100)
        await self.clocks(8)
        assert await tqv.read_word_reg(REG_PRELOAD + SHARD1) == 0x12345678
        assert await tqv.read_byte_reg(REG_COMPARE + SHARD1) == 0x56
        assert await tqv.read_word_reg(REG_CFG0 + SHARD1) == 0x00040100
        assert await tqv.read_word_reg(REG_PRELOAD) == 0x0000FA12
        assert await tqv.read_byte_reg(REG_COMPARE) == 0x34
        assert await tqv.read_word_reg(REG_CFG0) == 0
        await tqv.write_word_reg(REG_CFG0 + SHARD1, 0)

        # FIFO in TX mode: host pushes, reads do not pop, status write flushes;
        # CRC registers.  On both shards.
        self.log("FIFO and CRC registers")
        for base in (0, SHARD1):
            await tqv.write_word_reg(REG_CFG0 + base, CFG_FIFO_DIR_TX)
            assert await tqv.read_word_reg(REG_FIFO_ST + base) & 0x3FFF03 == 0x000001   # empty, count 0
            for b in (0x11, 0x22, 0x33):
                await tqv.write_byte_reg(REG_FIFO + base, b)
            st = await tqv.read_word_reg(REG_FIFO_ST + base)
            assert (st >> 8) & 0x3FFF == 3 and st & 0x3 == 0, f"{st:#x}"
            assert await tqv.read_byte_reg(REG_FIFO + base) == 0x11
            assert await tqv.read_byte_reg(REG_FIFO + base) == 0x11               # TX: no pop on read
            for b in range(fifo_depth(base) - 3):
                await tqv.write_byte_reg(REG_FIFO + base, (0x40 + b) & 0xFF)
            st = await tqv.read_word_reg(REG_FIFO_ST + base)
            assert fifo_count(st) == fifo_depth(base) and st & 0x2, f"{st:#x}"       # full
            await tqv.write_byte_reg(REG_FIFO + base, 0xEE)                        # dropped
            assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST + base)) == fifo_depth(base)
            await tqv.write_word_reg(REG_FIFO_ST + base, 0)                        # flush
            assert await tqv.read_word_reg(REG_FIFO_ST + base) & 0x3FFF03 == 0x000001
            await tqv.write_word_reg(REG_CRC_POLY + base, 0x04C11DB7)
            await tqv.write_word_reg(REG_CRC_EXP + base, 0xDEBB20E3)
            assert await tqv.read_word_reg(REG_CRC_POLY + base) == 0x04C11DB7
            assert await tqv.read_word_reg(REG_CRC_EXP + base) == 0xDEBB20E3
            await tqv.write_word_reg(REG_CFG0 + base, 0)
        # the other shard's FIFO must be untouched by the flush above
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x3FFF03 == 0x000001

        # FIFO flag input slots: inputs 20 / 21 show two of the own FIFO's four
        # flags and, for shard 0 unfractured, 26 / 27 two of FIFO B's.  Slot
        # select: bit 0 = almost- flag, bit 1 = the other side (20 / 26 default
        # empty, 21 / 27 full)
        self.log("FIFO flag input selects")
        await tqv.write_word_reg(REG_FRAC_CFG, 0)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)
        await tqv.write_word_reg(REG_CFG1 + SHARD1, (4 << 16) | (13 << 20))       # B: ae = count <= 4, af = count >= 3
        for b in range(3):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)                        # B holds 3: ae = af = 1
        async def flag_slots():
            v = await tqv.read_word_reg(REG_IN_DATA)
            return ((v >> 20) & 1, (v >> 21) & 1, (v >> 26) & 1, (v >> 27) & 1)
        def sel4(x): return (x << 24) | (x << 26) | (x << 28) | (x << 30)
        await tqv.write_word_reg(REG_CFG1, sel4(0))
        assert await flag_slots() == (1, 0, 0, 0)          # A empty / A full / B empty / B full
        await tqv.write_word_reg(REG_CFG1, sel4(2))
        assert await flag_slots() == (0, 1, 0, 0)          # A full / A empty / B full / B empty
        await tqv.write_word_reg(REG_CFG1, sel4(1))
        assert await flag_slots() == (1, 0, 1, 1)          # A ae / A af / B ae / B af
        await tqv.write_word_reg(REG_CFG1, sel4(3))
        assert await flag_slots() == (0, 1, 1, 1)          # A af / A ae / B af / B ae
        await tqv.write_word_reg(REG_FRAC_CFG, 1)
        assert await flag_slots() == (0, 1, 0, 0)          # fractured: B's slots read 0
        await tqv.write_word_reg(REG_FRAC_CFG, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, 0)


# =============================================================================
# State table
# =============================================================================
class StewIntegrityTest(PrismTest):
    ''' Shift patterns through all eight CFGMEM macros and read them back,
        then check the STEW the core fetches for states in both banks '''
    name = "state information integrity"

    @staticmethod
    def pattern(inst, k):
        return ((0x10101010 * k) ^ (0x01000100 * inst)) & 0xFFFFFFFF

    async def run(self):
        tqv, cfg, bench, pattern = self.tqv, self.cfg, self.bench, self.pattern

        # lo macros (bank A) through their chain, then the hi macros (bank B)
        await cfg.write_byte_reg(CFGMEM_REG_CTRL, CFGMEM_CTRL_BYP_LO)
        for i in range(2):
            for k in range(1, 9):
                for inst in range(STEW_WORDS):
                    await cfg.write_word_reg(CFGMEM_REG_LO(inst), pattern(inst, k))
                    await bench.cfgmem_wait()
        await cfg.write_byte_reg(CFGMEM_REG_CTRL, CFGMEM_CTRL_BYP_HI)
        for i in range(2):
            for k in range(1, 9):
                for inst in range(STEW_WORDS):
                    await cfg.write_word_reg(CFGMEM_REG_HI(inst), pattern(inst + 4, k))
                    await bench.cfgmem_wait()

        # Last words written sit in row 0, the first of the last 8 in row 7
        for inst in range(STEW_WORDS):
            assert await bench.cfgmem_read_lo(inst, 0) == pattern(inst, 8)
            assert await bench.cfgmem_read_lo(inst, 7) == pattern(inst, 1)
            assert await bench.cfgmem_read_hi(inst, 0) == pattern(inst + 4, 8)
            assert await bench.cfgmem_read_hi(inst, 7) == pattern(inst + 4, 1)
        await cfg.write_byte_reg(CFGMEM_REG_CTRL, 0)

        # Enable bit readback (CTRL[31:16] carries live status)
        self.log("enable bit")
        await bench.enable()
        await self.clocks(8)
        assert (await tqv.read_word_reg(REG_CTRL) & CTRL_ENABLE) == CTRL_ENABLE
        await bench.disable()

        # Unfractured STEW fetch from both banks: halt the debugger, force the
        # state index and read the STEW the core sees.  States 16..31 come
        # from the hi macros (shard 1's SI tracks shard 0's low bits), 0..15
        # from lo.  Row r of the second pattern pass holds pattern(., 8 - r).
        self.log("unfractured STEW fetch from both banks")
        await tqv.write_word_reg(REG_DBG_CTRL[0], DBG_HALT_REQ)
        await bench.enable()
        await self.clocks(8)
        for si, exp in ((20, lambda inst: pattern(inst + 4, 4)), (31, lambda inst: pattern(inst + 4, 1)),
                        (4,  lambda inst: pattern(inst, 4)),     (15, lambda inst: pattern(inst, 1))):
            await tqv.write_word_reg(REG_DBG_CTRL[0], DBG_HALT_REQ | DBG_NEW_SI(si))
            await self.clocks(8)
            st = await bench.dbg_status(0)
            assert (st & 0x1f) == si and (st & DBGS_HALT), f"si {si}: status {st:#x}"
            for inst in range(STEW_WORDS):
                got = await tqv.read_word_reg(REG_STEW0 + 4 * inst)
                assert got == exp(inst), f"state {si} STEW word {inst}: {got:#010x} != {exp(inst):#010x}"
        await tqv.write_word_reg(REG_DBG_CTRL[0], 0)
        await bench.disable()


# =============================================================================
# Chromas
# =============================================================================
class EncoderTest(PrismTest):
    ''' Quadrature encoder on ui_in[1:0], debounced by count1, position in count2 '''
    name = "encoder Chroma"
    clocks_per_phase = 600

    def encoder(self):
        return Encoder(self.dut.clk, self.dut.ui_in[0], self.dut.ui_in[1],
                       clocks_per_phase=self.clocks_per_phase,
                       noise_cycles=self.clocks_per_phase / 8)

    async def drive(self, base, encoder0):
        ''' Drive the encoder chroma in the shard whose window is at base '''
        tqv = self.tqv
        await tqv.write_byte_reg(REG_PRELOAD + base, 128)          # debounce count (short for the test)
        self.bench.chroma = 'encoder'

        self.log("Checking encoder 0")
        for i in range(self.clocks_per_phase * 2 * 20):
            await encoder0.update(1)
        self.log("Testing count2 value")
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 20

        self.log("Checking encoder 0 the other way")
        for i in range(self.clocks_per_phase * 2 * 12):
            await encoder0.update(-1)
        self.log("Testing count2 value")
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 9

    async def run(self):
        await self.tqv.write_byte_reg(REG_HOST, 0x00)
        await self.bench.load_chroma(chroma_encoder, chroma_encoder_ctrlReg, chroma_encoder_pinmuxReg)
        await self.drive(0, self.encoder())


# =============================================================================
# WS2812 RGB LED driver / Encoder unit test
# =============================================================================
class Ws2812Test(PrismTest):
    ''' WS2812 transmitter on uo_out[1] with the LUT-conditional breakpoint check '''
    name = "ws2812 Chroma"

    async def drive(self, base, irq_mask, slave):
        ''' Drive the ws2812 chroma in the shard whose window is at base '''
        tqv, bench = self.tqv, self.bench
        await tqv.write_byte_reg(REG_COMPARE + base, 51)          # 0.85 us at 60 MHz
        await tqv.write_byte_reg(REG_COMM + base, 26)             # 0.4 us
        await tqv.write_word_reg(REG_PRELOAD + base, 0x00FF5367)  # GRB data
        bench.chroma = 'ws2812'
        await tqv.write_byte_reg(REG_HOST + base, 0x01)           # start
        await self.clocks(6000)

        self.log("Testing if Interrupt was set")
        assert await bench.irq(irq_mask)
        assert slave.grb == 0xFF5367

        self.log("Writing new data using auto-toggle")
        await tqv.write_word_reg(REG_PRELOAD + base, 0x0036FE0C)
        await tqv.write_byte_reg(REG_TOGGLE + base, 0x00)
        self.log("Testing if Interrupt was cleared")
        assert await bench.irq(irq_mask)
        self.log("Testing if host_in[0] toggled")
        assert await tqv.read_byte_reg(REG_HOST + base) == 0

        # LUT-conditional breakpoint (changes.md item 7): the auto-toggle
        # started a second transfer (0x36FE0C, first bit 0).  Break in
        # SEND_T0_LOW (compiler row 4) when its "if" fires, i.e. count2 >=
        # compare (51): the FSM must stop with count2 == 51, the transition's
        # count2_clear / shift held off.
        shard = 0 if base == 0 else 1
        dbg   = REG_DBG_CTRL[shard]
        bp = DBG_BP0_EN | DBG_BP0_SI(4) | DBG_BP0_COND(1)
        await tqv.write_word_reg(dbg, bp)
        await self.clocks(400)

        self.log(f"Testing LUT-conditional breakpoint (shard {shard})")
        st = await bench.dbg_status(shard)
        assert (st & 0x1f) == 4, f"status {st:#x}"
        assert st & DBGS_HALT
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 51
        shc_before = (await tqv.read_word_reg(REG_COUNT2 + base) >> 24) & 0x1f

        # Single step (halt_req held so the FSM stays halted afterwards):
        # the transition and its outputs happen now
        self.log("Stepping out of the conditional breakpoint")
        await tqv.write_word_reg(dbg, bp | DBG_HALT_REQ)
        await tqv.write_word_reg(dbg, bp | DBG_HALT_REQ | DBG_STEP)
        st = await bench.dbg_status(shard)
        assert (st & 0x1f) == 6, f"status {st:#x}"                  # CHECK_SHIFT_COUNT
        assert st & DBGS_HALT
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 0     # count2_clear acted
        shc_after = (await tqv.read_word_reg(REG_COUNT2 + base) >> 24) & 0x1f
        assert shc_after == ((shc_before + 1) & 0x1f), f"{shc_before} -> {shc_after}"  # shift acted

        # Release: breakpoint off, halt_req dropped
        await tqv.write_word_reg(dbg, DBG_HALT_REQ)
        await tqv.write_word_reg(dbg, 0)
        await self.clocks(6000)
        assert not (await bench.dbg_status(shard) & DBGS_HALT)
        assert await bench.irq(irq_mask)

    async def run(self):
        await self.tqv.write_byte_reg(REG_HOST, 0x00)
        await self.bench.load_chroma(chroma_ws2812, chroma_ws2812_ctrlReg, chroma_ws2812_pinmuxReg)
        slave = self.start(Ws2812Slave(self.dut))
        await self.drive(0, IRQ0_MASK, slave)


# =============================================================================
# Gpio24 24-bit GPIO Expander unit test.
# =============================================================================
class Gpio24Test(PrismTest):
    ''' 24-bit GPIO expander: 74165 in on ui_in[0], 74595 out on uo_out[5],
        with a breakpoint, a single step and a resume on the way '''
    name = "gpio24 Chroma"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        await bench.load_chroma(chroma_gpio24, chroma_gpio24_ctrlReg, chroma_gpio24_pinmuxReg)
        await tqv.write_word_reg(REG_PRELOAD, 0x00F05077)          # 24-bit output data
        shift_in  = self.start(Shift74165(self.dut, 0x00BEEF))
        shift_out = self.start(Shift74595(self.dut))
        self.dut.ui_in[0].value = 0
        bench.chroma = 'gpio24'

        await tqv.write_word_reg(REG_DBG_CTRL[0], DBG_BP0_EN | DBG_BP0_SI(3))   # breakpoint in state 3
        self.log("Starting GPIO24 shift operation")
        await tqv.write_word_reg(REG_HOST, 3)
        await tqv.write_word_reg(REG_HOST, 2)
        await self.clocks(40)

        self.log("Testing if PRISM halted at breakpoint")
        st = await bench.dbg_status(0)
        assert (st & 0x1f) == 3
        assert st & DBGS_HALT

        self.log("Single stepping PRISM")
        await tqv.write_word_reg(REG_DBG_CTRL[0], DBG_BP0_EN | DBG_BP0_SI(3) | DBG_STEP)
        self.log("Testing if PRISM stepped")
        assert (await bench.dbg_status(0) & 0x1f) == 4              # STATE_DELAY2 (compiler index 4)

        await tqv.write_byte_reg(REG_INT_CLR0, 0xC0)                # clear the halt interrupt
        await tqv.write_word_reg(REG_DBG_CTRL[0], DBG_HALT_REQ)     # resume
        await tqv.write_word_reg(REG_DBG_CTRL[0], 0)
        await self.clocks(200)

        self.log("Testing input read value")
        assert await tqv.read_word_reg(REG_COUNT1) == 0x0000BEEF
        self.log("Testing output store value")
        assert shift_out.value == 0x00F05077


# =============================================================================
# SPI Slave device unit test
# =============================================================================
class SpiSlaveTest(PrismTest):
    ''' SPI slave: received bytes to comm and the RX FIFO with a CRC8, TX
        bytes staged in preload, one interrupt per byte '''
    name = "spislave Chroma"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        master = self.start(SpiMaster(self.dut))                    # CS high, SCLK / MOSI low
        await bench.load_chroma(chroma_spislave, chroma_spislave_ctrlReg, chroma_spislave_pinmuxReg)

        spi_data = [0xF5, 0x27]                                     # master sends
        tx_bytes = [0x67, 0xF3]                                     # slave answers
        bench.chroma = 'spislave'
        # TX bytes are staged in preload[7:0]; the chroma loads comm from it
        # at the first SCLK of each byte
        await tqv.write_word_reg(REG_PRELOAD, tx_bytes[0])
        await tqv.write_word_reg(REG_CRC_POLY, 0x07)               # CRC8 over the received bits
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x1 == 1

        # The master pauses after every byte until the host has read comm,
        # cleared the interrupt and staged the next byte
        master.transfer(spi_data)
        for n, rx in enumerate(spi_data):
            await master.wait_byte()
            await self.clocks(50)
            self.log(f"Testing received byte {n}")
            assert await tqv.read_byte_reg(REG_COMM) == rx
            assert await bench.irq()
            await tqv.write_byte_reg(REG_INT_CLR0, 0xC0)
            if n + 1 < len(tx_bytes):
                await tqv.write_word_reg(REG_PRELOAD, tx_bytes[n + 1])
            master.release()
        await master.wait_done()
        assert master.rx == tx_bytes

        self.log("Testing if Interrupt is clear after service")
        assert not await bench.irq()

        self.log("Testing RX FIFO and CRC8")
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert (st >> 8) & 0x3FFF == len(spi_data), f"{st:#x}"
        for rx in spi_data:
            assert await tqv.read_byte_reg(REG_FIFO) == rx
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x1 == 1
        assert await tqv.read_word_reg(REG_CRC) == crc_bytes_msb_first(spi_data)


# =============================================================================
# Full duplex 8N1 UART unit test
# =============================================================================
class UartTxTest(PrismTest):
    ''' 8N1 transmitter on uo_out[1] fed from the TX FIFO, CRC8 trailer on request '''
    name = "uart_tx Chroma"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await bench.load_chroma(chroma_uart_tx, chroma_uart_tx_ctrlReg, chroma_uart_tx_pinmuxReg)
        await tqv.write_word_reg(REG_PRELOAD, 62)                  # bit period 64 clocks (preload = period - 2)
        await tqv.write_word_reg(REG_CRC_POLY, 0x07)
        rx = self.start(UartRx(self.dut, period=64))
        bench.chroma = 'uart_tx'

        data = [0x55, 0xA3, 0x0F]
        for b in data:
            await tqv.write_byte_reg(REG_FIFO, b)
        await self.clocks(3 * 10 * 64 + 400)
        assert rx.bytes == data, rx.bytes
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x1 == 1
        assert await tqv.read_word_reg(REG_CRC) == crc_bytes_lsb_first(data)

        self.log("Requesting CRC trailer")
        await tqv.write_word_reg(REG_HOST, 1)
        await self.clocks(10 * 64 + 400)
        assert rx.bytes == data + [crc_bytes_lsb_first(data)], rx.bytes
        assert await bench.irq()
        assert await bench.curr_state() == 9                       # WAIT_ACK

        self.log("Acknowledging: the FSM clears the CRC and idles")
        await tqv.write_word_reg(REG_HOST, 0)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await self.clocks(20)
        assert await bench.curr_state() == 0
        assert await tqv.read_word_reg(REG_CRC) == 0
        assert not await bench.irq()


# =============================================================================
# Edge-clocked sampler unit test
# =============================================================================
class SamplerTest(PrismTest):
    ''' CFG3[27:16]: on the selected edge of one PRISM input the hardware
        shifts, counts, captures the in_prev flops or reloads count1 with no
        state transition.  An idle chroma (fifo_loop) leaves the datapath to
        the sampler; a clock on ui_in[1] and data on ui_in[3] are driven by
        the test.  Rising, falling and either edge, a 4-clock clock period,
        the pending flag, and its consumption by the uart_tx chroma's shift. '''
    name = "edge-clocked sampler (CFG3[27:16])"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        sh0 = dut.user_project.i_peripherals.i_prism.SH[0]
        CLK, DATA = 1, 3
        dut.ui_in[CLK].value = 0
        dut.ui_in[DATA].value = 0
        await bench.load_chroma(chroma_fifo_loop, chroma_fifo_loop_ctrlReg, chroma_fifo_loop_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0, (1 << 8) | DATA)            # shifter on, MSB first, input = ui_in[3]
        await tqv.write_word_reg(REG_CFG1, DATA)                       # in_prev[0] follows ui_in[3]

        def smp(edge, actions):
            return CFG3_SMP_EN | CFG3_SMP_SRC(CLK) | edge | actions

        async def clock_in(byte, setup=3, high=4, hold=1):
            ''' 8 clock pulses on ui_in[1]; each bit of the byte, MSB first, is on ui_in[3]
                `setup` clocks before the rising edge and `hold` clocks after the falling one '''
            for i in range(8):
                dut.ui_in[DATA].value = (byte >> (7 - i)) & 1
                await self.clocks(setup)
                dut.ui_in[CLK].value = 1
                await self.clocks(high)
                dut.ui_in[CLK].value = 0
                await self.clocks(hold)
            await self.clocks(8)

        async def flags():
            return await tqv.read_word_reg(REG_FLAGS)

        self.log("shift + count on rising edges")
        await tqv.write_word_reg(REG_CFG3, smp(CFG3_SMP_RISE, CFG3_SMP_SHIFT | CFG3_SMP_CNT2))
        await clock_in(0xA5)
        assert await tqv.read_byte_reg(REG_COMM) == 0xA5
        assert await tqv.read_byte_reg(REG_COUNT2) == 8
        f = await flags()
        assert f & (1 << 4) and f & FLAG_SMP_PENDING, f"{f:#x}"        # 8 shifts: shift_term; an edge pending
        await clock_in(0x3C)
        assert await tqv.read_byte_reg(REG_COMM) == 0x3C
        assert await tqv.read_byte_reg(REG_COUNT2) == 16

        self.log("shift on falling edges only")
        await tqv.write_byte_reg(REG_COUNT2, 0)
        await tqv.write_word_reg(REG_CFG3, smp(CFG3_SMP_FALL, CFG3_SMP_SHIFT))
        await clock_in(0x5A)
        assert await tqv.read_byte_reg(REG_COMM) == 0x5A
        assert await tqv.read_byte_reg(REG_COUNT2) == 0

        self.log("count either edge")
        await tqv.write_word_reg(REG_CFG3, smp(CFG3_SMP_ANY, CFG3_SMP_CNT2))
        await clock_in(0xFF)
        assert await tqv.read_byte_reg(REG_COUNT2) == 16
        assert await tqv.read_byte_reg(REG_COMM) == 0x5A                # no shift action

        self.log("a 4-clock clock period")
        await tqv.write_byte_reg(REG_COUNT2, 0)
        await tqv.write_word_reg(REG_CFG3, smp(CFG3_SMP_RISE, CFG3_SMP_SHIFT | CFG3_SMP_CNT2))
        await clock_in(0x96, setup=1, high=2, hold=1)                  # 4 clocks per bit
        assert await tqv.read_byte_reg(REG_COMM) == 0x96
        assert await tqv.read_byte_reg(REG_COUNT2) == 8

        self.log("count1 reload and in_prev capture on the edge")
        await tqv.write_word_reg(REG_PRELOAD, 0x1234)
        await tqv.write_word_reg(REG_COUNT1, 5)
        await tqv.write_word_reg(REG_CFG3, smp(CFG3_SMP_RISE, CFG3_SMP_TIMER | CFG3_SMP_LATCH))
        assert await tqv.read_word_reg(REG_COUNT1) == 5
        dut.ui_in[DATA].value = 1
        await self.clocks(4)
        assert int(sh0.in_prev.value) & 1 == 0                          # not captured yet
        dut.ui_in[CLK].value = 1
        await self.clocks(6)
        dut.ui_in[CLK].value = 0
        await self.clocks(4)
        assert await tqv.read_word_reg(REG_COUNT1) == 0x1234
        assert int(sh0.in_prev.value) & 1 == 1                          # in_prev[0] = ui_in[3] at the edge
        dut.ui_in[DATA].value = 0
        await self.clocks(6)
        assert int(sh0.in_prev.value) & 1 == 1                          # holds until the next edge
        assert await tqv.read_byte_reg(REG_COMM) == 0x96                # no shift action
        assert (await flags()) & FLAG_SMP_PENDING
        await tqv.write_word_reg(REG_CFG3, 0)                           # off: pending clears
        await self.clocks(3)
        assert not (await flags()) & FLAG_SMP_PENDING

        self.log("the timer action with a phase preset: count1 <= PRELOAD >> k on the edge")
        await tqv.write_word_reg(REG_COUNT1, 5)
        await tqv.write_word_reg(REG_CFG3, smp(CFG3_SMP_RISE, CFG3_SMP_TIMER) | CFG3_SMP_PRESET(2))
        dut.ui_in[CLK].value = 1
        await self.clocks(6)
        dut.ui_in[CLK].value = 0
        await self.clocks(4)
        assert await tqv.read_word_reg(REG_COUNT1) == 0x1234 >> 2, "preset = PRELOAD >> 2"
        await tqv.write_word_reg(REG_CFG3, 0)

        self.log("the pending flag is consumed by an FSM shift (uart_tx)")
        await bench.disable()
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await bench.load_chroma(chroma_uart_tx, chroma_uart_tx_ctrlReg, chroma_uart_tx_pinmuxReg)
        await tqv.write_word_reg(REG_PRELOAD, 14)                       # 16-clock bits
        await tqv.write_word_reg(REG_CFG3, smp(CFG3_SMP_RISE, 0))       # edge detector only
        dut.ui_in[CLK].value = 1
        await self.clocks(4)
        assert (await flags()) & FLAG_SMP_PENDING
        await tqv.write_byte_reg(REG_FIFO, 0x0F)                        # the FSM shifts while it sends
        await self.clocks(10 * 16 + 60)
        assert not (await flags()) & FLAG_SMP_PENDING
        dut.ui_in[CLK].value = 0
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await bench.disable()
        dut.ui_in[DATA].value = 0


# =============================================================================
# I2C master Chroma unit test
# =============================================================================
class I2cMasterTest(PrismTest):
    ''' I2C controller through external open-drain buffers: uo_out[1] pulls
        SCL low, uo_out[2] pulls SDA low, the lines come back on ui_in[1:0].
        FIFO B holds the bytes to send (address first), K0 the read address,
        COMPARE the read count, host_in[0] starts, the interrupt ends.  An
        I2cSlave model resolves the bus and answers to one address: write,
        read, write-then-repeated-START-read, and NAKs from an absent slave. '''
    name = "i2c_master Chroma (external open-drain buffers)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        ADDR, HALF = 0x3C, 24
        await tqv.write_byte_reg(REG_HOST, 0x00)
        slave = self.start(I2cSlave(dut, ADDR, scl_in=0, sda_in=2, scl_out=2, sda_out=1))   # SDA = line A (uo1 / ui2), SCL = line B (uo2 / ui0)
        await bench.load_chroma(chroma_i2c_master, chroma_i2c_master_ctrlReg, chroma_i2c_master_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)      # FIFO B: the host writes
        await tqv.write_word_reg(REG_CFG2, 14)                              # input 16 = flag2 (read phase)
        await tqv.write_word_reg(REG_PRELOAD, HALF - 1)                     # SCL phase = HALF clocks
        await tqv.write_word_reg(REG_CONST, (ADDR << 1) | 1)                # K0 = the read address

        async def transaction(tx, nread, read_data=(), clocks=6000):
            ''' Push `tx` into FIFO B, ask for `nread` bytes, go, wait for the interrupt; the bytes read '''
            slave.events.clear(); slave.rx.clear(); slave.scl_rises.clear()
            slave.read_data = list(read_data)
            for b in tx:
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
            await tqv.write_byte_reg(REG_COMPARE, nread)
            await tqv.write_word_reg(REG_HOST, 1)
            for _ in range(clocks // 50):
                if await bench.irq():
                    break
                await self.clocks(50)
            assert await bench.irq(), "no completion interrupt"
            assert await bench.curr_state() == 24                           # DONE
            await tqv.write_word_reg(REG_HOST, 0)
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await self.clocks(10)
            assert await bench.curr_state() == 0 and not await bench.irq()
            got = []
            for _ in range((await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF):
                got.append(await tqv.read_byte_reg(REG_FIFO))
            return got

        self.log("write 3 bytes")
        got = await transaction([ADDR << 1, 0x10, 0x20, 0x30], 0)
        assert slave.events == [('start',), ('addr', ADDR << 1, True), ('write', 0x10, True),
                                ('write', 0x20, True), ('write', 0x30, True), ('stop',)], slave.events
        assert got == [] and await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 1 == 1
        assert await tqv.read_byte_reg(REG_COUNT2) == 0
        periods = [b - a for a, b in zip(slave.scl_rises, slave.scl_rises[1:])]
        assert all(3 * HALF - 3 <= p <= 3 * HALF + 8 for p in periods[:7]), periods[:8]   # 3 phases per bit

        self.log("read 3 bytes (K0 address, NAK on the last)")
        got = await transaction([], 3, read_data=[0xA5, 0x5A, 0x0F])
        assert slave.events == [('start',), ('addr', (ADDR << 1) | 1, True), ('read', 0xA5, True),
                                ('read', 0x5A, True), ('read', 0x0F, False), ('stop',)], slave.events
        assert got == [0xA5, 0x5A, 0x0F], got
        assert await tqv.read_byte_reg(REG_COUNT2) == 3

        self.log("write a register address, repeated START, read 2 bytes")
        got = await transaction([ADDR << 1, 0x42], 2, read_data=[0x11, 0x22])
        assert slave.events == [('start',), ('addr', ADDR << 1, True), ('write', 0x42, True), ('start',),
                                ('addr', (ADDR << 1) | 1, True), ('read', 0x11, True), ('read', 0x22, False),
                                ('stop',)], slave.events
        assert got == [0x11, 0x22], got

        self.log("no slave at the address: NAK, STOP, the unsent byte stays in FIFO B")
        got = await transaction([(ADDR + 1) << 1, 0x99], 0)
        assert slave.events == [('start',), ('addr', (ADDR + 1) << 1, False), ('stop',)], slave.events
        assert got == []
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        assert (st >> 8) & 0x3FFF == 1, f"{st:#x}"
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)

        self.log("read from an absent slave: NAK, nothing read")
        await tqv.write_word_reg(REG_CONST, ((ADDR + 1) << 1) | 1)
        got = await transaction([], 2, read_data=[0x77])
        assert slave.events == [('start',), ('addr', ((ADDR + 1) << 1) | 1, False), ('stop',)], slave.events
        assert got == [] and await tqv.read_byte_reg(REG_COUNT2) == 0

        await bench.disable()
        for reg, v in ((REG_CONST, 0), (REG_CFG2, 0), (REG_CFG0 + SHARD1, 0), (REG_FIFO_ST, 0), (REG_FIFO_ST + SHARD1, 0)):
            await tqv.write_word_reg(reg, v)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_HOST, 0)
        dut.ui_in[0].value = 0
        dut.ui_in[1].value = 0


# =============================================================================
# I2C slave Chroma unit test
# =============================================================================
class I2cSlaveTest(PrismTest):
    ''' I2C target on the sampler: SCL rising edges shift SDA into comm and
        count, flag2 swaps the sampler to falling edges for reads, the FSM
        acts at byte boundaries (13 states).  An I2cMaster model drives the
        bus: writes into FIFO A, reads from FIFO B (0xFF when empty), a NAK
        for another address, a register write with a repeated-START read,
        the interrupt at STOP / end of read, and a fast clock.  The
        transaction sequence (`exercise`) is shared with the qualified-edge
        chroma's test (I2cSlaveDebTest) and the teeth test
        (I2cSlaveGlitchTeethTest). '''
    name = "i2c_slave Chroma (edge-clocked sampler)"
    ADDR = 0x51

    async def setup_sampler(self):
        ''' The 13-state chroma: the sampler shifts and counts on every SCL edge '''
        tqv, bench = self.tqv, self.bench
        await bench.load_chroma(chroma_i2c_slave, chroma_i2c_slave_ctrlReg, chroma_i2c_slave_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)      # FIFO B: the bytes to be read
        await tqv.write_word_reg(REG_CFG2, (13 << 4) | (14 << 8) | (5 << 12))   # match, flag2, comm[0]
        await tqv.write_word_reg(REG_CONST, (self.ADDR << 24) | 0xFF00)     # K3 = address, K1 = 0xFF, K0 = 0
        await tqv.write_byte_reg(REG_COMPARE, 7)
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_RISE |       # SCL on ui_in[2]
                                 CFG3_SMP_SHIFT | CFG3_SMP_CNT2 | CFG3_SMP_INV)

    async def run(self):
        await self.tqv.write_byte_reg(REG_HOST, 0x00)
        master = self.start(I2cMaster(self.dut, half=16, scl_in=2))
        await self.setup_sampler()
        await self.exercise(master, fast_half=8)

    async def exercise(self, master, fast_half):
        ''' The transactions every I2C slave chroma must get right; `master`
            is already running and the chroma loaded and configured '''
        tqv, bench, dut = self.tqv, self.bench, self.dut
        ADDR = self.ADDR
        await self.clocks(20)

        async def fifo_a():
            got = []
            for _ in range((await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF):
                got.append(await tqv.read_byte_reg(REG_FIFO))
            return got

        async def settle():
            await self.clocks(60)
            assert await bench.curr_state() == 0, await bench.curr_state()

        self.log("write 3 bytes")
        await master.send_start()
        assert await master.write_byte(ADDR << 1)
        for b in (0x10, 0x20, 0x30):
            assert await master.write_byte(b)
        await master.send_stop()
        await settle()
        assert await fifo_a() == [0x10, 0x20, 0x30]
        assert await bench.irq()
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("another address: NAK, nothing taken")
        await master.send_start()
        assert not await master.write_byte((ADDR + 1) << 1)
        assert not await master.write_byte(0x99)
        await master.send_stop()
        await settle()
        assert await fifo_a() == [] and not await bench.irq()

        self.log("read 3 bytes from FIFO B")
        for b in (0xA5, 0x5A, 0x0F):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await master.send_start()
        assert await master.write_byte((ADDR << 1) | 1)
        got = [await master.read_byte(True), await master.read_byte(True), await master.read_byte(False)]
        await master.send_stop()
        await settle()
        assert got == [0xA5, 0x5A, 0x0F], [hex(v) for v in got]
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 1 == 1
        assert await bench.irq()
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("read with FIFO B empty: 0xFF")
        await master.send_start()
        assert await master.write_byte((ADDR << 1) | 1)
        got = [await master.read_byte(True), await master.read_byte(False)]
        await master.send_stop()
        await settle()
        assert got == [0xFF, 0xFF], [hex(v) for v in got]
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("register write, repeated START, read 2")
        for b in (0x11, 0x22):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await master.send_start()
        assert await master.write_byte(ADDR << 1)
        assert await master.write_byte(0x42)
        await master.send_start()                                              # repeated START
        assert await master.write_byte((ADDR << 1) | 1)
        got = [await master.read_byte(True), await master.read_byte(False)]
        await master.send_stop()
        await settle()
        assert got == [0x11, 0x22], [hex(v) for v in got]
        assert await fifo_a() == [0x42]
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("8-byte write then 8-byte read (the board's failing case)")
        wr = [0x01, 0x0E, 0x1B, 0x28, 0x35, 0x42, 0x4F, 0x5C]
        for b in wr:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, (b + 1) & 0xFF)
        await master.send_start()
        assert await master.write_byte(ADDR << 1)
        for b in wr:
            assert await master.write_byte(b)
        await master.send_stop()
        await settle()
        assert await fifo_a() == wr
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await master.send_start()
        assert await master.write_byte((ADDR << 1) | 1)
        got = [await master.read_byte(i < 7) for i in range(8)]
        await master.send_stop()
        await settle()
        assert got == [(b + 1) & 0xFF for b in wr], [hex(v) for v in got]
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log(f"fast clock: {fast_half}-clock half period")
        master.half = fast_half
        for b in (0xC3,):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await master.send_start()
        assert await master.write_byte(ADDR << 1)
        assert await master.write_byte(0x77)
        assert await master.write_byte(0x88)
        await master.send_start()
        assert await master.write_byte((ADDR << 1) | 1)
        got = [await master.read_byte(False)]
        await master.send_stop()
        await settle()
        assert got == [0xC3] and await fifo_a() == [0x77, 0x88], [hex(v) for v in got]
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        if master.glitch:
            self.log(f"bounces injected: {master.bounces['scl']} on SCL, {master.bounces['sda']} on SDA")

        await bench.disable()
        for reg, v in ((REG_CFG3, 0), (REG_CONST, 0), (REG_CFG2, 0), (REG_CFG0 + SHARD1, 0), (REG_FIFO_ST, 0), (REG_FIFO_ST + SHARD1, 0), (REG_PRELOAD, 0)):
            await tqv.write_word_reg(reg, v)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        dut.ui_in[0].value = 0
        dut.ui_in[1].value = 0
        dut.ui_in[2].value = 0


class I2cSlaveDebTest(I2cSlaveTest):
    ''' The qualified-edge I2C slave (chroma_i2c_slave_deb, 27 states) on a
        bus whose lines bounce the way the test board's read-back does
        (I2cMaster glitch=12, seed 20261227: after every SCL and SDA
        transition the chip sees the old level again for 1..12 clocks,
        starting 1..3 clocks after the edge, i.e. a bounce of up to 200 ns
        ending up to 250 ns after the edge).  COMPARE = 20 (333 ns) is the
        qualifying time, longer than any bounce; the SCL half period is 48
        clocks (800 ns, a 625 kHz bus) and 36 in the fast section, both
        longer than COMPARE plus the FSM's 3 clocks of latency.  The same
        transactions as I2cSlaveTest must come out right: with the 13-state
        chroma under the same bounce they do not (I2cSlaveGlitchTeethTest). '''
    name = "i2c_slave_deb Chroma (qualified SCL edges, bouncing lines)"
    QUALIFY = 20

    async def setup_deb(self):
        ''' The 27-state chroma: the sampler only reports edges (slot 4 =
            pending), COMPARE is the qualifying time, PRELOAD the 7 address bits '''
        tqv, bench = self.tqv, self.bench
        await bench.load_chroma(chroma_i2c_slave_deb, chroma_i2c_slave_deb_ctrlReg, chroma_i2c_slave_deb_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)      # FIFO B: the bytes to be read
        await tqv.write_word_reg(REG_CFG2, (13 << 4) | (14 << 8) | (5 << 12) | (15 << 16))   # match, flag2, comm[0], edge pending on input 28
        await tqv.write_word_reg(REG_CONST, (self.ADDR << 24) | 0xFF00)     # K3 = address, K1 = 0xFF, K0 = 0
        await tqv.write_byte_reg(REG_COMPARE, self.QUALIFY)                # the qualifying time in clocks
        await tqv.write_word_reg(REG_PRELOAD, 7)                            # count1: the address bits per START
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_RISE | CFG3_SMP_INV)   # edges only: no shift, no count

    async def run(self):
        await self.tqv.write_byte_reg(REG_HOST, 0x00)
        master = self.start(I2cMaster(self.dut, half=48, scl_in=2, glitch=12))
        await self.setup_deb()
        await self.exercise(master, fast_half=36)


class I2cSlaveDeb400Test(I2cSlaveDebTest):
    ''' The 27-state chroma against the RP2350 master's 400 kHz clock as the
        Saleae measured it on 2026-12-27 (SCL high 1.13 us = 68 clocks, low
        1.63 us = 98, SDA hold 300 ns = 18) seen through the test board's
        read-back lag (about 170 ns = 10 clocks), clean lines.  On the board
        the 12-clock qualifying time NAKs the first data byte of every write
        at this speed while 8 clocks passes everything; this test is the
        simulation of that board run. '''
    name = "i2c_slave_deb Chroma at the RP2350's 400 kHz timing, 12-clock qualification"
    QUALIFY = 12
    LAG, LAG_RISE, GLITCH = 10, 10, 0        # I2C400_LAG / _LAG_RISE / _GLITCH / _QUAL in the environment override these

    async def run(self):
        import os
        self.QUALIFY = int(os.environ.get("I2C400_QUAL", self.QUALIFY))
        lag = int(os.environ.get("I2C400_LAG", self.LAG)); lag_rise = int(os.environ.get("I2C400_LAG_RISE", self.LAG_RISE))
        glitch = int(os.environ.get("I2C400_GLITCH", self.GLITCH))
        half = int(os.environ.get("I2C400_HALF", 68)); low = int(os.environ.get("I2C400_LOW", 98))
        self.log(f"400 kHz timing: SCL high {half} low {low} clocks, qualify {self.QUALIFY}, lag fall {lag} rise {lag_rise}, glitch {glitch}")
        await self.tqv.write_byte_reg(REG_HOST, 0x00)
        master = self.start(I2cMaster(self.dut, half=half, low=low, hold=18, lag=lag, lag_rise=lag_rise, glitch=glitch, scl_in=2))
        await self.setup_deb()
        await self.exercise(master, fast_half=half)


class I2cSlaveDeb400Q8Test(I2cSlaveDeb400Test):
    ''' The same with the 8-clock qualifying time the board passes with '''
    name = "i2c_slave_deb Chroma at the RP2350's 400 kHz timing, 8-clock qualification"
    QUALIFY = 8


class I2cSlaveGlitchTeethTest(I2cSlaveTest):
    ''' The teeth of I2cSlaveDebTest: the 13-state chroma (every sampler
        edge shifts a bit) on the same bouncing bus, same seed, same clock.
        It is expected to FAIL (registered with expect_fail in test.py): on
        2026-12-27 it failed in the first transaction, the 3-byte write
        arriving with extra bits, which is what the test board showed. '''
    name = "i2c_slave Chroma on bouncing lines (expected to fail)"

    async def run(self):
        await self.tqv.write_byte_reg(REG_HOST, 0x00)
        master = self.start(I2cMaster(self.dut, half=48, scl_in=2, glitch=12))
        await self.setup_sampler()
        await self.exercise(master, fast_half=36)


# =============================================================================
# PIO-style multi-bit shift unit test
# =============================================================================
class PioTest(PrismTest):
    ''' CFG0[2]: comm shifts {OUT_K_SEL1, OUT_K_SEL0} + 1 bits per shift from
        pins shift_in_sel.. and COMM_PINS routes any comm bit to a uo_out pin
        with pinmux code 6.  The pio chroma, armed on a rising (host_in[0] =
        0) or falling edge of ui_in[0]: as a 4-channel logic analyser
        (sampler-clocked, two samples per byte into FIFO A until it is full,
        MSB and LSB first) and as a 2-lane waveform generator (FIFO B bytes
        as four bit pairs per count1 period on uo_out[2:1] until empty). '''
    name = "pio Chroma (multi-bit comm shift, edge trigger)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        LA, WG, RISE, FALL = 0, 2, 0, 1
        for k in range(5):
            dut.ui_in[k].value = 0
        await tqv.write_byte_reg(REG_HOST, LA | RISE)
        await bench.load_chroma(chroma_pio, chroma_pio_ctrlReg, chroma_pio_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B: the waveform bytes
        await tqv.write_word_reg(REG_FIFO_ST, 0)                              # both FIFOs empty to start
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(4) | CFG3_SMP_RISE | CFG3_SMP_SHIFT | CFG3_SMP_CNT2)
        await tqv.write_byte_reg(REG_COMPARE, 2)
        await tqv.write_word_reg(REG_COMM_PINS, COMM_PINS((1, 7), (2, 6)))
        assert await tqv.read_word_reg(REG_COMM_PINS) == COMM_PINS((1, 7), (2, 6))

        async def sample(nibbles):
            ''' One sample-clock pulse on ui_in[4] per nibble on ui_in[3:0] '''
            for n in nibbles:
                for k in range(4):
                    dut.ui_in[k].value = (n >> k) & 1
                await self.clocks(3)
                dut.ui_in[4].value = 1
                await self.clocks(3)
                dut.ui_in[4].value = 0
                await self.clocks(2)
            await self.clocks(12)

        async def trigger(level):
            dut.ui_in[0].value = level
            await self.clocks(8)

        async def fifo_a():
            got = []
            for _ in range((await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF):
                got.append(await tqv.read_byte_reg(REG_FIFO))
            return got

        self.log(f"logic analyser: nothing before the rising trigger, then {2 * FIFO_DEPTH_A} samples fill FIFO A")
        await self.clocks(10)
        await sample([0x2, 0x4, 0x6])                                         # channel 0 low: no trigger
        assert await bench.curr_state() == 0 and await fifo_a() == []
        await trigger(1)                                                      # rising edge on ui_in[0]
        assert await bench.curr_state() == 2                                  # LA_WAIT
        nibbles = [(i * 7 + 3) & 0xF for i in range(2 * FIFO_DEPTH_A)]
        await sample(nibbles)
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert await bench.irq() and await bench.curr_state() == 0, (await bench.curr_state(), hex(st), await bench.irq())   # full: interrupt, re-armed
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert await fifo_a() == [(nibbles[2 * i] << 4) | nibbles[2 * i + 1] for i in range(FIFO_DEPTH_A)]

        self.log("logic analyser, LSB first, falling trigger")
        await tqv.write_word_reg(REG_CFG0, chroma_pio_ctrlReg | CFG_SHIFT_DIR_LSB)
        await tqv.write_byte_reg(REG_HOST, LA | FALL)
        await trigger(1)
        await sample([0x3, 0xD])                                              # channel 0 high: no trigger
        assert await bench.curr_state() == 0
        await trigger(0)                                                      # falling edge
        assert await bench.curr_state() == 2
        await sample([0x3, 0xC, 0x7, 0x8])
        assert await fifo_a() == [0xC3, 0x87]
        await bench.disable()                                                 # re-arm (not full)
        await tqv.write_word_reg(REG_CFG0, chroma_pio_ctrlReg)
        await bench.enable()

        self.log("waveform generator: falling trigger plays 4 bytes as 16 bit pairs, then interrupts")
        PERIOD = 8
        await tqv.write_word_reg(REG_PRELOAD, PERIOD - 1)
        await tqv.write_byte_reg(REG_HOST, WG | FALL)
        data = [0x1B, 0x6C, 0xE4, 0x93]                                       # consecutive pairs all differ
        pairs = [(b >> (6 - 2 * i)) & 3 for b in data for i in range(4)]
        runs = []                                                             # (lane value, clocks)
        async def watch():
            while True:
                await FallingEdge(dut.clk)
                uo = int(dut.uo_out.value)
                v = ((uo >> 1) & 1) << 1 | ((uo >> 2) & 1)                    # lane 1 = bit 7, lane 0 = bit 6
                if runs and runs[-1][0] == v:
                    runs[-1][1] += 1
                else:
                    runs.append([v, 1])
        await trigger(1)
        w = cocotb.start_soon(watch())
        for b in data:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await self.clocks(40)
        assert len(runs) == 1 and await bench.curr_state() == 0               # nothing plays before the trigger
        await trigger(0)                                                      # falling edge
        await self.clocks(16 * (PERIOD + 2) + 60)
        w.kill()
        seq = [r[0] for r in runs]
        i = seq.index(pairs[0])
        assert seq[i:i + 16] == pairs, (runs[:24], pairs)
        assert all(PERIOD - 1 <= r[1] <= PERIOD + 3 for r in runs[i + 1:i + 15]), runs[i:i + 16]
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 1 == 1
        assert await bench.irq() and await bench.curr_state() == 0            # played out: interrupt, re-armed
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("waveform generator, rising trigger")
        await tqv.write_byte_reg(REG_HOST, WG | RISE)
        runs.clear()
        w = cocotb.start_soon(watch())
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x6C)
        await trigger(1)                                                      # rising edge
        await self.clocks(4 * (PERIOD + 2) + 40)
        w.kill()
        seq = [r[0] for r in runs]
        i = seq.index(1)
        assert seq[i:i + 4] == [1, 2, 3, 0], runs[:8]
        assert await bench.irq() and await bench.curr_state() == 0
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        await bench.disable()
        for reg, v in ((REG_CFG3, 0), (REG_COMM_PINS, 0), (REG_CFG0 + SHARD1, 0), (REG_FIFO_ST, 0), (REG_FIFO_ST + SHARD1, 0)):
            await tqv.write_word_reg(reg, v)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_HOST, 0)
        for k in range(5):
            dut.ui_in[k].value = 0


# =============================================================================
# SPI master (single / quad) Chroma unit test
# =============================================================================
class SpiMasterTest(PrismTest):
    ''' Mode-0 SPI controller on the multi-bit shift: single lane (full
        duplex, 8 SCLKs per byte) and quad (half duplex, 2 SCLKs per byte),
        host_in[1] choosing the width per byte, FIFO B sent, FIFO A
        received, COMPARE bytes read after the send with the K0 / K3 dummy,
        host_in[0] framing CS.  A QspiSlave model resolves the lanes behind
        the external buffers. '''
    name = "spi_master Chroma (single / quad lanes)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        FRAME, QUAD = 1, 2
        await tqv.write_byte_reg(REG_HOST, 0x00)
        slave = self.start(QspiSlave(dut))
        await bench.load_chroma(chroma_spi_master, chroma_spi_master_ctrlReg, chroma_spi_master_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B: the bytes to send
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_word_reg(REG_CONST, 0xA5000000 | 0xFF)                # K3 = quad dummy, K0 = 0xFF
        HALF = 4
        await tqv.write_word_reg(REG_PRELOAD, HALF - 1)

        async def single_mode():
            await tqv.write_word_reg(REG_CFG0, (chroma_spi_master_ctrlReg & ~3) | 2)   # MISO = IO1 on ui_in[2]
            await tqv.write_word_reg(REG_COMM_PINS, COMM_PINS((4, 7)))                  # IO0 = comm[7]
            slave.quad = False

        async def quad_mode():
            await tqv.write_word_reg(REG_CFG0, (chroma_spi_master_ctrlReg & ~3) | 1)   # IO0..3 on ui_in[4:1]
            await tqv.write_word_reg(REG_COMM_PINS, COMM_PINS((4, 4), (5, 5), (6, 6), (7, 7)))
            slave.quad = True

        async def fifo_a():
            got = []
            for _ in range((await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF):
                got.append(await tqv.read_byte_reg(REG_FIFO))
            return got

        async def frame(tx, nread, width, clocks):
            ''' One CS frame: push `tx`, ask for `nread` more bytes, run, end; the bytes received '''
            slave.rx.clear(); slave.events.clear()
            for b in tx:
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
            await tqv.write_byte_reg(REG_COMPARE, nread)
            await tqv.write_byte_reg(REG_HOST, FRAME | width)
            await self.clocks(clocks)
            parked = await bench.curr_state()
            assert parked in (2, 4, 16), parked                              # parked: NEXT_A / NEXT2 / NEXT3
            await tqv.write_byte_reg(REG_HOST, width)                         # end the frame
            await self.clocks(HALF * 2 + 20)
            assert await bench.irq() and await bench.curr_state() == 0
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            assert slave.events == ['cs_low', 'cs_high'], slave.events
            return await fifo_a()

        self.log("single lane, full duplex: 4 bytes out, 4 back")
        await single_mode()
        slave.tx = [0xEF, 0x40, 0x18, 0xC2]
        got = await frame([0x9F, 0x00, 0x00, 0x00], 0, 0, 4 * 8 * 2 * HALF + 200)
        assert slave.rx == [0x9F, 0x00, 0x00, 0x00], [hex(v) for v in slave.rx]
        assert got == [0xEF, 0x40, 0x18, 0xC2], [hex(v) for v in got]
        assert slave.sclks == 32, slave.sclks

        self.log("single lane: a command byte, then 3 bytes read with the 0xFF dummy")
        slave.tx = [0x00, 0x11, 0x22, 0x33]
        got = await frame([0x05], 3, 0, 4 * 8 * 2 * HALF + 200)
        assert slave.rx == [0x05, 0xFF, 0xFF, 0xFF], [hex(v) for v in slave.rx]
        assert got == [0x00, 0x11, 0x22, 0x33], [hex(v) for v in got]
        assert await tqv.read_byte_reg(REG_COUNT2) == 3

        self.log("quad: 2 bytes out on four lanes (nothing kept), 3 bytes read")
        await quad_mode()
        slave.tx = [0x5A, 0xC3, 0x0F]
        got = await frame([0xA5, 0x3C], 3, QUAD, 5 * 2 * 2 * HALF + 200)
        assert slave.rx == [0xA5, 0x3C], [hex(v) for v in slave.rx]
        assert got == [0x5A, 0xC3, 0x0F], [hex(v) for v in got]
        assert slave.sclks == 10, slave.sclks                                  # 2 SCLKs per byte

        self.log("mixed frame: single-lane command, then quad data")
        await single_mode()
        slave.rx.clear(); slave.events.clear()
        slave.tx = [0xFF] * 8
        for b in (0x6B,):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_HOST, FRAME)                              # single width
        await self.clocks(8 * 2 * HALF + 60)
        assert await bench.curr_state() in (2, 4, 16) and slave.rx == [0x6B]
        await quad_mode()                                                      # switch width mid-frame ...
        await tqv.write_byte_reg(REG_HOST, FRAME | QUAD)                       # ... before pushing: a byte
        slave.tx = [0x12, 0x34]                                                # goes out as soon as it lands
        slave.prime()
        for b in (0x00, 0x10):                                                 # a 2-byte "address"
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await tqv.write_byte_reg(REG_COMPARE, 2)                               # the read count after the pushes:
                                                                               # with FIFO B empty it would read at once
        await self.clocks(4 * 2 * 2 * HALF + 100)
        assert await bench.curr_state() in (2, 4, 16)
        await tqv.write_byte_reg(REG_HOST, QUAD)
        await self.clocks(HALF * 2 + 20)
        assert await bench.irq() and await bench.curr_state() == 0
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert slave.rx == [0x6B, 0x00, 0x10], [hex(v) for v in slave.rx]
        assert await fifo_a() == [0xFF, 0x12, 0x34]                            # the command's full-duplex byte, then the read
        assert slave.events == ['cs_low', 'cs_high']

        self.log("quad input page program shape: a 4-byte single-lane header, then 64 bytes on four lanes")
        await single_mode()
        slave.rx.clear(); slave.events.clear(); slave.tx = [0xFF] * 80
        hdr = [0x32, 0xFF, 0x01, 0x00]
        data = [(0xE7 - 3 * i) & 0xFF for i in range(64)]                      # low nibbles with bits 3:2 clear too
        for b in hdr:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_HOST, FRAME)
        await self.clocks(4 * 8 * 2 * HALF + 60)
        assert await bench.curr_state() in (2, 4, 16) and slave.rx == hdr, [hex(x) for x in slave.rx]
        await quad_mode()
        await tqv.write_byte_reg(REG_HOST, FRAME | QUAD)
        for b in data:                                                         # pushed while the FSM sends: the pops keep up
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await self.clocks(64 * 2 * 2 * HALF + 100)
        assert await bench.curr_state() in (2, 4, 16)
        await tqv.write_byte_reg(REG_HOST, QUAD)
        await self.clocks(HALF * 2 + 20)
        assert await bench.irq() and await bench.curr_state() == 0
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert slave.rx == hdr + data, [hex(x) for x in slave.rx[:12]]
        assert await fifo_a() == [0xFF] * 4                                    # the header's full-duplex bytes only

        await bench.disable()
        for reg, v in ((REG_COMM_PINS, 0), (REG_CONST, 0), (REG_CFG0 + SHARD1, 0), (REG_FIFO_ST, 0), (REG_FIFO_ST + SHARD1, 0)):
            await tqv.write_word_reg(reg, v)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_HOST, 0)
        for k in range(1, 5):
            dut.ui_in[k].value = 0


# =============================================================================
# 1-Wire master Chroma unit test
# =============================================================================
class OneWireTest(PrismTest):
    ''' 1-Wire controller: reset and presence (timer 2 restarted on entry
        into RESET_LOW, presence latched into FLAGS[7]), bytes written from
        FIFO B LSB first with 1 / 12-unit low slots, bytes read into FIFO A
        while host_in[1] is set (DQ sampled 2 units into the slot), a device
        that is absent.  A OneWireSlave model plays a DS18B20-like device. '''
    name = "onewire Chroma (1-Wire master)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        U = 8                                                                 # clocks per unit
        ROM = [0x28, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0xC7]
        await tqv.write_byte_reg(REG_HOST, 0x00)
        slave = self.start(OneWireSlave(dut, unit=U))
        slave.responses = {0x33: ROM}
        await bench.load_chroma(chroma_onewire, chroma_onewire_ctrlReg, chroma_onewire_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B: bytes to write
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_word_reg(REG_PRELOAD, U - 1)                          # count1 unit
        await tqv.write_byte_reg(REG_COMPARE, 12)                             # 12 units = a slot
        await tqv.write_word_reg(REG_PRELOAD2, (96 * U - 1) | T2_RELOAD | T2_STATE(1))   # 96-unit reset, restarted in RESET_LOW
        await tqv.write_word_reg(REG_CONST, 0)                                # K0 = 0
        SLOT = 14 * U

        async def fifo_a():
            got = []
            for _ in range((await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF):
                got.append(await tqv.read_byte_reg(REG_FIFO))
            return got

        self.log("reset and presence")
        await tqv.write_byte_reg(REG_HOST, 0x01)                              # session
        await self.clocks(2 * 96 * U + 100)
        assert await bench.irq() and await bench.curr_state() in (4, 5)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert (await tqv.read_word_reg(REG_FLAGS)) & (1 << 7), hex(await tqv.read_word_reg(REG_FLAGS))   # presence
        assert slave.resets == 1

        self.log("write 4 bytes")
        data = [0xCC, 0x4E, 0x12, 0x34]
        for b in data:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await self.clocks(4 * 8 * SLOT + 200)
        assert slave.rx == data, [hex(v) for v in slave.rx]
        assert await bench.curr_state() in (4, 5)

        self.log("READ ROM: a command byte, then 8 bytes read while host_in[1] is set")
        slave.rx.clear()
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x33)
        await tqv.write_byte_reg(REG_HOST, 0x03)                              # read after the write
        for _ in range(200):
            if (await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF >= 8:
                break
            await self.clocks(SLOT)
        await tqv.write_byte_reg(REG_HOST, 0x01)                              # stop reading
        await self.clocks(9 * SLOT)
        got = await fifo_a()
        assert got[:8] == ROM and slave.rx[0] == 0x33, ([hex(v) for v in got], slave.rx)
        assert all(v == 0xFF for v in got[8:] + slave.rx[1:])                 # slots after the ROM: 1s both ways

        self.log("end of session, then a session with no device")
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await self.clocks(20)
        assert await bench.curr_state() == 0
        slave.present = False
        await tqv.write_byte_reg(REG_HOST, 0x01)
        await self.clocks(2 * 96 * U + 100)
        assert await bench.irq() and slave.resets == 2
        assert not (await tqv.read_word_reg(REG_FLAGS)) & (1 << 7)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await tqv.write_byte_reg(REG_HOST, 0x00)

        await bench.disable()
        for reg, v in ((REG_PRELOAD2, 0), (REG_CFG0 + SHARD1, 0), (REG_FIFO_ST, 0), (REG_FIFO_ST + SHARD1, 0), (REG_PRELOAD, 0)):
            await tqv.write_word_reg(reg, v)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        dut.ui_in[0].value = 0


# =============================================================================
# Shard FIFO sharing unit test
# =============================================================================
class FifoLoopTest(PrismTest):
    ''' Unfractured: shard 0 owns both FIFOs.  A (its own) is RX, B (shard 1's)
        is TX; the chroma moves every byte the host pushes into B over to A,
        OUT_FIFO_PUSH_POP picking the FIFO that OUT_FIFO_WR_RD strobes '''
    name = "fifo_loop Chroma (shard 0 owns both FIFOs)"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        await bench.load_chroma(chroma_fifo_loop, chroma_fifo_loop_ctrlReg, chroma_fifo_loop_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B: host writes
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 0x1 == 1
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x1 == 1

        data = [0x5A, 0x01, 0xFE, 0x80, 0x7F, 0x33]
        for b in data:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await self.clocks(100)
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 0x1 == 1      # B drained ...
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert (st >> 8) & 0x3FFF == len(data), f"{st:#x}"                      # ... into A
        for b in data:
            assert await tqv.read_byte_reg(REG_FIFO) == b
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x1 == 1
        assert await tqv.read_byte_reg(REG_COUNT2) == len(data)

        # More than A can hold: the FSM stops on fifo_a_full and resumes as the
        # host drains A; the bytes arrive in order
        self.log("FIFO A full back-pressure")
        for b in range(FIFO_DEPTH_A + 4):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, (0xC0 + b) & 0xFF)
        await self.clocks(200)
        assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST)) == FIFO_DEPTH_A
        assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST + SHARD1)) == 4
        for b in range(FIFO_DEPTH_A + 4):
            await self.clocks(20)
            assert await tqv.read_byte_reg(REG_FIFO) == (0xC0 + b) & 0xFF
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 0x1 == 1
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x1 == 1
        assert await tqv.read_byte_reg(REG_COUNT2) == (len(data) + FIFO_DEPTH_A + 4) & 0xFF
        await bench.disable()


# =============================================================================
# PRISM Edge Detect circuit unit test
# =============================================================================
class Fifo32Test(PrismTest):
    ''' 32-bit FIFO access (CFG3[11], FIFO32 at +0x54) on the fifo_loop chroma:
        shard 0 owns both FIFOs, B (shard 1's window) is TX and A is RX, and
        the chroma moves every byte from B to A.  A word written to B's
        FIFO32 is pushed a byte at a time, low byte first; A's pop machine
        assembles four bytes into its word register, flags it (FIFO_STATUS[4]
        and the shard 0 interrupt) and a read of A's FIFO32 takes it.  Byte
        reads of A's FIFO while the word register holds bytes come from its
        low byte and the machine refills behind them, so mixing never
        reorders; short messages leave their stragglers in the FIFO where
        byte reads find them.  The push machine stalls on a full FIFO
        (FIFO_STATUS[5] busy) and resumes as the host drains.  Repeated with
        A as the SRAM FIFO where the tile has one. '''
    name = "32-bit FIFO access (FIFO32 word push / pop)"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        WORD_FULL, BUSY = FIFO_ST_WORD_FULL, FIFO_ST_PUSH_BUSY

        async def st(base=0):
            return await tqv.read_word_reg(REG_FIFO_ST + base)

        async def count(base=0):
            return ((await st(base)) >> 8) & 0x3FFF

        async def wait_word(tries=60):
            for _ in range(tries):
                if (await st()) & WORD_FULL:
                    return
                await self.clocks(10)
            raise AssertionError("no complete word in A's word register")

        async def wait_idle(tries=60):
            for _ in range(tries):
                if not (await st(SHARD1)) & BUSY:
                    return True
                await self.clocks(10)
            return False

        async def push_word(w):
            assert await wait_idle(), "push machine stuck busy"
            await tqv.write_word_reg(REG_FIFO32 + SHARD1, w)

        async def settle(base=0):
            s0 = await st(base)
            assert not (s0 & WORD_FULL) and FIFO_ST_WORD_BYTES(s0) == 0 and s0 & 0x1, f"{s0:#x}"

        await bench.load_chroma(chroma_fifo_loop, chroma_fifo_loop_ctrlReg, chroma_fifo_loop_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # B: host pushes
        await tqv.write_word_reg(REG_CFG3, CFG3_FIFO32)                        # A: word pops
        await tqv.write_word_reg(REG_CFG3 + SHARD1, CFG3_FIFO32)               # B: word pushes
        await settle(); await settle(SHARD1)
        assert not await bench.irq()

        self.log("one word through: pushed low byte first, assembled low byte first")
        await push_word(0x44332211)
        await wait_word()
        s0 = await st()
        assert (s0 >> 8) & 0x3FFF == 0 and s0 & 0x1, f"{s0:#x}"              # A itself drained into the word register
        assert await bench.irq(), "no interrupt for the complete word"
        assert await tqv.read_word_reg(REG_FIFO32) == 0x44332211
        await settle()
        assert not await bench.irq(), "interrupt should clear with the word read"
        assert await tqv.read_byte_reg(REG_COUNT2) == 4                        # the chroma moved 4 bytes

        self.log("a run of words keeps its order")
        words = [0x01020304, 0xDEADBEEF, 0x00000000, 0xFFFFFFFF, 0x80000001, 0x7F00FF01]
        for w in words:
            await push_word(w)
        for w in words:
            await wait_word()
            got = await tqv.read_word_reg(REG_FIFO32)
            assert got == w, f"{got:#x} expected {w:#x}"
        await settle(); await settle(SHARD1)

        self.log("stragglers: the machine waits for four, byte reads take the rest")
        await push_word(0xA4A3A2A1)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0xB1)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0xB2)
        await wait_word()
        assert await tqv.read_word_reg(REG_FIFO32) == 0xA4A3A2A1
        await self.clocks(60)
        s0 = await st()
        assert FIFO_ST_WORD_BYTES(s0) == 0 and (s0 >> 8) & 0x3FFF == 2, f"{s0:#x}"
        assert not await bench.irq()
        assert await tqv.read_byte_reg(REG_FIFO) == 0xB1
        assert await tqv.read_byte_reg(REG_FIFO) == 0xB2
        await settle()

        self.log("a byte read of a complete word: low byte out, the FIFO's next byte refills the top")
        await push_word(0x14131211)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x15)
        await wait_word()
        await self.clocks(40)
        assert await count() == 1                                              # 0x15 waits in A
        assert await tqv.read_byte_reg(REG_FIFO) == 0x11
        await wait_word()                                                      # topped up with 0x15
        assert await count() == 0
        assert await tqv.read_word_reg(REG_FIFO32) == 0x15141312
        await settle()

        self.log("byte reads with nothing behind them leave a partial word; later bytes complete it")
        await push_word(0x24232221)
        await wait_word()
        assert await tqv.read_byte_reg(REG_FIFO) == 0x21
        await self.clocks(30)
        s0 = await st()
        assert FIFO_ST_WORD_BYTES(s0) == 3 and not (s0 & WORD_FULL), f"{s0:#x}"
        assert not await bench.irq()
        assert await tqv.read_byte_reg(REG_FIFO) == 0x22
        s0 = await st()
        assert FIFO_ST_WORD_BYTES(s0) == 2, f"{s0:#x}"
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x25)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x26)
        await wait_word()
        assert await bench.irq()
        assert await tqv.read_word_reg(REG_FIFO32) == 0x26252423
        await settle()

        self.log("back-pressure: words until the push machine stalls, then drained in order")
        sent = []
        for i in range(40):
            if not await wait_idle(tries=8):
                break                                                          # stalled on a full B: stop writing
            w = ((i + 1) * 0x11111111) & 0xFFFFFFFF
            await tqv.write_word_reg(REG_FIFO32 + SHARD1, w)
            sent.append(w)
        await self.clocks(100)
        sA, sB = await st(), await st(SHARD1)
        assert sA & WORD_FULL and sA & 0x2, f"A {sA:#x}"                     # word register and A full
        assert sB & 0x2 and sB & BUSY, f"B {sB:#x}"                            # B full, a word stuck in the machine
        assert len(sent) >= 4, len(sent)
        for w in sent:
            await wait_word()
            got = await tqv.read_word_reg(REG_FIFO32)
            assert got == w, f"{got:#x} expected {w:#x}"
        await self.clocks(60)
        await settle(); await settle(SHARD1)
        assert not (await st(SHARD1)) & BUSY

        self.log("mode off: the word register still drains first, then the FIFO")
        await push_word(0x34333231)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x35)
        await wait_word()
        await tqv.write_word_reg(REG_CFG3, 0)                                  # A: byte mode again
        await self.clocks(20)
        assert not await bench.irq()                                           # no word interrupt without the mode
        for b in (0x31, 0x32, 0x33, 0x34, 0x35):
            assert await tqv.read_byte_reg(REG_FIFO) == b
        await settle()
        await tqv.write_word_reg(REG_CFG3, CFG3_FIFO32)

        if os.environ.get("PRISM_SRAM_FIFO", "2") != "0":
            self.log("A as the SRAM FIFO: the machine rides out the SRAM's refetch gaps")
            await tqv.write_word_reg(REG_CFG0, chroma_fifo_loop_ctrlReg | CFG_FIFO_SRAM)
            await tqv.write_word_reg(REG_FIFO_ST, 0)                           # flush
            await settle()
            words = [0x11223344, 0x55667788, 0x99AABBCC, 0xDDEEFF00, 0x0F1E2D3C]
            for w in words:
                await push_word(w)
            await tqv.write_byte_reg(REG_FIFO + SHARD1, 0xE1)
            for w in words:
                await wait_word()
                got = await tqv.read_word_reg(REG_FIFO32)
                assert got == w, f"{got:#x} expected {w:#x}"
            await self.clocks(60)
            assert await count() == 1
            assert await tqv.read_byte_reg(REG_FIFO) == 0xE1
            await settle()
            await tqv.write_word_reg(REG_CFG0, chroma_fifo_loop_ctrlReg)

        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG3 + SHARD1, 0)
        await bench.disable()


class SramFifoTest(PrismTest):
    ''' The SRAM FIFOs as a shard's storage (CFG0[31]; one 512x32 macro per
        shard, 2 KB each).  Register-level
        first: host pushes and pops through the shard window in TX / RX
        mode with the PRISM disabled; then the fifo_loop chroma moves bytes
        SRAM -> flop FIFO and flop FIFO -> SRAM, crossing many word
        boundaries, with the host draining. '''
    name = "SRAM FIFO"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        await bench.disable()

        # Shard 1's FIFO as the SRAM, TX mode: host pushes, count grows past 16
        self.log("host pushes into the SRAM FIFO (shard 1, TX mode)")
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)                     # flush
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 0x3 == 0x1     # empty
        for b in range(40):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, (b * 7) & 0xFF)
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        assert (st >> 8) & 0x3FFF == 40, f"{st:#x}"
        assert st & 0x3 == 0                                                   # neither empty nor full
        assert await tqv.read_byte_reg(REG_FIFO + SHARD1) == 0                # TX: read shows the head, no pop
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1) >> 8) & 0x3FFF == 40
        # the flop FIFO of shard 1 stayed empty; shard 0's too
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 0x3FFF03 == 0x000001
        assert await tqv.read_word_reg(REG_FIFO_ST) & 0x3FFF03 == 0x000001
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1) >> 8) & 0x3FFF == 40  # contents kept
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)                     # flush
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 0x3FFF01 == 0x000001

        # Almost-empty / almost-full levels are in 64-byte units
        self.log("levels")
        await tqv.write_word_reg(REG_CFG1 + SHARD1, (1 << 16) | (1 << 20))    # ae: <= 64, af: >= 8192 - 64
        for b in range(70):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        assert (st >> 8) & 0x3FFF == 70 and (st & 0xC) == 0, f"{st:#x}"       # neither almost flag
        await tqv.write_word_reg(REG_CFG1 + SHARD1, (2 << 16) | (1 << 20))    # ae: <= 128
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 0x4) == 0x4
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)

        # Both SRAM FIFOs at once, one per shard: independent contents, counts
        # and flushes (the host pushes into each in TX mode)
        self.log("both SRAM FIFOs, one per shard")
        await tqv.write_word_reg(REG_CFG0, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        for b in range(30):
            await tqv.write_byte_reg(REG_FIFO, 0x40 + b)
        for b in range(50):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x80 + b)
        assert (await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF == 30
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1) >> 8) & 0x3FFF == 50
        assert await tqv.read_byte_reg(REG_FIFO) == 0x40
        assert await tqv.read_byte_reg(REG_FIFO + SHARD1) == 0x80
        await tqv.write_word_reg(REG_FIFO_ST, 0)                              # flush shard 0's only
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1) >> 8) & 0x3FFF == 50
        assert await tqv.read_byte_reg(REG_FIFO + SHARD1) == 0x80
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG0, 0)

        # SRAM (B, TX) -> flop FIFO (A, RX) through the fifo_loop chroma: the
        # host queues more than 16 bytes, the FSM drains B as the host reads A
        self.log("fifo_loop: SRAM FIFO B -> flop FIFO A")
        await bench.load_chroma(chroma_fifo_loop, chroma_fifo_loop_ctrlReg, chroma_fifo_loop_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        data = [(i * 13 + 5) & 0xFF for i in range(75)]
        for b in data:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        got = []
        for i in range(len(data)):
            for _ in range(200):
                if await tqv.read_word_reg(REG_FIFO_ST) & 1 == 0:
                    break
                await self.clocks(10)
            got.append(await tqv.read_byte_reg(REG_FIFO))
        assert got == data, [hex(x) for x in got]
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 1 == 1
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1
        assert await tqv.read_byte_reg(REG_COUNT2) == len(data) & 0xFF

        # flop FIFO (B, TX) -> SRAM (A, RX): shard 0 owns the SRAM as its RX
        # FIFO, and the host reads the SRAM through the shard 0 window
        self.log("fifo_loop: flop FIFO B -> SRAM FIFO A")
        await bench.disable()
        await bench.load_chroma(chroma_fifo_loop, chroma_fifo_loop_ctrlReg | CFG_FIFO_SRAM, chroma_fifo_loop_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        data = [(i * 29 + 1) & 0xFF for i in range(60)]
        for i in range(0, len(data), 12):                                     # the flop FIFO holds 16
            for b in data[i:i + 12]:
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
            await self.clocks(150)
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert (st >> 8) & 0x3FFF == len(data), f"{st:#x}"
        got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(len(data))]
        assert got == data, [hex(x) for x in got]
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1
        await bench.disable()


class EdgeTest(PrismTest):
    ''' in_prev edge capture: in_prev[0] follows ui_in[2] (input 2) and
        in_prev[1] follows host_in[0] (input 8), sources set in CFG1.  The
        chroma counts pin transitions in count2 and host toggles in count1.
        A flop captures its source only when a decision tree reading that
        source fires and the jump executes, so the debugger halt / step must
        be honoured. '''
    name = "edge Chroma (in_prev capture)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[2].value = 0
        await tqv.write_byte_reg(REG_HOST, 0x00)
        # Sources go in before the chroma runs: a flop only changes on a
        # capture, so a source changed afterwards leaves the old value behind
        await tqv.write_word_reg(REG_CFG1, (2 << 0) | (8 << 4))
        await bench.load_chroma(chroma_edge, chroma_edge_ctrlReg, chroma_edge_pinmuxReg)
        await self.clocks(20)
        assert await tqv.read_byte_reg(REG_COUNT2) == 0
        assert await tqv.read_word_reg(REG_COUNT1) == 0

        def toggle():
            dut.ui_in[2].value = 1 - int(dut.ui_in[2].value)
        n = 0
        for gap in (8, 5, 30, 4, 12, 9, 6, 40, 4, 7):
            toggle()
            n += 1
            await self.clocks(gap)
        await self.clocks(30)
        assert await tqv.read_byte_reg(REG_COUNT2) == n
        assert await tqv.read_word_reg(REG_COUNT1) == 0

        self.log("host_in[0] toggles through tree 1")
        for m in range(5):
            await tqv.write_byte_reg(REG_TOGGLE, 0x00)
        await self.clocks(30)
        assert await tqv.read_word_reg(REG_COUNT1) == 5
        assert await tqv.read_byte_reg(REG_COUNT2) == n

        self.log("debugger halt / step")
        dbg = REG_DBG_CTRL[0]
        await tqv.write_word_reg(dbg, DBG_HALT_REQ)
        await self.clocks(10)
        assert await bench.curr_state() == 0                       # WAIT
        toggle()                                                    # edge while halted
        await self.clocks(30)
        assert await tqv.read_byte_reg(REG_COUNT2) == n            # not consumed
        await tqv.write_word_reg(dbg, DBG_HALT_REQ | DBG_STEP)     # WAIT -> CNT_PIN, captures
        await tqv.write_word_reg(dbg, DBG_HALT_REQ)
        assert await bench.curr_state() == 1
        assert await tqv.read_byte_reg(REG_COUNT2) == n
        await tqv.write_word_reg(dbg, DBG_HALT_REQ | DBG_STEP)     # CNT_PIN -> WAIT, counts
        await tqv.write_word_reg(dbg, DBG_HALT_REQ)
        assert await bench.curr_state() == 0
        assert await tqv.read_byte_reg(REG_COUNT2) == n + 1
        await tqv.write_word_reg(dbg, DBG_HALT_REQ | DBG_STEP)     # nothing pending: stays
        await tqv.write_word_reg(dbg, DBG_HALT_REQ)
        assert await bench.curr_state() == 0
        assert await tqv.read_byte_reg(REG_COUNT2) == n + 1
        await tqv.write_word_reg(dbg, 0)                           # resume
        await self.clocks(20)
        assert await tqv.read_byte_reg(REG_COUNT2) == n + 1
        toggle()
        await self.clocks(30)
        assert await tqv.read_byte_reg(REG_COUNT2) == n + 2
        assert await tqv.read_word_reg(REG_COUNT1) == 5
        dut.ui_in[2].value = 0
        await tqv.write_word_reg(REG_CFG1, 0)
        await bench.disable()


class CounterTest(PrismTest):
    ''' CRC register counter mode (CFG3[10]): the 32-bit CRC register is an
        up / down counter on the CRC strobes, OUT_CRC_CLEAR presets it,
        OUT_CRC_UPDATE counts up, OUT_LOAD_CRC counts down, and crc_ok
        (input 22, FLAGS[10]) is the unsigned count >= CRC_EXPECTED.  The
        counter chroma steps once per ui_in[2] transition (down while
        host_in[1] is set), presets on a host_in[0] toggle, counts the steps
        that end at or above the compare value in count2 and shows the
        compare on uo_out[1].  Everything is checked against a model of the
        count; with the mode off the same strobes run the CRC as before. '''
    name = "up / down counter with compare (CRC register counter mode)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[2].value = 0
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG1, (2 << 0) | (8 << 4))     # in_prev0 <- ui_in[2], in_prev1 <- host_in[0]
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await bench.load_chroma(chroma_counter, chroma_counter_ctrlReg, chroma_counter_pinmuxReg)
        await self.clocks(20)

        m = {"v": 0, "hits": 0, "cmp": 0, "host0": 0, "down": False}

        async def compare(c):
            m["cmp"] = c
            await tqv.write_word_reg(REG_CRC_EXP, c)

        async def direction(down):
            m["down"] = down
            await tqv.write_byte_reg(REG_HOST, (0x02 if down else 0x00) | m["host0"])

        async def steps(n, gap=12):
            for _ in range(n):
                dut.ui_in[2].value = 1 - int(dut.ui_in[2].value)
                m["v"] = (m["v"] + (-1 if m["down"] else 1)) & 0xFFFFFFFF
                if m["v"] >= m["cmp"]:
                    m["hits"] += 1
                await self.clocks(gap)

        async def host_preset(v):                       # host_in[0] toggle -> ZERO state
            await tqv.write_byte_reg(REG_TOGGLE, 0x00)
            m["host0"] ^= 1
            m["v"] = v
            await self.clocks(12)

        async def preset(v):                            # host write of the count
            await tqv.write_word_reg(REG_CRC, v)
            m["v"] = v

        async def check(what):
            v = await tqv.read_word_reg(REG_CRC)
            assert v == m["v"], f"{what}: count {v:#x} expected {m['v']:#x}"
            hits = await tqv.read_byte_reg(REG_COUNT2)
            assert hits == m["hits"] & 0xFF, f"{what}: {hits} hits expected {m['hits']}"
            ge = m["v"] >= m["cmp"]
            flags = await tqv.read_word_reg(REG_FLAGS)
            assert bool(flags & FLAG_CRC_OK) == ge, f"{what}: FLAGS {flags:#x}, count >= compare should be {ge}"
            pin = (int(dut.uo_out.value) >> 1) & 1
            assert pin == ge, f"{what}: uo_out[1] {pin}, count >= compare should be {ge}"

        self.log("count up through the compare value, then down through it")
        await compare(5)
        await check("start")
        await steps(3)
        await check("3 up")
        await steps(4)                                   # 5, 6, 7 are at or above 5
        await check("7 up")
        await direction(True)
        await steps(4)                                   # 6, 5 are, 4, 3 are not
        await check("4 down")

        self.log("OUT_CRC_CLEAR presets 0, the host presets anything; 32-bit wrap both ways")
        await host_preset(0)
        await check("cleared")
        await direction(False)
        await preset(0xFFFF_FFFE)
        await check("host preset")
        await steps(3)                                   # FFFFFFFF, 0, 1
        await check("wrapped up")
        await preset(1)
        await direction(True)
        await steps(2)                                   # 0, FFFFFFFF
        await check("wrapped down")

        self.log("the compare is unsigned")
        await compare(0x8000_0000)
        await direction(False)
        await preset(0x7FFF_FFFF)
        await check("below")
        await steps(1)
        await check("at")
        await direction(True)
        await steps(1)
        await check("below again")
        await compare(0)                                 # always at or above
        await check("compare 0")
        await compare(0xFFFF_FFFF)
        await preset(0xFFFF_FFFF)
        await check("all ones")

        self.log("crc_init_ones presets all ones; a count down leaves the shifter alone")
        await tqv.write_word_reg(REG_CFG0, chroma_counter_ctrlReg | (1 << 25))
        await host_preset(0xFFFF_FFFF)
        await check("preset ones")
        await tqv.write_word_reg(REG_CFG0, chroma_counter_ctrlReg)
        await tqv.write_byte_reg(REG_COMM, 0xA5)
        await steps(1)
        await check("down 1")
        assert await tqv.read_byte_reg(REG_COMM) == 0xA5
        await host_preset(0)
        await check("preset zero")

        self.log("mode off: the strobes run the CRC register as before (mode 0: shift on OUT_LOAD_CRC only)")
        await tqv.write_word_reg(REG_CFG3, 0)
        await direction(False)
        await tqv.write_word_reg(REG_CRC, 0x1234_5678)
        await steps(2)                                   # OUT_CRC_UPDATE: nothing with crc_mode 0
        assert await tqv.read_word_reg(REG_CRC) == 0x1234_5678
        await direction(True)
        await steps(1)                                   # OUT_LOAD_CRC: comm <= low byte, register advances
        assert await tqv.read_word_reg(REG_CRC) == 0x3456_7800
        assert await tqv.read_byte_reg(REG_COMM) == 0x78
        assert not (await tqv.read_word_reg(REG_FLAGS) & FLAG_CRC_OK)
        assert ((int(dut.uo_out.value) >> 1) & 1) == 0
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG1, 0)
        dut.ui_in[2].value = 0
        await bench.disable()


class Count3Test(PrismTest):
    ''' count2's two-bit commands (OUT_COUNT2_INC alone + 1, OUT_COUNT2_DEC
        alone - 1, both clear) and the per-shard count3: it counts up only,
        its command is {pin_out[3] with CFG0[12], OUT_COUNT3} = 01 + 1,
        10 clear, 11 limit <= comm, and count3 >= limit is input 29 (slot
        default) and FLAGS[12].  The count3 chroma pops command bytes from
        its FIFO and decodes their low three bits (5 = the whole byte is the
        limit); uo_out[1] shows input 29.  Also: the COUNT3 register (byte
        lanes; a disable clears the count and keeps the limit), CFG0[12]
        off (pin_out[3] a plain pin, output 11 alone counts up), a sampler
        count2 + 1 cancelling an FSM decrement in the same clock, and
        shard 1's own count3. '''
    name = "count2 command encoding and count3 (an up counter with a limit from the data)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[3].value = 0
        await tqv.write_word_reg(REG_FIFO_ST, 0)                 # flush
        await tqv.write_word_reg(REG_CFG2, 0x765)                # inputs 16-18 = comm[0..2]; 29 stays count3 >= limit
        await tqv.write_word_reg(REG_PRELOAD, 200)               # op 6: 201 clocks of count2 - 1
        await bench.load_chroma(chroma_count3, chroma_count3_ctrlReg, chroma_count3_pinmuxReg)
        await self.clocks(20)

        m = {"c2": 0, "c3": 0, "lim": 0, "mode": True}

        async def ops(*cmds):
            for c in cmds:
                await tqv.write_byte_reg(REG_FIFO, c)
                op = c & 7
                if op == 0:
                    m["c2"] = (m["c2"] + 1) & 0xFF
                elif op == 1:
                    m["c2"] = (m["c2"] - 1) & 0xFF
                elif op == 2:
                    m["c2"] = 0
                elif op == 3 or (op == 5 and not m["mode"]):     # output 11 alone
                    m["c3"] = (m["c3"] + 1) & 0xFF
                elif op == 4 and m["mode"]:
                    m["c3"] = 0
                elif op == 5:
                    m["lim"] = c
                    m["c3"] = 0                                      # a limit load starts a new count
            for _ in range(50):
                if await tqv.read_word_reg(REG_FIFO_ST) & 1:     # empty: the last one is being decoded
                    break
            await self.clocks(10)

        async def check(what):
            c2 = await tqv.read_byte_reg(REG_COUNT2)
            assert c2 == m["c2"], f"{what}: count2 {c2} expected {m['c2']}"
            w = await tqv.read_word_reg(REG_COUNT3) & 0xFFFF       # (byte 2 is the mask)
            exp = (m["lim"] << 8) | m["c3"]
            assert w == exp, f"{what}: COUNT3 {w:#06x} expected {exp:#06x}"
            ge = m["c3"] >= m["lim"]
            flags = await tqv.read_word_reg(REG_FLAGS)
            assert bool(flags & FLAG_COUNT3) == ge, f"{what}: FLAGS {flags:#x}, count3 >= limit should be {ge}"
            pin = (int(dut.uo_out.value) >> 1) & 1
            assert pin == ge, f"{what}: uo_out[1] {pin} (input 29), count3 >= limit should be {ge}"

        self.log("count2: inc alone + 1, dec alone - 1, both clear; 8-bit wrap both ways")
        await check("start")
        await ops(0, 0, 0)
        await check("+3")
        await ops(1)
        await check("-1")
        await ops(2)
        await check("clear")
        await ops(1)
        await check("wrap down")
        await ops(0)
        await check("wrap up")

        self.log("count3 counts up; the limit comes from the command byte (comm)")
        await ops(3, 3, 3, 3, 3)
        await check("count3 5, limit 0")
        await ops(0x3D)                                          # op 5: limit = 0x3D
        await check("limit 0x3D")
        await ops(4)
        await check("count3 cleared")
        await ops(0x05)                                          # a length of 5 from the data
        for k in range(1, 6):
            await ops(3)
            await check(f"step {k} of 5")                        # the flag rises on exactly the fifth

        self.log("COUNT3 register: word and byte writes; a disable clears the count, not the limit")
        await tqv.write_word_reg(REG_COUNT3, 0x2010)
        m["c3"], m["lim"] = 0x10, 0x20
        await check("word write")
        await tqv.write_byte_reg(REG_COUNT3, 0x33)
        await tqv.write_byte_reg(REG_LIMIT3, 0x30)
        m["c3"], m["lim"] = 0x33, 0x30
        await check("byte writes")
        assert await tqv.read_byte_reg(REG_LIMIT3) == 0x30
        await tqv.write_byte_reg(REG_LIMIT3, 0)
        m["lim"] = 0
        await check("limit 0: always at or above")
        await tqv.write_byte_reg(REG_LIMIT3, 0x30)
        m["lim"] = 0x30
        await bench.disable()
        assert await tqv.read_word_reg(REG_COUNT3) == 0x3000, "a disable clears count3 and keeps the limit"
        await bench.enable()
        await self.clocks(10)
        m["c2"], m["c3"] = 0, 0                                  # (count2 is cleared by the disable too)
        await check("after the disable")

        self.log("CFG0[12] off: pin_out[3] is a plain pin, output 11 alone counts up")
        m["mode"] = False
        await tqv.write_word_reg(REG_CFG0, chroma_count3_ctrlReg & ~CFG_COUNT3_EN)
        await ops(3, 3)
        await check("+2 without the mode")
        watch = {"on": True, "pulses": 0}

        async def watcher():
            prev = 0
            while watch["on"]:
                await RisingEdge(dut.clk)
                v = (int(dut.uo_out.value) >> 2) & 1
                if v and not prev:
                    watch["pulses"] += 1
                prev = v
        cocotb.start_soon(watcher())
        await ops(4)                                             # pin_out[3] alone: a pin pulse, no clear
        watch["on"] = False
        await self.clocks(2)
        assert watch["pulses"] == 1, f"pin_out[3] reached uo_out[2] {watch['pulses']} times, expected once"
        await check("pin_out[3] alone does not clear")
        await ops(0x45)                                          # both: just + 1, the limit stays
        await check("both bits without the mode = + 1")
        m["mode"] = True
        await tqv.write_word_reg(REG_CFG0, chroma_count3_ctrlReg)

        self.log("a sampler count2 + 1 in the clock of an FSM decrement cancels it")
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(3) | CFG3_SMP_ANY | CFG3_SMP_CNT2)
        await tqv.write_byte_reg(REG_COUNT2, 250)
        m["c2"] = 250
        for _ in range(2):                                       # idle: each edge is + 1
            dut.ui_in[3].value = 1 - int(dut.ui_in[3].value)
            await self.clocks(20)
            m["c2"] += 1
        await check("two sampler steps")
        await tqv.write_byte_reg(REG_FIFO, 6)                    # 201 clocks of - 1
        await self.clocks(30)
        for _ in range(4):                                       # four edges inside the window
            dut.ui_in[3].value = 1 - int(dut.ui_in[3].value)
            await self.clocks(25)
        await self.clocks(250)
        m["c2"] = (m["c2"] - 201 + 4) & 0xFF                     # each edge clock nets 0 (old priority: + 1)
        await check("decrement window with four edges")
        await tqv.write_word_reg(REG_CFG3, 0)

        self.log("the mask: only a masked load (OUT_K_SEL0 with the command) clears bits")
        await tqv.write_byte_reg(REG_MASK3, 0xF0)
        assert (await tqv.read_word_reg(REG_COUNT3) >> 16) & 0xFF == 0xF0
        await ops(0x45)                                          # op 5 without K_SEL0: the whole byte
        await check("plain limit load with the mask set")
        await tqv.write_byte_reg(REG_MASK3, 0)
        assert (await tqv.read_word_reg(REG_COUNT3) >> 16) & 0xFF == 0
        self.log("shard 1 has its own count3")
        await tqv.write_word_reg(REG_COUNT3 + SHARD1, 0x0807)
        assert await tqv.read_word_reg(REG_COUNT3 + SHARD1) == 0x0807
        assert not (await tqv.read_word_reg(REG_FLAGS + SHARD1) & FLAG_COUNT3)
        await tqv.write_byte_reg(REG_LIMIT3 + SHARD1, 0x07)
        assert await tqv.read_word_reg(REG_FLAGS + SHARD1) & FLAG_COUNT3
        await check("shard 0 unchanged")
        dut.ui_in[3].value = 0
        await bench.disable()


class CanRxTest(PrismTest):
    ''' CAN 2.0A receiver chroma: standard data frames from a bus model on
        ui_in[3] (64 clocks per bit), each pushed into the RX FIFO as
        {SOF, ID[10:4]}, {ID[3:0], RTR, IDE, r0, DLC3}, {ID0, RTR, IDE, r0,
        DLC} and the data bytes, acknowledged on uo_out[1] when the CRC-15 is
        good, with the host interrupt after the EOF and the CRC register at 0
        for a good frame.  Frames: a 3-byte one, all-zero ID with 8 zero
        bytes (stuff bits every 5 bits), ID 0x7FF with no data, a bad CRC
        (no ACK, CRC register not 0), 0xFF / 0x00 patterns and two frames
        back to back with the minimum interframe space. '''
    name = "CAN 2.0A receiver chroma"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        bus = can.CanBus(dut, rxd=3, txd=1, bit_clocks=64)
        await tqv.write_word_reg(REG_FIFO_ST, 0)                        # flush
        await tqv.write_word_reg(REG_CFG1, 3)                           # in_prev0 <- input 3 (RXD)
        await tqv.write_word_reg(REG_CFG2, (15 << 4) | (8 << 8))        # in17 = sampler pending, in18 = comm[3]
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(3) | CFG3_SMP_FALL | CFG3_SMP_TIMER |
                                           CFG3_SMP_PRESET(2) | CFG3_STUFF_EN)
        await tqv.write_word_reg(REG_CONST, (19 << 24) | (15 << 16))          # K3 = 19 header bits, K2 = 15 CRC bits
        td_si = can.state_with_default_output(chroma_can_rx, 0, 0) - 1  # TD = the state before ACK (TXD low) in case order
        await tqv.write_word_reg(REG_PRELOAD2, 78 | T2_RELOAD | T2_STATE(td_si))   # 1.25 bits, periodic from the TD entry
        await tqv.write_word_reg(REG_COUNT3, 0xF0 << 16)                # limit loads keep comm[3:0] (the DLC)
        await tqv.write_byte_reg(REG_COMPARE, 4)                        # a run of five = stuff bit next
        await tqv.write_word_reg(REG_PRELOAD, 63)                       # one bit: the tick wraps at 63
        await tqv.write_word_reg(REG_CRC_POLY, 0x8B32)                  # CRC-15 0x4599 in 16-bit mode
        await tqv.write_word_reg(REG_CRC_EXP, 0)
        await bench.load_chroma(chroma_can_rx, chroma_can_rx_ctrlReg, chroma_can_rx_pinmuxReg)
        await self.clocks(200)

        async def receive(ident, data, rtr=False, bad_crc=False, ifs=3, expect_ack=True, dlc=None):
            acked = await bus.send(ident, data, rtr=rtr, bad_crc=bad_crc, ifs=ifs, dlc=dlc)
            assert acked == expect_ack, f"ID {ident:#x}: ACK {acked}, expected {expect_ack}"
            for _ in range(20):
                if await bench.irq():
                    break
                await self.clocks(16)
            assert await bench.irq(), f"ID {ident:#x}: no interrupt after the frame"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            _, body, _ = can.frame_bits(ident, data, rtr, bad_crc, dlc)
            exp = can.expected_bytes(body)
            st = await tqv.read_word_reg(REG_FIFO_ST)
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(st))]
            assert got == exp, f"ID {ident:#x}: FIFO {[hex(b) for b in got]} expected {[hex(b) for b in exp]}"
            crc = await tqv.read_word_reg(REG_CRC)
            assert (crc == 0) == (not bad_crc), f"ID {ident:#x}: CRC register {crc:#x}"

        self.log("a 3-byte frame")
        await receive(0x123, [0xDE, 0xAD, 0x42])
        self.log("ID 0 with eight zero bytes: a stuff bit every five bits")
        await receive(0x000, [0] * 8)
        self.log("ID 0x7FF, no data (the DLC = 0 path)")
        await receive(0x7FF, [])
        self.log("a bad CRC: no ACK, the CRC register is not 0")
        await receive(0x555, [1, 2, 3, 4], bad_crc=True, expect_ack=False)
        self.log("eight bytes of 0xFF / 0x00 patterns")
        await receive(0x2AA, [0xFF, 0x00, 0xFF, 0x00, 0xAA, 0x55, 0x0F, 0xF0])
        self.log("two frames back to back with the minimum interframe space")
        await receive(0x101, [0x11], ifs=3)
        await receive(0x102, [0x22, 0x33], ifs=3)
        self.log("CRCs ending in five equal bits: a stuff bit before the delimiter (ACK one bit later)")
        await receive(0x010, [])                                        # CRC ...11111
        await receive(0x016, [0x5A])                                    # CRC ...00000
        await bench.disable()


class CanTxTest(PrismTest):
    ''' CAN 2.0A transmitter chroma: frames packed by the host into the TX
        FIFO (19 header bits then the data, MSB first) with LIMIT3 = the bit
        count, started by a host_in[0] toggle, go out on uo_out[2] (1 =
        recessive) with hardware stuffing and the CRC-15; the remote node
        (can_model.CanNode) decodes them and acknowledges, and FLAGS shows
        F0 = acked, F1 = lost.  Frames: 3 bytes, ID 0 with eight zero bytes
        (a stuff bit every five), no data, 0xFF / 0x00 patterns, one the node
        does not acknowledge, and one lost in arbitration (the node drives an
        ID bit dominant): F1, the bus released, the FIFO flushed by the host. '''
    name = "CAN 2.0A transmitter chroma"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        node = can.CanNode(dut, rxd=3, txd=2, ack_pin=None, bit_clocks=64)   # no receiver shard: uo_out[1] is not a TXD
        dut.ui_in[3].value = 1
        await tqv.write_word_reg(REG_FIFO_ST, 0)                        # flush
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG1, 8 << 4)                      # in_prev1 <- host_in[0]
        await tqv.write_word_reg(REG_CFG3, CFG3_STUFF_EN | CFG3_STUFF_TX)
        await tqv.write_word_reg(REG_CONST, (11 << 24) | (14 << 16) | (0xFF << 8))   # K3 = 11 tail ticks, K2 = 14 (CRC bits - 1), K1 = recessive
        await tqv.write_byte_reg(REG_COMPARE, 4)
        await tqv.write_word_reg(REG_PRELOAD, 63)
        await tqv.write_word_reg(REG_CRC_POLY, 0x8B32)
        await tqv.write_byte_reg(REG_COMM, 0xFF)                        # the pin follows comm: recessive
        await bench.load_chroma(chroma_can_tx, chroma_can_tx_ctrlReg, chroma_can_tx_pinmuxReg)
        await self.clocks(100)

        async def send(ident, data, ack=True, jam=None):
            image, nbits = can.pack_frame(ident, data)
            listener = cocotb.start_soon(node.receive(ack=ack, jam=jam))   # armed before the SOF
            for b in image:
                await tqv.write_byte_reg(REG_FIFO, b)
            await tqv.write_byte_reg(REG_LIMIT3, nbits - 1)
            await tqv.write_byte_reg(REG_TOGGLE, 0)                      # go
            got = await listener
            for _ in range(40):
                if await bench.irq():
                    break
                await self.clocks(16)
            assert await bench.irq(), f"ID {ident:#x}: no interrupt"
            flags = await tqv.read_word_reg(REG_FLAGS)
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            return got, (flags >> 6) & 1, (flags >> 7) & 1             # acked, lost

        async def check(ident, data, ack=True):
            got, acked, lost = await send(ident, data, ack=ack)
            assert got and not got.get("lost"), f"ID {ident:#x}: the node saw no frame: {got}"
            if (got["ident"], got["data"], got["crc_ok"]) != (ident, data, True):
                stuffed, _, _ = can.frame_bits(ident, data)
                raw = got["raw"]
                first = next((i for i in range(min(len(raw), len(stuffed))) if raw[i] != stuffed[i]), None)
                self.log(f"expected {''.join(map(str, stuffed))}")
                self.log(f"raw      {''.join(map(str, raw[:len(stuffed) + 4]))}  first difference at {first}")
                assert False, f"ID {ident:#x}: node decoded {dict((k, v) for k, v in got.items() if k != 'raw')}"
            assert acked == (1 if ack else 0) and lost == 0, f"ID {ident:#x}: flags acked {acked} lost {lost}"
            assert (int(dut.uo_out.value) >> 2) & 1 == 1, "TXD released"
            st = await tqv.read_word_reg(REG_FIFO_ST)
            assert fifo_count(st) == 0, f"ID {ident:#x}: {fifo_count(st)} bytes left in the FIFO"
            return got

        self.log("a 3-byte frame, acknowledged")
        await check(0x123, [0xDE, 0xAD, 0x42])
        self.log("ID 0 with eight zero bytes: stuff bits inserted every five bits")
        got = await check(0x000, [0] * 8)
        assert got["stuffed"] > 19 + 64 + 15, "no stuff bits were inserted"
        self.log("no data")
        await check(0x7FF, [])
        self.log("0xFF / 0x00 patterns")
        await check(0x2AA, [0xFF, 0x00, 0xFF, 0x00, 0xAA, 0x55, 0x0F, 0xF0])
        self.log("CRCs ending in five equal bits: a stuff bit after the CRC")
        await check(0x010, [])                                          # CRC ...11111
        await check(0x016, [0x5A])                                      # CRC ...00000
        self.log("nobody acknowledges: F0 stays 0")
        await check(0x555, [1, 2, 3, 4], ack=False)
        self.log("lost arbitration on ID bit 4 (the node drives it dominant)")
        got, acked, lost = await send(0x7FF, [0x11, 0x22], jam=5)      # raw bit 5 = ID bit 6 (recessive)
        assert lost == 1 and acked == 0, f"flags acked {acked} lost {lost}"
        await self.clocks(64)
        assert (int(dut.uo_out.value) >> 2) & 1 == 1, "TXD released after losing"
        await tqv.write_word_reg(REG_FIFO_ST, 0)                        # the rest of the frame: flush
        await self.clocks(64 * 12)
        self.log("and the next frame goes out fine")
        await check(0x321, [0x99])
        await bench.disable()
        dut.ui_in[3].value = 0


class CanLoopTest(PrismTest):
    ''' A CAN node: the receiver chroma in shard 0 (ACK on uo_out[1]) and
        the transmitter in shard 1 (TXD on uo_out[2]), the bus a wired AND
        of the two on ui_in[3].  Frames sent by shard 1 land in shard 0's
        FIFO with the ACK from shard 0 seen by shard 1 (F0), interrupts on
        both shards. '''
    name = "CAN node: transmitter (shard 1) to receiver (shard 0) over the bus"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        node = can.CanNode(dut, rxd=3, txd=2, ack_pin=1, bit_clocks=64)
        dut.ui_in[3].value = 1
        for base in (0, SHARD1):
            await tqv.write_word_reg(REG_FIFO_ST + base, 0)
            await tqv.write_byte_reg(REG_HOST + base, 0x00)
            await tqv.write_byte_reg(REG_COMPARE + base, 4)
            await tqv.write_word_reg(REG_PRELOAD + base, 63)
            await tqv.write_word_reg(REG_CRC_POLY + base, 0x8B32)
            await tqv.write_word_reg(REG_CRC_EXP + base, 0)
        # receiver (shard 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_word_reg(REG_CFG2, 15 << 4)
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(3) | CFG3_SMP_FALL | CFG3_SMP_TIMER |
                                           CFG3_SMP_PRESET(2) | CFG3_STUFF_EN)
        await tqv.write_word_reg(REG_CONST, (19 << 24) | (15 << 16))
        await tqv.write_word_reg(REG_COUNT3, 0xF0 << 16)
        td_si = can.state_with_default_output(chroma_can_rx, 0, 0) - 1  # TD = the state before ACK (TXD low)
        await tqv.write_word_reg(REG_PRELOAD2, 78 | T2_RELOAD | T2_STATE(td_si))   # 1.25 bits, periodic from the TD entry
        # transmitter (shard 1)
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 8 << 4)
        await tqv.write_word_reg(REG_CFG3 + SHARD1, CFG3_STUFF_EN | CFG3_STUFF_TX)
        await tqv.write_word_reg(REG_CONST + SHARD1, (11 << 24) | (14 << 16) | (0xFF << 8))
        await tqv.write_byte_reg(REG_COMM + SHARD1, 0xFF)
        await bench.load_fractured(chroma_can_rx, chroma_can_rx_ctrlReg, chroma_can_rx_pinmuxReg,
                                   chroma_can_tx, chroma_can_tx_ctrlReg, chroma_can_tx_pinmuxReg)
        await self.clocks(100)

        async def send(ident, data):
            image, nbits = can.pack_frame(ident, data)
            bus = cocotb.start_soon(node.mirror(64 * (19 + 8 * len(data) + 15 + 24 + 20) + 600))
            for b in image:
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
            await tqv.write_byte_reg(REG_LIMIT3 + SHARD1, nbits - 1)
            await tqv.write_byte_reg(REG_TOGGLE + SHARD1, 0)
            await bus
            assert await bench.irq(IRQ0_MASK), f"ID {ident:#x}: no receive interrupt"
            assert await bench.irq(IRQ1_MASK), f"ID {ident:#x}: no transmit interrupt"
            flags = await tqv.read_word_reg(REG_FLAGS + SHARD1)
            assert (flags >> 6) & 3 == 1, f"ID {ident:#x}: transmitter flags {flags:#x} (acked, not lost expected)"
            assert await tqv.read_word_reg(REG_CRC) == 0, f"ID {ident:#x}: receiver CRC not 0"
            _, body, _ = can.frame_bits(ident, data)
            exp = can.expected_bytes(body)
            st = await tqv.read_word_reg(REG_FIFO_ST)
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(st))]
            assert got == exp, f"ID {ident:#x}: received {[hex(b) for b in got]} expected {[hex(b) for b in exp]}"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await tqv.write_byte_reg(REG_INT_CLR1, 0x80)

        self.log("three frames from shard 1 to shard 0")
        await send(0x123, [0xDE, 0xAD, 0x42])
        await send(0x000, [0] * 8)
        await send(0x7FF, [])
        await send(0x016, [0x5A])                                       # CRC ...00000: a stuff bit after the CRC
        await bench.disable()
        dut.ui_in[3].value = 0


class UartRxTest(PrismTest):
    ''' 8N1 receiver on ui_in[0] (chroma_uart_rx): the bit clock of 4b.2
        re-centred by the sampler on every falling edge, bytes into the RX
        FIFO with an interrupt each, a CRC-8 over the data bits.  Bytes at
        the nominal rate, 5 % fast and 5 % slow, back to back, a framing
        error (dropped), and the CRC against regs.crc_bits. '''
    name = "UART receiver chroma (chroma_uart_rx)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        uart = UartTx(dut, pin=0, period=64.0)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_CFG2, 15 << 4)                     # input 17 = the sampler's pending flag
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(0) | CFG3_SMP_FALL | CFG3_SMP_TIMER |
                                           CFG3_SMP_PRESET(1))
        await tqv.write_word_reg(REG_CONST, 0)
        await tqv.write_word_reg(REG_PRELOAD, 63)                       # 64-clock bits
        await tqv.write_word_reg(REG_CRC_POLY, 0x07)
        await bench.load_chroma(chroma_uart_rx, chroma_uart_rx_ctrlReg, chroma_uart_rx_pinmuxReg)
        await self.clocks(100)

        async def receive(data, period=64.0, gap=0, bad_stop=False):
            uart.period = period
            await tqv.write_word_reg(REG_CRC, 0)
            await uart.send(data, gap=gap, bad_stop=bad_stop)
            await self.clocks(100)
            st = await tqv.read_word_reg(REG_FIFO_ST)
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(st))]
            return got

        self.log("bytes at the nominal rate, with an interrupt per byte")
        got = await receive([0x55, 0xA3, 0x00, 0xFF])
        assert got == [0x55, 0xA3, 0x00, 0xFF], f"got {[hex(b) for b in got]}"
        assert await bench.irq()
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        self.log("5 % fast and 5 % slow bit rates, back to back")
        assert await receive([0x12, 0x34, 0x56], period=60.8) == [0x12, 0x34, 0x56]
        assert await receive([0x9A, 0xBC, 0xDE], period=67.2) == [0x9A, 0xBC, 0xDE]
        self.log("a framing error drops the byte; the next one is fine")
        assert await receive([0x77], bad_stop=True) == []
        assert await receive([0x88], gap=64) == [0x88]
        self.log("the CRC-8 over the data bits, as chroma_uart_tx computes it")
        msg = [0x31, 0x32, 0x33, 0x34]
        assert await receive(msg) == msg
        bits = [(b >> k) & 1 for b in msg for k in range(8)]
        assert await tqv.read_word_reg(REG_CRC) == crc_bits(bits, 0x07, 8)
        await tqv.write_word_reg(REG_CFG3, 0)
        await bench.disable()


class UartLoopTest(PrismTest):
    ''' chroma_uart_tx in shard 0 (uo_out[1]) to chroma_uart_rx in shard 1
        (ui_in[0], mirrored from uo_out[1] by the bench), fractured: a
        message and its CRC-8 trailer arrive in shard 1's FIFO, and shard
        1's CRC over the message equals the trailer. '''
    name = "UART loopback: transmitter (shard 0) to receiver (shard 1)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[0].value = 1
        for base in (0, SHARD1):
            await tqv.write_word_reg(REG_FIFO_ST + base, 0)
            await tqv.write_word_reg(REG_CRC_POLY + base, 0x07)
            await tqv.write_word_reg(REG_CRC + base, 0)
        await tqv.write_word_reg(REG_HOST, 0)
        await tqv.write_word_reg(REG_PRELOAD, 62)                       # tx: 64-clock bits (period - 2)
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, 63)              # rx: bit period - 1
        await tqv.write_word_reg(REG_CFG2 + SHARD1, 15 << 4)
        await tqv.write_word_reg(REG_CFG3 + SHARD1, CFG3_SMP_EN | CFG3_SMP_SRC(0) | CFG3_SMP_FALL | CFG3_SMP_TIMER |
                                                    CFG3_SMP_PRESET(1))
        await tqv.write_word_reg(REG_CONST + SHARD1, 0)
        await bench.load_fractured(chroma_uart_tx, chroma_uart_tx_ctrlReg, chroma_uart_tx_pinmuxReg,
                                   chroma_uart_rx, chroma_uart_rx_ctrlReg, chroma_uart_rx_pinmuxReg)

        async def mirror(clocks):
            for _ in range(clocks):
                dut.ui_in[0].value = (int(dut.uo_out.value) >> 1) & 1
                await RisingEdge(dut.clk)
        wire = cocotb.start_soon(mirror(64 * 10 * 8 + 2000))
        msg = [0x48, 0x65, 0x6C, 0x6C, 0x6F]                            # "Hello"
        for b in msg:
            await tqv.write_byte_reg(REG_FIFO, b)
        await tqv.write_word_reg(REG_HOST, 1)                           # send, then the CRC trailer
        await wire
        assert await bench.irq(IRQ0_MASK), "transmitter done interrupt"
        bits = [(b >> k) & 1 for b in msg for k in range(8)]
        trailer = crc_bits(bits, 0x07, 8)
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        got = [await tqv.read_byte_reg(REG_FIFO + SHARD1) for _ in range(fifo_count(st))]
        assert got == msg + [trailer], f"received {[hex(b) for b in got]}, expected {[hex(b) for b in msg + [trailer]]}"
        await tqv.write_word_reg(REG_HOST, 0)
        await tqv.write_word_reg(REG_CFG3 + SHARD1, 0)
        await bench.disable()
        dut.ui_in[0].value = 0


class Timer2Test(PrismTest):
    ''' Timer 2 (PRELOAD2): free-running it ticks every PRELOAD2 + 1 clocks
        whatever the FSM does; with [24] the count restarts each time the
        shard enters state [29:25] (a retriggerable timeout, no STEW bits);
        with [30] as well it ticks once per entry and then waits.  The edge
        chroma's WAIT -> CNT_PIN -> WAIT round trip on every pin transition
        is the entry; the timer and its tick are peeked and replayed against
        a model of the counter clock by clock. '''
    name = "timer 2 (PRELOAD2 restart on state entry)"

    class Peek:
        def __init__(self, dut, shard):
            prism = dut.user_project.i_peripherals.i_prism
            self.clk  = dut.clk
            self.si   = prism.i_prism.trace_si if shard == 0 else prism.i_prism.trace_si_1
            self.t    = prism.SH[shard].timer2
            self.tick = prism.SH[shard].timer2_tick
            self.samples = []
        async def _run(self):
            while True:
                await FallingEdge(self.clk)
                self.samples.append((int(self.si.value), int(self.t.value), int(self.tick.value)))
        def start(self):
            self.task = cocotb.start_soon(self._run())
        def stop(self):
            self.task.kill()
        def replay(self, first, period, state=None, one_shot=False, armed=False):
            ''' Samples first.. against the counter model; returns (ticks, entries) '''
            s = self.samples
            t, ticks, entries = s[first][1], 0, 0
            for k in range(first + 1, len(s)):
                entry = state is not None and s[k][0] == state and s[k - 1][0] != state
                tick = 0
                if entry:
                    t, armed = period - 1, True; entries += 1
                elif one_shot and state is not None and not armed:
                    pass
                elif t == 0:
                    t, tick, armed = period - 1, 1, not one_shot
                else:
                    t -= 1
                assert s[k][1:] == (t, tick), f"sample {k}: {s[k]} expected timer {t} tick {tick}"
                ticks += tick
            return ticks, entries

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[2].value = 0
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG1, (2 << 0) | (8 << 4))
        await bench.load_chroma(chroma_edge, chroma_edge_ctrlReg, chroma_edge_pinmuxReg)
        peek = self.Peek(dut, 0)
        peek.start()
        await self.clocks(20)
        P = 20

        def toggle():
            dut.ui_in[2].value = 1 - int(dut.ui_in[2].value)

        async def toggles(gaps):
            for g in gaps:
                toggle()
                await self.clocks(g)

        self.log("free-running: a tick every 20 clocks, pin transitions change nothing")
        await tqv.write_word_reg(REG_PRELOAD2, P - 1)
        await self.clocks(5)
        first = len(peek.samples)
        await toggles((8, 5, 30, 4, 12, 9, 6, 40, 4, 7))
        await self.clocks(60)
        ticks, entries = peek.replay(first, P)
        n = len(peek.samples) - first
        assert ticks in (n // P, n // P + 1) and entries == 0, (ticks, entries, n)
        n = await tqv.read_byte_reg(REG_COUNT2)
        assert n == 10, n

        self.log("restart on entry into CNT_PIN: a tick 20 clocks after the last entry")
        await tqv.write_word_reg(REG_PRELOAD2, (P - 1) | T2_RELOAD | T2_STATE(1))
        await self.clocks(5)
        first = len(peek.samples)
        await toggles((8, 5, 30, 4, 12, 9, 6, 40, 4, 7))     # the 30 and 40 gaps time out, then free-running
        await self.clocks(100)
        ticks, entries = peek.replay(first, P, state=1)
        assert entries == 10 and 6 <= ticks <= 8, (ticks, entries)
        # a burst closer than the period never ticks: the timeout is held off
        first = len(peek.samples)
        await toggles((8, 5, 4, 7, 9, 6, 4, 8, 5, 4))
        ticks, entries = peek.replay(first, P, state=1)
        assert entries == 10 and ticks == 0, (ticks, entries)
        await self.clocks(60)
        ticks, entries = peek.replay(first, P, state=1)
        assert ticks == 3, ticks                                # 60 clocks after the burst: 3 free-running ticks

        self.log("one-shot: one tick per entry, none while entries keep coming")
        await tqv.write_word_reg(REG_PRELOAD2, (P - 1) | T2_RELOAD | T2_STATE(1) | T2_ONESHOT)
        await self.clocks(5)
        first = len(peek.samples)
        await self.clocks(100)
        assert peek.replay(first, P, state=1, one_shot=True) == (0, 0)       # idle until an entry
        await toggles((40, 40, 40))
        ticks, entries = peek.replay(first, P, state=1, one_shot=True)
        assert (ticks, entries) == (3, 3), (ticks, entries)
        first = len(peek.samples)
        await toggles((8, 5, 4, 7, 9, 6, 4, 8, 5, 4))
        await self.clocks(100)
        ticks, entries = peek.replay(first, P, state=1, one_shot=True, armed=False)
        assert (ticks, entries) == (1, 10), (ticks, entries)  # the burst ends in one timeout
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await self.clocks(3)
        assert peek.samples[-1][1:] == (0, 0)
        peek.stop()

        self.log("fractured: shard 1's timer restarts on its own entries into CNT_HOST")
        await bench.disable()
        await tqv.write_word_reg(REG_CFG1 + SHARD1, (2 << 0) | (8 << 4))
        await bench.load_fractured(chroma_edge, chroma_edge_ctrlReg, chroma_edge_pinmuxReg,
                                   chroma_edge, chroma_edge_ctrlReg, chroma_edge_pinmuxReg)
        peek = self.Peek(dut, 1)
        peek.start()
        await tqv.write_word_reg(REG_PRELOAD2 + SHARD1, (P - 1) | T2_RELOAD | T2_STATE(2) | T2_ONESHOT)
        await self.clocks(5)
        first = len(peek.samples)
        for m in range(4):                                  # shard 1's host toggles: CNT_HOST entries
            await tqv.write_byte_reg(REG_TOGGLE + SHARD1, 0x00)
            await self.clocks(30)
        await toggles((30, 30))                             # pin transitions are shard 0's business
        await self.clocks(30)
        ticks, entries = peek.replay(first, P, state=2, one_shot=True)
        assert (ticks, entries) == (4, 4), (ticks, entries)
        peek.stop()
        await tqv.write_word_reg(REG_PRELOAD2 + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 0)
        dut.ui_in[2].value = 0
        await bench.disable()


class ConstTableTest(PrismTest):
    ''' CONST_TAB: the shard's 16x8 latch FIFO as addressable constants.
        The host loads 16 bytes through the flop FIFO, then the const_tab
        chroma performs six comm loads with the index modes clear, + 1, + 1,
        + add_to_idx, = / + idx_load, + 1 and pushes each byte into the
        SRAM FIFO for the host to read back.  Pre and post index update,
        the add-idx_load option, wrap-around, the host's index write and
        read-back, the host's view of the current row, and the same loads
        from CONST's K[] with the table off. '''
    name = "constant table (the latch FIFO as addressable constants)"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        table = [((i + 1) * 0x1D) & 0xFF for i in range(16)]         # 16 distinct bytes
        MODES = (0, 1, 1, 2, 3, 1)                                    # the chroma's six loads

        def model(L, A, load_adds, post, idx):
            out = []
            for m in MODES:
                nxt = (0 if m == 0 else idx + 1 if m == 1 else idx + A if m == 2 else
                       idx + L if load_adds else L) & 15
                out.append(table[idx if post else nxt])
                idx = nxt
            return out, idx

        self.log("load the table through the flop FIFO")
        await bench.disable()
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG0, CFG_FIFO_DIR_TX)          # the flop FIFO, host pushes
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        for b in table:
            await tqv.write_byte_reg(REG_FIFO, b)
        assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST)) == 16          # the 16 table rows
        await bench.load_chroma(chroma_const_tab, chroma_const_tab_ctrlReg, chroma_const_tab_pinmuxReg)
        await tqv.write_word_reg(REG_FIFO_ST, 0)                     # the SRAM FIFO (RX) takes the pushes

        async def run_once(cfg, idx0=0):
            ''' One pass of the chroma with CONST_TAB = cfg and the index preset; the six bytes '''
            await tqv.write_word_reg(REG_CTAB, cfg | CT_IDX(idx0))
            assert (await tqv.read_word_reg(REG_CTAB)) == (cfg | CT_IDX(idx0))
            c2 = await tqv.read_byte_reg(REG_COUNT2)
            await tqv.write_byte_reg(REG_HOST, 0x01)
            await self.clocks(60)
            await tqv.write_byte_reg(REG_HOST, 0x00)
            await self.clocks(20)
            assert await bench.curr_state() == 0
            assert (await tqv.read_byte_reg(REG_COUNT2) - c2) & 0xFF == 6
            st = await tqv.read_word_reg(REG_FIFO_ST)
            assert (st >> 8) & 0x3FFF == 6, f"{st:#x}"
            got = []
            for _ in range(6):
                for _ in range(20):
                    if await tqv.read_word_reg(REG_FIFO_ST) & 1 == 0:
                        break
                    await self.clocks(2)
                got.append(await tqv.read_byte_reg(REG_FIFO))
            return got

        async def check(cfg, L, A, load_adds, post, idx0=0):
            got = await run_once(cfg, idx0)
            exp, idx = model(L, A, load_adds, post, idx0)
            assert got == exp, f"{cfg:#x} idx0 {idx0}: got {got} expected {exp}"
            assert (await tqv.read_word_reg(REG_CTAB) >> 16) & 0xF == idx

        self.log("pre-update: the row after the move; load, then add idx_load")
        await check(CT_EN | CT_LOAD(9) | CT_ADD(3), 9, 3, False, False)
        await check(CT_EN | CT_LOAD_ADDS | CT_LOAD(9) | CT_ADD(3), 9, 3, True, False)
        self.log("post-update: the row before the move, from a preset index")
        await check(CT_EN | CT_POST | CT_LOAD(9) | CT_ADD(3), 9, 3, False, True, idx0=4)
        await check(CT_EN | CT_POST | CT_LOAD_ADDS | CT_LOAD(9) | CT_ADD(3), 9, 3, True, True)
        self.log("wrap-around")
        await check(CT_EN | CT_LOAD(15) | CT_ADD(7), 15, 7, False, False)
        await check(CT_EN | CT_LOAD_ADDS | CT_LOAD(15) | CT_ADD(7), 15, 7, True, False, idx0=13)

        self.log("table off: the same loads take K[] from CONST")
        await tqv.write_word_reg(REG_CONST, 0xD4C3B2A1)
        await tqv.write_word_reg(REG_CFG0, CFG_FIFO_SRAM | CFG_COMM_LOAD_K)
        got = await run_once(0)
        assert got == [0xA1, 0xB2, 0xB2, 0xC3, 0xD4, 0xB2], got
        await tqv.write_word_reg(REG_CFG0, CFG_FIFO_SRAM)
        got = await run_once(0)                                      # neither: preload[7:0] = 0
        assert got == [0] * 6, got

        self.log("host view: with the flop FIFO selected, the FIFO register reads the row at the index")
        await tqv.write_word_reg(REG_CFG0, 0)                        # the flop FIFO, RX
        for i in (7, 0, 15):                                         # executing: the row post mode names
            await tqv.write_word_reg(REG_CTAB, CT_EN | CT_POST | CT_IDX(i))
            assert await tqv.read_byte_reg(REG_FIFO) == table[i]
        await tqv.write_word_reg(REG_CTAB, CT_EN | CT_IDX(7))        # pre mode while executing (idle
        assert await tqv.read_byte_reg(REG_FIFO) == table[0]        # outputs = "clear"): row 0
        await bench.disable()                                        # not executing: the index's row
        for i in (7, 3, 15):
            await tqv.write_word_reg(REG_CTAB, CT_EN | CT_IDX(i))
            assert await tqv.read_byte_reg(REG_FIFO) == table[i]
        await tqv.write_word_reg(REG_CTAB, 0)
        await tqv.write_word_reg(REG_CFG0, CFG_FIFO_DIR_TX)
        await tqv.write_word_reg(REG_FIFO_ST, 0)                     # the table's bytes out of the flop FIFO
        await tqv.write_word_reg(REG_CFG0, 0)
        await tqv.write_word_reg(REG_CONST, 0)


# =============================================================================
# Low-Speed USB interface Chroma unit test
# =============================================================================
class UsbDeviceTest(PrismTest):
    ''' USB low-speed device: the host model drives D+ / D- on ui_in[4:5] at
        BIT clocks per bit and reads the device's D+ / D- / OE on uo_out[2:4].
        SETUP / OUT data lands in FIFO A (with its CRC16) and is ACKed; IN is
        answered from FIFO B (PID, payload, CRC16 queued by the host) or
        NAKed when it is empty. '''
    name = "USB low-speed device Chroma"
    BIT = 40

    async def run(self):
        tqv, bench, BIT = self.tqv, self.bench, self.BIT
        host = self.start(usb.UsbHost(self.dut, BIT))                         # idle J
        await tqv.write_word_reg(REG_CFG1, (5 << 4) | 4)                      # in_prev1 <- D- (input 5)
        await tqv.write_word_reg(REG_CFG2, 0xD876500E)                        # in16 flag2, in19 comm0, in28-30 comm1-3, in31 match
        await tqv.write_word_reg(REG_CONST, (0x00 << 24) | (0x5A << 16) | (0xD2 << 8) | 0x80)
        await tqv.write_byte_reg(REG_COMPARE, 6)                              # bit stuffing: six ones
        await tqv.write_word_reg(REG_PRELOAD, BIT // 2 - 1)                   # half-bit timer
        await tqv.write_word_reg(REG_CRC_POLY, 0xA001)                        # CRC-16/USB, reflected
        await tqv.write_word_reg(REG_CRC_EXP, 0xB001)                         # its residual
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B = TX (host writes)
        await bench.load_chroma(chroma_usb_ls, chroma_usb_ls_ctrlReg, chroma_usb_ls_pinmuxReg)
        await self.clocks(4 * BIT)
        assert host.device_lines()[2] == 0                                    # not driving

        self.log("SETUP + DATA0 -> ACK")
        payload = [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x40, 0x00]            # GET_DESCRIPTOR
        await host.send(usb.token_bits(usb.PID_SETUP, 0, 0))
        await host.send(usb.data_bits(usb.PID_DATA0, payload))
        reply = await host.receive()
        assert reply == [usb.PID_ACK], reply
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert (st >> 8) & 0x3FFF == len(payload) + 2, f"{st:#x}"
        got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(len(payload) + 2)]
        assert got == payload + usb.crc16(payload), [hex(x) for x in got]

        self.log("IN with nothing queued -> NAK")
        await host.send(usb.token_bits(usb.PID_IN, 0, 0))
        reply = await host.receive()
        assert reply == [usb.PID_NAK], reply

        self.log("IN -> DATA1 from FIFO B, then ACK it")
        resp = [0x12, 0x01, 0x10, 0x01]
        for b in [usb.PID_DATA1] + resp + usb.crc16(resp):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await host.send(usb.token_bits(usb.PID_IN, 0, 0))
        reply = await host.receive()
        assert reply == [usb.PID_DATA1] + resp + usb.crc16(resp), [hex(x) for x in (reply or [])]
        await host.send(usb.handshake_bits(usb.PID_ACK))
        await self.clocks(4 * BIT)
        assert await tqv.read_word_reg(REG_FIFO_ST + SHARD1) & 1 == 1         # B drained

        self.log("OUT + DATA1 with bit stuffing -> ACK")
        payload2 = [0xFF, 0xFF, 0x7F, 0x00, 0xFE]
        await host.send(usb.token_bits(usb.PID_OUT, 0, 0))
        await host.send(usb.data_bits(usb.PID_DATA1, payload2))
        reply = await host.receive()
        assert reply == [usb.PID_ACK], reply
        got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(len(payload2) + 2)]
        assert got == payload2 + usb.crc16(payload2), [hex(x) for x in got]
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1
        host.idle()
        await bench.disable()


# =============================================================================
# Unit test for a fractured PRISM (i.e. two separate 16-state FSMs)
# =============================================================================
class EthernetTxTest(PrismTest):
    ''' 10BASE-T transmitter from the SRAM FIFO: Manchester at 6 clocks per
        bit, preamble from the constant table and the FIFO, CRC32 FCS from
        the CRC unit, TP_IDL, link pulses on request.  The decoder model
        checks every frame byte for byte. '''
    name = "Ethernet transmitter Chroma (SRAM FIFO)"
    BIT = 6

    async def run(self):
        tqv, bench, BIT = self.tqv, self.bench, self.BIT
        dec = self.start(eth.EthDecoder(self.dut, BIT))
        await tqv.write_word_reg(REG_CFG1, 8 | (9 << 4))                      # in_prev0/1 <- host_in[0]/[1]
        await tqv.write_word_reg(REG_CONST, 0x55)                             # K0 = preamble byte
        await tqv.write_byte_reg(REG_COMPARE, 3)                              # count2 phases of four
        await tqv.write_word_reg(REG_PRELOAD, BIT // 2 - 1)                   # half-bit timer
        await tqv.write_word_reg(REG_CRC_POLY, 0xEDB88320)                    # CRC32, reflected
        await tqv.write_byte_reg(REG_HOST, 0)
        await bench.load_chroma(chroma_eth_tx, chroma_eth_tx_ctrlReg | CFG_FIFO_SRAM, chroma_eth_tx_pinmuxReg)
        await self.clocks(20)
        assert dec.lines()[1] == 0                                            # TX_EN low

        def frame(payload):
            return [0x55, 0x55, 0x55, 0xD5] + payload

        self.log("64-byte frame")
        payload = [0x01, 0x80, 0xC2, 0x00, 0x00, 0x0E] + [0x02, 0x00, 0x00, 0x00, 0x00, 0x01] + \
                  [0x88, 0xCC] + [(i * 7 + 3) & 0xFF for i in range(46)]
        for b in frame(payload):
            await tqv.write_byte_reg(REG_FIFO, b)
        await tqv.write_byte_reg(REG_TOGGLE, 0)                               # host_in[0] toggles: send
        for _ in range(200):
            if dec.frames:
                break
            await self.clocks(BIT * 8)
        assert len(dec.frames) == 1, dec.frames
        expect = [0x55] * 7 + [0xD5] + payload + eth.crc32(payload)
        got = dec.frames[0]
        assert got == expect, f"{len(got)} bytes: {[hex(x) for x in got[:12]]} .. {[hex(x) for x in got[-6:]]}"
        assert not dec.edges[0], f"edges off the half-bit grid (phase steps): {dec.edges[0][:4]}"
        await self.clocks(BIT * 4)
        assert await bench.irq()                                              # frame done
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1

        self.log("link pulse")
        host = await tqv.read_byte_reg(REG_HOST)
        await tqv.write_word_reg(REG_HOST, host ^ 2)                          # host_in[1] toggles, [0] kept
        for _ in range(40):
            if dec.pulses:
                break
            await self.clocks(BIT)
        assert dec.pulses == 1

        self.log("link pulses from the free-running timer (PRELOAD2)")
        period = BIT * 40                                                     # 40 bit times between pulses
        await tqv.write_word_reg(REG_PRELOAD2, period - 1)
        before = dec.pulses
        await self.clocks(period * 4 + BIT * 4)
        assert 3 <= dec.pulses - before <= 5, f"{dec.pulses - before} pulses in four periods"
        await tqv.write_word_reg(REG_PRELOAD2, 0)                             # off
        before = dec.pulses
        await self.clocks(period * 2)
        assert dec.pulses == before, "pulses with the timer off"

        self.log("300-byte frame streamed from the SRAM")
        payload = [(i * 31 + 11) & 0xFF for i in range(300)]
        for b in frame(payload):
            await tqv.write_byte_reg(REG_FIFO, b)
        await tqv.write_byte_reg(REG_TOGGLE, 0)
        for _ in range(600):
            if len(dec.frames) == 2:
                break
            await self.clocks(BIT * 8)
        assert len(dec.frames) == 2
        expect = [0x55] * 7 + [0xD5] + payload + eth.crc32(payload)
        got = dec.frames[1]
        assert got == expect, f"{len(got)} bytes"
        assert not dec.edges[1], f"edges off the half-bit grid (phase steps): {dec.edges[1][:4]}"
        await self.clocks(BIT * 4)
        assert await bench.irq()

        self.log("timer pulses do not disturb a frame")
        await tqv.write_word_reg(REG_PRELOAD2, BIT * 20 - 1)                  # a tick every 20 bit times
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        payload = [(i * 3 + 7) & 0xFF for i in range(80)]
        for b in frame(payload):
            await tqv.write_byte_reg(REG_FIFO, b)
        await tqv.write_byte_reg(REG_TOGGLE, 0)
        for _ in range(300):
            if len(dec.frames) == 3:
                break
            await self.clocks(BIT * 8)
        assert len(dec.frames) == 3
        assert dec.frames[2] == [0x55] * 7 + [0xD5] + payload + eth.crc32(payload)
        assert not dec.edges[2], f"edges off the half-bit grid with timer ticks: {dec.edges[2][:4]}"
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await bench.disable()


class EthernetRxTest(PrismTest):
    ''' 10BASE-T receive: the Manchester bit recoverer (CFG3) on ui_in[3],
        the eth_rx chroma assembling bytes into the SRAM FIFO, the host
        checking the bytes and the CRC32 residue.  A link pulse first (no
        frame), a 64-byte frame, a 300-byte frame from a line 8% slower than
        the clock, a frame with a bad FCS.  Then double-edge sampling
        (CFG3[9], half clocks per half bit): a 12% slow frame at 60 MHz, and
        a 50 MHz clock (2.5 clocks per half bit, hb = 5) with a slow line. '''
    name = "ethernet rx"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        BIT = 6                                                               # clocks per bit
        PIN = 3
        await tqv.write_word_reg(REG_CFG3, PIN | (1 << 3) | ((BIT // 2) << 4) | (1 << 8))
        await tqv.write_word_reg(REG_CFG2, 15 | (12 << 4) | (11 << 8))       # in16 bit valid, in17 comm[7], in18 comm[6]
        await tqv.write_word_reg(REG_CONST, 0)                                # K0 = 0 clears comm
        await tqv.write_byte_reg(REG_COMPARE, 8)                              # bits per byte
        await tqv.write_word_reg(REG_PRELOAD, 2 * BIT)                        # idle: two bit times
        await tqv.write_word_reg(REG_CRC_POLY, 0xEDB88320)                    # CRC32, reflected
        await tqv.write_word_reg(REG_CRC_EXP, 0xDEBB20E3)                     # residue over data + FCS
        await bench.load_chroma(chroma_eth_rx, chroma_eth_rx_ctrlReg | CFG_FIFO_SRAM, chroma_eth_rx_pinmuxReg)
        await tqv.write_word_reg(REG_FIFO_ST, 0)                              # flush
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        enc = eth.EthEncoder(self.dut, BIT, rxd=PIN)
        await enc.idle(BIT * 4)

        async def receive(payload, fcs=None, stretch=0, bit=BIT):
            e = eth.EthEncoder(self.dut, bit, rxd=PIN, stretch=stretch)
            await e.frame(payload, fcs=fcs)
            await self.clocks(BIT * 4)
            assert await bench.irq(), "no end-of-frame interrupt"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            expect = payload + (eth.crc32(payload) if fcs is None else fcs)
            st = await tqv.read_word_reg(REG_FIFO_ST)
            assert (st >> 8) & 0x3FFF == len(expect), f"FIFO holds {(st >> 8) & 0x3FFF}, expected {len(expect)}"
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(len(expect))]
            assert got == expect, f"{len(got)} bytes: {[hex(x) for x in got[:12]]} .. {[hex(x) for x in got[-6:]]}"
            assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1
            return await tqv.read_word_reg(REG_FLAGS), await tqv.read_word_reg(REG_CRC)

        self.log("link pulse: no frame")
        await enc.link_pulse()
        await self.clocks(BIT * 4)
        assert not await bench.irq()
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1

        self.log("64-byte frame")
        payload = [0x01, 0x80, 0xC2, 0x00, 0x00, 0x0E] + [0x02, 0x00, 0x00, 0x00, 0x00, 0x01] + \
                  [0x88, 0xCC] + [(i * 7 + 3) & 0xFF for i in range(46)]
        flags, crc = await receive(payload)
        assert flags & FLAG_CRC_OK, f"crc_ok clear, CRC = {crc:#x}"

        self.log("300-byte frame, line 8% slower than the clock")
        payload = [(i * 31 + 11) & 0xFF for i in range(300)]
        flags, crc = await receive(payload, stretch=6)
        assert flags & FLAG_CRC_OK, f"crc_ok clear, CRC = {crc:#x}"

        self.log("frame with a corrupted FCS")
        payload = [(i * 5 + 1) & 0xFF for i in range(60)]
        bad = eth.crc32(payload)
        bad[1] ^= 0x10
        flags, crc = await receive(payload, fcs=bad)
        assert not (flags & FLAG_CRC_OK), f"crc_ok set on a bad FCS, CRC = {crc:#x}"

        self.log("double-edge sampling: 6 half clocks per half bit, 300-byte frame 12% slow")
        await tqv.write_word_reg(REG_CFG3, PIN | (1 << 3) | (BIT << 4) | (1 << 8) | CFG3_MRX_DDR)
        payload = [(i * 13 + 5) & 0xFF for i in range(300)]
        flags, crc = await receive(payload, stretch=4)
        assert flags & FLAG_CRC_OK, f"crc_ok clear, CRC = {crc:#x}"

        self.log("double-edge sampling at a 50 MHz clock: 2.5 clocks per half bit, hb = 5, line 8% slow")
        await tqv.write_word_reg(REG_CFG3, PIN | (1 << 3) | (5 << 4) | (1 << 8) | CFG3_MRX_DDR)
        await tqv.write_word_reg(REG_PRELOAD, 10)                             # idle: two 5-clock bit times
        payload = [(i * 3 + 7) & 0xFF for i in range(200)]
        flags, crc = await receive(payload, bit=5.4)                          # 2.7 clocks per half bit: 2, 3, 3, ...
        assert flags & FLAG_CRC_OK, f"crc_ok clear, CRC = {crc:#x}"
        flags, crc = await receive(payload[:60], bit=5)
        assert flags & FLAG_CRC_OK, f"crc_ok clear, CRC = {crc:#x}"
        await bench.disable()


class EthernetLoopTest(PrismTest):
    ''' The Ethernet stretch goal in one PRISM: eth_tx in shard 0 (SRAM 0 as
        its TX FIFO) and eth_rx in shard 1 (SRAM 1 as its RX FIFO), fractured,
        with TXD looped back into the receive pin by the bench.  The host
        queues a frame in shard 0 and reads it back from shard 1. '''
    name = "ethernet tx -> rx loopback (fractured)"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        BIT = 6
        PIN = 3

        async def loopback():
            while True:
                await RisingEdge(self.dut.clk)
                v = int(self.dut.uo_out.value)
                txd = (v >> 1) & 1 if (v >> 2) & 1 else 0                    # TXD while TX_EN, else idle low
                ui = int(self.dut.ui_in.value)
                self.dut.ui_in.value = (ui | (1 << PIN)) if txd else (ui & ~(1 << PIN))
        loop_task = cocotb.start_soon(loopback())

        # shard 0: transmitter (as EthernetTxTest)
        await tqv.write_word_reg(REG_CFG1, 8 | (9 << 4))
        await tqv.write_word_reg(REG_CONST, 0x55)
        await tqv.write_byte_reg(REG_COMPARE, 3)
        await tqv.write_word_reg(REG_PRELOAD, BIT // 2 - 1)
        await tqv.write_word_reg(REG_CRC_POLY, 0xEDB88320)
        await tqv.write_byte_reg(REG_HOST, 0)
        # shard 1: receiver (as EthernetRxTest)
        await tqv.write_word_reg(REG_CFG3 + SHARD1, PIN | (1 << 3) | ((BIT // 2) << 4) | (1 << 8))
        await tqv.write_word_reg(REG_CFG2 + SHARD1, 15 | (12 << 4) | (11 << 8))
        await tqv.write_word_reg(REG_CONST + SHARD1, 0)
        await tqv.write_byte_reg(REG_COMPARE + SHARD1, 8)
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, 2 * BIT)
        await tqv.write_word_reg(REG_CRC_POLY + SHARD1, 0xEDB88320)
        await tqv.write_word_reg(REG_CRC_EXP + SHARD1, 0xDEBB20E3)
        await bench.load_fractured(chroma_eth_tx, chroma_eth_tx_ctrlReg | CFG_FIFO_SRAM, chroma_eth_tx_pinmuxReg,
                                   chroma_eth_rx, chroma_eth_rx_ctrlReg | CFG_FIFO_SRAM, chroma_eth_rx_pinmuxReg)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await tqv.write_byte_reg(REG_INT_CLR1, 0x80)
        await self.clocks(BIT * 8)

        async def send_receive(payload):
            for b in [0x55, 0x55, 0x55, 0xD5] + payload:
                await tqv.write_byte_reg(REG_FIFO, b)
            await tqv.write_byte_reg(REG_TOGGLE, 0)                           # shard 0: send
            for _ in range(len(payload) * 2 + 100):
                if await bench.irq(IRQ1_MASK):
                    break
                await self.clocks(BIT * 8)
            assert await bench.irq(IRQ1_MASK), "receiver never finished"
            assert await bench.irq(IRQ0_MASK), "transmitter never finished"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await tqv.write_byte_reg(REG_INT_CLR1, 0x80)
            expect = payload + eth.crc32(payload)
            st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
            assert (st >> 8) & 0x3FFF == len(expect), f"RX FIFO holds {(st >> 8) & 0x3FFF}, expected {len(expect)}"
            got = [await tqv.read_byte_reg(REG_FIFO + SHARD1) for _ in range(len(expect))]
            assert got == expect, f"{len(got)} bytes: {[hex(x) for x in got[:12]]} .. {[hex(x) for x in got[-6:]]}"
            assert await tqv.read_word_reg(REG_FLAGS + SHARD1) & FLAG_CRC_OK, "crc_ok clear"
            assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1                # TX FIFO drained

        self.log("64-byte frame, shard 0 -> shard 1")
        await send_receive([0x01, 0x80, 0xC2, 0x00, 0x00, 0x0E] + [0x02, 0x00, 0x00, 0x00, 0x00, 0x01] +
                           [0x88, 0xCC] + [(i * 7 + 3) & 0xFF for i in range(46)])
        self.log("300-byte frame through both SRAM FIFOs")
        await send_receive([(i * 31 + 11) & 0xFF for i in range(300)])
        loop_task.kill()
        await tqv.write_word_reg(REG_FRAC_CFG, 0)
        await bench.disable()


class FracturedTest(PrismTest):
    ''' Fractured: encoder in shard 0 (ui_in[1:0], no output pins) and ws2812
        in shard 1 (uo_out[1], host_in, interrupt), each on its own datapath '''
    name = "fractured PRISM (encoder + ws2812)"

    async def run(self):
        tqv, bench = self.tqv, self.bench
        encoder_test = EncoderTest(bench)
        ws2812_test  = Ws2812Test(bench)
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_byte_reg(REG_HOST + SHARD1, 0x00)
        await bench.load_fractured(chroma_encoder, chroma_encoder_ctrlReg, chroma_encoder_pinmuxReg,
                                   chroma_ws2812,  chroma_ws2812_ctrlReg,  chroma_ws2812_pinmuxReg)

        self.log("Shard 0: encoder")
        await encoder_test.drive(0, encoder_test.encoder())

        # Let the encoder's last debounced step land, then remember its position
        await self.clocks(512)
        pos0 = await tqv.read_byte_reg(REG_COUNT2)

        self.log("Shard 1: ws2812")
        slave = self.start(Ws2812Slave(self.dut))
        await ws2812_test.drive(SHARD1, IRQ1_MASK, slave)

        # Shard 0's count2 (encoder position) must be untouched by shard 1's run
        self.log("Testing shard isolation")
        assert await tqv.read_byte_reg(REG_COUNT2) == pos0
        assert not await bench.irq(IRQ0_MASK)
        assert await tqv.read_word_reg(REG_INT_STATUS) & 0x3 == 0x2

        # Shard 1 interrupt clear through its own INT_CLR byte
        await tqv.write_byte_reg(REG_INT_CLR1, 0x80)
        assert not await bench.irq(IRQ1_MASK)
        await tqv.write_word_reg(REG_FRAC_CFG, 0)


# =============================================================================
# Trace: execution capture into the SRAMs
# =============================================================================
class TraceMonitor:
    ''' Golden model of the trace: what the tracer records every clock for
        one shard, sampled at the falling edge (stable, and what the next
        rising edge captures), plus the outputs actually driven, to check
        the host's reconstruction. '''
    def __init__(self, dut, shard):
        prism = dut.user_project.i_peripherals.i_prism
        core  = prism.i_prism
        self.clk = dut.clk
        self.si  = core.trace_si    if shard == 0 else core.trace_si_1
        self.mux = core.trace_mux   if shard == 0 else core.trace_mux_1
        self.mt  = core.trace_match if shard == 0 else core.trace_match_1
        self.out = core.out_data    if shard == 0 else core.out_data_1
        self.inp = core.in_data     if shard == 0 else core.in_data_1
        self.ex  = prism.SH[shard].exec
        self.cap = prism.SH[shard].trc_capture          # the cycles an entry is captured
        self.entries = []
        self.outs    = []
        self.inputs  = []
        self.caps    = []
        self.task = None
        self.chroma = None                              # for check_sparse's output check

    @staticmethod
    def iv(sig):
        try: return int(sig.value)
        except ValueError: return 0

    async def _run(self):
        while True:
            await FallingEdge(self.clk)
            self.entries.append(trace_entry(self.iv(self.si), self.iv(self.mux), self.iv(self.mt), self.iv(self.ex)))
            self.outs.append(self.iv(self.out))
            self.inputs.append(self.iv(self.inp))
            self.caps.append(self.iv(self.cap))

    def start(self):
        self.task = cocotb.start_soon(self._run())

    def stop(self):
        if self.task is not None:
            self.task.kill()

    def start_of_capture(self):
        ''' Golden index of entry 0 of the most recent capture '''
        i = len(self.caps) - 1
        while i >= 0 and not self.caps[i]:
            i -= 1
        while i >= 0 and self.caps[i]:
            i -= 1
        assert i + 1 < len(self.caps), "no capture seen"
        return i + 1

    def check(self, got, first=0):
        ''' `got` must be entries first.. of the most recent capture; returns
            the golden index of entry 0 '''
        off = self.start_of_capture()
        exp = self.entries[off + first: off + first + len(got)]
        if got != exp:
            k = next((i for i in range(min(len(got), len(exp))) if got[i] != exp[i]), min(len(got), len(exp)))
            assert False, (f"entries {first}..: {len(got)} read, {len(exp)} expected; first difference at {first + k}: "
                           f"got " + " ".join(f"{e:04x}" for e in got[k:k + 6]) + " expected " +
                           " ".join(f"{e:04x}" for e in exp[k:k + 6]) + f" (capture run length {self.run_length()})")
        return off

    def check_sparse(self, got):
        ''' `got` must be ALL the entries of the most recent capture, whose
            clocks need not be consecutive (change-only); returns their golden
            indices '''
        idx = [i for i, c in enumerate(self.caps) if c][-len(got):]
        exp = [self.entries[i] for i in idx]
        if got != exp:
            k = next((i for i in range(len(got)) if got[i] != exp[i]), len(got))
            assert False, (f"{len(got)} sparse entries; first difference at {k}: got " +
                           " ".join(f"{e:04x}" for e in got[k:k + 6]) + " expected " + " ".join(f"{e:04x}" for e in exp[k:k + 6]))
        for k, e in enumerate(got):
            exp_o = trace_outputs(e, self.chroma) if self.chroma is not None else None
            if exp_o is not None:
                assert exp_o == self.outs[idx[k]], f"entry {k} {e:04x}: outputs {exp_o:06x} != {self.outs[idx[k]]:06x}"
        return idx

    def run_length(self):
        off = self.start_of_capture(); n = 0
        while off + n < len(self.caps) and self.caps[off + n]:
            n += 1
        return n

    def check_outputs(self, got, chroma, first=0):
        ''' The host's reconstruction of the outputs from each entry and the
            chroma must be what the shard drove in that clock '''
        off = self.start_of_capture()
        for k, e in enumerate(got):
            exp = trace_outputs(e, chroma)
            if exp is not None:
                assert exp == self.outs[off + first + k], f"entry {first + k} {e:04x}: outputs {exp:06x} != {self.outs[off + first + k]:06x}"


class TraceTest(PrismTest):
    ''' The tracer: from the trigger on, every clock's {executing, tree
        results, six LUT inputs, SI} of a shard goes into its SRAM (two
        16-bit entries per word) until the buffer is full, then the host
        reads the entries back as FIFO bytes and rebuilds the outputs from
        the chroma.  Triggers: at once, in a state, a state taking a jump,
        an edge on a PRISM input.  Each shard into its own SRAM at the same
        time, or one shard into both SRAMs as a 2048-entry buffer.  Checked
        against a golden record of the core's taps every clock. '''
    name = "trace (execution capture into the SRAMs)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[2].value = 0
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG1, (2 << 0) | (8 << 4))
        await bench.load_chroma(chroma_edge, chroma_edge_ctrlReg, chroma_edge_pinmuxReg)
        mon0 = self.start(TraceMonitor(dut, 0))
        mon0.chroma = chroma_edge
        await self.clocks(20)

        def toggle():
            dut.ui_in[2].value = 1 - int(dut.ui_in[2].value)

        async def activity(clocks):
            ''' Pin transitions at odd gaps for about `clocks` clocks '''
            gaps = (5, 9, 13, 7, 30, 11, 6, 8, 21, 4)
            n = 0
            while n < clocks:
                for g in gaps:
                    toggle()
                    await self.clocks(g)
                    n += g

        async def status(base=0):
            return await tqv.read_word_reg(REG_TRACE_CTRL + base)

        async def readout(count, base=0):
            ''' The next `count` entries of the trace in the SRAM read through
                window `base`: two FIFO bytes each, low byte first '''
            for _ in range(50):
                if await tqv.read_word_reg(REG_FIFO_ST + base) & 1 == 0:
                    break
                await self.clocks(4)
            got = []
            for _ in range(count):
                lo = await tqv.read_byte_reg(REG_FIFO + base)
                got.append(lo | (await tqv.read_byte_reg(REG_FIFO + base)) << 8)
            return got

        # The STEW word order the reconstruction relies on: the core's STEW
        # of the current state (WAIT) reads back as the chroma's words
        stew = 0
        for w in range(STEW_WORDS):
            stew |= (await tqv.read_word_reg(REG_STEW0 + 4 * w)) << (32 * w)
        assert stew == stew_of(chroma_edge, 0), f"{stew:#034x} != {stew_of(chroma_edge, 0):#034x}"

        async def fifo_bytes(base=0):
            return (await tqv.read_word_reg(REG_FIFO_ST + base) >> 8) & 0x3FFF

        # ---- trigger in a state: CNT_PIN (1) ---------------------------------
        self.log("trigger in state CNT_PIN, 1024 entries into SRAM 0")
        cfg = TRC_EN | TRC_TRIG_STATE | TRC_STATE(1)
        await tqv.write_word_reg(REG_TRACE_CFG, cfg)                # (write-only)
        st = await status()
        assert st & 0x1f == TRC_ST_ACTIVE, f"{st:#x}"
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await self.clocks(60)                                       # WAIT, no transition: still armed
        st = await status()
        assert st & 0x1f == TRC_ST_ACTIVE | TRC_ST_ARMED, f"{st:#x}"
        await activity(1200)
        st = await status()
        assert st & 0x1f == TRC_ST_ACTIVE | TRC_ST_DONE, f"{st:#x}"
        assert await fifo_bytes() == TRC_ENTRIES * 2                # the FIFO serves the trace
        got = await readout(48)
        assert trace_si(got[0]) == 1 and got[0] & TRC_E_EXEC, f"{got[0]:#x}"   # entry 0: the trigger cycle
        assert trace_outputs(got[0], chroma_edge) & (1 << 9)        # CNT_PIN: OUT_COUNT2_INC
        assert trace_si(got[1]) == 0                                # back to WAIT
        off = mon0.check(got)
        mon0.check_outputs(got, chroma_edge)
        assert trace_si(mon0.entries[off - 1]) != 1                 # not in CNT_PIN the cycle before
        assert await fifo_bytes() == (TRC_ENTRIES - 48) * 2
        mon0.check(await readout(16), 48)                           # reading on continues

        # ---- trigger on a jump: WAIT (0) taking either branch ----------------
        self.log("trigger on WAIT taking a jump")
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_TRIG_JUMP | TRC_STATE(0))
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await self.clocks(80)                                       # in WAIT, nothing jumps
        assert (await status()) & TRC_ST_ARMED
        toggle()
        await activity(1200)
        st = await status()
        assert st & 0x1f == TRC_ST_ACTIVE | TRC_ST_DONE, f"{st:#x}"
        got = await readout(8)
        assert trace_si(got[0]) == 0 and trace_si(got[1]) == 1, [hex(e) for e in got[:2]]
        assert got[0] & (TRC_E_MATCH0 | TRC_E_MATCH1)               # the jump cycle
        assert trace_outputs(got[1], chroma_edge) & (1 << 9)
        off = mon0.check(got)
        mon0.check_outputs(got, chroma_edge)
        assert trace_si(mon0.entries[off - 1]) == 0                  # WAIT before the jump

        # ---- trigger on an input edge: input 2 rising, falling, either -------
        self.log("trigger on an edge of input 2")
        dut.ui_in[2].value = 0
        await self.clocks(30)
        for edge, level in ((TRC_EDGE_RISE, 1), (TRC_EDGE_FALL, 0), (TRC_EDGE_ANY, 1)):
            await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_TRIG_EDGE | edge | TRC_INPUT(2))
            await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
            await self.clocks(60)
            assert (await status()) & TRC_ST_ARMED
            dut.ui_in[2].value = level
            await activity(1200)
            st = await status()
            assert st & TRC_ST_DONE and await fifo_bytes() == TRC_ENTRIES * 2, f"{st:#x}"
            got = await readout(8)
            off = mon0.check(got)
            assert (mon0.inputs[off] >> 2) & 1 == level             # the edge cycle
            assert (mon0.inputs[off - 1] >> 2) & 1 == 1 - level
            assert trace_si(got[0]) == 0                            # WAIT sees the edge
            dut.ui_in[2].value = level
            await self.clocks(30)

        # ---- trigger at once, stopped by the host ----------------------------
        self.log("immediate trigger, stop")
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_TRIG_NOW)
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await activity(41)                                          # (an odd count is likely)
        st = await status()
        assert st & 0x7 == TRC_ST_RUNNING, f"{st:#x}"
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_STOP)
        st = await status()
        n = await fifo_bytes() // 2
        assert st & 0x7 == TRC_ST_DONE and 40 < n < TRC_ENTRIES, f"{st:#x} {n}"
        got = await readout(n)                                      # every entry
        mon0.check(got)
        mon0.check_outputs(got, chroma_edge)
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1        # and nothing more

        # ---- change-only capture: the first clock of every state ------------
        self.log("change-only: trigger in CNT_PIN, then one entry per state")
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_CHG | TRC_TRIG_STATE | TRC_STATE(1))
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await activity(1500)
        st = await status()
        assert st & 0x7 == TRC_ST_RUNNING, f"{st:#x}"                # 1500 clocks of changes do not fill 1024 entries
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_STOP)
        n = await fifo_bytes() // 2
        assert 10 < n < 600, n
        got = await readout(n)
        idx = mon0.check_sparse(got)
        off, last = idx[0], idx[-1]
        assert trace_si(got[0]) == 1 and got[0] & TRC_E_EXEC, f"{got[0]:#x}"   # entry 0: the trigger cycle
        assert all(trace_si(a) != trace_si(b) for a, b in zip(got, got[1:])), "two entries in a row from one state"
        for i in range(off + 1, last + 1):                          # every clock in the window: captured iff the state changed
            chg = trace_si(mon0.entries[i]) != trace_si(mon0.entries[i - 1])
            assert bool(mon0.caps[i]) == chg, f"golden clock {i - off}: captured {mon0.caps[i]}, state change {chg}"
        self.log(f"  {n} entries for {last - off + 1} clocks")

        # ---- change-only with the selected input's changes too ---------------
        self.log("change-only: states and the changes of input 2")
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_CHG | TRC_CHG_IN | TRC_INPUT(2) | TRC_TRIG_NOW)
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await activity(1000)
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_STOP)
        n = await fifo_bytes() // 2
        got = await readout(n)
        idx = mon0.check_sparse(got)
        off, last = idx[0], idx[-1]
        n_in = 0
        for i in range(off + 1, last + 1):
            chg = trace_si(mon0.entries[i]) != trace_si(mon0.entries[i - 1])
            inp = ((mon0.inputs[i] ^ mon0.inputs[i - 1]) >> 2) & 1
            n_in += inp and not chg
            assert bool(mon0.caps[i]) == bool(chg or inp), f"golden clock {i - off}: captured {mon0.caps[i]}, state {chg} input {inp}"
        assert n_in > 5, n_in                                       # input changes alone did get entries
        self.log(f"  {n} entries, {n_in} of them for an input change alone")

        # ---- second trigger condition: AND ------------------------------------
        self.log("trigger 2: in CNT_PIN AND input 2 high")
        dut.ui_in[2].value = 1
        await self.clocks(30)
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_TRIG_STATE | TRC_STATE(1) | TRC_T2_EN | TRC_T2_HIGH | TRC_T2_SEL(2))
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        dut.ui_in[2].value = 0                                      # a falling edge: CNT_PIN with input 2 low
        await self.clocks(60)
        st = await status()
        assert st & 0x7 == TRC_ST_ARMED, f"{st:#x}: triggered with the input low"
        dut.ui_in[2].value = 1                                      # rising: CNT_PIN with input 2 high
        await activity(1200)
        st = await status()
        assert st & 0x7 == TRC_ST_DONE, f"{st:#x}"
        got = await readout(8)
        off = mon0.check(got)
        assert trace_si(got[0]) == 1 and (mon0.inputs[off] >> 2) & 1 == 1, f"{got[0]:#x}"
        self.log("trigger 2: at once AND a rising edge of input 2")
        dut.ui_in[2].value = 0
        await self.clocks(30)
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_TRIG_NOW | TRC_T2_EN | TRC_T2_RISE | TRC_T2_SEL(2))
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await self.clocks(60)
        assert (await status()) & 0x7 == TRC_ST_ARMED
        dut.ui_in[2].value = 1
        await activity(1200)
        got = await readout(8)
        off = mon0.check(got)
        assert (mon0.inputs[off] >> 2) & 1 == 1 and (mon0.inputs[off - 1] >> 2) & 1 == 0
        assert trace_si(got[0]) == 0                                # WAIT sees the edge

        # ---- second trigger condition: OR -------------------------------------
        self.log("trigger 2: state 15 (never) OR in CNT_PIN")
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_TRIG_STATE | TRC_STATE(15) | TRC_T2_EN | TRC_T2_OR | TRC_T2_STATE | TRC_T2_SEL(1))
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await self.clocks(60)
        assert (await status()) & 0x7 == TRC_ST_ARMED
        await activity(1200)
        got = await readout(8)
        off = mon0.check(got)
        assert trace_si(got[0]) == 1 and trace_si(mon0.entries[off - 1]) != 1, f"{got[0]:#x}"
        self.log("trigger 2: a rising edge of input 2 OR a falling one")
        dut.ui_in[2].value = 1
        await self.clocks(30)
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_TRIG_EDGE | TRC_EDGE_RISE | TRC_INPUT(2) | TRC_T2_EN | TRC_T2_OR | TRC_T2_FALL | TRC_T2_SEL(2))
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await self.clocks(60)
        assert (await status()) & 0x7 == TRC_ST_ARMED
        dut.ui_in[2].value = 0                                      # the falling edge triggers through condition 2
        await activity(1200)
        got = await readout(8)
        off = mon0.check(got)
        assert (mon0.inputs[off] >> 2) & 1 == 0 and (mon0.inputs[off - 1] >> 2) & 1 == 1
        dut.ui_in[2].value = 0
        await self.clocks(30)

        # ---- both SRAMs as one buffer for shard 0 ----------------------------
        self.log("big buffer: 2048 entries across both SRAMs")
        await tqv.write_word_reg(REG_TRACE_CFG + SHARD1, TRC_EN)   # shard 1 asks too: it gets nothing
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_BIG | TRC_TRIG_NOW)
        assert (await status(SHARD1)) & TRC_ST_ACTIVE == 0
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)
        await activity(2200)
        st = await status()
        assert st & 0x1f == TRC_ST_ACTIVE | TRC_ST_BIG | TRC_ST_DONE, f"{st:#x}"
        assert await fifo_bytes() == TRC_ENTRIES * 2 and await fifo_bytes(SHARD1) == TRC_ENTRIES * 2
        got = await readout(TRC_ENTRIES)                                       # all of SRAM 0 through window 0
        mon0.check(got)
        mon0.check_outputs(got, chroma_edge)
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1 == 1
        mon0.check(await readout(8, SHARD1), TRC_ENTRIES)                      # SRAM 1 through window 1
        await tqv.write_word_reg(REG_TRACE_CFG, 0)
        assert (await status(SHARD1)) & TRC_ST_ACTIVE                          # shard 1 has SRAM 1 now
        await tqv.write_word_reg(REG_TRACE_CFG + SHARD1, 0)

        # ---- the SRAM FIFO while traced, and back once the trace lets go -----
        self.log("SRAM FIFO around a trace")
        await bench.disable()
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        for b in range(5):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x30 + b)
        assert await fifo_bytes(SHARD1) == 5
        # traced (a trigger that cannot fire: state 15 with the PRISM off): pushes dropped
        await tqv.write_word_reg(REG_TRACE_CFG + SHARD1, TRC_EN | TRC_TRIG_STATE | TRC_STATE(15))
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x77)
        assert await fifo_bytes(SHARD1) == 5
        await tqv.write_word_reg(REG_TRACE_CTRL + SHARD1, TRC_ARM)             # arm flushes it
        assert await fifo_bytes(SHARD1) == 0
        assert (await status(SHARD1)) & 0x1f == TRC_ST_ACTIVE | TRC_ST_ARMED
        await tqv.write_word_reg(REG_TRACE_CTRL + SHARD1, TRC_STOP)            # nothing recorded
        st = await status(SHARD1)
        assert st & 0x1f == TRC_ST_ACTIVE | TRC_ST_DONE, f"{st:#x}"
        assert await fifo_bytes(SHARD1) == 0
        await tqv.write_word_reg(REG_TRACE_CFG + SHARD1, 0)
        for b in range(3):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x40 + b)
        assert await fifo_bytes(SHARD1) == 3
        assert await tqv.read_byte_reg(REG_FIFO + SHARD1) == 0x40
        await tqv.write_word_reg(REG_CFG0 + SHARD1, 0)

        # ---- into the other SRAM: shard 0 traces into SRAM 1, its own SRAM FIFO untouched
        self.log("shard 0 traces into SRAM 1 (TRC_OTHER) while its SRAM 0 FIFO keeps its bytes")
        await tqv.write_word_reg(REG_CFG0, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        for b in range(5):
            await tqv.write_byte_reg(REG_FIFO, 0x50 + b)
        await tqv.write_word_reg(REG_TRACE_CFG, TRC_EN | TRC_OTHER | TRC_TRIG_STATE | TRC_STATE(1))
        st = await status()
        assert st & 0x1b == TRC_ST_ACTIVE, f"{st:#x}"              # (done lingers from the last trace)
        await tqv.write_byte_reg(REG_FIFO, 0x55)                 # SRAM 0 is not traced: the push lands
        assert await fifo_bytes() == 6
        await bench.enable()
        await tqv.write_word_reg(REG_TRACE_CTRL, TRC_ARM)         # arm flushes SRAM 1, not SRAM 0
        await self.clocks(40)
        assert (await status()) & TRC_ST_ARMED and await fifo_bytes() == 6
        await activity(1200)
        st = await status()
        assert st & 0x1f == TRC_ST_ACTIVE | TRC_ST_DONE, f"{st:#x}"
        assert await fifo_bytes() == 6 and await fifo_bytes(SHARD1) == TRC_ENTRIES * 2
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x77)        # SRAM 1 is traced: dropped
        assert await fifo_bytes(SHARD1) == TRC_ENTRIES * 2
        got = await readout(48, SHARD1)                          # shard 0's entries through window 1
        off = mon0.check(got)
        assert trace_si(got[0]) == 1 and got[0] & TRC_E_EXEC, f"{got[0]:#x}"
        mon0.check_outputs(got, chroma_edge)
        assert trace_si(mon0.entries[off - 1]) != 1
        assert await fifo_bytes(SHARD1) == (TRC_ENTRIES - 48) * 2
        assert await fifo_bytes() == 6                           # SRAM 0's FIFO bytes, all still there
        assert await tqv.read_byte_reg(REG_FIFO) == 0x50
        await tqv.write_word_reg(REG_TRACE_CFG, 0)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG0, 0)
        await bench.disable()

        # ---- fractured: one shard at a time (shard 0 wins), each into its own SRAM
        self.log("fractured: shard 0 then shard 1 trace the same kind of edge into their own SRAMs")
        await tqv.write_word_reg(REG_CFG1 + SHARD1, (2 << 0) | (8 << 4))
        await bench.load_fractured(chroma_edge, chroma_edge_ctrlReg, chroma_edge_pinmuxReg,
                                   chroma_edge, chroma_edge_ctrlReg, chroma_edge_pinmuxReg)
        mon1 = self.start(TraceMonitor(dut, 1))
        await self.clocks(20)
        for base in (0, SHARD1):
            await tqv.write_word_reg(REG_TRACE_CFG + base, TRC_EN | TRC_TRIG_EDGE | TRC_EDGE_ANY | TRC_INPUT(2))
        assert (await status()) & TRC_ST_ACTIVE and not (await status(SHARD1)) & TRC_ST_ACTIVE   # shard 0 wins
        gots = {}
        for base, mon in ((0, mon0), (SHARD1, mon1)):
            await tqv.write_word_reg(REG_TRACE_CTRL + base, TRC_ARM)
            await self.clocks(40)
            assert (await status(base)) & TRC_ST_ARMED
            toggle()
            for m in range(3):                                      # shard 1's host toggles: only it sees them
                await tqv.write_byte_reg(REG_TOGGLE + SHARD1, 0x00)
            await activity(1200)
            st = await status(base)
            assert st & 0x1f == TRC_ST_ACTIVE | TRC_ST_DONE, f"{base:#x}: {st:#x}"
            assert await fifo_bytes(base) == TRC_ENTRIES * 2
            got = await readout(60, base)
            mon.check(got)
            mon.check_outputs(got, chroma_edge)
            assert trace_si(got[0]) == 0
            gots[base] = got
            await tqv.write_word_reg(REG_TRACE_CFG + base, 0)          # hand over to shard 1
            if base == 0:
                assert (await status(SHARD1)) & TRC_ST_ACTIVE
        # shard 1 counted its host toggles (CNT_HOST = 2) somewhere in its trace, shard 0 never
        assert any(trace_si(e) == 2 for e in gots[SHARD1]) and not any(trace_si(e) == 2 for e in gots[0])

        await tqv.write_word_reg(REG_TRACE_CFG, 0)
        await tqv.write_word_reg(REG_TRACE_CFG + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 0)
        dut.ui_in[2].value = 0
        await bench.disable()
        await tqv.write_word_reg(REG_FRAC_CFG, 0)


class JtagMasterTest(PrismTest):
    ''' JTAG controller: TMS walks and IR / DR scans of N bits (LIMIT3)
        from FIFO B with the TDO bits back in FIFO A, against a TAP model:
        reset, IDCODE, an IR scan, a 20-bit register written and read
        back (a partial last byte), BYPASS, and a 300-bit register scanned
        in three chained operations (the first two stay in Shift-DR). '''
    name = "jtag_master Chroma (TAP walks, IR / DR scans)"
    HALF = int(os.environ.get("JTAG_HALF", 3))       # TCK half period in clocks

    async def run(self):
        tqv, bench, dut, HALF = self.tqv, self.bench, self.dut, self.HALF
        T = JtagTap
        await tqv.write_byte_reg(REG_HOST, 0x00)
        tap = self.start(JtagTap(dut))
        sync = int(os.environ.get("JTAG_SYNC", 0))                           # CFG0[19:18]: 0 = two flops, 1 = one, 2 = raw
        await bench.load_chroma(chroma_jtag_master, chroma_jtag_master_ctrlReg | (sync << 18), chroma_jtag_master_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B: the bytes to shift out
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG1, 8)                                 # in_prev0 <- host_in[0]
        await tqv.write_word_reg(REG_PRELOAD, HALF - 1)
        self.mode = 0

        async def op(value, nbits, walk=False, stay=False):
            ''' One operation of `nbits`: `value` out LSB first; the TDO bits as an integer '''
            mode = 2 if walk else 0
            if mode != self.mode:
                host = await tqv.read_byte_reg(REG_HOST)
                await tqv.write_byte_reg(REG_HOST, (host & 1) | mode)         # host_in[1], [0] kept
                self.mode = mode
            await tqv.write_byte_reg(REG_LIMIT3, nbits - 1)
            await tqv.write_byte_reg(REG_COMPARE, 1 if stay else 0)
            nbytes = (nbits + 7) // 8
            for k in range(nbytes):
                await tqv.write_byte_reg(REG_FIFO + SHARD1, (value >> (8 * k)) & 0xFF)
            before = tap.tcks
            await tqv.write_byte_reg(REG_TOGGLE, 0)                           # go
            for _ in range(nbits * 2 * HALF // 8 + 40):
                if await bench.irq():
                    break
                await self.clocks(8)
            assert await bench.irq(), f"no interrupt, state {await bench.curr_state()}"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            assert await bench.curr_state() == 0
            assert tap.tcks - before == nbits, f"{tap.tcks - before} TCKs for {nbits} bits"
            count = (await tqv.read_word_reg(REG_FIFO_ST) >> 8) & 0x3FFF
            assert count == nbytes, f"{count} bytes in FIFO A, {nbytes} expected"
            got = 0
            for k in range(nbytes):
                b = await tqv.read_byte_reg(REG_FIFO)
                if k == nbytes - 1 and nbits % 8:
                    b >>= 8 - nbits % 8                                       # a partial byte sits at the top
                got |= b << (8 * k)
            return got

        async def shift_dr():
            await op(0b001, 3, walk=True)                                     # Select-DR, Capture-DR, Shift-DR
            assert tap.state == T.SH_DR, tap.state

        async def shift_ir():
            await op(0b0011, 4, walk=True)                                    # Select-DR, Select-IR, Capture-IR, Shift-IR
            assert tap.state == T.SH_IR, tap.state

        async def to_idle():
            await op(0b01, 2, walk=True)                                      # Update, Run-Test/Idle
            assert tap.state == T.RTI, tap.state

        async def set_ir(ir):
            await shift_ir()
            got = await op(ir, T.IR_LEN)
            assert tap.state == T.EX1_IR
            await to_idle()
            assert tap.ir == ir
            return got

        self.log("reset: five TMS ones, then Run-Test/Idle")
        tap.state = T.SH_DR                                                   # from anywhere
        await op(0b011111, 6, walk=True)
        assert tap.state == T.RTI and T.TLR in tap.trail, tap.trail
        assert tap.ir == T.IDCODE

        self.log("IDCODE: 32 bits")
        await shift_dr()
        got = await op(0, 32)
        assert got == tap.idcode, hex(got)
        assert tap.state == T.EX1_DR                                          # TMS rose on the last bit
        await to_idle()

        self.log("IR scan: USER")
        assert await set_ir(T.USER) == 0b0001                                 # the IR's capture value

        self.log("20-bit register: written, the old value comes back")
        await shift_dr()
        got = await op(0xABCDE, 20)
        assert got == 0x5A5A5, hex(got)
        await to_idle()
        assert tap.user == 0xABCDE and tap.updates[-1] == (T.USER, 0xABCDE), tap.updates[-1:]
        await shift_dr()
        got = await op(0x12345, 20)
        assert got == 0xABCDE, hex(got)
        await to_idle()
        assert tap.user == 0x12345

        self.log("BYPASS: one bit of delay")
        await set_ir(0xF)
        await shift_dr()
        got = await op(0x1A5, 9)
        assert got == (0x1A5 << 1) & 0x1FF, hex(got)                          # the bypass bit captures 0
        await to_idle()

        self.log("300-bit register in three chained operations")
        await set_ir(T.LONG)
        old = tap.long
        new = int.from_bytes(bytes((i * 37 + 11) & 0xFF for i in range(38)), 'little') & ((1 << 300) - 1)
        await shift_dr()
        got = await op(new & ((1 << 128) - 1), 128, stay=True)
        assert tap.state == T.SH_DR                                           # no exit: TMS stayed low
        got |= await op((new >> 128) & ((1 << 128) - 1), 128, stay=True) << 128
        assert tap.state == T.SH_DR
        got |= await op(new >> 256, 44) << 256
        assert tap.state == T.EX1_DR
        assert got == old, hex(got ^ old)
        await to_idle()
        assert tap.long == new, hex(tap.long ^ new)

        self.log("FIFO B runs dry: the operation ends early")
        await tqv.write_byte_reg(REG_HOST, (await tqv.read_byte_reg(REG_HOST) & 1) | 2)
        self.mode = 2
        await tqv.write_byte_reg(REG_LIMIT3, 15)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, 0x00)                     # one byte for a 16-bit walk (TMS 0: stays idle)
        before = tap.tcks
        await tqv.write_byte_reg(REG_TOGGLE, 0)
        await self.clocks(16 * 2 * HALF + 60)
        assert await bench.irq() and await bench.curr_state() == 0
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert tap.tcks - before == 8, tap.tcks - before
        assert await tqv.read_byte_reg(REG_COUNT3) == 8
        assert await tqv.read_byte_reg(REG_FIFO) == 0xFF                      # TDO released: ones
        assert tap.state == T.RTI

        assert tap.unstable == 0, f"{tap.unstable} rising edges without TMS / TDI setup"
        await bench.disable()


class SpwTxTest(PrismTest):
    ''' SpaceWire transmitter: Data-Strobe bits of exactly one bit-clock
        period, NULLs while idle, an FCT per host request, data characters
        from the FIFO under credit (count2 FCTs of eight characters each),
        EOP / EEP on request, the parity of every character; a decoder model
        recovers the bits from the edges of D xor S.  Unfractured the host
        writes the credit into COUNT2. '''
    name = "spw_tx Chroma (SpaceWire transmitter)"
    BIT = int(os.environ.get("SPW_BIT", 6))          # clocks per bit
    FRACTURED = False

    async def credit(self, fcts):
        ''' `fcts` more FCTs of credit: the host adds them to COUNT2 (no character is using one up meanwhile) '''
        have = await self.tqv.read_byte_reg(REG_COUNT2 + self.base)
        await self.tqv.write_byte_reg(REG_COUNT2 + self.base, have + fcts)

    async def load(self):
        await self.bench.load_chroma(chroma_spw_tx, chroma_spw_tx_ctrlReg, chroma_spw_tx_pinmuxReg)

    async def run(self):
        tqv, bench, dut, BIT = self.tqv, self.bench, self.dut, self.BIT
        self.base = base = SHARD1 if self.FRACTURED else 0
        irq_mask, irq_clr = (IRQ1_MASK, REG_INT_CLR1) if self.FRACTURED else (IRQ0_MASK, REG_INT_CLR0)
        for b in (0, SHARD1):
            await tqv.write_byte_reg(REG_HOST + b, 0x00)
            await tqv.write_word_reg(REG_FIFO_ST + b, 0)
            await tqv.write_byte_reg(REG_COUNT2 + b, 0)                       # no credit yet
        await tqv.write_word_reg(REG_CFG1, 8 | (9 << 4))                      # in_prev0 / 1 <- host_in[0] / [1]
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 8 | (9 << 4))
        await tqv.write_word_reg(REG_CFG2 + base, (7 << 8) | (14 << 12))      # inputs 18, 19 = comm[2] (the ESC's mark), flag2
        await tqv.write_word_reg(REG_CONST + base, 0x030B1F00)                # K3 FCT, K2 EOP, K1 ESC + mark, K0 data prefix
        await tqv.write_word_reg(REG_CRC_POLY + base, 0x80)                   # CRC8 with x^8 + x^7: the parity
        await tqv.write_word_reg(REG_CRC_EXP + base, 0)
        await tqv.write_word_reg(REG_PRELOAD + base, BIT - 1)
        await tqv.write_byte_reg(REG_COMPARE + base, 1)                       # credit: count2 >= 1
        await tqv.write_byte_reg(REG_LIMIT3 + base, 7)                        # eight characters per FCT
        dec = self.start(spw.SpwDecoder(dut))
        self.host = 0
        self.seen = 0

        async def news(clocks):
            ''' Run, then the events since the last call; the stream must stay clean '''
            await self.clocks(clocks)
            events, errors = dec.decode()
            assert not errors, errors
            assert dec.both == 0, f"D and S changed together {dec.both} times"
            bad = [p for p in dec.periods() if p != BIT]
            assert not bad, f"bit periods other than {BIT} clocks: {bad[:8]}"
            new, self.seen = events[self.seen:], len(events)
            return new

        async def until(done, bits=200):
            ''' Run until done(events so far in this call) holds; the events '''
            new = []
            for _ in range(bits // 4):
                new += await news(4 * BIT)
                if done(new):
                    return new + await news(12 * BIT)                         # and what follows it
            assert False, f"not within {bits} bits: {new}"

        async def toggle(bit):
            self.host ^= 1 << bit
            await tqv.write_byte_reg(REG_HOST + base, self.host)

        def data(new):
            return [e[1] for e in new if isinstance(e, tuple) and e[0] == 'DATA']

        async def push(values):
            ''' Into the FIFO, no faster than the link takes them '''
            for b in values:
                for _ in range(200):
                    if fifo_count(await tqv.read_word_reg(REG_FIFO_ST + base)) < 12:
                        break
                    await self.clocks(4 * BIT)
                await tqv.write_byte_reg(REG_FIFO + base, b)

        self.log("the link starts from D = S = 0: a NULL, the first FCT, NULLs")
        await self.load()
        new = await news(60 * BIT)
        assert dec.first == (0, 0), dec.first
        assert dec.bits[:8] == [0, 1, 1, 1, 0, 1, 0, 0], dec.bits[:8]          # the NULL of the standard
        assert len(new) >= 5 and new[:2] == ['NULL', 'FCT'] and set(new[2:]) == {'NULL'}, new

        self.log("an FCT for the host")
        await toggle(1)
        new = await until(lambda n: 'FCT' in n)
        assert new.count('FCT') == 1 and set(new) == {'NULL', 'FCT'}, new
        await toggle(1)
        new = await until(lambda n: 'FCT' in n)                               # a request is taken between two characters:
        await toggle(1)                                                       # the next one only after that
        new += await until(lambda n: 'FCT' in n)
        assert new.count('FCT') == 2 and set(new) == {'NULL', 'FCT'}, new

        self.log("data waits for credit")
        packet = [0x00, 0xFF, 0x01, 0x80, 0x5A]
        await push(packet)
        new = await news(40 * BIT)
        assert set(new) == {'NULL'}, new
        await self.credit(1)                                                  # one FCT: eight characters
        new = await until(lambda n: len(data(n)) == len(packet))
        assert [e for e in new if e != 'NULL'] == [('DATA', b) for b in packet], new

        self.log("EOP on request, with the interrupt")
        await tqv.write_byte_reg(irq_clr, 0x80)
        assert not await bench.irq(irq_mask)
        await toggle(0)
        new = await until(lambda n: 'EOP' in n)
        assert new.count('EOP') == 1 and set(new) == {'NULL', 'EOP'}, new
        assert await bench.irq(irq_mask)
        await tqv.write_byte_reg(irq_clr, 0x80)
        assert await tqv.read_byte_reg(REG_COUNT3 + base) == 6                # five data characters and the EOP
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 1

        self.log("the credit runs out after eight characters")
        more = [0xA5, 0x3C, 0x7E, 0x11, 0xEE]
        await push(more)
        new = await until(lambda n: len(data(n)) == 2) + await news(40 * BIT)
        assert data(new) == more[:2], new                                     # characters seven and eight
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 0
        assert await tqv.read_byte_reg(REG_COUNT3 + base) == 0
        await toggle(1)                                                       # FCTs need no credit
        new = await until(lambda n: 'FCT' in n)
        assert new.count('FCT') == 1 and not data(new), new
        await self.credit(2)                                                  # two more FCTs
        new = await until(lambda n: len(data(n)) == 3)
        assert data(new) == more[2:], new
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 2

        self.log("EEP instead of EOP: K2")
        await tqv.write_word_reg(REG_CONST + base, 0x03071F00)
        await toggle(0)
        new = await until(lambda n: 'EEP' in n)
        assert new.count('EEP') == 1 and 'EOP' not in new, new
        await tqv.write_word_reg(REG_CONST + base, 0x030B1F00)

        self.log("a packet of 40 bytes, the FIFO refilled on the way")
        await self.credit(7)                                                  # seven FCTs at once: all the standard allows
        assert await tqv.read_byte_reg(REG_COUNT2 + base) == 9
        packet = [(i * 29 + 7) & 0xFF for i in range(40)]
        before = len(data(dec.decode()[0]))
        await push(packet)
        for _ in range(100):
            await news(8 * BIT)
            if len(data(dec.decode()[0])) - before == len(packet):
                break
        got = data(dec.decode()[0])[before:]
        assert got == packet, [hex(v) for v in got]
        await toggle(0)
        new = await until(lambda n: 'EOP' in n)
        assert new.count('EOP') == 1 and not data(new), new
        self.log(f"    {len(dec.bits)} bits, {self.seen} characters, every period {BIT} clocks")
        await bench.disable()
        await tqv.write_word_reg(REG_FRAC_CFG, 0)


class SpwTxFracturedTest(SpwTxTest):
    ''' The same transmitter on shard 1 of the fractured PRISM, its 13
        states in one bank; shard 0 runs a stub that sets the semaphore
        COUNT2 times, two clocks apart, on a toggle of its host_in[0], as a
        receiver does for every FCT it decodes.  The sampler counts the
        semaphore's edges into the transmitter's count2: the credit. '''
    name = "spw_tx Chroma on one shard, credit by semaphore"
    FRACTURED = True

    async def credit(self, fcts):
        ''' A burst of `fcts` semaphores from the stub; count2 must rise by as many '''
        tqv = self.tqv
        before = await tqv.read_byte_reg(REG_COUNT2 + self.base)
        used = await tqv.read_byte_reg(REG_COUNT3 + self.base)
        await tqv.write_byte_reg(REG_COUNT2, fcts)                            # the stub's own count
        self.stub_host ^= 1
        await tqv.write_byte_reg(REG_HOST, self.stub_host)
        await self.clocks(4 * fcts + 40)
        assert await tqv.read_byte_reg(REG_COUNT2) == 0
        after = await tqv.read_byte_reg(REG_COUNT2 + self.base)
        # characters that went out meanwhile may have used one FCT up
        spent = 1 if await tqv.read_byte_reg(REG_COUNT3 + self.base) < used else 0
        assert after == before + fcts - spent, (before, fcts, spent, after)

    async def load(self):
        tqv = self.tqv
        self.stub_host = 0
        await tqv.write_byte_reg(REG_COMPARE, 1)                              # the stub: while count2 >= 1
        await tqv.write_word_reg(REG_CFG3 + self.base, CFG3_SMP_EN | CFG3_SMP_SRC(24) | CFG3_SMP_RISE | CFG3_SMP_CNT2)
        await self.bench.load_fractured(chroma_spw_fct_stub, chroma_spw_fct_stub_ctrlReg, chroma_spw_fct_stub_pinmuxReg,
                                        chroma_spw_tx, chroma_spw_tx_ctrlReg, chroma_spw_tx_pinmuxReg)

    async def run(self):
        await super().run()
        await self.tqv.write_word_reg(REG_CFG3 + SHARD1, 0)


class SpwRxTest(PrismTest):
    ''' SpaceWire receiver on shard 0 (D on ui_in[1], S on ui_in[2]) fed by
        an encoder model, the transmitter on shard 1: the receiver waits for
        a quiet line and the first bit, the transmitter for the receiver
        (a NULL, then the link's first FCT); FCTs into the transmitter's
        credit, packets into the FIFO with their ends escaped, NULLs and
        FCTs inside a packet; then every link error (parity on data, on
        control, on a NULL, anything but an FCT after an ESC, a time-code,
        the lines stopping): interrupt, one more link lost, the transmitter
        silent, and a new link without the host touching the PRISM. '''
    name = "spw_rx Chroma (SpaceWire receiver, the link's passive end)"
    BIT = int(os.environ.get("SPW_BIT", 6))          # clocks per bit of the other end
    TX_BIT = max(BIT, 6)                             # ours: the transmitter's minimum is 6
    ESC_BYTE = 0xF0
    TIMEOUT = 51                                     # 850 ns at 60 MHz
    QUIET, FIRST = 0, 1                              # the receiver's states without a link

    async def configure(self):
        tqv, BIT = self.tqv, self.BIT
        for b in (0, SHARD1):
            await tqv.write_byte_reg(REG_HOST + b, 0x00)
            await tqv.write_word_reg(REG_FIFO_ST + b, 0)
            await tqv.write_byte_reg(REG_COUNT2 + b, 0)
            await tqv.write_byte_reg(REG_COUNT3 + b, 0)
            await tqv.write_word_reg(REG_CRC_POLY + b, 0x80)                  # CRC8 with x^8 + x^7: the parity
            await tqv.write_word_reg(REG_CRC + b, 0)
        # the receiver, shard 0
        await tqv.write_word_reg(REG_CFG2, 15 | (12 << 4) | (11 << 8) | (13 << 12))   # edge pending, comm[7], comm[6], comm == K3
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(1) | CFG3_SMP_DS | CFG3_SMP_TIMER | CFG3_SMP_CNT2)
        await tqv.write_byte_reg(REG_COMPARE, 8)                              # the bits of a data character
        await tqv.write_word_reg(REG_CONST, (self.ESC_BYTE << 24) | 0x010000)  # K3 escape, K2 EEP, K0 EOP
        await tqv.write_word_reg(REG_CRC_EXP, 0x80)                           # odd
        await tqv.write_word_reg(REG_PRELOAD, self.TIMEOUT - 1)
        # the transmitter, shard 1
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 8 | (9 << 4))
        await tqv.write_word_reg(REG_CFG2 + SHARD1, (7 << 8) | (14 << 12))
        await tqv.write_word_reg(REG_CFG3 + SHARD1, CFG3_SMP_EN | CFG3_SMP_SRC(24) | CFG3_SMP_RISE | CFG3_SMP_CNT2)
        await tqv.write_word_reg(REG_CONST + SHARD1, 0x030B1F00)
        await tqv.write_word_reg(REG_CRC_EXP + SHARD1, 0)
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, self.TX_BIT - 1)
        await tqv.write_byte_reg(REG_COMPARE + SHARD1, 1)
        await tqv.write_byte_reg(REG_LIMIT3 + SHARD1, 7)
        self.host = 0

    async def load(self):
        await self.bench.load_fractured(chroma_spw_rx, chroma_spw_rx_ctrlReg, chroma_spw_rx_pinmuxReg,
                                        chroma_spw_tx, chroma_spw_tx_ctrlReg, chroma_spw_tx_pinmuxReg)

    async def unload(self):
        tqv, dut = self.tqv, self.dut
        await self.bench.disable()
        for b in (0, SHARD1):
            await tqv.write_word_reg(REG_CFG3 + b, 0)
            await tqv.write_word_reg(REG_CFG2 + b, 0)
            await tqv.write_byte_reg(REG_HOST + b, 0)
        await tqv.write_word_reg(REG_FRAC_CFG, 0)
        dut.ui_in[1].value = 0
        dut.ui_in[2].value = 0

    async def toggle(self, bit):
        ''' A request to the transmitter: 1 an FCT, 0 an EOP '''
        self.host ^= 1 << bit
        await self.tqv.write_byte_reg(REG_HOST + SHARD1, self.host)

    async def fifo(self):
        tqv = self.tqv
        return [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(await tqv.read_word_reg(REG_FIFO_ST)))]

    async def lost(self):
        ''' Links the receiver has lost '''
        return await self.tqv.read_byte_reg(REG_COUNT3)

    async def credit(self):
        return await self.tqv.read_byte_reg(REG_COUNT2 + SHARD1)

    async def run(self):
        tqv, bench, dut, BIT = self.tqv, self.bench, self.dut, self.BIT
        E = self.ESC_BYTE
        await self.configure()
        enc = spw.SpwEncoder(dut, BIT)
        dec = spw.SpwDecoder(dut)
        self.tasks += [enc, dec]

        async def packet(stream, settle=6):
            ''' Send it, then what the FIFO holds '''
            await enc.send(stream)
            await self.clocks(settle * BIT)
            return await self.fifo()

        self.log("no link: the receiver waits, the transmitter is silent")
        await self.load()
        dec.start()
        await self.clocks(6 * self.TIMEOUT)
        assert await bench.curr_state() == self.FIRST and await bench.curr_state(1) == 0
        assert dec.bits == [] and dec.lines() == (0, 0)
        assert not await bench.irq() and await self.lost() == 0

        self.log("the link comes in: the transmitter answers with a NULL and the FCT")
        enc.start()
        await self.clocks(100 * BIT)
        events, errors = dec.decode()
        assert not errors and dec.both == 0, errors
        assert events[:3] == ['NULL', 'FCT', 'NULL'] and set(events[2:]) == {'NULL'}, events[:6]
        assert [p for p in dec.periods() if p != self.TX_BIT] == []
        assert not await bench.irq() and await self.lost() == 0
        assert await self.fifo() == [] and await self.credit() == 0

        self.log("FCTs are the transmitter's credit")
        await enc.send(['FCT'] * 3)
        await self.clocks(6 * BIT)
        assert await self.credit() == 3, await self.credit()
        await enc.send(['FCT', 'NULL', 'FCT', 'FCT', 'FCT'])
        await self.clocks(6 * BIT)
        assert await self.credit() == 7, await self.credit()

        self.log("a packet, the escape value in its data")
        data = [0x00, 0xFF, E, 0x5A, 0x01, 0x80, E, E]
        stream = [('DATA', b) for b in data] + ['EOP']
        got = await packet(stream)
        assert got == spw.escaped(stream, E), f"{[hex(v) for v in got]} expected {[hex(v) for v in spw.escaped(stream, E)]}"
        assert await bench.irq()
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("EEP; NULLs and an FCT inside a packet")
        stream = [('DATA', 0x11), 'NULL', ('DATA', 0x22), 'FCT', 'NULL', ('DATA', 0x33), 'EEP']
        got = await packet(stream)
        assert got == [0x11, 0x22, 0x33, E, 0x01], [hex(v) for v in got]
        assert await self.credit() == 8
        assert await bench.irq()
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("two packets back to back, an empty one between them")
        stream = [('DATA', 0xA1), ('DATA', 0xA2), 'EOP', 'EOP', ('DATA', 0xB1), 'EOP']
        got = await packet(stream)
        assert got == [0xA1, 0xA2, E, 0, E, 0, 0xB1, E, 0], [hex(v) for v in got]
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert await self.lost() == 0
        events, errors = dec.decode()
        assert not errors and events.count('FCT') == 1, errors                # the transmitter: NULLs all along

        async def error(what, stream, keeps, before=None):
            ''' The stream ends in an error: interrupt, one more link lost, only `keeps` in the
                FIFO, the transmitter silent; then the next link, with nothing done to the PRISM '''
            self.log(f"error: {what}")
            if before is None:
                before = await self.lost()
            if stream is not None:
                await enc.send(stream)
            for _ in range(40):
                if await self.lost() != before:
                    break
                await self.clocks(BIT)
            assert await self.lost() == before + 1, f"{await self.lost()} links lost, state {await bench.curr_state()}"
            assert await bench.irq()
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            got = await self.fifo()
            assert got == keeps, [hex(v) for v in got]
            await self.clocks(12 * self.TX_BIT)                               # the transmitter: to the end of its NULL
            assert dec.lines() == (0, 0) and await bench.curr_state(1) == 0, (dec.lines(), await bench.curr_state(1))
            assert dec.both == 0
            await self.clocks(20 * BIT)
            assert await self.lost() == before + 1 and await self.fifo() == []    # what is on the line is left alone
            assert await bench.curr_state() == (self.QUIET if enc.running else self.FIRST)
            # the other end notices the silence and starts again; lines that were left
            # standing come down first, which is one more link that comes to nothing
            standing = not enc.running and (enc.D, enc.S) != (0, 0)
            enc.restart()
            await self.clocks(3 * self.TIMEOUT)
            assert await bench.curr_state() == self.FIRST
            assert await self.lost() == before + (2 if standing else 1)
            before = await self.lost() - 1
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            dec.restart()
            enc.start()
            got = await packet(['NULL', 'NULL', ('DATA', 0x77), 'EOP'], settle=40)
            assert got == [0x77, E, 0], [hex(v) for v in got]
            assert await self.lost() == before + 1 and await self.credit() == 0
            events, errors = dec.decode()
            assert not errors and events[:2] == ['NULL', 'FCT'] and set(events[2:]) == {'NULL'}, (errors, events[:6])
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        await error("parity of a data character", [('DATA', 0x42), ('BAD', ('DATA', 0x33)), ('DATA', 0x44)], [0x42])
        await error("parity of a control character", [('DATA', 0x42), ('BAD', 'FCT')], [0x42])
        await error("parity of a NULL", [('BAD', 'NULL')], [])
        await error("ESC, then EOP", ['ESC', 'EOP'], [])
        await error("ESC, then ESC", ['ESC', 'ESC'], [])
        await error("a time-code (not taken)", [('TIME', 0x15)], [])

        before = await self.lost()
        await enc.send([('DATA', 0x55)])
        enc.stop()                                                            # the lines stop where they are
        await error("disconnect", None, [0x55], before)

        self.log("enabled with the line busy: nothing until it has been quiet")
        await bench.disable()
        lost = await self.lost()
        await enc.send(['FCT', ('DATA', 0x66), 'EOP'])
        await bench.enable()                                                  # in the middle of the NULLs
        await enc.send(['FCT', ('DATA', 0x67), 'EOP', 'NULL', 'NULL'])
        assert await bench.curr_state() == self.QUIET and await bench.curr_state(1) == 0
        assert await self.fifo() == [] and await self.credit() == 0 and await self.lost() == lost
        assert not await bench.irq() and dec.lines() == (0, 0)
        enc.restart()
        await self.clocks(2 * self.TIMEOUT)
        dec.restart()
        enc.start()
        got = await packet(['FCT', ('DATA', 0x99), 'EOP'], settle=40)
        assert got == [0x99, E, 0], [hex(v) for v in got]
        assert await self.credit() == 1 and await self.lost() == lost

        enc.stop()
        dec.stop()
        await self.unload()


class SpwLinkTest(SpwRxTest):
    ''' A SpaceWire link: the two chromas (receiver on shard 0, transmitter
        on shard 1) against the other end, a model of the standard's link
        state machine that starts the link.  The link reaches Run on the
        first attempt, packets go both ways under the credit of the FCTs,
        a parity error from the other end and the other end switched off
        and on take the link down, and it forms again with nothing done by
        the host. '''
    name = "SpaceWire link: the passive end against the standard's state machine"

    async def run(self):
        tqv, bench, dut, BIT = self.tqv, self.bench, self.dut, self.BIT
        E = self.ESC_BYTE
        US = 60                                                               # clocks per microsecond
        await self.configure()
        peer = spw.SpwPeer(dut, BIT, grant=2, disconnect=self.TIMEOUT)
        self.tasks.append(peer)

        async def up(within_us, since):
            ''' The clock at which the other end reached Run '''
            for _ in range(within_us):
                if peer.runs(since):
                    return peer.runs(since)[0]
                await self.clocks(US)
            assert False, f"no link in {within_us} us: {peer.history[-8:]}"

        async def push(values):
            for b in values:
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)

        async def received(n, within=400):
            ''' Wait until the other end has n packets '''
            for _ in range(within):
                if len(peer.packets) >= n:
                    return
                await self.clocks(BIT * 4)
            assert False, f"{len(peer.packets)} packets, {n} expected; {peer.errors[-3:]} {peer.history[-4:]}"

        self.log("the link: ErrorReset, ErrorWait, Started, Connecting, Run")
        await self.load()
        peer.start()
        t = await up(200, 0)
        states = [st for _, st, _ in peer.history]
        assert states == ['ErrorReset', 'ErrorWait', 'Ready', 'Started', 'Connecting', 'Run'], peer.history
        started = [c for c, st, _ in peer.history if st == 'Started'][0]
        self.log(f"    Run {(t - started) / US:.1f} us after the other end's first NULL")
        assert t - started < 12.8 * US
        await self.clocks(20 * BIT)
        assert await self.credit() == 2 and peer.tx_credit == 8               # its two FCTs, our one
        assert not await bench.irq() and await self.lost() == 0 and not peer.errors

        self.log("a packet to the other end")
        data = [0x53, 0x70, 0x57, E, 0x00, 0xFF, 0x80]
        await push(data)
        await self.clocks(12 * len(data) * BIT)
        await self.toggle(0)                                                  # EOP
        await received(1)
        assert peer.packets[0] == data + ['EOP'], peer.packets
        assert await bench.irq(IRQ1_MASK)
        await tqv.write_byte_reg(REG_INT_CLR1, 0x80)
        assert await self.credit() == 1                                       # eight characters: one FCT used

        self.log("a packet from the other end, inside the credit of our FCT")
        back = [0xC0, E, 0xC2, 0x01, 0x02]
        peer.send([('DATA', b) for b in back] + ['EOP'])
        await self.clocks((10 * len(back) + 30) * BIT)
        got = await self.fifo()
        assert got == spw.escaped([('DATA', b) for b in back] + ['EOP'], E), [hex(v) for v in got]
        assert await bench.irq(IRQ0_MASK)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert peer.tx_credit == 2

        self.log("it waits for our next FCT")
        peer.send([('DATA', b) for b in (1, 2, 3, 4)] + ['EOP'])
        await self.clocks(80 * BIT)
        assert await self.fifo() == [1, 2] and peer.tx_credit == 0
        await self.toggle(1)                                                  # the host has room again
        await self.clocks(80 * BIT)
        assert await self.fifo() == [3, 4, E, 0] and peer.tx_credit == 5
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert not peer.errors and await self.lost() == 0

        self.log("a parity error from the other end: both ends start again")
        mark = peer.clock
        peer.bad_parity = 1
        t = await up(200, mark + 1)
        self.log(f"    Run again {(t - mark) / US:.1f} us after the error")
        assert await self.lost() == 1 and await bench.irq(IRQ0_MASK)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert [e[2] for e in peer.errors] == ['disconnect'], peer.errors     # it saw our silence
        after = [st for c, st, _ in peer.history if c > mark]
        assert after == ['ErrorReset', 'ErrorWait', 'Ready', 'Started', 'Connecting', 'Run'], peer.history[-8:]
        await self.clocks(20 * BIT)
        assert await self.credit() == 2 and peer.tx_credit == 8               # credit from zero on both sides
        lost = await self.lost()

        self.log("the link works again")
        await push([0xAA, 0x55])
        await self.clocks(40 * BIT)
        await self.toggle(0)
        await received(2)
        assert peer.packets[1] == [0xAA, 0x55, 'EOP'], peer.packets
        peer.send([('DATA', 0x5A), 'EEP'])
        await self.clocks(60 * BIT)
        assert await self.fifo() == [0x5A, E, 1]
        assert await self.lost() == lost and len(peer.errors) == 1

        self.log("the other end is switched off, and on again")
        peer.enabled = False
        peer._enter('ErrorReset', 'switched off')
        await self.clocks(4 * self.TIMEOUT)
        assert await self.lost() == lost + 1 and await bench.curr_state() == self.FIRST
        await self.clocks(10 * BIT)
        assert await bench.curr_state(1) == 0                                 # the transmitter stopped too
        uo = int(dut.uo_out.value)
        assert (uo >> 1) & 3 == 0
        mark = peer.clock
        peer.enabled = True
        await up(200, mark)
        await self.clocks(20 * BIT)
        assert await self.credit() == 2 and await self.lost() == lost + 1, (await self.credit(), await self.lost(), peer.history[-6:])

        self.log("links lost at every point of a NULL: the next one always forms")
        for k in range(1, 9):
            await self.clocks((8 * 3 + k) * BIT - (peer.clock % (8 * BIT)))   # a different bit of the NULL each time
            mark = peer.clock
            peer.enabled = False
            peer._enter('ErrorReset', 'switched off')
            await self.clocks(4 * self.TIMEOUT)
            peer.enabled = True
            await up(200, mark)
            await self.clocks(20 * BIT)
            assert await self.credit() == 2, (k, await self.credit(), peer.history[-6:])
        assert len([e for e in peer.errors if e[2] != 'disconnect']) == 0, peer.errors

        peer.stop()
        await self.unload()


class SwdHostTest(PrismTest):
    ''' SWD host against a target model: the line reset, DPIDR, registers
        written and read back, a WAIT and a FAULT (no data phase), a target
        that is not there, a write with the wrong parity, a request the
        target does not answer; the clocks of every operation counted and
        the line never driven from both ends. '''
    name = "swd_host Chroma (Serial Wire Debug)"
    HALF = int(os.environ.get("SWD_HALF", 3))        # SWCLK half period in clocks

    async def run(self):
        tqv, bench, dut, HALF = self.tqv, self.bench, self.dut, self.HALF
        T = SwdTarget
        await tqv.write_byte_reg(REG_HOST, 0x00)
        target = self.start(SwdTarget(dut))
        await tqv.write_word_reg(REG_CFG1, 8)                                 # in_prev0 <- host_in[0]
        await tqv.write_word_reg(REG_CFG2, (10 << 4) | (11 << 8) | (12 << 12))   # inputs 17-19 = comm[5], [6], [7]: the ACK
        await tqv.write_word_reg(REG_CONST, 0x2002FF00)                       # K3 32, K2 2, K1 0xFF
        await tqv.write_word_reg(REG_PRELOAD, HALF - 1)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B: the bytes to send
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        sync = int(os.environ.get("SWD_SYNC", 0))                            # CFG0[19:18]: 0 = two flops, 1 = one, 2 = raw
        await bench.load_chroma(chroma_swd_host, chroma_swd_host_ctrlReg | (sync << 18), chroma_swd_host_pinmuxReg)
        await tqv.write_byte_reg(REG_COMM, 0xFF)                              # the line idles high
        self.host = 0
        await self.clocks(8)
        uo = int(dut.uo_out.value)
        assert (uo >> 1) & 7 == 0b111, bin(uo)                                # SWCLK high, SWDIO high and driven

        async def go(nbits, clocks):
            ''' Start what is set up and wait for its interrupt; the clocks it made '''
            before = target.clocks
            await tqv.write_byte_reg(REG_LIMIT3, nbits - 1)
            await tqv.write_byte_reg(REG_TOGGLE, 0)
            for _ in range(clocks * 2 * HALF // 8 + 60):
                if await bench.irq():
                    break
                await self.clocks(8)
            assert await bench.irq(), f"no interrupt, state {await bench.curr_state()}"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            assert await bench.curr_state() == 0
            assert target.fights == 0, f"the line was driven from both ends in {target.fights} clocks"
            uo = int(dut.uo_out.value)
            assert (uo >> 1) & 7 == 0b111, bin(uo)                            # back to idle
            return target.clocks - before

        async def raw(value, nbits):
            await tqv.write_byte_reg(REG_COMPARE, 1)
            for k in range((nbits + 7) // 8):
                await tqv.write_byte_reg(REG_FIFO + SHARD1, (value >> (8 * k)) & 0xFF)
            made = await go(nbits, nbits)
            assert made == nbits, f"{made} clocks for {nbits} bits"
            assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST)) == 0

        async def transfer(ap, read, addr, data=0, parity=None):
            ''' (ACK, data read or None, its parity ok); the clocks are checked against the ACK '''
            await tqv.write_byte_reg(REG_COMPARE, 0)
            if (self.host >> 1) != read:
                self.host = (self.host & 1) | (read << 1)
                host = await tqv.read_byte_reg(REG_HOST)
                await tqv.write_byte_reg(REG_HOST, (host & 1) | (read << 1))
            await tqv.write_byte_reg(REG_FIFO + SHARD1, T.request(ap, read, addr))
            if not read:
                for k in range(4):
                    await tqv.write_byte_reg(REG_FIFO + SHARD1, (data >> (8 * k)) & 0xFF)
                await tqv.write_byte_reg(REG_FIFO + SHARD1, T.parity(data) if parity is None else parity)
            made = await go(8, 46)
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(await tqv.read_word_reg(REG_FIFO_ST)))]
            ack = got[0] >> 5
            assert made == (46 if ack == T.OK else 13), f"{made} clocks, ACK {ack}"
            left = fifo_count(await tqv.read_word_reg(REG_FIFO_ST + SHARD1))
            if ack == T.OK and read:
                assert len(got) == 6 and left == 0, (got, left)
                value = sum(b << (8 * k) for k, b in enumerate(got[1:5]))
                return ack, value, (got[5] >> 7) == T.parity(value)
            assert len(got) == 1, got
            assert left == (0 if ack == T.OK or read else 5), left           # the data of a write not made stays
            if left:
                await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
            return ack, None, None

        self.log("line reset: 56 ones, 8 idle clocks")
        await raw((1 << 56) - 1, 64)
        assert target.resets == 1 and target.state == 'idle'

        self.log("DPIDR")
        ack, value, ok = await transfer(0, 1, 0x0)
        assert (ack, value, ok) == (T.OK, target.dpidr, True), (ack, hex(value or 0), ok)

        self.log("SELECT and CTRL/STAT written, CTRL/STAT read back")
        assert (await transfer(0, 0, 0x8, 0x000000F0))[0] == T.OK
        assert (await transfer(0, 0, 0x4, 0x50000000))[0] == T.OK
        assert target.reg[8] == 0x000000F0 and target.reg[4] == 0x50000000
        assert target.log[-2:] == [('W', 0, 8, 0x000000F0, True), ('W', 0, 4, 0x50000000, True)], target.log[-2:]
        assert await transfer(0, 1, 0x4) == (T.OK, 0x50000000, True)

        self.log("an AP register: every bit pattern, both parities")
        for value in (0x00000000, 0xFFFFFFFF, 0x00000001, 0x80000000, 0xA5A5A5A5, 0x12345678, 0xDEADBEEF):
            assert (await transfer(1, 0, 0xC, value))[0] == T.OK
            assert await transfer(1, 1, 0xC) == (T.OK, value, True), hex(value)

        self.log("WAIT and FAULT: no data")
        entries = len(target.log)
        for ack in (T.WAIT, T.FAULT):
            target.next_ack = ack
            assert await transfer(0, 1, 0x4) == (ack, None, None)
            target.next_ack = ack
            assert await transfer(0, 0, 0x4, 0x11111111) == (ack, None, None)
        assert len(target.log) == entries and target.reg[4] == 0x50000000
        assert await transfer(0, 1, 0x4) == (T.OK, 0x50000000, True)          # and the next one is answered

        self.log("a write with the wrong parity is not taken")
        assert (await transfer(0, 0, 0x4, 0x0F0F0F0F, parity=1))[0] == T.OK
        assert target.log[-1] == ('W', 0, 4, 0x0F0F0F0F, False) and target.reg[4] == 0x50000000

        self.log("a request with the wrong parity is not answered: the ACK reads as 7")
        bad = target.bad
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_FIFO + SHARD1, T.request(0, 1, 0x0) ^ 0x20)
        made = await go(8, 46)
        assert made == 13 and target.bad == bad + 1
        assert [await tqv.read_byte_reg(REG_FIFO)][0] >> 5 == 7
        await raw((1 << 56) - 1, 64)                                          # the way back
        assert target.resets == 2
        assert await transfer(0, 1, 0x0) == (T.OK, target.dpidr, True)

        self.log("no target")
        target.present = False
        assert (await transfer(0, 1, 0x0))[0] == 7
        target.present = True

        self.log("nothing to send: no clock")
        await tqv.write_byte_reg(REG_COMPARE, 1)
        assert await go(8, 8) == 0
        assert target.fights == 0
        await bench.disable()
        dut.ui_in[2].value = 0


class VgaPinsTest(PrismTest):
    ''' The output pin changes for a VGA chroma (2026-09-30): uo_out[0] is in
        the pinmux (PINMUX[23:21]; TinyQV's GPIO output function select routes
        the pin, the bench routes all eight to the PRISM) and the multi-bit
        shift window is six lanes wide (comm[base+5:base], 3-bit lane per pin),
        so an RGB222 byte in comm[5:0] can drive the Tiny VGA PMOD's six
        colour pins at once: R1 G1 B1 on uo_out[2:0], R0 G0 B0 on uo_out[6:4],
        the syncs on uo_out[3] and uo_out[7] from pin_out bits.  The pio chroma
        is loaded only to have a running shard; comm is written by the host. '''
    name = "VGA pins (uo_out[0] in the pinmux, six comm lanes)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        COLOUR = ((0, 5), (1, 4), (2, 3), (4, 2), (5, 1), (6, 0))                 # (uo_out pin, comm bit)
        pinmux = PINMUX(*[(uo, 6) for uo, _ in COLOUR], (3, 0), (7, 1))         # colour lanes, syncs = pin_out[0] / [1]
        await bench.load_chroma(chroma_pio, chroma_pio_ctrlReg | CFG_MSHIFT_EN, pinmux)
        assert await tqv.read_word_reg(REG_PINMUX) == pinmux                    # 24 bits read back
        await tqv.write_word_reg(REG_COMM_PINS, COMM_PINS(*COLOUR))
        assert await tqv.read_word_reg(REG_COMM_PINS) == COMM_PINS(*COLOUR)

        def expect(comm):
            uo = 0
            for pin, bit in COLOUR:
                uo |= ((comm >> bit) & 1) << pin
            return uo                                                            # pin_out[1:0] are 0 in state 0

        self.log("six colour lanes follow comm, the sync pins stay at their pin_out bits")
        for comm in (0x00, 0x3F, 0x15, 0x2A, 0x07, 0x38, 0xFF, 0xC0):
            await tqv.write_byte_reg(REG_COUNT2 + 2, comm)                       # COUNTS lane 2 = comm
            await self.clocks(3)
            uo = int(dut.uo_out.value)
            assert uo == expect(comm), (hex(comm), bin(uo), bin(expect(comm)))

        self.log("window base 2: the lanes move up two bits; lanes 6 and 7 read 0")
        await tqv.write_word_reg(REG_COMM_PINS, COMM_PINS((0, 7), (1, 6), (2, 5), (4, 4), (5, 3), (6, 2)))
        await tqv.write_byte_reg(REG_COUNT2 + 2, 0xA4)                           # comm[7:2] = 101001
        await self.clocks(3)
        assert int(dut.uo_out.value) == 0b0100_0101, bin(int(dut.uo_out.value))  # pins 0..2 = 1,0,1; 4..6 = 0,0,1
        await tqv.write_word_reg(REG_COMM_PINS, 2 | (6 << 4) | (7 << 7))         # pins 0 / 1 name lanes 6 / 7
        await self.clocks(3)
        assert int(dut.uo_out.value) & 0b11 == 0

        self.log("pin 0 not driven (code 7) reads 0; a 21-bit pinmux word leaves it on pin_out[0]")
        await tqv.write_word_reg(REG_PINMUX, PINMUX(*[(uo, 6) for uo, _ in COLOUR], (0, 7), (3, 0), (7, 1)))
        await tqv.write_word_reg(REG_COMM_PINS, COMM_PINS(*COLOUR))
        await tqv.write_byte_reg(REG_COUNT2 + 2, 0x3F)
        await self.clocks(3)
        assert int(dut.uo_out.value) == expect(0x3F) & ~1
        await tqv.write_word_reg(REG_PINMUX, chroma_pio_pinmuxReg)               # the chroma's own 21-bit value
        assert await tqv.read_word_reg(REG_PINMUX) == chroma_pio_pinmuxReg
        await self.clocks(3)
        assert int(dut.uo_out.value) & 1 == 0                                    # pin_out[0] of state 0


class VgaTest(PrismTest):
    ''' The VGA pair (2026-09-30): chroma_vga_ln in shard 0 (vertical timing:
        VSync on uo_out[3], the active-lines flag to shard 1 over input 26,
        lines counted from shard 1's per-line semaphore) and chroma_vga_px in
        shard 1 (a line of 160 pixel bytes popped from FIFO B into comm, each
        held 12 clocks, the six colour lanes on uo_out[6:4] / [2:0], HSync on
        uo_out[7], front porch / sync / back porch from timer 2, the counter
        mode and count3).  640x480 timing at three clocks per pixel: 2400
        clocks per line; the test shortens the frame to a few lines with the
        host constants and checks the line timing, the pixel data, black in
        the blanking and the vertical structure over two frames.  Every
        source line is shown four times from one transfer: FIFO B holds the
        line, three showings re-push what they pop (CFG3[29] and the pixel
        shard's cond_out[0] under the line shard's replay flag), and entering
        the fourth the line shard interrupts the host, which pushes the next
        line behind the one being consumed (a test coroutine here, TinyQV's
        TX DMA on the chip). '''
    name = "vga Chromas (pixel + line shards, fractured, four showings per line)"

    A_LINES, K1, K2, K3 = 8, 1, 2, 4                # active lines (2 source lines x 4); blanking = K3 + 3 lines, vsync 2 lines
    UNIT = 12                                       # clocks per pixel byte (four pixels)
    BYTES = 160
    HS_UNITS = 24                                   # hsync (CRC_EXPECTED + 1)
    BP_LIMIT = 250                                  # count3 limit: the back porch is BP_LIMIT + 2 units.  The real
                                                    # 640x480 line uses 10 (2400 clocks); the test's host, a coroutine
                                                    # on the TinyQV bus model, needs about 160 clocks per word pushed,
                                                    # so the line is stretched to give it the next line's 40 words
                                                    # between the interrupt and the line's first showing
    LINE = (BYTES + 4 + HS_UNITS + BP_LIMIT + 2) * UNIT

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        A, K1, K2, K3 = self.A_LINES, self.K1, self.K2, self.K3
        BLANK = K3 + 3
        FRAME = A + BLANK

        await bench.load_fractured(chroma_vga_ln, chroma_vga_ln_ctrlReg, chroma_vga_ln_pinmuxReg,
                                   chroma_vga_px, chroma_vga_px_ctrlReg | CFG_FIFO_SRAM, chroma_vga_px_pinmuxReg)
        await bench.disable()
        fp_si = can.state_with_default_output(chroma_vga_px, 12)               # FP: the state presetting the counter
        # shard 1, the pixel shard
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, self.UNIT - 1)          # count1: the 12-clock unit, free-running
        await tqv.write_byte_reg(REG_COMPARE + SHARD1, self.BYTES - 1)         # count2: the last pop
        await tqv.write_word_reg(REG_CFG3 + SHARD1, CFG3_CNT_EN | CFG3_FIFO_REPUSH | CFG3_FIFO32)   # hsync unit counter; replay; word pushes
        await tqv.write_word_reg(REG_CRC_EXP + SHARD1, self.HS_UNITS - 1)      # units of hsync
        await tqv.write_byte_reg(REG_COUNT3 + SHARD1 + 1, self.BP_LIMIT)       # count3 limit: BP_LIMIT + 1 units of back porch + the ST_LINE unit
        await tqv.write_word_reg(REG_PRELOAD2 + SHARD1, 47 | T2_RELOAD | T2_STATE(fp_si) | T2_ONESHOT)   # 48-clock front porch
        await tqv.write_word_reg(REG_CONST + SHARD1, 0)                        # K0 = black
        await tqv.write_word_reg(REG_COMM_PINS + SHARD1, COMM_PINS((0, 5), (1, 4), (2, 3), (4, 2), (5, 1), (6, 0)))
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)
        # shard 0, the line shard
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await tqv.write_word_reg(REG_CRC, 0)                                   # line counter preset
        await tqv.write_word_reg(REG_CRC_EXP, A - 1)
        await tqv.write_byte_reg(REG_COUNT3 + 1, 2)                            # count3 limit: three replays, then the next line
        await tqv.write_word_reg(REG_CONST, (K3 << 24) | (K2 << 16) | (K1 << 8))

        # the source lines, each shown four times; no byte 0 so the active window is visible
        src = [[((ln * 37 + i * 11) % 63) + 1 for i in range(self.BYTES)] for ln in range(A // 4)]
        data = [line for _ in range(2) for line in src for _ in range(4)]     # what two frames show
        for b in src[0]:                                                       # the first line, before the start
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1) >> 8) & 0x3FFF == self.BYTES

        served, stop = [0], [False]
        async def cpu():
            ''' TinyQV's part: on the line shard's interrupt push the next source line (32-bit pushes) '''
            nxt = 1
            while not stop[0]:
                await self.clocks(40)
                if not await bench.irq():
                    continue
                await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
                line = src[nxt % len(src)]
                for k in range(0, self.BYTES, 4):                             # a bus write outlasts the 4-clock push machine
                    await tqv.write_word_reg(REG_FIFO32 + SHARD1, line[k] | (line[k + 1] << 8) | (line[k + 2] << 16) | (line[k + 3] << 24))
                served[0] += 1
                nxt += 1

        colour, hsync, vsync = [], [], []
        async def watch():
            while True:
                await FallingEdge(dut.clk)
                uo = int(dut.uo_out.value)
                c = 0
                for pin, bit in ((0, 5), (1, 4), (2, 3), (4, 2), (5, 1), (6, 0)):
                    c |= ((uo >> pin) & 1) << bit
                colour.append(c)
                hsync.append((uo >> 7) & 1)
                vsync.append((uo >> 3) & 1)
        w = cocotb.start_soon(watch())
        await bench.enable()
        c = cocotb.start_soon(cpu())                                          # the only bus user from here on
        await self.clocks(2 * FRAME * self.LINE + 3 * self.LINE)
        w.kill()
        stop[0] = True                                                         # between transactions: the bus model stays sane
        await c
        self.log(f"the host served {served[0]} line requests")

        falls = [i for i in range(1, len(hsync)) if hsync[i - 1] and not hsync[i]]
        rises = [i for i in range(1, len(hsync)) if not hsync[i - 1] and hsync[i]]
        periods = [b - a for a, b in zip(falls, falls[1:])]
        widths = [next(r for r in rises if r > f) - f for f in falls[:-1]]
        self.log(f"hsync: {len(falls)} pulses, periods {sorted(set(periods))}, widths {sorted(set(widths))}")
        assert periods[1:] and all(p == self.LINE for p in periods[1:]), periods
        assert all(wd == self.HS_UNITS * self.UNIT - 1 for wd in widths), widths   # HS units, less the clock the exit leg takes

        # the active window of every line, from its hsync's rising edge
        starts = []
        for f, nf in zip(falls, falls[1:]):
            r = next(r for r in rises if r > f)
            seg = colour[r:nf]
            nz = [i for i, c in enumerate(seg) if c]
            starts.append((r + nz[0] - r, r + nz[-1] + 1 - r) if nz else None)
        active = [s is not None for s in starts]
        self.log(f"lines after each hsync: {''.join('P' if a else '.' for a in active)}")
        vs_low = [i for i in range(1, len(vsync)) if vsync[i - 1] and not vsync[i]]
        vs_high = [i for i in range(1, len(vsync)) if not vsync[i - 1] and vsync[i]]
        self.log(f"vsync falls at {vs_low}, rises at {vs_high}")

        self.log("pixels: each active line is the 160 pushed bytes, 12 clocks each, black elsewhere")
        spans, i = [], 0
        while i < len(colour):
            if colour[i]:
                j = i
                while j < len(colour) and colour[j]:
                    j += 1
                spans.append((i, j))
                i = j
            else:
                i += 1
        assert len(spans) >= 2 * A, len(spans)
        for ln, (s, e) in enumerate(spans[:2 * A]):
            assert e - s == self.BYTES * self.UNIT, (ln, s, e)
            got = [colour[s + i * self.UNIT + 6] for i in range(self.BYTES)]
            want = [b & 0x3F for b in data[ln]]
            if got != want:
                k = next(i for i in range(self.BYTES) if got[i] != want[i])
                self.log(f"line {ln}: first mismatch at byte {k}: got {got[k:k + 12]} want {want[k:k + 12]}; "
                         f"got[{k}:] looks like src line {[m for m in range(len(src)) if got[k:k + 8] == [b & 0x3F for b in src[m][k:k + 8]]]}")
            assert got == want, (ln, k)
            prev_falls = [f for f in falls if f < s]
            if prev_falls:                                                     # not the first line after enable
                r = next(r for r in rises if r > prev_falls[-1])
                assert s - r == (self.BP_LIMIT + 2) * self.UNIT, (ln, s - r)   # back porch: BP_LIMIT + 2 units exactly
        assert all(colour[s - 1] == 0 and colour[e] == 0 for s, e in spans[:2 * A])
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        self.log(f"FIFO B after two frames: {(st >> 8) & 0x3FFF} bytes held (the next line, waiting); {served[0]} requests served")
        assert (st >> 8) & 0x3FFF == self.BYTES, hex(st)
        assert served[0] in (2 * A // 4, 2 * A // 4 + 1), served[0]            # one request per source line shown (the margin lines may add one)

        self.log("frames: A active lines, then K3 + 3 blank ones; vsync low for two lines after K1 + 1 blank ones")
        runs = []
        for a in active:
            if runs and runs[-1][0] == a:
                runs[-1][1] += 1
            else:
                runs.append([a, 1])
        assert runs[0] == [True, A - 1], runs                                  # the first line precedes the first hsync
        assert runs[1] == [False, BLANK], runs
        assert runs[2] == [True, A], runs
        assert runs[3] == [False, BLANK], runs
        vs_high = [r for r in vs_high if r > vs_low[0]]                        # the pin's reset value is 0: ignore the first rise
        assert len(vs_low) >= 2 and len(vs_high) >= 2
        assert vs_high[0] - vs_low[0] == 2 * self.LINE, (vs_low, vs_high)
        assert vs_low[1] - vs_low[0] == FRAME * self.LINE, (vs_low, vs_high)
        # the falling edge sits at hsync number A + K1 + 1 (falls[0] is the first line's), two clocks after the semaphore
        assert 0 <= vs_low[0] - falls[A + K1] <= 4, (vs_low[0], falls[A + K1])


class Ps2HostTest(PrismTest):
    ''' PS/2 host against a device model: bytes from the device (every
        parity), a wrong parity, a wrong stop bit, a frame that stops (the
        time-out), a glitch on CLK; commands to the device with its
        acknowledge and its 0xFA reply, a device that does not acknowledge,
        no device at all (timer 2), and a command while the device sends. '''
    name = "ps2_host Chroma (PS/2 keyboard / mouse port)"
    CHROMA = (chroma_ps2_host, chroma_ps2_host_ctrlReg, chroma_ps2_host_pinmuxReg)
    COMPARE = None                                    # the glitch-rejecting chroma's qualifying time
    HALF = 32                                         # the device's half clock period, in clocks
    TIMEOUT = 256                                     # CLK low for a request; no clock inside a frame
    FIRST = 2000                                      # the device's first clock after a request

    async def run(self):
        tqv, bench, dut, HALF = self.tqv, self.bench, self.dut, self.HALF
        chroma, ctrl_reg, pinmux_reg = self.CHROMA
        await tqv.write_byte_reg(REG_HOST, 0x00)
        dev = self.start(Ps2Device(dut, HALF, hold=100, first=300, reply=0xFA))
        wait1 = can.state_with_default_output(chroma, 2)                      # the state that drives pin_out[2]
        if self.COMPARE is not None:
            await tqv.write_byte_reg(REG_COMPARE, self.COMPARE)
        await tqv.write_word_reg(REG_CFG1, 8)                                 # in_prev0 <- host_in[0]
        await tqv.write_word_reg(REG_CFG2, 15 << 4)                           # input 17 = edge pending
        await tqv.write_word_reg(REG_CFG3, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_FALL | CFG3_SMP_TIMER)
        await tqv.write_word_reg(REG_CRC_POLY, 0x80)                          # CRC8 with x^8 + x^7: the parity
        await tqv.write_word_reg(REG_CRC_EXP, 0x80)                           # odd
        await tqv.write_word_reg(REG_PRELOAD, self.TIMEOUT - 1)
        await tqv.write_word_reg(REG_PRELOAD2, (self.FIRST - 1) | T2_RELOAD | T2_STATE(wait1) | T2_ONESHOT)
        await tqv.write_byte_reg(REG_COUNT3, 0)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await bench.load_chroma(chroma, ctrl_reg, pinmux_reg)
        FRAME = 11 * 2 * HALF

        async def fifo():
            return [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(await tqv.read_word_reg(REG_FIFO_ST)))]

        async def errors():
            return await tqv.read_byte_reg(REG_COUNT3)

        async def idle():
            assert await bench.curr_state() == 0
            assert (int(dut.uo_out.value) >> 1) & 3 == 0                      # both lines released

        async def from_device(values, clocks=None):
            dev.send(*values)
            await self.clocks(clocks or len(values) * (FRAME + 4 * HALF) + 200)
            return await fifo()

        async def command(value, clocks=None):
            ''' Send it; True if the interrupt came without an error '''
            before = await errors()
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            parity = (bin(value).count('1') + 1) & 1
            await tqv.write_word_reg(REG_CONST, (parity << 8) | value)
            await tqv.write_byte_reg(REG_TOGGLE, 0)
            await self.clocks(clocks or self.TIMEOUT + 300 + FRAME + 400)
            assert await bench.irq()
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            return await errors() == before

        self.log("bytes from the device, every parity")
        await self.clocks(100)
        await idle()
        values = [0x1C, 0xF0, 0x00, 0xFF, 0x01, 0x80, 0xAA, 0x55]
        got = await from_device(values)
        assert got == values, [hex(v) for v in got]
        assert await bench.irq() and await errors() == 0
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("a wrong parity, a wrong stop bit: nothing in the FIFO")
        for what in ('bad_parity', 'bad_stop'):
            setattr(dev, what, True)
            before = await errors()
            assert await from_device([0x5A]) == []
            assert await errors() == before + 1 and await bench.irq()
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            assert await from_device([0x5B]) == [0x5B]                        # and the next one is taken
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("a frame that stops after 6 bits: the time-out")
        dev.cut = 6
        before = await errors()
        assert await from_device([0x77], clocks=6 * 2 * HALF + self.TIMEOUT + 300) == []
        assert await errors() == before + 1 and await bench.irq()
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await idle()
        assert await from_device([0x78]) == [0x78]
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("a glitch on CLK with DATA high is not a start bit")
        before = await errors()
        dev.clk_low = 1
        await self.clocks(6)
        dev.clk_low = 0
        await self.clocks(200)
        assert await fifo() == [] and await errors() == before and not await bench.irq()
        await idle()

        self.log("commands to the device: acknowledged, and its 0xFA comes back")
        for value in (0xED, 0x02, 0xF4, 0x00, 0xFF):
            assert await command(value), hex(value)
            assert dev.received[-1] == (value, True), dev.received[-1]
            assert dev.holds[-1] >= self.TIMEOUT, dev.holds[-1]              # CLK was held for the whole time-out
            await self.clocks(FRAME + 8 * HALF)
            assert await fifo() == [0xFA]
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await idle()

        self.log("a device that does not acknowledge")
        dev.ack = False
        dev.reply = None
        assert not await command(0xF5)
        assert dev.received[-1] == (0xF5, True)
        dev.ack = True
        await idle()

        self.log("no device: the first clock never comes")
        dev.present = False
        taken = len(dev.received)
        assert not await command(0xF2, clocks=self.TIMEOUT + self.FIRST + 400)
        assert len(dev.received) == taken
        await idle()
        dev.present = True

        self.log("a command asked for while the device sends: its byte first")
        dev.send(0x2A)
        await self.clocks(5 * 2 * HALF)                                       # in the middle of the frame
        assert await command(0xEE, clocks=FRAME + self.TIMEOUT + 300 + FRAME + 600)
        assert dev.received[-1] == (0xEE, True)
        assert await fifo() == [0x2A]
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await idle()

        await self.crosstalk(dev, from_device, command, fifo, errors, idle)
        await bench.disable()
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG2, 0)
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        if self.COMPARE is not None:
            await tqv.write_byte_reg(REG_COMPARE, 0)
        dut.ui_in[2].value = 0
        dut.ui_in[3].value = 0

    GLITCH_VALUES = [0xAA, 0x55, 0x00, 0xFF, 0x1C, 0xF0, 0x81, 0x7E]

    async def crosstalk(self, dev, from_device, command, fifo, errors, idle):
        ''' The test board's crosstalk (a dip on CLK at every DATA fall) is
            taken for a clock by this chroma: 0xAA arrives as 0x5A / 0x56 or
            fails its checks.  chroma_ps2_host_deb (Ps2HostDebTest) is the
            one that rejects it. '''
        self.log("crosstalk: a 3-clock dip on CLK at every DATA fall is taken for a clock here")
        dev.glitch = 3
        before = await errors()
        got = await from_device(self.GLITCH_VALUES)
        assert got != self.GLITCH_VALUES or await errors() > before, "the dips did no harm: the model's glitch has no teeth"
        self.log("  received %s, %d errors" % ([hex(v) for v in got], await errors() - before))
        dev.glitch = 0
        await self.tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await self.clocks(self.TIMEOUT + 100)                                 # a frame cut short times out
        await self.tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await idle()


class Ps2HostDebTest(Ps2HostTest):
    ''' The glitch-rejecting PS/2 host (chroma_ps2_host_deb, 24 states):
        everything the 16-state chroma does, then with the device model
        coupling a dip onto CLK at every DATA fall, as the test board's
        mouse does: every byte arrives right, the commands are acknowledged
        through the dip at the acknowledge, and a dip longer than the
        qualifying time is a clock again. '''
    name = "ps2_host_deb Chroma (PS/2 host with CLK glitch rejection)"
    CHROMA = (chroma_ps2_host_deb, chroma_ps2_host_deb_ctrlReg, chroma_ps2_host_deb_pinmuxReg)
    COMPARE = 6                                       # the qualifying time, clocks: the dips are 3 and 5, DATA leads CLK by 16

    async def crosstalk(self, dev, from_device, command, fifo, errors, idle):
        tqv = self.tqv
        for dip in (3, 5):
            self.log("crosstalk: a %d-clock dip on CLK at every DATA fall; every byte is right" % dip)
            dev.glitch = dip
            before = await errors()
            got = await from_device(self.GLITCH_VALUES)
            assert got == self.GLITCH_VALUES, [hex(v) for v in got]
            assert await errors() == before, "%d errors" % (await errors() - before)
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await idle()

        self.log("commands with the dip at the device's acknowledge, and its reply through the dips")
        dev.glitch = 3
        dev.reply = 0xFA                                                      # (the no-acknowledge section took it away)
        for value in (0xF4, 0xFF):
            assert await command(value), hex(value)
            assert dev.received[-1] == (value, True), dev.received[-1]
            await self.clocks(11 * 2 * self.HALF + 8 * self.HALF)
            got = await fifo()
            assert got == [0xFA], "reply %s, %d errors, state %d, device sent %d" % (got, await errors(), await self.bench.curr_state(), dev.sent)
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await idle()

        self.log("a dip that outlasts the qualifying time is a clock again (the limit)")
        dev.glitch = self.COMPARE + 8                                         # the check comes COMPARE + the sampler's ~5 clocks after the dip starts
        before = await errors()
        got = await from_device(self.GLITCH_VALUES[:2])
        assert got != self.GLITCH_VALUES[:2] or await errors() > before
        dev.glitch = 0
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await self.clocks(self.TIMEOUT + 100)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await idle()


class HdlcRxTest(PrismTest):
    ''' Synchronous HDLC receiver (chroma_hdlc_rx): RXC on ui_in[2], RXD on
        ui_in[3], 16-clock bits from hdlc_model.HdlcLine.  Frames between
        flags land in the FIFO with their FCS, one interrupt per frame and
        FLAGS F0 = FCS good: a plain frame, one full of ones and 0x7E (zero
        deletion), a bad FCS, two frames sharing one flag, an abort in the
        middle of a frame (reported with F0 = 0), a 62-byte frame, idle flags
        and mark idle that report nothing. '''
    name = "HDLC receiver chroma (chroma_hdlc_rx)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        line = hdlc.HdlcLine(dut, clk_pin=2, data_pin=3, half=8)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_byte_reg(REG_COMPARE, 5)                         # five ones in a row
        await tqv.write_byte_reg(REG_LIMIT3, 1)                          # a frame reports with one byte or more
        await tqv.write_word_reg(REG_CRC_POLY, 0x8408)
        await tqv.write_word_reg(REG_CRC_EXP, hdlc.RESIDUE)
        await bench.load_chroma(chroma_hdlc_rx, chroma_hdlc_rx_ctrlReg, chroma_hdlc_rx_pinmuxReg)
        await line.mark(16)

        async def take(what):
            assert await bench.irq(), f"{what}: no interrupt"
            flags = await tqv.read_word_reg(REG_FLAGS)
            st = await tqv.read_word_reg(REG_FIFO_ST)
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(st))]
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            return got, (flags >> 6) & 1

        async def frame(data, bad=False, lead=2, tail=2):
            await line.flags(lead)
            await line.send(hdlc.frame_bits(data, bad_fcs=bad))
            await line.flags(tail)                                       # the first one closes the frame
            got, ok = await take(f"frame {[hex(b) for b in data[:4]]}")
            want = hdlc.with_fcs(data, bad=bad)
            assert got == want, f"received {[hex(b) for b in got]}, expected {[hex(b) for b in want]}"
            assert ok == (0 if bad else 1), f"FLAGS F0 {ok} for a {'bad' if bad else 'good'} FCS"

        self.log("idle flags and mark idle: no frame, no interrupt")
        await line.flags(6)
        await line.mark(20)
        await line.flags(3)
        assert not await bench.irq(), "an interrupt from idle flags"
        assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST)) == 0, "bytes from idle flags"
        self.log("a plain frame (address, control, information)")
        await frame([0xFF, 0x03, 0xC0, 0x21, 0x09])
        self.log("ones and 0x7E in the data: zero deletion")
        await frame([0xFF] * 4 + [0x7E] * 3 + [0x3F, 0xFC, 0xF8, 0x1F, 0x00])
        self.log("a bad FCS: the bytes arrive, F0 = 0")
        await frame([0x01, 0x02, 0x03], bad=True)
        self.log("and the next frame is fine")
        await frame([0xAA, 0x55])
        self.log("two frames sharing one flag")
        a, b = [0x10, 0x20, 0x30], [0x40, 0x50]
        await line.flags(1)
        await line.send(hdlc.frame_bits(a) + hdlc.FLAG + hdlc.frame_bits(b))
        await line.flags(2)
        got, ok = await take("shared flag")
        assert got == hdlc.with_fcs(a) + hdlc.with_fcs(b) and ok == 1, f"received {[hex(x) for x in got]}, F0 {ok}"
        self.log("an abort in the middle of a frame: reported with F0 = 0")
        await line.flags(2)
        await line.send(hdlc.frame_bits([0x11, 0x22, 0x33, 0x44])[:24] + [1] * 9)   # three whole bytes, then seven ones and more
        await line.mark(12)
        got, ok = await take("abort")
        assert ok == 0 and got == [0x11, 0x22, 0x33], f"abort: received {[hex(x) for x in got]}, F0 {ok}"
        self.log("after mark idle, a frame")
        await frame([0x5A, 0xA5, 0x99], lead=1)
        self.log("a 14-byte frame: the 16-byte flop FIFO full")
        await frame([(i * 37 + 11) & 0xFF for i in range(14)])
        self.log("a 200-byte frame through the SRAM FIFO (CFG0 bit 31)")
        await bench.disable()
        await tqv.write_word_reg(REG_CFG0, chroma_hdlc_rx_ctrlReg | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await bench.enable()
        await frame([(i * 37 + 11) & 0xFF for i in range(200)])
        await bench.disable()
        await tqv.write_word_reg(REG_CFG0, 0)
        dut.ui_in[2].value = 0
        dut.ui_in[3].value = 0


class HdlcTxTest(PrismTest):
    ''' Synchronous HDLC transmitter (chroma_hdlc_tx): TXC on uo_out[3],
        TXD on uo_out[2], 16-clock bits (PRELOAD = 7: half a bit - 1).  It
        idles with flags; each frame written into the FIFO and started by a
        host_in[0] toggle goes out stuffed with its FCS and a closing flag,
        then the interrupt.  hdlc_model.decode checks the line: a plain
        frame, ones and 0x7E (zero insertion), one byte, 16 bytes (the flop
        FIFO full), the clock's period, and 200 bytes from the SRAM FIFO. '''
    name = "HDLC transmitter chroma (chroma_hdlc_tx)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        mon = hdlc.HdlcMonitor(dut, clk_pin=3, data_pin=2)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_byte_reg(REG_HOST, 0)
        await tqv.write_word_reg(REG_CFG1, 8 << 4)                       # in_prev1 <- host_in[0]
        await tqv.write_byte_reg(REG_COMPARE, 4)                         # the fifth one in a row
        await tqv.write_word_reg(REG_PRELOAD, 7)                         # 8 clocks per half bit
        await tqv.write_word_reg(REG_CONST, 0x7E)                        # K0 = the flag
        await tqv.write_word_reg(REG_CRC_POLY, 0x8408)
        await bench.load_chroma(chroma_hdlc_tx, chroma_hdlc_tx_ctrlReg, chroma_hdlc_tx_pinmuxReg)
        mon.running = True
        watch = cocotb.start_soon(mon.run())
        await self.clocks(16 * 40)

        self.log("idle: flags only")
        idle = mon.raw[8:]
        k = next(i for i in range(8) if idle[i:i + 8] == hdlc.FLAG)
        assert idle[k:k + 24] == hdlc.FLAG * 3, f"idle line {''.join(map(str, idle[:32]))}"
        assert hdlc.decode(mon.raw)[0] == [], "a frame while idle"

        async def send(data):
            start = len(mon.raw)
            for b in data:
                await tqv.write_byte_reg(REG_FIFO, b)
            await tqv.write_byte_reg(REG_TOGGLE, 0)                      # go
            nbits = len(hdlc.frame_bits(data)) + 16
            for _ in range(nbits):
                if await bench.irq():
                    break
                await self.clocks(16)
            assert await bench.irq(), f"{[hex(b) for b in data[:4]]}: no interrupt"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await self.clocks(16 * 24)                                   # the closing flag and idle flags
            frames, aborts = hdlc.decode(mon.raw[start:])
            want = hdlc.with_fcs(data)
            assert aborts == 0 and frames == [(want, True, True)], \
                f"line decoded to {[([hex(b) for b in f], ok, al) for f, ok, al in frames]}, aborts {aborts}; expected {[hex(b) for b in want]}"
            st = await tqv.read_word_reg(REG_FIFO_ST)
            assert fifo_count(st) == 0, f"{fifo_count(st)} bytes left in the FIFO"

        self.log("a plain frame")
        await send([0xFF, 0x03, 0xC0, 0x21, 0x09])
        self.log("ones and 0x7E in the data: zero insertion")
        await send([0xFF] * 4 + [0x7E] * 3 + [0x3F, 0xFC, 0xF8, 0x1F, 0x00])
        self.log("one byte")
        await send([0x00])
        self.log("16 bytes: the flop FIFO full")
        await send([(i * 37 + 11) & 0xFF for i in range(16)])
        odd = [(i, b - a) for i, (a, b) in enumerate(zip(mon.edges, mon.edges[1:])) if b - a != 16]
        assert not odd, f"TXC periods other than 16 at edges {odd[:8]} of {len(mon.edges)}"
        self.log("200 bytes through the SRAM FIFO (CFG0 bit 31)")
        await bench.disable()
        await tqv.write_word_reg(REG_CFG0, chroma_hdlc_tx_ctrlReg | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await bench.enable()
        await self.clocks(16 * 20)
        await send([(i * 37 + 11) & 0xFF for i in range(200)])
        mon.running = False
        await watch
        await bench.disable()
        await tqv.write_word_reg(REG_CFG0, 0)


class HdlcLoopTest(PrismTest):
    ''' HDLC link: chroma_hdlc_tx in shard 1 (TXC uo_out[3], TXD uo_out[2])
        looped back by the bench into chroma_hdlc_rx in shard 0 (RXC
        ui_in[2], RXD ui_in[3]), fractured.  Frames written into shard 1's
        FIFO arrive in shard 0's FIFO with their FCS and F0 = good, with a
        transmit and a receive interrupt each; at 16-clock bits and at the
        fastest the transmitter can do, 10-clock bits. '''
    name = "HDLC link: transmitter (shard 1) to receiver (shard 0)"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        for base in (0, SHARD1):
            await tqv.write_word_reg(REG_FIFO_ST + base, 0)
            await tqv.write_word_reg(REG_CRC_POLY + base, 0x8408)
        # receiver (shard 0)
        await tqv.write_byte_reg(REG_COMPARE, 5)
        await tqv.write_byte_reg(REG_LIMIT3, 1)
        await tqv.write_word_reg(REG_CRC_EXP, hdlc.RESIDUE)
        # transmitter (shard 1)
        await tqv.write_byte_reg(REG_HOST + SHARD1, 0)
        await tqv.write_word_reg(REG_CFG1 + SHARD1, 8 << 4)
        await tqv.write_byte_reg(REG_COMPARE + SHARD1, 4)
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, 7)
        await tqv.write_word_reg(REG_CONST + SHARD1, 0x7E)
        running = True

        async def mirror():
            while running:
                uo = int(dut.uo_out.value)
                dut.ui_in[2].value = (uo >> 3) & 1
                dut.ui_in[3].value = (uo >> 2) & 1
                await RisingEdge(dut.clk)
        wire = cocotb.start_soon(mirror())
        await bench.load_fractured(chroma_hdlc_rx, chroma_hdlc_rx_ctrlReg, chroma_hdlc_rx_pinmuxReg,
                                   chroma_hdlc_tx, chroma_hdlc_tx_ctrlReg, chroma_hdlc_tx_pinmuxReg)
        await self.clocks(16 * 30)
        assert not await bench.irq(IRQ0_MASK), "a receive interrupt from idle flags"

        async def send(data):
            for b in data:
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
            await tqv.write_byte_reg(REG_TOGGLE + SHARD1, 0)
            for _ in range(len(hdlc.frame_bits(data)) + 24):
                if await bench.irq(IRQ0_MASK):
                    break
                await self.clocks(16)
            assert await bench.irq(IRQ0_MASK), f"{[hex(b) for b in data]}: no receive interrupt"
            assert await bench.irq(IRQ1_MASK), f"{[hex(b) for b in data]}: no transmit interrupt"
            flags = await tqv.read_word_reg(REG_FLAGS)
            st = await tqv.read_word_reg(REG_FIFO_ST)
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(fifo_count(st))]
            want = hdlc.with_fcs(data)
            assert got == want and (flags >> 6) & 1 == 1, \
                f"received {[hex(b) for b in got]} F0 {(flags >> 6) & 1}, expected {[hex(b) for b in want]}"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            await tqv.write_byte_reg(REG_INT_CLR1, 0x80)

        self.log("three frames from shard 1 to shard 0")
        await send([0xFF, 0x03, 0xC0, 0x21])
        await send([0x7E, 0xFF, 0xFF, 0x7D, 0x00, 0x3F])
        await send([(i * 29 + 3) & 0xFF for i in range(14)])
        self.log("the fastest link: 10-clock bits (PRELOAD 4: five clocks per half bit)")
        await bench.disable()                                            # (count1 must not be above a new PRELOAD)
        await tqv.write_word_reg(REG_PRELOAD + SHARD1, 4)
        for base in (0, SHARD1):
            await tqv.write_word_reg(REG_FIFO_ST + base, 0)
        await bench.enable()
        await self.clocks(10 * 30)
        await send([0xFF, 0xFF, 0x7E, 0x00, 0xF8, 0x1F, 0x3F, 0xFC])
        await send([(i * 53 + 7) & 0xFF for i in range(14)])
        running = False
        await wire
        await bench.disable()
        dut.ui_in[2].value = 0
        dut.ui_in[3].value = 0


# =============================================================================
# Full-speed USB device Chroma unit test
# =============================================================================
class UsbFs48Test(PrismTest):
    ''' The USB full-speed device at 4 clocks per bit (the 48 MHz FPGA
        build) with the host's D+ rising 1 ns before and falling 1 ns after
        the falling clock edge: the two halves of the double-edge sampler
        see alternate edges and the recoverer's strobes would come 3 and 5
        clocks apart.  The chroma reads the PID three clocks after the byte
        completes, so a 3-clock gap shifts the next bit in first and an IN
        token decodes as a SOF (the board's silence after 25 NAKs,
        2026-12-21).  The recoverer now holds an early strobe one clock. '''
    name = "USB full-speed device at 4 clocks per bit, edges at the falling clock edge"
    BIT = 4.0
    EDGE = (7.0, 9.0)        # (rise, fall) ns after the rising clock edge; the 16 ns bench clock falls at 8

    async def run(self):
        tqv, bench, BIT = self.tqv, self.bench, self.BIT
        nbit = int(BIT)
        host = self.start(usb.UsbHost(self.dut, BIT, fs=True, edge_ns=self.EDGE))
        await tqv.write_word_reg(REG_CFG3, 4 | (1 << 3) | (nbit << 4) | (1 << 8) | CFG3_MRX_DDR | CFG3_NRZI_RX | CFG3_NRZI_TX)
        await tqv.write_word_reg(REG_PRELOAD2, nbit - 1)                      # bit clock
        await tqv.write_word_reg(REG_COMM_PINS, 0x22000)
        await tqv.write_word_reg(REG_CFG2, 0xD876500F)
        await tqv.write_word_reg(REG_CONST, (0x5A << 16) | (0xD2 << 8) | 0x80)
        await tqv.write_byte_reg(REG_COUNT2, 0x80)
        await tqv.write_byte_reg(REG_COMPARE, 0xFF)
        await tqv.write_word_reg(REG_PRELOAD, (14 * nbit + 2) // 5)           # turnaround: J bit + 2 bit times (the firmware's formula: 11 at 4, 14 at 5)
        await tqv.write_word_reg(REG_CRC_POLY, 0xA001)
        await tqv.write_word_reg(REG_CRC_EXP, 0xB001)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)
        await bench.load_chroma(chroma_usb_fs, chroma_usb_fs_ctrlReg | CFG_FIFO_SRAM, chroma_usb_fs_pinmuxReg)
        await tqv.write_byte_reg(REG_COUNT2, 0x80)
        await self.clocks(int(8 * BIT))
        for phase in range(6):                                                # six host phases against the clock
            self.log(f"IN with nothing queued -> NAK (phase {phase})")
            await host.send(usb.token_bits(usb.PID_IN, 0, 0))
            reply = await host.receive()
            assert reply == [usb.PID_NAK], f"phase {phase}: {reply}"
            await self.clocks(int(4 * BIT) + phase)
        self.log("IN -> DATA1 from FIFO B")
        resp = [0x12, 0x01, 0x10, 0x01]
        await tqv.write_byte_reg(REG_HOST, 0x00)                              # not ready while writing
        for b in [usb.PID_DATA1] + resp + usb.crc16(resp):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await tqv.write_byte_reg(REG_COMPARE, 0xFF)
        await tqv.write_byte_reg(REG_HOST, 0x01)                              # ready
        await host.send(usb.token_bits(usb.PID_IN, 0, 0))
        reply = await host.receive()
        assert reply == [usb.PID_DATA1] + resp + usb.crc16(resp), [hex(x) for x in (reply or [])]
        self.log("SETUP + DATA0 -> ACK, record in FIFO A")
        payload = [0x00, 0x05, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00]            # SET_ADDRESS 7
        await host.send(usb.token_bits(usb.PID_SETUP, 0, 0))
        await host.send(usb.data_bits(usb.PID_DATA0, payload))
        reply = await host.receive()
        assert reply == [usb.PID_ACK], reply
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert (st >> 8) & 0x3FFF == 3 + len(payload) + 2, f"FIFO A holds {(st >> 8) & 0x3FFF} ({st:#x})"


def usb_fs_phase_class(bit, rise, fall):
    ''' UsbFs48Test at `bit` clocks per bit with the host's D+ rising `rise` ns
        and falling `fall` ns after the rising clock edge (16 ns period): one
        point of the edge-phase sweep. '''
    class UsbFsPhase(UsbFs48Test):
        name = f"USB full-speed device at {bit} clocks per bit, D+ rise {rise} ns / fall {fall} ns"
        BIT = float(bit)
        EDGE = (float(rise), float(fall))
    return UsbFsPhase


class UsbFsDeviceTest(PrismTest):
    ''' USB full-speed device: the bit level is hardware (CFG3[31:30], the
        NRZI recoverer and transmitter at 5 clocks per bit), the chroma works
        on bytes.  Tokens to our address are matched (K3 for even endpoints,
        count2 for odd ones); SETUP / OUT tokens and their DATA packet land
        in FIFO A (token bytes, PID, payload, CRC16) and are ACKed; IN is
        answered from FIFO B when the packet is complete (host_in[0] =
        ready, cleared by the host before it writes and set after the tag)
        and its tag (COMPARE) says the queued packet is for that endpoint,
        else NAKed: every IN to us gets an answer.  The host runs at BIT
        clocks per bit, fractional. '''
    name = "USB full-speed device Chroma"
    BIT = 5.0

    @staticmethod
    def token_bytes(pid, addr, endp):
        bits = usb.token_bits(pid, addr, endp)
        return [sum(bits[8 * k + i] << i for i in range(8)) for k in range(2, 4)]

    async def set_address(self, addr):
        tqv = self.tqv
        await tqv.write_word_reg(REG_CONST, (addr << 24) | (0x5A << 16) | (0xD2 << 8) | 0x80)
        await tqv.write_byte_reg(REG_COUNT2, 0x80 | addr)                      # odd-endpoint match

    async def fifo_a(self, n):
        tqv = self.tqv
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert (st >> 8) & 0x3FFF == n, f"FIFO A holds {(st >> 8) & 0x3FFF}, expected {n} ({st:#x})"
        return [await tqv.read_byte_reg(REG_FIFO) for _ in range(n)]

    async def queue_b(self, pid, payload, for_odd):
        tqv = self.tqv
        await tqv.write_byte_reg(REG_HOST, 0x00)                              # not ready: INs are NAKed meanwhile
        for b in [pid] + list(payload) + usb.crc16(payload):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await tqv.write_byte_reg(REG_COMPARE, 0x00 if for_odd else 0xFF)      # the packet's endpoint tag
        await tqv.write_byte_reg(REG_HOST, 0x01)                              # ready

    async def run(self):
        tqv, bench, BIT = self.tqv, self.bench, self.BIT
        host = self.start(usb.UsbHost(self.dut, BIT, fs=True))                # idle J (D+ high)
        await tqv.write_word_reg(REG_CFG3, 4 | (1 << 3) | (5 << 4) | (1 << 8) | CFG3_MRX_DDR | CFG3_NRZI_RX | CFG3_NRZI_TX)
        await tqv.write_word_reg(REG_PRELOAD2, 4)                             # bit clock: 5 clocks
        await tqv.write_word_reg(REG_COMM_PINS, 0x22000)                      # uo_out[2] D+, [3] D-, [4] OE
        await tqv.write_word_reg(REG_CFG2, 0xD876500F)                        # in16 busy, in19 comm0, in28-30 comm1-3, in31 match
        await self.set_address(0)
        await tqv.write_byte_reg(REG_COMPARE, 0xFF)                           # nothing queued for the odd endpoint
        await tqv.write_word_reg(REG_PRELOAD, 14)                             # turnaround: J bit + 2 bit times
        await tqv.write_word_reg(REG_CRC_POLY, 0xA001)                        # CRC-16/USB, reflected
        await tqv.write_word_reg(REG_CRC_EXP, 0xB001)                         # its residual
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B = TX (host writes)
        await bench.load_chroma(chroma_usb_fs, chroma_usb_fs_ctrlReg | CFG_FIFO_SRAM, chroma_usb_fs_pinmuxReg)
        await self.set_address(0)                                             # count2 holds only while enabled
        await self.clocks(int(8 * BIT))
        assert host.device_lines()[2] == 0                                    # not driving

        self.log("SETUP + DATA0 -> ACK, token and data in FIFO A")
        payload = [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x40, 0x00]            # GET_DESCRIPTOR
        await host.send(usb.token_bits(usb.PID_SETUP, 0, 0))
        await host.send(usb.data_bits(usb.PID_DATA0, payload))
        reply = await host.receive()
        assert reply == [usb.PID_ACK], reply
        got = await self.fifo_a(3 + len(payload) + 2)
        want = self.token_bytes(usb.PID_SETUP, 0, 0) + [usb.PID_DATA0] + payload + usb.crc16(payload)
        assert got == want, [hex(x) for x in got]

        self.log("IN with nothing queued -> NAK")
        await host.send(usb.token_bits(usb.PID_IN, 0, 0))
        reply = await host.receive()
        assert reply == [usb.PID_NAK], reply

        self.log("IN -> DATA1 from FIFO B, then the host's ACK")
        resp = [0x12, 0x01, 0x10, 0x01]
        await self.queue_b(usb.PID_DATA1, resp, for_odd=False)
        await host.send(usb.token_bits(usb.PID_IN, 0, 0))
        reply = await host.receive()
        assert reply == [usb.PID_DATA1] + resp + usb.crc16(resp), [hex(x) for x in (reply or [])]
        await host.send(usb.handshake_bits(usb.PID_ACK))
        reply = await host.receive(timeout_bits=30)
        assert reply is None, reply
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1)) & 1            # FIFO B empty

        self.log("zero-length IN (a status stage)")
        await self.queue_b(usb.PID_DATA1, [], for_odd=False)
        await host.send(usb.token_bits(usb.PID_IN, 0, 0))
        reply = await host.receive()
        assert reply == [usb.PID_DATA1] + usb.crc16([]), [hex(x) for x in (reply or [])]

        self.log("zero-length OUT (the status stage of a control read) -> ACK, its record in FIFO A")
        await host.send(usb.token_bits(usb.PID_OUT, 0, 0))
        await host.send(usb.data_bits(usb.PID_DATA1, []))
        reply = await host.receive()
        assert reply == [usb.PID_ACK], reply
        got = await self.fifo_a(3 + 2)
        assert got == self.token_bytes(usb.PID_OUT, 0, 0) + [usb.PID_DATA1] + usb.crc16([]), [hex(x) for x in got]

        self.log("a packet still being queued is not sent: ready gates it, whatever the tag says")
        await tqv.write_byte_reg(REG_HOST, 0x00)                              # not ready
        await tqv.write_byte_reg(REG_COMPARE, 0xFF)                           # the tag already says "for endpoint 0"
        for b in [usb.PID_DATA1, 0x12, 0x01]:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        for endp in (0, 1, 0):                                                # both parities are NAKed, not ignored
            await host.send(usb.token_bits(usb.PID_IN, 0, endp))
            reply = await host.receive()
            assert reply == [usb.PID_NAK], (endp, reply)
        for b in [0x10, 0x01] + usb.crc16([0x12, 0x01, 0x10, 0x01]):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await tqv.write_byte_reg(REG_HOST, 0x01)                              # complete
        await host.send(usb.token_bits(usb.PID_IN, 0, 0))
        reply = await host.receive()
        assert reply == [usb.PID_DATA1, 0x12, 0x01, 0x10, 0x01] + usb.crc16([0x12, 0x01, 0x10, 0x01]), [hex(x) for x in (reply or [])]
        await host.send(usb.handshake_bits(usb.PID_ACK))
        await self.clocks(int(40 * BIT))

        self.log("another address: ignored")
        await host.send(usb.token_bits(usb.PID_SETUP, 5, 0))
        await host.send(usb.data_bits(usb.PID_DATA0, payload))
        reply = await host.receive(timeout_bits=30)
        assert reply is None, reply
        await self.fifo_a(0)
        await host.send(usb.token_bits(usb.PID_IN, 5, 0))
        reply = await host.receive(timeout_bits=30)
        assert reply is None, reply

        self.log("SOF tokens: ignored")
        for frame in (0x000, 0x080, 0x0FF):                                   # frame numbers that look like our address
            field = [(frame >> i) & 1 for i in range(11)]
            await host.send(usb.bytes_to_bits([0x80, 0xA5]) + field + usb.crc5(field))
        await self.fifo_a(0)

        self.log("address 7: SETUP, IN to endpoint 1 by tag, endpoint 2 -> NAK")
        await self.set_address(7)
        await host.send(usb.token_bits(usb.PID_SETUP, 7, 0))
        await host.send(usb.data_bits(usb.PID_DATA0, payload[:4]))
        reply = await host.receive()
        assert reply == [usb.PID_ACK], reply
        got = await self.fifo_a(3 + 4 + 2)
        assert got[:2] == self.token_bytes(usb.PID_SETUP, 7, 0), [hex(x) for x in got]
        await self.queue_b(usb.PID_DATA0, [0x55, 0xAA], for_odd=True)         # for endpoint 1
        await host.send(usb.token_bits(usb.PID_IN, 7, 0))                     # endpoint 0 asks: not yours
        reply = await host.receive()
        assert reply == [usb.PID_NAK], reply
        await host.send(usb.token_bits(usb.PID_IN, 7, 2))
        reply = await host.receive()
        assert reply == [usb.PID_NAK], reply
        await host.send(usb.token_bits(usb.PID_IN, 7, 1))
        reply = await host.receive()
        assert reply == [usb.PID_DATA0, 0x55, 0xAA] + usb.crc16([0x55, 0xAA]), [hex(x) for x in (reply or [])]

        self.log("OUT to endpoint 1 with 32 bytes, and a bad CRC gets no ACK")
        data = list(range(32))
        await host.send(usb.token_bits(usb.PID_OUT, 7, 1))
        await host.send(usb.data_bits(usb.PID_DATA1, data))
        reply = await host.receive()
        assert reply == [usb.PID_ACK], reply
        got = await self.fifo_a(3 + 32 + 2)
        assert got == self.token_bytes(usb.PID_OUT, 7, 1) + [usb.PID_DATA1] + data + usb.crc16(data), [hex(x) for x in got]
        bad = usb.data_bits(usb.PID_DATA0, data[:4])
        bad[-1] ^= 1
        await host.send(usb.token_bits(usb.PID_OUT, 7, 1))
        await host.send(bad)
        reply = await host.receive(timeout_bits=30)
        assert reply is None, reply
        await self.fifo_a(3 + 4 + 2)                                          # the bytes came anyway: the host checks

        self.log("FIFO B as shard 1's SRAM FIFO: a 64-byte IN packet")
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX | CFG_FIFO_SRAM)
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)                     # flush
        big = [(3 * i + 1) & 0xFF for i in range(64)]
        await self.queue_b(usb.PID_DATA1, big, for_odd=False)
        await host.send(usb.token_bits(usb.PID_IN, 7, 0))
        reply = await host.receive()
        assert reply == [usb.PID_DATA1] + big + usb.crc16(big), [hex(x) for x in (reply or [])]
        await host.send(usb.handshake_bits(usb.PID_ACK))
        await self.clocks(int(40 * BIT))
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1)) & 1            # FIFO B empty

        self.log("a bulk IN polling storm (endpoint 2 interleaved) while a 43-byte packet is queued")
        await tqv.write_word_reg(REG_FIFO_ST + SHARD1, 0)                     # flush
        await tqv.write_byte_reg(REG_COMPARE, 0xFF)
        pkt = [(7 * i + 3) & 0xFF for i in range(43)]

        async def queue_slowly():
            await tqv.write_byte_reg(REG_HOST, 0x00)                          # not ready while writing
            await tqv.write_byte_reg(REG_COMPARE, 0x00)                       # the tag set first on purpose: ready alone gates
            for b in [usb.PID_DATA0] + pkt + usb.crc16(pkt):
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
                await self.clocks(20)
            await tqv.write_byte_reg(REG_HOST, 0x01)                          # complete: for endpoint 1

        got, naks, after, setups = [], 0, 0, 0
        turn = []
        queued = None
        for poll in range(600):
            endp = 2 if poll % 7 == 3 else 1
            await host.send(usb.token_bits(usb.PID_IN, 7, endp))
            reply = await host.receive()
            if reply is not None:
                turn.append(host.turnaround)
            await self.clocks(int(2 * BIT))
            if poll == 5:
                queued = cocotb.start_soon(queue_slowly())
            if poll in (8, 11):                                               # a SETUP while the packet is being written
                await host.send(usb.token_bits(usb.PID_SETUP, 7, 0))          # (no register access here: the
                await host.send(usb.data_bits(usb.PID_DATA0, payload))        # writer owns the bus; FIFO A is read below)
                r2 = await host.receive()
                assert r2 == [usb.PID_NAK] or r2 == [usb.PID_ACK], (poll, r2)
                assert r2 == [usb.PID_ACK], (poll, r2)
                setups += 1
            if reply == [usb.PID_NAK]:
                naks += 1
                if got:
                    after += 1
                    if after >= 30:
                        break
                continue
            assert reply is not None, f"poll {poll} endpoint {endp}: no answer"
            assert endp == 1, f"poll {poll}: endpoint {endp} answered {[hex(x) for x in reply]}"
            got.append(reply)
            await host.send(usb.handshake_bits(usb.PID_ACK))
            await host.send(usb.token_bits(usb.PID_SETUP, 7, 0))              # the host moves on at once
            await host.send(usb.data_bits(usb.PID_DATA0, payload))
            r2 = await host.receive()
            assert r2 == [usb.PID_ACK], ("SETUP right after the bulk packet", r2)
            setups += 1
        assert queued.done()
        rec = await self.fifo_a(setups * (3 + 8 + 2))
        for k in range(setups):
            r = rec[13 * k:13 * k + 13]
            assert r == self.token_bytes(usb.PID_SETUP, 7, 0) + [usb.PID_DATA0] + payload + usb.crc16(payload), (k, [hex(x) for x in r])
        assert got == [[usb.PID_DATA0] + pkt + usb.crc16(pkt)], [[hex(x) for x in r] for r in got]
        assert after >= 30, (len(got), naks, after)
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1)) & 1            # FIFO B empty
        self.log(f"  {naks} NAKs, the packet once; turnaround {min(turn)}..{max(turn)} clocks after the EOP's idle bit "
                 f"({(min(turn) + BIT) / BIT:.1f}..{(max(turn) + BIT) / BIT:.1f} bit times from the end of SE0)")

        self.log("a host 3 % slow and 3 % fast")
        for bit in (5.15, 4.85):
            host.bit, host.acc = bit, 0.0
            await host.send(usb.token_bits(usb.PID_SETUP, 7, 0))
            await host.send(usb.data_bits(usb.PID_DATA0, payload))
            reply = await host.receive()
            assert reply == [usb.PID_ACK], (bit, reply)
            got = await self.fifo_a(3 + 8 + 2)
            assert got[3:11] == payload, (bit, [hex(x) for x in got])
        host.bit = BIT



class UsbFsHostResetTest(PrismTest):
    ''' USB full-speed host chroma, the bus reset: host_in = 10 with FIFO B
        empty puts the chroma in RESET, whose pin_out[1] makes the NRZI
        transmitter drive SE0 (D+ = D- = 0, OE on) for as long as the CPU
        holds the bit; clearing it releases the bus and returns to IDLE.
        The reset holds the receiver off, so the line going low is not
        taken for a packet. '''
    name = "USB full-speed host Chroma: bus reset"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        await tqv.write_word_reg(REG_CFG3, 4 | (1 << 3) | (5 << 4) | (1 << 8) | CFG3_MRX_DDR | CFG3_NRZI_RX | CFG3_NRZI_TX)
        await tqv.write_word_reg(REG_PRELOAD2, 4)                             # bit clock: 5 clocks
        await tqv.write_word_reg(REG_COMM_PINS, 0x22000)                      # uo_out[2] D+, [3] D-, [4] OE
        await tqv.write_word_reg(REG_CFG2, 0x7806500F)                        # in16 busy, in19 comm0, in28 comm1, in29 count3_cmp, in30 comm3, in31 comm2
        await tqv.write_word_reg(REG_CONST, (0xD2 << 8) | 0x80)              # K0 sync, K1 ACK
        await tqv.write_word_reg(REG_PRELOAD, 25)                             # 5 bit times
        await tqv.write_byte_reg(REG_LIMIT3, 3)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B = TX
        await bench.load_chroma(chroma_usb_fs_host, chroma_usb_fs_host_ctrlReg, chroma_usb_fs_host_pinmuxReg)
        dut.ui_in[4].value = 1                                                # the device's pull-up: idle J
        dut.ui_in[5].value = 0
        await self.clocks(20)

        def line():
            uo = int(dut.uo_out.value)
            return (uo >> 2) & 1, (uo >> 3) & 1, (uo >> 4) & 1              # D+, D-, OE

        assert line()[2] == 0, f"bus driven while idle: {line()}"
        await tqv.write_byte_reg(REG_HOST, 0x02)                              # reset: no_answer alone, FIFO B empty
        await self.clocks(10)
        assert line() == (0, 0, 1), f"not SE0 during the reset: {line()}"
        dut.ui_in[4].value = 0                                                # the line follows our drive
        await self.clocks(600)                                                # 100 bit times of SE0
        assert line() == (0, 0, 1), f"SE0 not held: {line()}"
        await tqv.write_byte_reg(REG_HOST, 0x00)                              # release
        dut.ui_in[4].value = 1
        await self.clocks(20)
        assert line()[2] == 0, f"bus still driven after the release: {line()}"
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert (st >> 8) & 0x3FFF == 0 and st & 1, f"FIFO A not empty after the reset: {st:#x}"
        self.log("SE0 held for 100 bit times on host_in[1], released on its clear, nothing received")


class UsbFsHostTest(PrismTest):
    ''' USB full-speed host chroma: the CPU queues a token (3 bytes) and,
        for SETUP / OUT, the DATA packet behind it in FIFO B, sets COMPARE
        (0 = a DATA packet follows, 1 = token only) and host_in[0]; the
        chroma sends the packets with the inter-packet gap, waits for the
        device with a timeout, pushes the answer into FIFO A (a handshake
        PID, or DATA PID + payload + CRC16), ACKs good data and interrupts.
        The device end is the usb_model peer (the bit level is symmetric):
        it decodes what the chroma drives on uo_out[2:4] and answers on
        ui_in[4:5] at BIT clocks per bit. '''
    name = "USB full-speed host Chroma"
    BIT = 5.0
    FS = True                                   # the model's polarity
    CHROMA = (chroma_usb_fs_host, chroma_usb_fs_host_ctrlReg, chroma_usb_fs_host_pinmuxReg)
    IRQ_READS = 60

    def cfg3(self, nbit):
        return 4 | (1 << 3) | (nbit << 4) | (1 << 8) | CFG3_MRX_DDR | CFG3_NRZI_RX | CFG3_NRZI_TX

    def preload2(self, nbit):
        return nbit - 1                                                       # the transmitter's bit clock

    @staticmethod
    def token_bytes(pid, addr, endp):
        bits = usb.token_bits(pid, addr, endp)
        return [sum(bits[8 * k + i] << i for i in range(8)) for k in range(1, 4)]   # PID, {endp0, addr}, {crc5, endp[3:1]}

    @staticmethod
    def data_bytes(pid, payload):
        return [pid] + list(payload) + usb.crc16(payload)

    async def setup(self, nbit):
        tqv, bench = self.tqv, self.bench
        await tqv.write_word_reg(REG_CFG3, self.cfg3(nbit))
        await tqv.write_word_reg(REG_PRELOAD2, self.preload2(nbit))
        await tqv.write_word_reg(REG_COMM_PINS, 0x22000)                      # uo_out[2] D+, [3] D-, [4] OE
        await tqv.write_word_reg(REG_CFG2, 0x7806500F)                        # in16 busy, in19 comm0, in28 comm1, in29 count3_cmp, in30 comm3, in31 comm2
        await tqv.write_word_reg(REG_CONST, (0xD2 << 8) | 0x80)              # K0 sync, K1 ACK
        await tqv.write_word_reg(REG_PRELOAD, 5 * nbit)                       # one timeout / gap / turnaround period: 5 bit times
        await tqv.write_byte_reg(REG_LIMIT3, 3)                               # token bytes; timeout periods
        await tqv.write_word_reg(REG_CRC_POLY, 0xA001)                        # CRC-16/USB, reflected
        await tqv.write_word_reg(REG_CRC_EXP, 0xB001)                         # its residual
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)          # FIFO B = TX (the CPU writes)
        await bench.load_chroma(self.CHROMA[0], self.CHROMA[1] | CFG_FIFO_SRAM, self.CHROMA[2])
        await tqv.write_byte_reg(REG_LIMIT3, 3)                               # (holds only while enabled)

    async def fill(self, token, data=None):
        ''' One transaction into FIFO B (go cleared first: the chroma starts on go with FIFO B filled) '''
        tqv = self.tqv
        await tqv.write_byte_reg(REG_HOST, 0x00)
        for b in token + (data or []):
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        await tqv.write_byte_reg(REG_COMPARE, 0x00 if data else 0x01)

    async def go(self, no_answer=False):
        await self.tqv.write_byte_reg(REG_HOST, 0x03 if no_answer else 0x01)

    async def wait_irq(self, reads=None):
        for _ in range(reads or self.IRQ_READS):
            if await self.bench.irq():
                await self.tqv.write_byte_reg(REG_INT_CLR0, 0x80)
                return True
        return False

    async def fifo_a(self):
        tqv = self.tqv
        st = await tqv.read_word_reg(REG_FIFO_ST)
        n = (st >> 8) & 0x3FFF
        return [await tqv.read_byte_reg(REG_FIFO) for _ in range(n)]

    async def run(self):
        tqv, bench, BIT = self.tqv, self.bench, self.BIT
        nbit = int(BIT)
        dev = self.start(usb.UsbHost(self.dut, BIT, fs=self.FS))              # the device end: idle J by its pull-up
        await self.setup(nbit)
        await self.clocks(8 * nbit)
        assert dev.device_lines()[2] == 0, "bus driven while idle"

        self.log("bus reset: SE0 while host_in = 10")
        await tqv.write_byte_reg(REG_HOST, 0x02)
        await self.clocks(10)
        assert dev.device_lines() == (0, 0, 1), dev.device_lines()
        await self.clocks(100 * nbit)
        assert dev.device_lines() == (0, 0, 1), dev.device_lines()
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await self.clocks(20)
        assert dev.device_lines()[2] == 0

        self.log("SETUP + DATA0, the device ACKs: FIFO A = ACK")
        payload = [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x08, 0x00]            # GET_DESCRIPTOR device, 8 bytes
        tok = self.token_bytes(usb.PID_SETUP, 0, 0)
        dat = self.data_bytes(usb.PID_DATA0, payload)

        async def device_setup():
            t = await dev.receive(timeout_bits=400)
            d = await dev.receive(timeout_bits=40)
            await dev.clocks(2 * nbit)                                        # the device's turnaround
            await dev.send(usb.handshake_bits(usb.PID_ACK))
            return t, d
        await self.fill(tok, dat)
        task = cocotb.start_soon(device_setup())
        await self.go()
        t, d = await task
        assert t == tok, [hex(x) for x in (t or [])]
        assert d == dat, [hex(x) for x in (d or [])]
        assert await self.wait_irq(), "no interrupt after the ACK"
        got = await self.fifo_a()
        assert got == [usb.PID_ACK], [hex(x) for x in got]
        gap = dev.turnaround
        self.log(f"token and data received intact; the device's ACK landed")

        self.log("IN, the device answers DATA1: payload in FIFO A, the chroma ACKs")
        desc = [0x12, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x40]
        tok = self.token_bytes(usb.PID_IN, 0, 0)

        async def device_in(reply_bits, expect_ack=True):
            t = await dev.receive(timeout_bits=400)
            await dev.clocks(2 * nbit)
            await dev.send(reply_bits)
            a = await dev.receive(timeout_bits=40)
            return t, a
        await self.fill(tok)
        task = cocotb.start_soon(device_in(usb.data_bits(usb.PID_DATA1, desc)))
        await self.go()
        t, a = await task
        assert t == tok, [hex(x) for x in (t or [])]
        assert a == [usb.PID_ACK], f"the chroma's ACK: {a}"
        assert await self.wait_irq(), "no interrupt after the data"
        got = await self.fifo_a()
        assert got == self.data_bytes(usb.PID_DATA1, desc), [hex(x) for x in got]

        self.log("IN, the device NAKs: FIFO A = NAK, no ACK from us")
        await self.fill(tok)
        task = cocotb.start_soon(device_in(usb.handshake_bits(usb.PID_NAK)))
        await self.go()
        t, a = await task
        assert t == tok and a is None, (t, a)
        assert await self.wait_irq(), "no interrupt after the NAK"
        got = await self.fifo_a()
        assert got == [usb.PID_NAK], [hex(x) for x in got]

        self.log("IN, no answer: the timeout interrupt with FIFO A empty")
        async def device_silent():
            return await dev.receive(timeout_bits=400)
        await self.fill(tok)
        task = cocotb.start_soon(device_silent())
        await self.go()
        t = await task
        assert t == tok
        assert await self.wait_irq(reads=200), "no timeout interrupt"
        got = await self.fifo_a()
        assert got == [], [hex(x) for x in got]
        assert await bench.curr_state() == 0, await bench.curr_state()

        self.log("IN, the device's DATA has a bad CRC: reported, not ACKed")
        bad = usb.bytes_to_bits([0x80, usb.PID_DATA1] + desc + [usb.crc16(desc)[0] ^ 0x10, usb.crc16(desc)[1]])
        await self.fill(tok)
        task = cocotb.start_soon(device_in(bad))
        await self.go()
        t, a = await task
        assert t == tok and a is None, (t, a)
        assert await self.wait_irq(), "no interrupt after the bad data"
        got = await self.fifo_a()
        assert got[0] == usb.PID_DATA1 and len(got) == 11, [hex(x) for x in got]
        assert (await tqv.read_word_reg(REG_CRC)) & 0xFFFF != 0xB001

        self.log("OUT + DATA1 (the status stage), the device ACKs")
        tok = self.token_bytes(usb.PID_OUT, 0, 0)
        dat = self.data_bytes(usb.PID_DATA1, [])
        await self.fill(tok, dat)
        task = cocotb.start_soon(device_setup())
        await self.go()
        t, d = await task
        assert t == tok and d == dat, (t, d)
        assert await self.wait_irq()
        assert await self.fifo_a() == [usb.PID_ACK]

        self.log("SOF with no answer expected: sent, no interrupt, back to IDLE")
        bits = usb.bytes_to_bits([0x80, 0xA5]) + [(1234 >> i) & 1 for i in range(11)]
        bits += usb.crc5(bits[16:])
        sof = [sum(bits[8 * k + i] << i for i in range(8)) for k in range(1, 4)]
        await self.fill(sof)
        task = cocotb.start_soon(device_silent())
        await self.go(no_answer=True)
        t = await task
        assert t == sof, [hex(x) for x in (t or [])]
        await self.clocks(40 * nbit)
        assert not await bench.irq(), "an interrupt after a SOF"
        assert await bench.curr_state() == 0, await bench.curr_state()

        self.log("SETUP to address 5 endpoint 1 after the SOF: the device still answers")
        tok = self.token_bytes(usb.PID_SETUP, 5, 1)
        dat = self.data_bytes(usb.PID_DATA0, payload)
        await self.fill(tok, dat)
        task = cocotb.start_soon(device_setup())
        await self.go()
        t, d = await task
        assert t == tok and d == dat, (t, d)
        assert await self.wait_irq()
        assert await self.fifo_a() == [usb.PID_ACK]
        self.log(f"all transactions complete at {BIT} clocks per bit (first ACK turnaround {gap} clocks)")


class UsbFsHost4Test(UsbFsHostTest):
    ''' The host chroma at 4 clocks per bit (48 MHz) '''
    name = "USB full-speed host Chroma at 4 clocks per bit"
    BIT = 4.0


class UsbLsHostTest(UsbFsHostTest):
    ''' The low-speed host chroma (chroma_usb_ls_host) at 40 clocks per bit
        (1.5 Mb/s at 60 MHz): PRELOAD2[31] puts the line-code units in low
        speed (J = D- high, the recoverer stepping every fourth clock with 5
        steps per half bit, no double-edge sampling) and the device end of
        the model answers in low-speed polarity.  The same scenarios. '''
    name = "USB low-speed host Chroma (40 clocks per bit)"
    BIT = 40.0
    FS = False
    CHROMA = (chroma_usb_ls_host, chroma_usb_ls_host_ctrlReg, chroma_usb_ls_host_pinmuxReg)
    IRQ_READS = 500

    def cfg3(self, nbit):
        return 4 | (1 << 3) | (5 << 4) | (1 << 8) | CFG3_NRZI_RX | CFG3_NRZI_TX   # 5 steps of 4 clocks per half bit

    def preload2(self, nbit):
        return (nbit - 1) | (1 << 31)                                         # 40 clocks a bit, low speed


IMA_STEP = [7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73,
            80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494,
            544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499,
            2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487,
            12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767]


class CntPathsTest(PrismTest):
    ''' The counter paths of 2026-12-23 (counter mode, CFG3[10]): count1
        loaded from comm (CFG0[4], two FIFO bytes make 16 bits), the count
        += / -= count1 in one clock (OUT_CRC_CLEAR with UPDATE / LOAD_CRC),
        the count exported a byte at a time into comm and the FIFO
        (OUT_LOAD_CRC with OUT_CRC_UPDATE, byte by the K_SEL bits), the IMA
        step ROM read at count2 into comm (CFG0[3]), and the 8-bit accumulator
        with its carry on crc_ok (CFG0[5]).  Every round pops two bytes from
        FIFO B, adds or subtracts them, pushes the count's four bytes and the
        ROM entry's two into FIFO A and steps count2; a Python model of the
        count, the carry and the table checks each round. '''
    name = "counter paths: count1 <= comm, count +/- count1, count -> FIFO, step ROM, acc8 carry"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        await tqv.write_byte_reg(REG_HOST, 0x00)
        await tqv.write_word_reg(REG_CFG1, 8 << 4)                  # in_prev1 <- host_in[0]
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await bench.load_chroma(chroma_cnt_paths, chroma_cnt_paths_ctrlReg, chroma_cnt_paths_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)   # FIFO B: host writes
        await self.clocks(20)

        m = {"v": 0, "host0": 0, "acc8": False, "carry": 0, "cmp": 0, "idx": 0}

        async def preset(v):
            await tqv.write_word_reg(REG_CRC, v)
            m["v"] = v
            m["carry"] = 0

        async def compare(c):
            await tqv.write_word_reg(REG_CRC_EXP, c)
            m["cmp"] = c

        async def index(i):
            await tqv.write_byte_reg(REG_COUNT2, i)
            m["idx"] = i

        async def round(x, sub):
            ''' one round: count1 <= x (two bytes), count +/- x, six bytes out '''
            await tqv.write_byte_reg(REG_HOST, (0x02 if sub else 0x00) | m["host0"])
            await tqv.write_byte_reg(REG_FIFO + SHARD1, (x >> 8) & 0xFF)
            await tqv.write_byte_reg(REG_FIFO + SHARD1, x & 0xFF)
            await tqv.write_byte_reg(REG_TOGGLE, 0x00)
            m["host0"] ^= 1
            op = -x if sub else x
            if m["acc8"]:
                s = (m["v"] & 0xFF) + (op & 0xFF)
                m["v"] = s & 0xFF
                m["carry"] = (s >> 8) & 1
            else:
                m["v"] = (m["v"] + op) & 0xFFFFFFFF
            await self.clocks(60)
            st = await tqv.read_word_reg(REG_FIFO_ST)
            assert fifo_count(st) == 6, f"FIFO A holds {fifo_count(st)} bytes, expected 6"
            got = [await tqv.read_byte_reg(REG_FIFO) for _ in range(6)]
            step = IMA_STEP[min(m["idx"], 88)]
            exp = [(m["v"] >> (8 * k)) & 0xFF for k in range(4)] + [step & 0xFF, step >> 8]
            assert got == exp, f"x={x:#x} {'-' if sub else '+'}: FIFO {[hex(b) for b in got]} expected {[hex(b) for b in exp]}"
            v = await tqv.read_word_reg(REG_CRC)
            assert v == m["v"], f"count {v:#x} expected {m['v']:#x}"
            c1 = await tqv.read_word_reg(REG_COUNT1)
            assert c1 == x, f"count1 {c1:#x} expected {x:#x}"
            m["idx"] += 1
            c2 = await tqv.read_byte_reg(REG_COUNT2)
            assert c2 == m["idx"] & 0xFF, f"count2 {c2} expected {m['idx']}"
            ok = m["carry"] if m["acc8"] else int(m["v"] >= m["cmp"])
            flags = await tqv.read_word_reg(REG_FLAGS)
            assert int(bool(flags & FLAG_CRC_OK)) == ok, f"FLAGS crc_ok {flags:#x}, expected {ok}"
            pin = (int(dut.uo_out.value) >> 1) & 1
            assert pin == ok, f"uo_out[1] {pin}, expected {ok}"

        await bench.enable()
        await self.clocks(10)

        self.log("add and subtract 16-bit values through comm, export every byte, the table from index 0")
        await preset(0x00010000)
        await compare(0x00020000)
        await round(0x1234, False)
        await round(0x0001, False)
        await round(0xFFFF, False)                  # crosses the compare
        await round(0x8000, True)
        await round(0x8000, True)
        await round(0x0002, True)                   # 0x1234 + 0x10000 again

        self.log("wrap below zero and the top entries of the table")
        await preset(0x00000005)
        await compare(0x00000000)
        await index(86)
        await round(0x0006, True)                   # 0xFFFFFFFF
        await round(0x0001, False)                  # 0
        await round(0x0000, False)                  # index 88 then 89 (reads the last entry)
        await round(0x00FF, False)

        self.log("acc8: 8-bit accumulator, the carry on crc_ok and uo_out[1]")
        await tqv.write_word_reg(REG_CFG0, chroma_cnt_paths_ctrlReg | CFG_CNT_ACC8)
        m["acc8"] = True
        await preset(0x00000000)
        await index(0)
        for x in (0x0080, 0x0080, 0x0040, 0x0040, 0x00C0, 0x0001, 0x00FF, 0x0000, 0x00FF):
            await round(x, False)
        await round(0x0001, True)                   # a subtract: no borrow = carry
        await round(0x00FF, True)

        await bench.disable()


# =============================================================================
# IMA ADPCM decoder Chroma unit test (on the 2026-12-23 counter paths)
# =============================================================================
from user_peripherals.prism.chroma_adpcm import *
from user_peripherals.prism import adpcm_model as adpcm


class AdpcmTest(PrismTest):
    ''' chroma_adpcm on the counter paths: the step from the ROM at count2
        into count1 (three clocks), each term one add / subtract of count1
        into the predictor (the CRC register in counter mode) with count1
        halved by the wide shifter between the terms, the clamps by the one
        compare (0x10000) with FIX presetting 0 or building 0xFFFF from K1,
        the index in count2 with both clamps, the nibble saved in the FSM
        flags (flag2, latched_in, count3's limit) before the ROM reads take
        comm.  The host only pushes nibbles into FIFO B and reads the sample
        at CRC on the interrupt.  Streams: every nibble at index 0, a 1 kHz
        sine through the reference encoder, a full-scale square that clamps
        the predictor both ways and the index at 88, silence that walks the
        index back to 0, then a 16-nibble burst decoded without the host in
        the loop.  Every sample and index is compared exactly, and the
        clocks per sample are counted against the state walk. '''
    name = "IMA ADPCM decoder (counter paths: ROM, add / subtract, flags)"

    OFFSET = 32768                                   # predictor 0 in the counter

    @staticmethod
    def busy_clocks(nibble, index):
        ''' Clocks outside IDLE for one unclamped sample: the state walk '''
        c = 12                                                    # LATCH .. CHK3: fixed
        c += 1                                                    # IDXD
        if nibble & 4:
            k = adpcm.INDEX_TABLE[nibble & 7]
            room = 88 - index
            c += 1 + (k if k <= room else room + 1)               # IDXHI / IDXLO, the INC chain
        else:
            c += 1                                                # DEC1
        return c + 1                                              # DONE

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        # white-box clock counting (the shard's state every clock) at RTL only: a gate-level
        # netlist has no hierarchy, there the test checks the decoded samples and the registers
        core = None if os.environ.get("GATES") == "yes" else dut.user_project.i_peripherals.i_prism.i_prism

        self.log("configure: counter mode, compare 0x10000, K0 = 88, K1 = 0xFF, COMPARE = 1, MASK3 = 0xFE, flags on 16-19")
        await tqv.write_word_reg(REG_CFG2, 0x876E)                 # 16 = flag2, 17-19 = comm[1..3]
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await tqv.write_word_reg(REG_CRC_EXP, 0x10000)
        await tqv.write_word_reg(REG_CONST, 0xFF58)                # K0 = 88 (the index stop), K1 = 0xFF
        await tqv.write_byte_reg(REG_COMPARE, 1)                   # count2 >= 1: a decrement is allowed
        await tqv.write_byte_reg(REG_MASK3, 0xFE)                  # the limit load keeps nibble bit 0
        await bench.load_chroma(chroma_adpcm, chroma_adpcm_ctrlReg, chroma_adpcm_pinmuxReg)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, CFG_FIFO_DIR_TX)   # FIFO B: the nibble stream
        await tqv.write_word_reg(REG_CRC, self.OFFSET)             # predictor 0 (after the enable)
        await self.clocks(4)
        assert await tqv.read_byte_reg(REG_COUNT2) == 0

        # clocks per sample: count the clocks the shard spends outside IDLE
        busy = {"n": 0, "episodes": []}
        async def monitor():
            last = 0
            if core is None:
                return
            while True:
                await RisingEdge(dut.clk)
                si = int(core.curr_si[0].value)
                if si != 0:
                    busy["n"] += 1
                elif last != 0:
                    busy["episodes"].append(busy["n"])
                    busy["n"] = 0
                last = si
        mon = cocotb.start_soon(monitor())

        ref = adpcm.ImaState()
        stats = {"samples": 0, "max": 0, "sum": 0, "clamped": 0}

        async def sample(nibble):
            ''' One nibble through the chroma, checked against the reference '''
            index = ref.index
            step = adpcm.STEP_TABLE[index]
            diff = adpcm.diff_of(step, nibble)
            raw = ref.predictor + (-diff if nibble & 8 else diff)
            clamped = raw < -32768 or raw > 32767
            exp = ref.decode(nibble)
            busy["episodes"].clear()
            await tqv.write_byte_reg(REG_FIFO + SHARD1, nibble)
            for _ in range(200):
                if await bench.irq():
                    break
            else:
                assert False, f"no interrupt for nibble {nibble:#x} at index {index}"
            got = await tqv.read_word_reg(REG_CRC) - self.OFFSET
            assert got == exp, f"nibble {nibble:#x} step {step} index {index}: pcm {got} expected {exp}"
            c2 = await tqv.read_byte_reg(REG_COUNT2)
            assert c2 == ref.index, f"index {c2} expected {ref.index}"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            assert not await bench.irq()
            assert await bench.curr_state() == 0
            if core is None:
                clocks = 0
            else:
                assert len(busy["episodes"]) == 1, busy["episodes"]
                clocks = busy["episodes"][0]
            if clamped:
                stats["clamped"] += 1
                assert core is None or clocks <= 32, f"clamped sample took {clocks} clocks"
            elif core is not None:
                want = self.busy_clocks(nibble, index)
                assert clocks == want, f"nibble {nibble:#x} step {step} index {index}: {clocks} clocks, expected {want}"
            stats["samples"] += 1
            stats["sum"] += clocks
            stats["max"] = max(stats["max"], clocks)
            return got

        self.log("all sixteen nibbles from index 0, then a few at a larger step")
        for n in range(16):
            await sample(n)
        for n in (0x7, 0x7, 0xF, 0x3, 0xB, 0x0, 0x8):
            await sample(n)

        self.log("a 1 kHz sine at 8 kHz, amplitude 6000, through the reference encoder")
        enc = adpcm.ImaState(ref.predictor, ref.index)
        pcm_in = adpcm.sine(96, 6000, 1000)
        out = [await sample(enc.encode(x)) for x in pcm_in]
        err = max(abs(a - b) for a, b in zip(out, pcm_in))
        self.log(f"    sine decoded, worst error against the input {err} LSB")
        assert err < 1500

        self.log("full-scale square: clamps the predictor both ways and the index at 88")
        enc = adpcm.ImaState(ref.predictor, ref.index)
        for x in adpcm.square(48, 32767, 24):
            await sample(enc.encode(x))
        assert stats["clamped"] > 0
        self.log(f"    {stats['clamped']} clamped samples so far, index now {ref.index}")

        self.log("a full-scale 1 kHz sine: real time needs under 7500 clocks per sample")
        enc = adpcm.ImaState(ref.predictor, ref.index)
        for x in adpcm.sine(64, 32767, 1000):
            await sample(enc.encode(x))

        self.log("silence: the index walks back to 0 and stops there")
        enc = adpcm.ImaState(ref.predictor, ref.index)
        for _ in range(100):
            await sample(enc.encode(ref.predictor))
        assert ref.index == 0
        for n in (0x0, 0x8, 0x3):                                   # - 1 at 0 stays at 0
            await sample(n)
        assert await tqv.read_byte_reg(REG_COUNT2) == 0

        mean = stats["sum"] / stats["samples"]
        self.log(f"{stats['samples']} samples decoded exactly; clocks per sample: max {stats['max']}, mean {mean:.1f}")
        assert stats["max"] < 7500

        self.log("a burst of 16 nibbles decoded back to back, no host in the loop")
        enc = adpcm.ImaState(ref.predictor, ref.index)
        burst = [enc.encode(x) for x in adpcm.sine(16, 12000, 1000)]
        for n in burst:
            ref.decode(n)
        busy["episodes"].clear()
        n0 = busy["n"]
        for n in burst:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, n)
        await self.clocks(16 * 32)
        assert await bench.curr_state() == 0
        assert (await tqv.read_word_reg(REG_FIFO_ST + SHARD1)) & 1  # FIFO B empty
        got = await tqv.read_word_reg(REG_CRC) - self.OFFSET
        assert got == ref.predictor, f"burst: pcm {got} expected {ref.predictor}"
        assert await tqv.read_byte_reg(REG_COUNT2) == ref.index
        total = sum(busy["episodes"])
        self.log(f"    burst: {len(busy['episodes'])} samples in {total} busy clocks")
        assert core is None or (len(busy["episodes"]) == 16 and total <= 16 * 32)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        mon.kill()
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG2, 0)
        await tqv.write_word_reg(REG_CONST, 0)
        await tqv.write_byte_reg(REG_COMPARE, 0)
        await tqv.write_byte_reg(REG_MASK3, 0)
        await tqv.write_word_reg(REG_CFG0 + SHARD1, 0)
        await bench.disable()


# =============================================================================
# Sigma-delta ADC (count into the FIFO) and sigma-delta PDM DAC chromas on
# the 2026-12-23 counter paths
# =============================================================================
from user_peripherals.prism.chroma_sdadc2 import *
from user_peripherals.prism.chroma_sddac2 import *
from user_peripherals.prism.models import RcIntegrator, _uo_out
NO_SRAM = os.environ.get("PRISM_SRAM_FIFO", "2") == "0"      # tiles without SRAM FIFOs


class SdAdc2Test(PrismTest):
    """ chroma_sdadc2: the first-order sigma-delta ADC with its window
        count in the FIFO.  The RcIntegrator model is the external network
        (Vin and the feedback pin through equal resistors into one
        capacitor, the comparator at Vdd / 2 on ui_in[2]); the chroma feeds
        back the complement of the comparator on uo_out[1], counts the ones
        in the CRC register's counter, and on every timer-2 tick (PRELOAD2 =
        N - 1) exports the count's two bytes into the RX FIFO (low first)
        and presets it: five clocks a window are not counted.  Checks, at
        five input levels: the window starts (EXP_LO clocks) are exactly N
        apart; the FIFO's 16-bit counts are Vin / Vdd * (N - 5) within a few
        counts and linear in Vin; the node stays at the threshold; 40
        back-to-back windows into the SRAM FIFO lose nothing; the flop FIFO's
        almost-full interrupt and its overflow (pushes on full dropped). """
    name = "sigma-delta ADC chroma v2 (window counts into the FIFO, counter paths)"

    class Peek:
        """ shard 0's state every clock """
        def __init__(self, dut):
            prism = dut.user_project.i_peripherals.i_prism
            self.clk = dut.clk
            self.si = prism.i_prism.trace_si
            self.samples = []
        async def _run(self):
            while True:
                await FallingEdge(self.clk)
                try:
                    self.samples.append(int(self.si.value))
                except ValueError:
                    self.samples.append(-1)
        def start(self):
            self.task = cocotb.start_soon(self._run())
        def stop(self):
            self.task.kill()
        def starts(self, first):
            """ the clocks of every EXP_LO (row 1) from sample `first` on """
            return [k for k in range(first, len(self.samples)) if self.samples[k] == 1]

    VDD = 3.3
    TOL = 4           # counts, independent of N: the 3-clock loop delay (2 sync flops + the output register) plus the rounding
    DEAD = 5          # clocks a window that are not counted

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[2].value = 0
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await tqv.write_word_reg(REG_CFG1, (2 << 20) | (1 << 26))    # input 21 = almost full, count >= 14
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await bench.load_chroma(chroma_sdadc2, chroma_sdadc2_ctrlReg, chroma_sdadc2_pinmuxReg)
        assert not (chroma_sdadc2_ctrlReg & ((1 << 23) | (1 << 10) | (1 << 5))), "RX FIFO, no shift_wide, no acc8"
        peek = self.Peek(dut)
        peek.start()
        await self.clocks(10)

        async def drain():
            """ the FIFO's bytes as 16-bit counts, low byte first """
            n = fifo_count(await tqv.read_word_reg(REG_FIFO_ST))
            raw = [await tqv.read_byte_reg(REG_FIFO) for _ in range(n)]
            assert n % 2 == 0, f"{n} bytes in the FIFO"
            return [raw[2 * k] | (raw[2 * k + 1] << 8) for k in range(n // 2)]

        async def measure(vin, N, windows=4, settle=2, tau=10000.0):
            """ the loop at vin with N-clock windows: (window starts' spacing, the counts after settling, the model) """
            rc = RcIntegrator(dut, vin, tau=tau, vdd=self.VDD)
            rc.start()
            await self.clocks(2000)                            # the node starts at the threshold: the limit cycle settles
            await tqv.write_word_reg(REG_FIFO_ST, 0)           # flush
            await tqv.write_word_reg(REG_PRELOAD2, N - 1)      # (ticks at once, then every N)
            first = len(peek.samples)
            rc.mark()
            await self.clocks(N * (windows + settle) + 8)
            await tqv.write_word_reg(REG_PRELOAD2, 0)
            rc.stop()
            s = peek.starts(first)
            gaps = [b - a for a, b in zip(s, s[1:])]
            counts = await drain()
            assert len(counts) >= windows + settle + 1, f"{len(counts)} windows in the FIFO, expected {windows + settle + 1}"
            return gaps, counts[settle + 1:settle + 1 + windows], rc

        self.log("five input levels, N = 1024: window spacing, FIFO count vs Vin / Vdd * (N - 5), the loop stays closed")
        N = 1024
        levels = [0.1, 0.25, 0.5, 0.75, 0.9]
        means = []
        for lv in levels:
            gaps, counts, rc = await measure(lv * self.VDD, N)
            exp = lv * (N - self.DEAD)
            self.log(f"  Vin = {lv:.2f} Vdd: windows {gaps[:3]}... FIFO counts {counts} expected {exp:.1f}, "
                     f"node ripple {rc.ripple() * 1000:.1f} mV, feedback high {rc.fb_ones / rc.n:.3f} of the clocks")
            assert all(g == N for g in gaps), f"window spacing {gaps}, expected {N}"
            for c in counts:
                assert abs(c - exp) <= self.TOL, f"Vin {lv} Vdd: count {c}, expected {exp:.1f} +- {self.TOL}"
            assert rc.ripple() < 0.05, f"RC node ripple {rc.ripple():.3f} V: the loop is not holding the threshold"
            assert abs(rc.fb_ones / rc.n - (1 - lv)) < 0.01, "the feedback duty is not 1 - Vin / Vdd"
            means.append(sum(counts) / len(counts))
        n = len(levels)
        sx, sy = sum(levels), sum(means)
        sxx = sum(x * x for x in levels)
        sxy = sum(x * y for x, y in zip(levels, means))
        slope = (n * sxy - sx * sy) / (n * sxx - sx * sx)
        icpt  = (sy - slope * sx) / n
        self.log(f"  linear fit: {slope:.1f} counts per Vdd (ideal {N - self.DEAD}), intercept {icpt:.2f} counts")
        assert abs(slope - (N - self.DEAD)) <= 0.01 * N, f"slope {slope:.1f}, expected {N - self.DEAD} within 1 %"
        assert abs(icpt) <= 2.0, f"intercept {icpt:.2f} counts"

        self.log("N = 256 (8 bits, 234 kS/s at 60 MHz) at a quarter and half scale")
        for lv in (0.25, 0.5):
            gaps, counts, rc = await measure(lv * self.VDD, 256, windows=4)
            exp = lv * (256 - self.DEAD)
            self.log(f"  Vin = {lv:.2f} Vdd: counts {counts} expected {exp:.1f}")
            assert all(g == 256 for g in gaps), gaps
            assert all(abs(c - exp) <= self.TOL for c in counts), (counts, exp)

        self.log("the flop FIFO: almost full (14 bytes = 7 windows) raises the interrupt, pushes on full are dropped")
        rc = RcIntegrator(dut, 0.5 * self.VDD, tau=10000.0, vdd=self.VDD)
        rc.start()
        await self.clocks(2000)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await tqv.write_word_reg(REG_PRELOAD2, 255)
        await self.clocks(256 * 12)                            # 12 windows: 24 bytes offered, 16 kept
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        rc.stop()
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert fifo_count(st) == 16 and st & 2, f"FIFO status {st:#x}: expected full with 16 bytes"
        assert await bench.irq(), "no almost-full interrupt"
        counts = await drain()
        self.log(f"  8 windows kept: {counts}")
        assert len(counts) == 8 and all(abs(c - 0.5 * (256 - self.DEAD)) <= self.TOL for c in counts[1:]), counts
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        if not NO_SRAM:
            self.log("40 back-to-back windows into the SRAM FIFO (CFG0[31]): nothing lost, every count in range")
            await tqv.write_word_reg(REG_CFG0, chroma_sdadc2_ctrlReg | CFG_FIFO_SRAM)
            await tqv.write_word_reg(REG_FIFO_ST, 0)
            rc = RcIntegrator(dut, 0.75 * self.VDD, tau=10000.0, vdd=self.VDD)
            rc.start()
            await self.clocks(2000)
            await tqv.write_word_reg(REG_FIFO_ST, 0)
            first = len(peek.samples)
            await tqv.write_word_reg(REG_PRELOAD2, 511)         # (the immediate tick's window is the first)
            await self.clocks(512 * 41 + 8)
            await tqv.write_word_reg(REG_PRELOAD2, 0)
            rc.stop()
            s = peek.starts(first)
            assert len(s) >= 41 and all(b - a == 512 for a, b in zip(s, s[1:])), [b - a for a, b in zip(s, s[1:])][:5]
            n = fifo_count(await tqv.read_word_reg(REG_FIFO_ST))
            assert n == 2 * len(s), f"{n} bytes for {len(s)} windows"
            counts = await drain()
            exp = 0.75 * (512 - self.DEAD)
            self.log(f"  {len(counts)} windows, first {counts[:6]}, expected {exp:.1f}")
            assert all(abs(c - exp) <= self.TOL for c in counts[2:]), counts
            await tqv.write_word_reg(REG_CFG0, chroma_sdadc2_ctrlReg)
            await tqv.write_word_reg(REG_FIFO_ST, 0)

        peek.stop()
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        dut.ui_in[2].value = 0
        await bench.disable()


class SdDac2Test(PrismTest):
    """ chroma_sddac2: a first-order sigma-delta (PDM) DAC on uo_out[2]:
        the sample popped from the FIFO is loaded into count1 and added to
        the 8-bit accumulator (the CRC counter with acc8) every clock, the
        carry is the pin.  The pin and the state are sampled every clock;
        a period starts at every LOAD / ULOAD clock and its bits are read
        three clocks later (the add, the carry register, the output
        register).  Checks: a 16-step ramp prefilled into the FIFO (0 and
        255 included) gives exactly `sample` ones per 256-clock period, one
        pop per period, the idle level K0 = 0x80 before and after, the
        underrun interrupt once; a 64-sample sine streamed through FIFO32
        with refills on the almost-empty interrupt, exact means, no
        underrun; then 8 kS/s samples of a 1 kHz sine (PRELOAD2 = 7499)
        captured at the full 60 MHz PDM rate, decimated and FFT'd in numpy:
        the mean error per sample period, the SNR in the 0-4 kHz band
        against the ideal sine and against the sample staircase, and the
        same for a Python model of the v1 PWM on the same samples. """
    name = "sigma-delta PDM DAC chroma v2 (acc8 carry on the pin, counter paths)"

    class Peek:
        """ shard 0's state and the PDM pin every clock """
        def __init__(self, dut, pin=2):
            prism = dut.user_project.i_peripherals.i_prism
            self.dut, self.pin = dut, pin
            self.si = prism.i_prism.trace_si
            self.samples = []
        async def _run(self):
            while True:
                await FallingEdge(self.dut.clk)
                try:
                    si = int(self.si.value)
                except ValueError:
                    si = -1
                self.samples.append((si, (_uo_out(self.dut) >> self.pin) & 1))
        def start(self):
            self.task = cocotb.start_soon(self._run())
        def stop(self):
            self.task.kill()
        LAG = 3           # the add in the load clock's successor, the carry register, the output register
        def periods(self, first):
            """ From sample `first`: (start clock, length, ones, idle) per period, a period
                starting at every ULOAD (row 1, idle) or LOAD (row 3) clock """
            s = self.samples
            starts = [k for k in range(first, len(s)) if s[k][0] in (1, 3)]
            return [(a, b - a, sum(x[1] for x in s[a + self.LAG:b + self.LAG]), s[a][0] == 1)
                    for a, b in zip(starts, starts[1:])]

    K0 = 0x80

    async def run(self):
        import math
        import numpy as np
        tqv, bench, dut = self.tqv, self.bench, self.dut
        P = 256
        await tqv.write_word_reg(REG_PRELOAD2, P - 1)
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await tqv.write_word_reg(REG_CFG1, (4 << 16) | (3 << 26))     # input 21 = almost empty, count <= 4
        await tqv.write_word_reg(REG_CONST, self.K0)                 # the idle level
        await tqv.write_word_reg(REG_CFG0, chroma_sddac2_ctrlReg)    # TX FIFO: fill it before the FSM starts
        assert chroma_sddac2_ctrlReg & CFG_CNT_ACC8 and chroma_sddac2_ctrlReg & CFG_COUNT1_COMM
        assert not (chroma_sddac2_ctrlReg & (1 << 10)), "shift_wide must stay clear (export caveat)"
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        ramp = [17 * k for k in range(16)]                           # 0 .. 255
        for b in ramp:
            await tqv.write_byte_reg(REG_FIFO, b)
        peek = self.Peek(dut)
        peek.start()
        t0 = len(peek.samples)
        await bench.load_chroma(chroma_sddac2, chroma_sddac2_ctrlReg, chroma_sddac2_pinmuxReg)
        await self.clocks(P * 22)

        self.log("a 16-step ramp: 256-clock periods, ones per period = sample, one pop per period, then the idle level")
        per = peek.periods(t0)
        data = [p for p in per if not p[3]]
        idle = [p for p in per if p[3]]
        self.log(f"  {len(per)} periods: {len(data)} samples {[p[2] for p in data]}, {len(idle)} idle")
        assert [p[2] for p in data] == ramp, "the ones per period are not the ramp"
        assert all(p[1] == P for p in per[1:]), f"period lengths {[p[1] for p in per[1:]]}"
        k = per.index(data[0])
        assert k >= 1 and all(p[3] for p in per[:k]), "samples before the first tick"
        assert per[k:k + 16] == data, "idle periods among the samples"
        assert all(p[3] and p[2] == self.K0 for p in per[k + 16:]), "not idle at K0 after the FIFO ran dry"
        tail = sum(x[1] for x in peek.samples[-256:])                # (the idle period never closes: count the pin)
        assert tail == self.K0, f"{tail} ones in the last 256 clocks, expected the idle level {self.K0}"
        assert all(p[2] == self.K0 for p in per[1:k]), "the start is not the idle level"
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1, "FIFO not empty"
        assert await bench.irq(), "no interrupt (almost empty, then the underrun)"
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await self.clocks(P * 4)
        assert not await bench.irq(), "the underrun interrupt repeats while idle"

        self.log("a 64-sample sine streamed through FIFO32, refilled on the almost-empty interrupt")
        sine = [int(round(128 + 100 * math.sin(2 * math.pi * k / 64))) for k in range(64)]
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN | CFG3_FIFO32)
        words = [sine[4 * k] | (sine[4 * k + 1] << 8) | (sine[4 * k + 2] << 16) | (sine[4 * k + 3] << 24) for k in range(16)]
        t1 = len(peek.samples)
        for w in words[:3]:
            await tqv.write_word_reg(REG_FIFO32, w, sync=False)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        nxt = 3
        while nxt < len(words):
            if await bench.irq():
                await tqv.write_byte_reg(REG_INT_CLR0, 0x80, sync=False)
                for w in words[nxt:nxt + 2]:
                    await tqv.write_word_reg(REG_FIFO32, w, sync=False)
                nxt += 2
        await self.clocks(P * 20)
        per = peek.periods(t1)
        data = [p for p in per if not p[3]]
        self.log(f"  {len(data)} sample periods, ones {[p[2] for p in data]}")
        assert [p[2] for p in data] == sine, "the ones per period are not the sine"
        k = per.index(data[0])
        assert per[k:k + 64] == data, "an idle period (underrun) inside the sine"
        assert all(p[1] == P for p in per), [p[1] for p in per]
        err = max(abs(p[2] / P - s / 256) for p, s in zip(data, sine))
        self.log(f"  mean level per period = sample / 256 exactly (max error {err:.4f})")
        assert err == 0
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("a 1 kHz sine at 8 kS/s (PRELOAD2 = 7499), the PDM captured at 60 MHz: means, spectrum, SNR vs the v1 PWM")
        SP = 7500
        CYC = 6
        tone = [int(round(128 + 100 * math.sin(2 * math.pi * k / 8))) for k in range(8 * CYC)]
        await tqv.write_word_reg(REG_PRELOAD2, SP - 1)
        await self.clocks(SP * 2)
        t2 = len(peek.samples)
        for b in tone[:8]:
            await tqv.write_byte_reg(REG_FIFO, b, sync=False)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        nxt = 8
        while nxt < len(tone):
            if await bench.irq():
                await tqv.write_byte_reg(REG_INT_CLR0, 0x80, sync=False)
                for b in tone[nxt:nxt + 4]:
                    await tqv.write_byte_reg(REG_FIFO, b, sync=False)
                nxt += 4
        await self.clocks(SP * 10)                                   # the last 8 samples in the FIFO play out
        per = peek.periods(t2)
        data = [p for p in per if not p[3]]
        assert [p[1] for p in data] == [SP] * len(tone) and len(data) == len(tone), ([p[1] for p in data], len(data))
        k = per.index(data[0])
        assert per[k:k + len(tone)] == data, "an underrun inside the tone"
        lsb_err = [p[2] * 256 / SP - s for p, s in zip(data, tone)]
        self.log(f"  {len(data)} periods of {SP} clocks, ones * 256 / {SP} - sample: max |error| {max(abs(e) for e in lsb_err):.4f} LSB")
        assert max(abs(e) for e in lsb_err) < 1.0

        # the PDM bits of the tone, one per clock, from the first LOAD + LAG
        a = data[0][0] + peek.LAG
        pdm = np.array([x[1] for x in peek.samples[a:a + SP * len(tone)]], dtype=float)
        # the v1 PWM on the same samples: 256-clock carrier cycles, high for `sample` clocks, the period truncated
        pwm = np.zeros_like(pdm)
        for n, s in enumerate(tone):
            cyc = np.zeros(256); cyc[:s] = 1.0
            pwm[n * SP:(n + 1) * SP] = np.tile(cyc, SP // 256 + 1)[:SP]
        zoh = np.repeat(np.array(tone, dtype=float) / 256.0, SP)
        FS = 60e6

        def band_snr(x, ref, fmax):
            """ SNR of x against the reference in 0..fmax: decimate by 75 (800 kHz) with a boxcar, FFT,
                signal = the 1 kHz bin, noise = every other bin up to fmax except DC """
            D = 75
            xd = x.reshape(-1, D).mean(axis=1) - x.mean()
            X = np.fft.rfft(xd * np.hanning(len(xd)))
            fr = np.fft.rfftfreq(len(xd), D / FS)
            sig = CYC                                        # 1 kHz = bin CYC over CYC cycles
            p = np.abs(X) ** 2
            s = p[sig - 1:sig + 2].sum()
            band = (fr > 0) & (fr <= fmax)
            band[sig - 1:sig + 2] = False
            return 10 * math.log10(s / p[band].sum())

        def err_snr(x, ref, fmax):
            """ SNR of x against ref: the ideal's power over the in-band power of (x - ref) """
            D = 75
            e = (x - ref).reshape(-1, D).mean(axis=1)
            r = (ref - ref.mean()).reshape(-1, D).mean(axis=1)
            E = np.abs(np.fft.rfft(e * np.hanning(len(e)))) ** 2
            R = np.abs(np.fft.rfft(r * np.hanning(len(r)))) ** 2
            fr = np.fft.rfftfreq(len(e), D / FS)
            band = (fr > 0) & (fr <= fmax)
            return 10 * math.log10(R[band].sum() / E[band].sum())

        t = np.arange(len(pdm)) / FS
        ideal = (128 + 100 * np.sin(2 * np.pi * 1000 * t)) / 256.0
        res = {}
        for name, x in (("PDM", pdm), ("PWM", pwm), ("ZOH", zoh)):
            res[name] = (band_snr(x, None, 4e3), band_snr(x, None, 20e3), err_snr(x, ideal, 4e3), err_snr(x, zoh, 4e3) if name != "ZOH" else float("inf"))
            self.log(f"  {name}: SNR 0-4 kHz {res[name][0]:.1f} dB, 0-20 kHz {res[name][1]:.1f} dB (bins vs the 1 kHz line; the 8 kS/s "
                     f"images limit the wider band); error vs the sample staircase {res[name][3]:.1f} dB below the signal "
                     f"(vs the continuous sine {res[name][2]:.1f} dB: the staircase's own half-sample delay, the same for all three)")
        # the full-rate spectrum: the strongest line above 20 kHz (the PWM's carrier at 234 kHz) and the PDM's level there
        X = np.abs(np.fft.rfft(pdm - pdm.mean())) ** 2
        Y = np.abs(np.fft.rfft(pwm - pwm.mean())) ** 2
        fr = np.fft.rfftfreq(len(pdm), 1 / FS)
        sig = X[(fr > 900) & (fr < 1100)].sum()
        car = (fr > 230e3) & (fr < 240e3)
        self.log(f"  full-rate spectrum, 230-240 kHz relative to the 1 kHz tone: PWM {10 * math.log10(Y[car].sum() / sig):+.1f} dB, "
                 f"PDM {10 * math.log10(X[car].sum() / sig):+.1f} dB; PDM noise 1-10 MHz {10 * math.log10(X[(fr > 1e6) & (fr < 10e6)].sum() / sig):+.1f} dB")
        assert res["PDM"][0] > 40 and res["PDM"][3] > 60, res["PDM"]

        peek.stop()
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_word_reg(REG_CONST, 0)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await bench.disable()


# =============================================================================
# Pictures for the sigma-delta write-up: capture runs of the v2 DAC (the PDM
# pin stream per clock) and the v2 ADC (window counts of synthetic inputs
# through the RC model) into test/sd_captures/ for the offline plot scripts
# in the blog's assets/plots/ (sd_dac_plots.py, sd_adc_plots.py).
# Run with SIM_BUILD=sim_build/sdplot WAVES=0.
# =============================================================================
import numpy as _np
from user_peripherals.prism import adpcm_model as _adpcm

SD_CAPTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "sd_captures")


class RcSource(RcIntegrator):
    ''' The RcIntegrator with a time-varying input: `seq` is Vin per clock
        (a numpy array, the last value held afterwards) '''
    def __init__(self, dut, seq, **kw):
        super().__init__(dut, float(seq[0]), **kw)
        self.seq, self.k = seq, 0

    async def run(self):
        seq, last = self.seq, len(self.seq) - 1
        while True:
            await RisingEdge(self.dut.clk)
            self.vin = float(seq[self.k if self.k < last else last])
            self.k += 1
            fb = (_uo_out(self.dut) >> self.pin) & 1
            self.v += ((self.vin - self.v) + (self.vdd * fb - self.v)) / self.tau
            c = 1 if self.v > self.vdd / 2 else 0
            self.dut.ui_in[self.comp].value = c
            self.n += 1


class SdPlotDacTest(PrismTest):
    ''' chroma_sddac2 capture run for the plots: the PDM pin (uo_out[2]) per
        clock while the DAC plays (1) a 1 kHz sine at 8 kS/s, 160 samples,
        and (2) the ADPCM test's audio sequence (sine 6000 / square / full-
        scale sine / sine 12000) decoded by the Python IMA model that the
        ADPCM chroma test matches exactly, top 8 bits, at 8 kS/s.  Writes
        sd_captures/sd_dac_<name>_pdm.npy (packed bits from the first LOAD
        + 3 clocks, len(samples) * 7500 bits) and _samples.npy. '''
    name = "sigma-delta DAC capture for the plots"

    async def run(self):
        import math
        tqv, bench, dut = self.tqv, self.bench, self.dut
        SP = 7500
        os.makedirs(SD_CAPTURES, exist_ok=True)
        await tqv.write_word_reg(REG_PRELOAD2, SP - 1)
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN)
        await tqv.write_word_reg(REG_CFG1, (4 << 16) | (3 << 26))
        await tqv.write_word_reg(REG_CONST, 0x80)
        await tqv.write_word_reg(REG_CFG0, chroma_sddac2_ctrlReg)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await bench.load_chroma(chroma_sddac2, chroma_sddac2_ctrlReg, chroma_sddac2_pinmuxReg)
        peek = SdDac2Test.Peek(dut)
        peek.start()
        await self.clocks(SP * 2)

        async def play(name, samples):
            t0 = len(peek.samples)
            for b in samples[:8]:
                await tqv.write_byte_reg(REG_FIFO, b, sync=False)
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            nxt = 8
            while nxt < len(samples):
                if await bench.irq():
                    await tqv.write_byte_reg(REG_INT_CLR0, 0x80, sync=False)
                    for b in samples[nxt:nxt + 4]:
                        await tqv.write_byte_reg(REG_FIFO, b, sync=False)
                    nxt += 4
            await self.clocks(SP * 10)
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            per = peek.periods(t0)
            data = [p for p in per if not p[3]]
            assert len(data) == len(samples) and all(p[1] == SP for p in data), (len(data), len(samples))
            k = per.index(data[0])
            assert per[k:k + len(samples)] == data, "underrun inside the stream"
            a = data[0][0] + peek.LAG
            bits = _np.array([x[1] for x in peek.samples[a:a + SP * len(samples)]], dtype=_np.uint8)
            ones = bits.reshape(len(samples), SP).sum(axis=1)
            err = _np.abs(ones * 256.0 / SP - _np.array(samples)).max()
            self.log(f"  {name}: {len(samples)} samples, {len(bits)} PDM bits, max mean error {err:.4f} LSB")
            assert err < 1.0
            _np.save(os.path.join(SD_CAPTURES, f"sd_dac_{name}_pdm.npy"), _np.packbits(bits))
            _np.save(os.path.join(SD_CAPTURES, f"sd_dac_{name}_samples.npy"), _np.array(samples, dtype=_np.uint8))
            del peek.samples[:a]

        self.log("1 kHz sine, 8 kS/s, 160 samples (20 ms)")
        sine = [int(round(128 + 100 * math.sin(2 * math.pi * k / 8))) for k in range(160)]
        await play("sine1k", sine)

        self.log("the ADPCM test's audio through the IMA model, top 8 bits (8 kS/s)")
        pcm = (_adpcm.sine(96, 6000, 1000) + _adpcm.square(48, 32767, 24) +
               _adpcm.sine(64, 32767, 1000) + _adpcm.sine(16, 12000, 1000))
        dec = [max(-32768, min(32767, d[1])) for d in _adpcm.decode(_adpcm.encode(pcm))]
        aud = [(s >> 8) + 128 for s in dec]
        await play("adpcm", aud)

        peek.stop()
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_word_reg(REG_CONST, 0)
        await bench.disable()


class SdPlotAdcTest(PrismTest):
    ''' chroma_sdadc2 capture run for the plots: N = 1024 (58.59 kS/s, counts
        0 .. 1019) into the SRAM FIFO, the host popping FIFO32 words live;
        the RcSource model drives the RC node from a per-clock Vin array:
        a coherent ~1 kHz sine, a two-tone, a V.32bis-style 16-QAM modem
        signal (2400 baud, 1800 Hz, RRC 0.12) and a V.34-style one (3200
        baud, 1829 Hz), each about 80 % of the range around mid-scale.
        Writes sd_captures/sd_adc_<name>_counts.npy (int16) and
        _vin.npy (Vin / Vdd at the window centres). '''
    name = "sigma-delta ADC capture for the plots"

    N = 1024
    M = 2304          # windows per signal (2048 + the settling)
    VDD = 3.3
    FS = 60e6

    @staticmethod
    def rrc(alpha, sps, span):
        t = _np.arange(-span * sps, span * sps + 1) / sps
        h = _np.zeros_like(t)
        for i, x in enumerate(t):
            if abs(x) < 1e-9:
                h[i] = 1 - alpha + 4 * alpha / _np.pi
            elif abs(abs(4 * alpha * x) - 1) < 1e-9:
                h[i] = alpha / _np.sqrt(2) * ((1 + 2 / _np.pi) * _np.sin(_np.pi / (4 * alpha)) +
                                              (1 - 2 / _np.pi) * _np.cos(_np.pi / (4 * alpha)))
            else:
                h[i] = (_np.sin(_np.pi * x * (1 - alpha)) + 4 * alpha * x * _np.cos(_np.pi * x * (1 + alpha))) / \
                       (_np.pi * x * (1 - (4 * alpha * x) ** 2))
        return h / _np.sqrt((h ** 2).sum())

    def qam16(self, baud, fc, alpha, dur, seed):
        ''' a 16-QAM passband signal on a 480 kHz grid, peak 1.0 '''
        fi = 480000
        sps = fi // baud
        n_sym = int(dur * baud) + 24
        rng = _np.random.default_rng(seed)
        lv = _np.array([-3, -1, 1, 3], dtype=float)
        sym = lv[rng.integers(0, 4, n_sym)] + 1j * lv[rng.integers(0, 4, n_sym)]
        up = _np.zeros(n_sym * sps, dtype=complex)
        up[::sps] = sym
        h = self.rrc(alpha, sps, 12)
        bb = _np.convolve(up, h)[len(h) // 2:len(h) // 2 + n_sym * sps]
        t = _np.arange(len(bb)) / fi
        pb = (bb * _np.exp(2j * _np.pi * fc * t)).real
        return fi, pb / _np.abs(pb).max()

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        N, M, VDD = self.N, self.M, self.VDD
        os.makedirs(SD_CAPTURES, exist_ok=True)
        dut.ui_in[2].value = 0
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await tqv.write_word_reg(REG_CFG3, CFG3_CNT_EN | CFG3_FIFO32)
        await tqv.write_word_reg(REG_CFG1, 0)
        ctrl = chroma_sdadc2_ctrlReg | CFG_FIFO_SRAM
        await tqv.write_word_reg(REG_CFG0, ctrl)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        await bench.load_chroma(chroma_sdadc2, ctrl, chroma_sdadc2_pinmuxReg)
        await self.clocks(10)
        clocks = N * (M + 2) + 4000
        tt = _np.arange(clocks) / self.FS

        async def capture(name, vin):
            ''' vin: Vin per clock in volts '''
            src = RcSource(dut, vin.astype(_np.float32), tau=10000.0, vdd=VDD)
            src.start()
            await self.clocks(2000)
            await tqv.write_word_reg(REG_FIFO_ST, 0)
            k0 = src.k
            await tqv.write_word_reg(REG_PRELOAD2, N - 1)
            got = []
            polls = 0
            while len(got) < M + 1:
                st = await tqv.read_word_reg(REG_FIFO_ST)
                polls += 1
                if fifo_count(st) >= 4:
                    w = await tqv.read_word_reg(REG_FIFO32)
                    got += [w & 0xFFFF, (w >> 16) & 0xFFFF]
                else:
                    await self.clocks(400)
            await tqv.write_word_reg(REG_PRELOAD2, 0)
            src.stop()
            counts = _np.array(got[1:M + 1], dtype=_np.int16)        # the immediate tick's stale window dropped
            # Vin / Vdd at the window centres: window i spans clocks k0 + ~bus + i * N .. the bus delay is
            # unknown to the clock, so take the model's own timeline: the first real window starts at the
            # first tick after the PRELOAD2 write, within ~300 clocks of k0
            cen = k0 + 300 + N * (_np.arange(M) + 0.5)
            vref = vin[_np.minimum(cen.astype(int), len(vin) - 1)] / VDD
            self.log(f"  {name}: {len(counts)} windows, counts {counts.min()} .. {counts.max()}, "
                     f"mean {counts.mean():.1f}, expected mean {(N - 5) * vref.mean():.1f}; {polls} status polls")
            assert counts.min() >= 0 and counts.max() <= N - 5
            _np.save(os.path.join(SD_CAPTURES, f"sd_adc_{name}_counts.npy"), counts)
            _np.save(os.path.join(SD_CAPTURES, f"sd_adc_{name}_vin.npy"), vref.astype(_np.float32))

        fs_adc = self.FS / N
        f1 = fs_adc * 35 / 2048                        # coherent in 2048 windows: 1001.28 Hz
        f2 = fs_adc * 245 / 2048                       # 7008.97 Hz
        self.log(f"ADC at {fs_adc:.2f} S/s, N = {N}: sine {f1:.2f} Hz, two-tone {f1:.2f} + {f2:.2f} Hz, V.32bis, V.34")
        mid = VDD / 2
        await capture("sine1k", mid + 0.4 * VDD * _np.sin(2 * _np.pi * f1 * tt))
        await capture("twotone", mid + 0.2 * VDD * (_np.sin(2 * _np.pi * f1 * tt) + _np.sin(2 * _np.pi * f2 * tt)))
        for name, baud, fc, seed in (("v32bis", 2400, 1800, 1), ("v34", 3200, 1829, 2)):
            fi, pb = self.qam16(baud, fc, 0.12, clocks / self.FS + 0.01, seed)
            vin = mid + 0.4 * VDD * _np.interp(tt, _np.arange(len(pb)) / fi, pb)
            await capture(name, vin)

        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG0, chroma_sdadc2_ctrlReg)
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        dut.ui_in[2].value = 0
        await bench.disable()


class SdAdcTest(PrismTest):
    """ chroma_sdadc: a first-order sigma-delta ADC on one input and one
        output pin.  The RcIntegrator model is the external network (Vin
        and the feedback pin through equal resistors into one capacitor,
        the comparator at Vdd / 2 on ui_in[2]); the chroma feeds back the
        complement of the comparator on uo_out[1] and steps count1 on every
        comparator one; timer 2 (PRELOAD2 = N - 1) marks the N-clock
        windows and the host interrupt.  Checks, against the model at five
        input levels: every window is exactly N clocks (the IRQ-state
        clocks, from the state trace); the count of ones per window is
        Vin / Vdd * (N - 1) within a few counts and linear in Vin (slope
        and intercept of a least-squares fit); the RC node stays within a
        few mV of the threshold (the loop is closed); the host's view: the
        interrupt flag per window and the COUNT1 difference over an exact
        number of windows. """
    name = "sigma-delta ADC chroma (first order, RC integrator model)"

    class Peek:
        """ shard 0's state and count1 every clock """
        def __init__(self, dut):
            prism = dut.user_project.i_peripherals.i_prism
            self.clk = dut.clk
            self.si = prism.i_prism.trace_si
            self.count1 = prism.SH[0].count1
            self.samples = []
        async def _run(self):
            while True:
                await FallingEdge(self.clk)
                try:
                    self.samples.append((int(self.si.value), int(self.count1.value)))
                except ValueError:
                    self.samples.append((-1, 0))
        def start(self):
            self.task = cocotb.start_soon(self._run())
        def stop(self):
            self.task.kill()
        def windows(self, first):
            """ (clock, count1) at every IRQ-state clock from sample `first` on """
            return [(k, s[1]) for k, s in enumerate(self.samples) if k >= first and s[0] == 1]

    VDD = 3.3
    TOL = 3           # counts: the first-order loop's bounded error plus the 3-clock loop delay (tau = 10000 clocks)

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[2].value = 0
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await bench.load_chroma(chroma_sdadc, chroma_sdadc_ctrlReg, chroma_sdadc_pinmuxReg)
        assert chroma_sdadc_ctrlReg & (1 << 11) and chroma_sdadc_ctrlReg & (1 << 14), "count1 32-bit, counting up"
        peek = self.Peek(dut)
        peek.start()
        await self.clocks(10)

        async def measure(vin, N, windows=4, settle=2, tau=10000.0):
            """ the loop at vin with N-clock windows: (window lengths, counts per window, the model) """
            rc = RcIntegrator(dut, vin, tau=tau, vdd=self.VDD)
            rc.start()
            await self.clocks(2000)                            # the node starts at the threshold: the limit cycle settles
            await tqv.write_word_reg(REG_PRELOAD2, N - 1)      # the first tick N clocks from here
            first = len(peek.samples)
            rc.mark()
            await self.clocks(N * (windows + settle + 1) + 4)
            await tqv.write_word_reg(REG_PRELOAD2, 0)
            rc.stop()
            w = peek.windows(first)
            gaps   = [b[0] - a[0] for a, b in zip(w, w[1:])]
            counts = [(b[1] - a[1]) & 0xFFFFFFFF for a, b in zip(w, w[1:])]
            assert len(counts) >= windows + settle, f"{len(counts)} windows seen, expected {windows + settle}"
            return gaps, counts[settle:settle + windows], rc

        self.log("five input levels, N = 1024: window length, count vs Vin / Vdd * (N - 1), the loop stays closed")
        N = 1024
        levels = [0.1, 0.25, 0.5, 0.75, 0.9]
        means = []
        for lv in levels:
            gaps, counts, rc = await measure(lv * self.VDD, N)
            exp = lv * (N - 1)
            self.log(f"  Vin = {lv:.2f} Vdd: windows {gaps[:3]}... counts {counts} expected {exp:.1f}, "
                     f"node ripple {rc.ripple() * 1000:.1f} mV, feedback high {rc.fb_ones / rc.n:.3f} of the clocks")
            assert all(g == N for g in gaps), f"window lengths {gaps}, expected {N}"
            for c in counts:
                assert abs(c - exp) <= self.TOL, f"Vin {lv} Vdd: count {c}, expected {exp:.1f} +- {self.TOL}"
            assert rc.ripple() < 0.05, f"RC node ripple {rc.ripple():.3f} V: the loop is not holding the threshold"
            assert abs(rc.fb_ones / rc.n - (1 - lv)) < 0.01, "the feedback duty is not 1 - Vin / Vdd"
            means.append(sum(counts) / len(counts))
        # least-squares line through (level, mean count)
        n = len(levels)
        sx, sy = sum(levels), sum(means)
        sxx = sum(x * x for x in levels)
        sxy = sum(x * y for x, y in zip(levels, means))
        slope = (n * sxy - sx * sy) / (n * sxx - sx * sx)
        icpt  = (sy - slope * sx) / n
        self.log(f"  linear fit: {slope:.1f} counts per Vdd (ideal {N - 1}), intercept {icpt:.2f} counts")
        assert abs(slope - (N - 1)) <= 0.01 * (N - 1), f"slope {slope:.1f}, expected {N - 1} within 1 %"
        assert abs(icpt) <= 2.0, f"intercept {icpt:.2f} counts"

        self.log("N = 256 (8 bits, 234 kS/s at 60 MHz) at a quarter and half scale")
        for lv in (0.25, 0.5):
            gaps, counts, rc = await measure(lv * self.VDD, 256, windows=6)
            exp = lv * 255
            self.log(f"  Vin = {lv:.2f} Vdd: counts {counts} expected {exp:.1f}")
            assert all(g == 256 for g in gaps), gaps
            assert all(abs(c - exp) <= self.TOL for c in counts), (counts, exp)

        self.log("the host's view: an interrupt per window, cleared by the host; COUNT1 reads the live total (N = 4096)")
        N = 4096
        rc = RcIntegrator(dut, 0.5 * self.VDD, tau=10000.0, vdd=self.VDD)
        rc.start()
        await self.clocks(2000)
        await tqv.write_word_reg(REG_PRELOAD2, N - 1)           # (timer 2 ticks at once when started from 0)
        await self.clocks(8)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert not await bench.irq(), "interrupt before the first window ended"
        for _ in range(40):                                     # the first tick, within N clocks
            if await bench.irq():
                break
        else:
            assert False, "no interrupt at the end of the window"
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        assert not await bench.irq()
        k1 = len(peek.samples)
        c1 = await tqv.read_word_reg(REG_COUNT1)
        await self.clocks(3 * N)
        c2 = await tqv.read_word_reg(REG_COUNT1)
        k2 = len(peek.samples)
        assert await bench.irq(), "no interrupt during three windows"
        trace = [c for _, c in peek.samples[k1:k2]]
        assert c1 in trace and c2 in trace, "COUNT1 did not read the live total"
        span = trace.index(c2) - trace.index(c1)                # clocks between the two reads
        d = (c2 - c1) & 0xFFFFFFFF
        exp = 0.5 * span * (N - 1) / N
        self.log(f"  COUNT1 {c1:#x} -> {c2:#x}: {d} ones in {span} clocks (~{span / N:.2f} windows), expected {exp:.1f}")
        assert abs(d - exp) <= 2 * self.TOL, (d, exp)
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        rc.stop()
        peek.stop()
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        dut.ui_in[2].value = 0
        await bench.disable()


class SdDacTest(PrismTest):
    """ chroma_sddac: an 8-bit PWM DAC on uo_out[2] fed from the shard's
        FIFO, one sample per 256-clock period (timer 2), high for `sample`
        clocks (count3 counts the clocks against a limit loaded from the
        popped byte), idle at K0 when the FIFO is empty.  The pin is sampled
        every clock and cut into periods at the LOAD / URLOAD clocks (the
        state trace): every period is 256 clocks, its high time is the
        sample (a 16-step ramp pushed before enabling, 0 and 255 included),
        one pop per period, the idle level K0 = 0x80 before the first
        sample and after the FIFO runs dry, the underrun interrupt once, a
        64-sample sine streamed through FIFO32 with refills on the
        almost-empty interrupt and no underrun, and a 512-clock period
        (half the sample rate: count3 wraps, so the 256-clock carrier runs
        twice per sample). """
    name = "PWM audio DAC chroma (8-bit samples from the FIFO, 256-clock period)"

    class Peek:
        """ shard 0's state and the PWM pin every clock """
        def __init__(self, dut, pin=2):
            prism = dut.user_project.i_peripherals.i_prism
            self.dut, self.pin = dut, pin
            self.si = prism.i_prism.trace_si
            self.samples = []
        async def _run(self):
            while True:
                await FallingEdge(self.dut.clk)
                try:
                    si = int(self.si.value)
                except ValueError:
                    si = -1
                self.samples.append((si, (_uo_out(self.dut) >> self.pin) & 1))
        def start(self):
            self.task = cocotb.start_soon(self._run())
        def stop(self):
            self.task.kill()
        def periods(self, first):
            """ From sample `first`: a list of (start clock, length, high clocks, idle) per
                period, a period starting at every URLOAD (idle = True) or LOAD clock """
            s = self.samples
            starts = [k for k in range(first, len(s)) if s[k][0] in (1, 3)]      # compiled rows: URLOAD 1, LOAD 3
            out = []
            for a, b in zip(starts, starts[1:]):
                # the pin is registered: it shows the state's cond_out one clock later
                out.append((a, b - a, sum(x[1] for x in s[a + 1:b + 1]), s[a][0] == 1))
            return out

    K0 = 0x80

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        P = 256
        await tqv.write_word_reg(REG_PRELOAD2, P - 1)
        await tqv.write_word_reg(REG_CFG1, (4 << 16) | (3 << 26))     # input 21 = almost empty, count <= 4
        await tqv.write_word_reg(REG_CONST, self.K0)                 # the idle level
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_CFG0, chroma_sddac_ctrlReg)     # TX FIFO: fill it before the FSM starts
        await tqv.write_word_reg(REG_FIFO_ST, 0)
        ramp = [17 * k for k in range(16)]                           # 0 .. 255
        for b in ramp:
            await tqv.write_byte_reg(REG_FIFO, b)
        assert fifo_count(await tqv.read_word_reg(REG_FIFO_ST)) == 16
        peek = self.Peek(dut)
        peek.start()
        t0 = len(peek.samples)
        await bench.load_chroma(chroma_sddac, chroma_sddac_ctrlReg, chroma_sddac_pinmuxReg)
        await self.clocks(P * 22)

        self.log("a 16-step ramp: 256-clock periods, high time = sample, one pop per period, then the idle level")
        per = peek.periods(t0)
        data = [p for p in per if not p[3]]
        idle = [p for p in per if p[3]]
        self.log(f"  {len(per)} periods: {len(data)} samples {[p[2] for p in data]}, {len(idle)} idle")
        assert [p[2] for p in data] == ramp, "the high times are not the ramp"
        assert all(p[1] == P for p in per[1:]), f"period lengths {[p[1] for p in per[1:]]}"   # the first starts at enable
        # the samples came out back to back, after one or more idle periods, then idle again at K0
        k = per.index(data[0])
        assert k >= 1 and all(p[3] for p in per[:k]), "samples before the first tick"
        assert per[k:k + 16] == data, "idle periods among the samples"
        assert all(p[3] and p[2] == self.K0 for p in per[k + 16:]), "not idle at K0 after the FIFO ran dry"
        assert all(p[2] == self.K0 for p in per[1:k]), "the start is not the idle level"
        assert await tqv.read_word_reg(REG_FIFO_ST) & 1, "FIFO not empty"
        assert await bench.irq(), "no interrupt (almost empty, then the underrun)"
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await self.clocks(P * 4)
        assert not await bench.irq(), "the underrun interrupt repeats while idle"

        self.log("a 64-sample sine streamed through FIFO32, refilled on the almost-empty interrupt")
        import math
        sine = [int(round(128 + 100 * math.sin(2 * math.pi * k / 64))) for k in range(64)]
        await tqv.write_word_reg(REG_CFG3, CFG3_FIFO32)
        words = [sine[4 * k] | (sine[4 * k + 1] << 8) | (sine[4 * k + 2] << 16) | (sine[4 * k + 3] << 24) for k in range(16)]
        t1 = len(peek.samples)
        for w in words[:3]:
            await tqv.write_word_reg(REG_FIFO32, w, sync=False)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        nxt = 3
        while nxt < len(words):
            if await bench.irq():
                await tqv.write_byte_reg(REG_INT_CLR0, 0x80, sync=False)
                for w in words[nxt:nxt + 2]:
                    await tqv.write_word_reg(REG_FIFO32, w, sync=False)
                nxt += 2
        await self.clocks(P * 20)
        per = peek.periods(t1)
        data = [p for p in per if not p[3]]
        self.log(f"  {len(data)} sample periods, high times {[p[2] for p in data]}")
        assert [p[2] for p in data] == sine, "the high times are not the sine"
        k = per.index(data[0])
        assert per[k:k + 64] == data, "an idle period (underrun) inside the sine"
        assert all(p[1] == P for p in per), [p[1] for p in per]
        mean = [p[2] / P for p in data]
        err = max(abs(m - s / P) for m, s in zip(mean, sine))
        self.log(f"  mean level per period = sample / 256 exactly (max error {err:.4f}), e.g. {mean[:4]}")
        assert err == 0
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("a 512-clock period (PRELOAD2 = 511, half the sample rate): two 256-clock carrier cycles per sample")
        await tqv.write_word_reg(REG_PRELOAD2, 511)
        t2 = len(peek.samples)
        for b in (10, 200, 255, 0):
            await tqv.write_byte_reg(REG_FIFO, b, sync=False)
        await self.clocks(512 * 8)
        per = peek.periods(t2)
        data = [p for p in per if not p[3]]
        halves = [(sum(x[1] for x in peek.samples[p[0] + 1:p[0] + 257]),
                   sum(x[1] for x in peek.samples[p[0] + 257:p[0] + 513])) for p in data]
        self.log(f"  periods {sorted(set(p[1] for p in per[2:]))}, high times {[p[2] for p in data]}, per carrier cycle {halves}")
        assert [p[2] for p in data] == [20, 400, 510, 0], [p[2] for p in data]
        assert halves == [(10, 10), (200, 200), (255, 255), (0, 0)], halves   # count3 wraps: the carrier stays 256 clocks
        assert all(p[1] == 512 for p in per[2:]), [p[1] for p in per]
        assert all(p[2] == 2 * self.K0 for p in per if p[3] and p[1] == 512), "idle level at the new period"
        peek.stop()
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await tqv.write_word_reg(REG_CFG1, 0)
        await tqv.write_word_reg(REG_CONST, 0)
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await bench.disable()


class PrbsTest(PrismTest):
    ''' chroma_prbs_gen (PRBS-7 on uo_out[1], one error per host_in[1]
        toggle) and chroma_prbs_chk (RX on ui_in[2], SYNC on uo_out[2], ERR
        on uo_out[3], errors in the 32-bit counter, loss of sync = the
        interrupt).  Three parts: the generator alone against the PRBS-7
        reference (a full period, the period itself, the bit timing, three
        injected errors); the checker alone against a Python source (lock,
        zero errors over 1000 bits, the exact count of five sparse errors,
        an inserted and a dropped bit each re-synchronising, a burst, the
        shortest bit period, a dead line); then both fractured through a
        loopback wire with error and slip injection. '''
    name = "PRBS bit-error-rate tester (chroma_prbs_gen / chroma_prbs_chk)"
    P = 8                                    # clocks per bit for the main run
    WINDOW = 32                              # bits per sync window (LIMIT3 + 1)
    LOSS = 8                                 # errors in a window = loss of sync (COMPARE)
    FAST = (6, 5, 4, 3, 2)                   # bit periods tried for the speed limit

    # the checker's states (chroma_prbs_chk.v)
    SYNC_STATES = (0, 1, 2)

    async def gen_setup(self, base, period, seed=0x7F):
        ''' The generator's host-side registers (chroma_prbs_gen.v header) '''
        tqv = self.tqv
        await tqv.write_word_reg(REG_PRELOAD + base, period - 1)
        await tqv.write_byte_reg(REG_COMM + base, seed)
        await tqv.write_byte_reg(REG_COMPARE + base, 1)
        await tqv.write_word_reg(REG_CFG2 + base, 6 | (7 << 4))
        await tqv.write_word_reg(REG_CFG3 + base, CFG3_SMP_EN | CFG3_SMP_SRC(9) | CFG3_SMP_ANY | CFG3_SMP_CNT2)
        await tqv.write_word_reg(REG_HOST + base, 0)

    async def chk_setup(self, base, period, window=None, loss=None):
        ''' The checker's host-side registers (chroma_prbs_chk.v header) '''
        tqv = self.tqv
        await tqv.write_word_reg(REG_PRELOAD + base, period - 1)
        await tqv.write_word_reg(REG_CFG2 + base, 6 | (7 << 4) | (15 << 8))
        await tqv.write_word_reg(REG_CFG3 + base, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_ANY | CFG3_SMP_TIMER |
                                                  CFG3_SMP_PRESET(1) | CFG3_CNT_EN)
        await tqv.write_byte_reg(REG_LIMIT3 + base, (window or self.WINDOW) - 1)
        await tqv.write_byte_reg(REG_COMPARE + base, loss or self.LOSS)
        await tqv.write_word_reg(REG_CRC + base, 0)

    async def bits(self, n, period=None):
        await self.clocks(n * (period or self.P))

    async def errors(self, base=0):
        return await self.tqv.read_word_reg(REG_CRC + base)

    async def run(self):
        parts = os.environ.get("PRBS_PART", "gen,chk,loop").split(",")     # a subset while debugging
        if "gen" in parts:
            await self.generator()
        if "chk" in parts:
            await self.checker()
        if "loop" in parts:
            await self.loopback()

    # ---- the generator against the reference -------------------------------------
    async def generator(self):
        tqv, bench, dut, P = self.tqv, self.bench, self.dut, self.P
        self.log("generator: PRBS-7 on uo_out[1] against the reference sequence")
        await self.gen_setup(0, P)
        await bench.load_chroma(chroma_prbs_gen, chroma_prbs_gen_ctrlReg, chroma_prbs_gen_pinmuxReg)
        bench.chroma = 'prbs_gen'
        mon = self.start(prbs.PrbsMonitor(dut, pin=1, period=P))
        await self.bits(20)
        assert mon.edges == [] and (int(dut.uo_out.value) >> 1) & 1 == 1, "TX idles high before the start"
        await tqv.write_word_reg(REG_HOST, 1)                           # run
        await self.bits(300)
        got = mon.bits
        assert len(got) >= 290, f"{len(got)} bits recovered"
        assert prbs.is_prbs7(got), f"not a PRBS-7 window: {''.join(map(str, got[:64]))}"
        assert prbs.period(got[:254]) == 127, f"period {prbs.period(got[:254])}"
        gaps = [(b - a) for a, b in zip(mon.edges, mon.edges[1:])]
        assert all(g % P == 0 for g in gaps), f"edge spacings not multiples of {P}: {sorted(set(gaps))[:8]}"
        self.log(f"    {len(got)} bits, period 127, edge spacings all multiples of {P} clocks")

        self.log("generator: three injected errors, one per host_in[1] toggle")
        n0 = len(got)
        for k in range(3):
            await tqv.write_word_reg(REG_HOST, 1 | (((k + 1) & 1) << 1))  # toggle host_in[1], keep running
            await self.bits(12)
        await self.bits(20)
        got = mon.bits
        want = prbs.continuation(got[:n0], len(got) - n0)
        wrong = [i for i, (a, b) in enumerate(zip(got[n0:], want)) if a != b]
        assert len(wrong) == 3, f"{len(wrong)} wrong bits at {wrong[:8]}, expected 3"
        assert all(wrong[i + 1] - wrong[i] >= 8 for i in range(2)), f"errors at {wrong}"
        assert await tqv.read_byte_reg(REG_COUNT2) == 0, "count2 not cleared after the injection"
        self.log(f"    wrong bits at {wrong} of {len(got) - n0}, the stream in phase after each")
        await tqv.write_word_reg(REG_HOST, 0)
        await bench.disable()
        await tqv.write_word_reg(REG_CFG3, 0)
        mon.stop()

    # ---- the checker against a Python source --------------------------------------
    async def checker(self):
        tqv, bench, dut, P = self.tqv, self.bench, self.dut, self.P
        self.log("checker: lock onto a PRBS-7 source on ui_in[2]")
        src = self.start(prbs.PrbsSource(dut, pin=2, period=P))
        sync = self.start(prbs.EdgeCounter(dut, 2))
        err = self.start(prbs.EdgeCounter(dut, 3))
        await self.chk_setup(0, P)
        await self.bits(10)
        await bench.load_chroma(chroma_prbs_chk, chroma_prbs_chk_ctrlReg, chroma_prbs_chk_pinmuxReg)
        bench.chroma = 'prbs_chk'
        await self.bits(40)
        assert sync.level() == 1, "SYNC low 40 bits after the start"
        assert len(sync.rises) == 1 and sync.falls == [], f"SYNC rises {sync.rises} falls {sync.falls}"
        assert await bench.curr_state() not in self.SYNC_STATES
        self.log(f"    locked (SYNC up at clock {sync.rises[0]} of this part)")

        self.log("checker: 1000 clean bits")
        e0 = await self.errors()
        await self.bits(1000)
        assert await self.errors() == e0 == 0, f"{await self.errors()} errors on a clean line"
        assert not await bench.irq() and sync.falls == [] and err.rises == []

        self.log("checker: five single errors, 50 bits apart, counted exactly")
        src.inject(5, gap=50)
        await self.bits(5 * 50 + 60)
        assert src.flips == 5
        assert await self.errors() == 5, f"counter {await self.errors()}, 5 injected"
        assert len(err.rises) == 5, f"{len(err.rises)} ERR pulses"
        assert all((b - a) % P == 0 or (b - a) % P == P - 1 or (b - a) % P == 1 for a, b in zip(err.rises, err.rises[1:]))
        assert sync.falls == [] and not await bench.irq(), "a sync loss on sparse errors"
        self.log(f"    ERR pulses {[b - a for a, b in zip(err.rises, err.rises[1:])]} clocks apart")

        async def disturb(what, action, losses=1):
            ''' A slip or a burst: the interrupt, SYNC down and up again (a
                burst longer than the re-seed may cost a second loss), and
                no more errors once re-locked '''
            self.log(f"checker: {what}")
            falls0, rises0 = len(sync.falls), len(sync.rises)
            action()
            await self.bits(3 * self.WINDOW + 40)
            assert await bench.irq(), "no loss-of-sync interrupt"
            n = len(sync.falls) - falls0
            assert n == len(sync.rises) - rises0 and (n == losses if losses == 1 else n >= 1), \
                f"SYNC falls {sync.falls[falls0:]} rises {sync.rises[rises0:]}"
            assert sync.level() == 1 and await bench.curr_state() not in self.SYNC_STATES, "not locked again"
            down = sync.rises[-1] - sync.falls[-1]
            e1 = await self.errors()
            await self.bits(500)
            assert await self.errors() == e1, f"errors after re-lock: {await self.errors() - e1}"
            await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
            assert not await bench.irq()
            self.log(f"    re-locked, SYNC low for {down} clocks ({down / P:.1f} bits), counter at {e1}")
            return e1

        e = await disturb("an inserted bit (slip +1)", lambda: src.slip(+1))
        assert 5 < e <= 5 + 3 * self.WINDOW, f"transient errors {e - 5}"
        e = await disturb("a dropped bit (slip -1)", lambda: src.slip(-1))
        e = await disturb("a burst of 20 errors", lambda: src.inject(20, gap=1), losses=2)

        self.log("checker: the shortest bit period")
        best = None
        for p in self.FAST:
            await bench.disable()
            src.period = p
            await tqv.write_word_reg(REG_PRELOAD, p - 1)
            await tqv.write_word_reg(REG_CRC, 0)
            await self.bits(10, p)
            falls0 = len(sync.falls)
            await bench.enable()
            await self.bits(60, p)
            await self.bits(1000, p)
            ok = sync.level() == 1 and len(sync.falls) == falls0 and await self.errors() == 0
            self.log(f"    {p} clocks per bit: {'clean' if ok else 'FAILS'} ({await self.errors()} errors, "
                     f"{len(sync.falls) - falls0} sync losses)")
            if ok:
                best = p
            else:
                break
        assert best is not None and best <= 4, f"shortest clean bit period {best}"
        self.min_period = best
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)

        self.log("checker: a line that dies while locked: one loss, then no lock until it lives again")
        await bench.disable()
        await tqv.write_word_reg(REG_PRELOAD, P - 1)
        await tqv.write_word_reg(REG_CRC, 0)
        src.period = P
        await bench.enable()
        await self.bits(60)
        assert sync.level() == 1
        src.stop()
        self.tasks.remove(src)
        falls0, rises0 = len(sync.falls), len(sync.rises)
        dut.ui_in[2].value = 1                                           # all ones: no edges
        await self.bits(6 * self.WINDOW)
        assert len(sync.falls) == falls0 + 1 and len(sync.rises) == rises0 and sync.level() == 0, \
            f"SYNC falls {sync.falls[falls0:]} rises {sync.rises[rises0:]} on all ones"
        assert await bench.irq() and await bench.curr_state() == 0, "one loss of sync, then START"
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        e1 = await self.errors()
        dut.ui_in[2].value = 0                                           # one edge, then all zeros
        await self.bits(6 * self.WINDOW)
        assert len(sync.rises) == rises0 + 1 and sync.level() == 1 and await self.errors() == e1, \
            f"SYNC rises {sync.rises[rises0:]}, {await self.errors() - e1} errors on all zeros"
        self.log("    (the 1 -> 0 edge let START seed: an all-zero line after one edge is a false lock, as in "
                 "every PRBS checker without a zeros detector)")
        await bench.disable()
        await tqv.write_word_reg(REG_CFG3, 0)
        for m in (sync, err):
            m.stop()
            self.tasks.remove(m)

    # ---- both chromas, fractured, through a loopback wire --------------------------
    async def loopback(self):
        tqv, bench, dut, P = self.tqv, self.bench, self.dut, self.P
        self.log("loopback: generator in shard 0 (uo_out[1]) to checker in shard 1 (ui_in[2]), fractured")
        G, C = 0, SHARD1                                                # the generator's and the checker's windows
        IRQ, CLR = IRQ1_MASK, REG_INT_CLR1
        await self.gen_setup(G, P)
        await self.chk_setup(C, P)
        wire = self.start(prbs.PrbsWire(dut, src=1, dst=2, period=P, delay=3))
        sync = self.start(prbs.EdgeCounter(dut, 2))
        await bench.load_fractured(chroma_prbs_gen, chroma_prbs_gen_ctrlReg, chroma_prbs_gen_pinmuxReg,
                                   chroma_prbs_chk, chroma_prbs_chk_ctrlReg, chroma_prbs_chk_pinmuxReg)
        bench.chroma = 'prbs_gen+chk'
        # Both shards start together: the checker sees the generator's idle
        # line (high) first, the wire's start-up edge lets it seed all ones,
        # and it counts errors until the pattern arrives and the window
        # declares the loss.  A BERT operator zeroes the counters once SYNC
        # is up; so does the host here.
        await tqv.write_word_reg(REG_HOST + G, 1)                       # the pattern starts
        await self.bits(2 * self.WINDOW + 60)
        assert sync.level() == 1, "the checker did not lock on the generator"
        idle_errors = await self.errors(C)
        await tqv.write_word_reg(REG_CRC + C, 0)
        await tqv.write_byte_reg(CLR, 0x80)
        falls0 = len(sync.falls)
        await self.bits(1000)
        assert await self.errors(C) == 0, f"{await self.errors(C)} errors over the loopback"
        assert len(sync.falls) == falls0 and not await bench.irq(IRQ)
        self.log(f"    locked ({idle_errors} errors counted on the idle line before the pattern started, "
                 f"{len(sync.falls)} false lock), counters zeroed, 1000 bits, 0 errors")

        self.log("loopback: seven errors on the wire and one from the generator's button")
        wire.inject(7, gap=40)
        await self.bits(7 * 40 + 60)
        assert wire.flips == 7
        assert await self.errors(C) == 7, f"counter {await self.errors(C)}"
        await tqv.write_word_reg(REG_HOST + G, 3)                           # host_in[1] toggles: one error
        await self.bits(40)
        assert await self.errors(C) == 8, f"counter {await self.errors(C)}"
        assert len(sync.falls) == falls0 and not await bench.irq(IRQ)

        self.log("loopback: a slip on the wire, re-lock, then a clean stretch")
        wire.slip(+1)
        await self.bits(3 * self.WINDOW + 40)
        assert await bench.irq(IRQ), "no loss-of-sync interrupt from shard 1"
        assert len(sync.falls) == falls0 + 1 and len(sync.rises) == falls0 + 2 and sync.level() == 1, \
            f"SYNC {sync.falls} {sync.rises}"
        e1 = await self.errors(C)
        await self.bits(500)
        assert await self.errors(C) == e1, "errors after the re-lock"
        await tqv.write_byte_reg(CLR, 0x80)
        assert not await bench.irq(IRQ)
        self.log(f"    re-locked after {sync.rises[-1] - sync.falls[-1]} clocks, counter {e1}")
        await tqv.write_word_reg(REG_HOST + G, 0)
        await bench.disable()
        for b in (0, SHARD1):
            await tqv.write_word_reg(REG_CFG3 + b, 0)
        dut.ui_in[2].value = 0


# =============================================================================
# I2S microphone receiver
# =============================================================================
class I2sMicTest(PrismTest):
    """ chroma_i2s_mic: the I2S master for a MEMS microphone.  The I2sMic
        model is the microphone (24-bit words in a 32-bit slot, MSB one CK
        after the WS edge, left channel when L/R is low, tri-stated
        elsewhere, a 3-clock output delay).  Checks: CK = clk / (2 (PRELOAD
        + 1)) from the first edge on, WS = CK / 64 with its edges on CK's
        falling edges, L/R low, a known sequence of samples (signs, full
        scale, patterns, a ramp) arriving bit-exactly as byte triples MSB
        first, the almost-full interrupt, the SRAM FIFO holding 40 samples,
        and the framing surviving a pause in the host's reads. """
    name = "I2S microphone chroma"

    SAMPLES = [1, -1, 0x7FFFFF, -0x800000, 0, 0x123456, -0x123456, 0x555555, -0x2AAAAB,
               0x00FF00, -0x00FF00, 0x000001, 0x800001 - 0x1000000] + [k * 0x010203 - 0x400000 for k in range(16)]

    async def setup(self, preload, sram=False):
        tqv, bench = self.tqv, self.bench
        await bench.disable()
        await tqv.write_word_reg(REG_PRELOAD, preload)
        await tqv.write_byte_reg(REG_COMPARE, 31)                  # CK periods per WS half - 1
        await tqv.write_byte_reg(REG_LIMIT3, 3)                    # bytes per sample
        await tqv.write_word_reg(REG_CFG1, (4 << 20) | (1 << 26))  # input 21 = almost full at 12 bytes
        await tqv.write_word_reg(REG_CFG2, 0)
        await tqv.write_word_reg(REG_CFG3, 0)
        await tqv.write_word_reg(REG_PRELOAD2, 0)
        await tqv.write_word_reg(REG_FIFO_ST, 0)                   # flush
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        await bench.load_chroma(chroma_i2s_mic, chroma_i2s_mic_ctrlReg, chroma_i2s_mic_pinmuxReg)
        if sram:
            await bench.disable()
            await tqv.write_word_reg(REG_CFG0, chroma_i2s_mic_ctrlReg | (1 << 31))
            await tqv.write_word_reg(REG_FIFO_ST, 0)
            await bench.enable()

    async def pop_samples(self, got):
        """ every complete byte triple in the FIFO, as signed 24-bit values """
        n = fifo_count(await self.tqv.read_word_reg(REG_FIFO_ST))
        raw = [await self.tqv.read_byte_reg(REG_FIFO) for _ in range(n - n % 3)]
        for k in range(0, len(raw), 3):
            v = (raw[k] << 16) | (raw[k + 1] << 8) | raw[k + 2]
            got.append(v - 0x1000000 if v & 0x800000 else v)
        return n % 3

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        PRELOAD = 9
        CK = 2 * (PRELOAD + 1)                                      # 20 clocks: 3.0 MHz at 60 MHz
        FRAME = 64 * CK
        assert chroma_i2s_mic_ctrlReg == 0x0000d101, f"ctrl_reg {chroma_i2s_mic_ctrlReg:#x}"
        await self.setup(PRELOAD)
        mic = self.start(I2sMic(dut, self.SAMPLES))

        self.log("the clocks: CK every 20 clocks, WS every 64 CK on falling edges, L/R low")
        await self.clocks(3 * FRAME)
        rises = mic.rises
        gaps = [b - a for a, b in zip(rises, rises[1:])]
        assert len(rises) >= 3 * 64 - 2, f"{len(rises)} CK rising edges in three frames"
        assert all(g == CK for g in gaps), f"CK periods {sorted(set(gaps))}, expected {CK}"
        ws = mic.ws_edges
        assert len(ws) >= 5, f"WS edges {ws}"
        assert all(fell for _, _, fell in ws), "a WS edge not on a falling edge of CK"
        assert all(b[0] - a[0] == 32 * CK for a, b in zip(ws, ws[1:])), f"WS half periods {[b[0]-a[0] for a, b in zip(ws, ws[1:])]}"
        assert all(a[1] != b[1] for a, b in zip(ws, ws[1:])), "WS did not alternate"
        assert ws[0][1] == 0, "the first WS edge after enable is not the fall into the left half"
        assert mic.lr_levels == {0}, f"L/R levels seen {mic.lr_levels}"
        self.log(f"  {len(rises)} CK edges all {CK} clocks apart, WS edges every {32 * CK} clocks")

        self.log("the samples: every byte triple matches the words the microphone sent")
        got = []
        for _ in range(26):
            await self.clocks(FRAME)
            await self.pop_samples(got)                        # (a partial triple may be in flight: left in the FIFO)
        assert len(got) >= len(self.SAMPLES), f"{len(got)} samples received"
        assert got == mic.sent[:len(got)], f"received {[hex(v & 0xFFFFFF) for v in got[:8]]} sent {[hex(v & 0xFFFFFF) for v in mic.sent[:8]]}"
        assert not await bench.irq(), "interrupt while the FIFO was drained every frame"
        self.log(f"  {len(got)} samples bit-exact, first {[hex(v & 0xFFFFFF) for v in got[:5]]}")

        self.log("the almost-full interrupt: the reads stop until it fires (12 bytes), then the framing holds")
        for _ in range(64):
            await self.clocks(FRAME // 8)
            if await bench.irq():
                break
        assert await bench.irq(), "no interrupt with the reads stopped"
        st = await tqv.read_word_reg(REG_FIFO_ST)
        assert 12 <= fifo_count(st) <= 15, f"FIFO holds {fifo_count(st)} bytes at the interrupt"
        await tqv.write_byte_reg(REG_INT_CLR0, 0x80)
        n1 = len(got)
        await self.pop_samples(got)                            # drain at once: 16 bytes is five samples
        for _ in range(6):
            await self.clocks(FRAME)
            await self.pop_samples(got)
        assert len(got) >= n1 + 8, f"{len(got) - n1} samples after the pause"
        assert got == mic.sent[:len(got)], f"samples after the pause: {[hex(v & 0xFFFFFF) for v in got[n1 - 1:n1 + 6]]} vs {[hex(v & 0xFFFFFF) for v in mic.sent[n1 - 1:n1 + 6]]}"
        self.log(f"  interrupt at {fifo_count(st)} bytes, {len(got) - n1} more samples in order ({len(got)} in all)")

        self.log("the SRAM FIFO (CFG0[31]): 40 samples collect, then drain in one go")
        mic.stop()
        await self.setup(PRELOAD, sram=True)
        mic = self.start(I2sMic(dut, self.SAMPLES))
        await self.clocks(41 * FRAME)
        got = []
        await self.pop_samples(got)
        assert len(got) >= 40, f"{len(got)} samples from the SRAM FIFO"
        assert got == mic.sent[:len(got)], "SRAM FIFO samples"
        self.log(f"  {len(got)} samples, all in order")

        self.log("PRELOAD 11: CK 2.5 MHz, three samples")
        mic.stop()
        await self.setup(11)
        mic = self.start(I2sMic(dut, self.SAMPLES, delay=8))
        await self.clocks(5 * 64 * 24)
        got = []
        await self.pop_samples(got)
        gaps = set(b - a for a, b in zip(mic.rises, mic.rises[1:]))
        assert gaps == {24}, f"CK periods {gaps}"
        assert len(got) >= 3 and got == mic.sent[:len(got)], (got, mic.sent)
        self.log(f"  CK period 24 clocks, {len(got)} samples bit-exact")
        mic.stop()
        await bench.disable()
        await tqv.write_word_reg(REG_CFG0, chroma_i2s_mic_ctrlReg)
        dut.ui_in[1].value = 0
