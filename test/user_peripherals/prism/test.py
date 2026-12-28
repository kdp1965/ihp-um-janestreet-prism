# PRISM peripheral unit tests (cocotb).  One cocotb test per subject; each
# resets the shared bench (bench.py) and runs one PrismTest class from
# prism_tests.py.  Run all with `make prism.test` in test/, or one with
# `TESTCASE=test_usb_device MODULE=user_peripherals.prism.test make -f test_basic.mk`.
# PRISM_TRACE=1 logs every state change of shard 0 (PRISM_TRACE_MAX=n).

import os

import cocotb

from user_peripherals.prism.bench import PrismBench
# A gate-level netlist has no design hierarchy: the tests that probe internal
# signals (SamplerTest, Timer2Test, TraceMonitor, the sigma-delta Peek classes,
# the MFM PushMon) cannot run on it.
GATE_LEVEL = os.environ.get("GATES") == "yes"
# Tiles built without SRAM FIFOs (PRISM_SRAM_FIFO=0) cannot run the tests that
# stream from them, trace into them or read the constant table through them.
NO_SRAM = os.environ.get("PRISM_SRAM_FIFO", "2") == "0"

from user_peripherals.prism.prism_tests import (
    RegisterTest, StewIntegrityTest, EncoderTest, Ws2812Test, Gpio24Test,
    SpiSlaveTest, UartTxTest, FifoLoopTest, SramFifoTest, EdgeTest, UsbDeviceTest, EthernetTxTest, EthernetRxTest, EthernetLoopTest, FracturedTest,
    TraceTest, Timer2Test, ConstTableTest, I2cMasterTest, SamplerTest, I2cSlaveTest, I2cSlaveDebTest, I2cSlaveDeb400Test, I2cSlaveDeb400Q8Test, I2cSlaveGlitchTeethTest, PioTest, SpiMasterTest,
    OneWireTest, Fifo32Test, CounterTest, Count3Test, CanRxTest, CanTxTest, CanLoopTest, UartRxTest, UartLoopTest, JtagMasterTest, SpwTxTest, SpwTxFracturedTest, SpwRxTest, SpwLinkTest, SwdHostTest, Ps2HostTest, VgaPinsTest, VgaTest,
    HdlcRxTest, HdlcTxTest, HdlcLoopTest, UsbFsDeviceTest, UsbFs48Test, UsbFsHostResetTest, UsbFsHostTest, UsbFsHost4Test, UsbLsHostTest, CntPathsTest, Ps2HostDebTest, PrbsTest, SdAdcTest, SdDacTest, usb_fs_phase_class)


async def run(dut, test_class):
    bench = await PrismBench.get(dut)
    await bench.reset()
    await test_class(bench).execute()


@cocotb.test()
async def test_registers(dut):
    await run(dut, RegisterTest)

@cocotb.test()
async def test_stew_integrity(dut):
    await run(dut, StewIntegrityTest)

@cocotb.test()
async def test_encoder(dut):
    await run(dut, EncoderTest)

@cocotb.test()
async def test_ws2812(dut):
    await run(dut, Ws2812Test)

@cocotb.test()
async def test_gpio24(dut):
    await run(dut, Gpio24Test)

@cocotb.test()
async def test_spislave(dut):
    await run(dut, SpiSlaveTest)

@cocotb.test()
async def test_uart_tx(dut):
    await run(dut, UartTxTest)

@cocotb.test()
async def test_fifo_loop(dut):
    await run(dut, FifoLoopTest)

@cocotb.test()
async def test_fifo32(dut):
    await run(dut, Fifo32Test)

@cocotb.test(skip=NO_SRAM)
async def test_sram_fifo(dut):
    await run(dut, SramFifoTest)

@cocotb.test()
async def test_edge(dut):
    await run(dut, EdgeTest)

@cocotb.test()
async def test_usb_device(dut):
    await run(dut, UsbDeviceTest)

@cocotb.test(skip=NO_SRAM)
async def test_ethernet_tx(dut):
    await run(dut, EthernetTxTest)

@cocotb.test(skip=NO_SRAM)
async def test_ethernet_rx(dut):
    await run(dut, EthernetRxTest)

@cocotb.test(skip=NO_SRAM)
async def test_ethernet_loop(dut):
    await run(dut, EthernetLoopTest)

@cocotb.test()
async def test_fractured(dut):
    await run(dut, FracturedTest)

@cocotb.test(skip=NO_SRAM or GATE_LEVEL)
async def test_trace(dut):
    await run(dut, TraceTest)

@cocotb.test()
async def test_counter(dut):
    await run(dut, CounterTest)

@cocotb.test()
async def test_count3(dut):
    await run(dut, Count3Test)

@cocotb.test()
async def test_cnt_paths(dut):
    await run(dut, CntPathsTest)

@cocotb.test()
async def test_can_rx(dut):
    await run(dut, CanRxTest)

@cocotb.test()
async def test_can_tx(dut):
    await run(dut, CanTxTest)

@cocotb.test()
async def test_can_loop(dut):
    await run(dut, CanLoopTest)

@cocotb.test()
async def test_uart_rx(dut):
    await run(dut, UartRxTest)

@cocotb.test()
async def test_uart_loop(dut):
    await run(dut, UartLoopTest)

@cocotb.test(skip=GATE_LEVEL)
async def test_timer2(dut):
    await run(dut, Timer2Test)

@cocotb.test(skip=NO_SRAM)
async def test_const_table(dut):
    await run(dut, ConstTableTest)

@cocotb.test()
async def test_i2c_master(dut):
    await run(dut, I2cMasterTest)

@cocotb.test(skip=GATE_LEVEL)
async def test_sampler(dut):
    await run(dut, SamplerTest)

@cocotb.test()
async def test_i2c_slave(dut):
    await run(dut, I2cSlaveTest)

# ---- the I2C slave with qualified SCL edges (2026-12-27) on bouncing lines; the
# 13-state chroma under the same bounce is the teeth: it must fail (extra bits
# shifted in), so a pass there would mean the glitch model stopped biting
@cocotb.test()
async def test_i2c_slave_deb(dut):
    await run(dut, I2cSlaveDebTest)


@cocotb.test()
async def test_i2c_slave_deb400(dut):
    await run(dut, I2cSlaveDeb400Test)


@cocotb.test()
async def test_i2c_slave_deb400_q8(dut):
    await run(dut, I2cSlaveDeb400Q8Test)

@cocotb.test(expect_fail=True)
async def test_i2c_slave_glitch_teeth(dut):
    await run(dut, I2cSlaveGlitchTeethTest)

@cocotb.test()
async def test_pio(dut):
    await run(dut, PioTest)

@cocotb.test()
async def test_spi_master(dut):
    await run(dut, SpiMasterTest)

@cocotb.test()
async def test_onewire(dut):
    await run(dut, OneWireTest)

@cocotb.test()
async def test_jtag_master(dut):
    await run(dut, JtagMasterTest)

@cocotb.test()
async def test_spw_tx(dut):
    await run(dut, SpwTxTest)

@cocotb.test()
async def test_spw_tx_fractured(dut):
    await run(dut, SpwTxFracturedTest)

@cocotb.test()
async def test_spw_rx(dut):
    await run(dut, SpwRxTest)

@cocotb.test()
async def test_spw_link(dut):
    await run(dut, SpwLinkTest)

@cocotb.test()
async def test_swd_host(dut):
    await run(dut, SwdHostTest)

@cocotb.test()
async def test_ps2_host(dut):
    await run(dut, Ps2HostTest)

@cocotb.test()
async def test_ps2_host_deb(dut):
    await run(dut, Ps2HostDebTest)

@cocotb.test()
async def test_vga_pins(dut):
    await run(dut, VgaPinsTest)

@cocotb.test()
async def test_vga(dut):
    await run(dut, VgaTest)

@cocotb.test()
async def test_hdlc_rx(dut):
    await run(dut, HdlcRxTest)

@cocotb.test()
async def test_hdlc_tx(dut):
    await run(dut, HdlcTxTest)

@cocotb.test()
async def test_hdlc_loop(dut):
    await run(dut, HdlcLoopTest)

@cocotb.test()
async def test_usb_fs_device(dut):
    await run(dut, UsbFsDeviceTest)

@cocotb.test()
async def test_usb_fs_48(dut):
    await run(dut, UsbFs48Test)

@cocotb.test()
async def test_usb_fs_host_reset(dut):
    await run(dut, UsbFsHostResetTest)

@cocotb.test()
async def test_usb_fs_host(dut):
    await run(dut, UsbFsHostTest)

@cocotb.test()
async def test_usb_fs_host_4(dut):
    await run(dut, UsbFsHost4Test)


@cocotb.test()
async def test_usb_ls_host(dut):
    await run(dut, UsbLsHostTest)

# The edge-phase sweep: one test per point (the bench resets once per test).
# D+ rises `rise` ns after the rising clock edge and falls 2 ns later or
# earlier than that (the pad's rise/fall asymmetry); 5 clocks per bit is the
# 60 MHz chip, 4 the 48 MHz FPGA build.  Run them all with
#   TESTCASE=$(python3 -c "from user_peripherals.prism.test import SWEEP; print(','.join(SWEEP[5]))")
def _usb_fs_sweep_point(bit, rise, fall):
    async def point(dut):
        await run(dut, usb_fs_phase_class(bit, rise, fall))
    point.__name__ = point.__qualname__ = f"test_usb_fs_p{bit}_r{rise}_f{fall}"
    return cocotb.test()(point)

SWEEP = {}
for _bit in (5, 4):
    SWEEP[_bit] = []
    for _rise in range(16):
        for _fall in ((_rise + 2) % 16, (_rise - 2) % 16):
            _name = f"test_usb_fs_p{_bit}_r{_rise}_f{_fall}"
            globals()[_name] = _usb_fs_sweep_point(_bit, _rise, _fall)
            SWEEP[_bit].append(_name)


# ---- IMA ADPCM decoder on the counter paths (2026-12-23) ----
from user_peripherals.prism.prism_tests import AdpcmTest

@cocotb.test()
async def test_adpcm(dut):
    await run(dut, AdpcmTest)


# ---- sigma-delta ADC (count into the FIFO) and PDM DAC on the counter paths (2026-12-23) ----
from user_peripherals.prism.prism_tests import SdAdc2Test, SdDac2Test

@cocotb.test(skip=GATE_LEVEL)             # white-box: probes the shard's state / FIFO pushes
async def test_sdadc2(dut):
    await run(dut, SdAdc2Test)

@cocotb.test(skip=GATE_LEVEL)             # white-box: probes the shard's state / FIFO pushes
async def test_sddac2(dut):
    await run(dut, SdDac2Test)


# ---- sigma-delta capture runs for the plots (2026-12-23; SIM_BUILD=sim_build/sdplot WAVES=0) ----
from user_peripherals.prism.prism_tests import SdPlotDacTest, SdPlotAdcTest

@cocotb.test(skip=GATE_LEVEL)             # white-box: probes the shard's state / FIFO pushes
async def test_sdplot_dac(dut):
    await run(dut, SdPlotDacTest)

@cocotb.test(skip=GATE_LEVEL)             # white-box: probes the shard's state / FIFO pushes
async def test_sdplot_adc(dut):
    await run(dut, SdPlotAdcTest)


# ---- MFM floppy: flux capture, playback, hardware decoder (2026-12-23; SIM_BUILD=sim_build/mfm) ----
from user_peripherals.prism.mfm_tests import MfmFluxTest, MfmLoopTest, MfmDecTest, MfmRealTest, HAVE_REAL

@cocotb.test(skip=GATE_LEVEL)             # white-box: probes the shard's state / FIFO pushes
async def test_mfm_flux(dut):
    await run(dut, MfmFluxTest)

@cocotb.test(skip=GATE_LEVEL)             # white-box: probes the shard's state / FIFO pushes
async def test_mfm_loop(dut):
    await run(dut, MfmLoopTest)

@cocotb.test(skip=GATE_LEVEL)             # white-box: probes the shard's state / FIFO pushes
async def test_mfm_dec(dut):
    await run(dut, MfmDecTest)

@cocotb.test(skip=GATE_LEVEL or not HAVE_REAL)   # white-box; needs the real captures under test/mfm_flux
async def test_mfm_real(dut):
    await run(dut, MfmRealTest)


# ---- LIN 2.x slave: protocol cases at a scaled bit, and the real rates (2026-12-23; SIM_BUILD=sim_build/lin) ----
from user_peripherals.prism.lin_tests import LinTest, LinRateTest

@cocotb.test()
async def test_lin(dut):
    await run(dut, LinTest)

@cocotb.test()
async def test_lin_rates(dut):
    await run(dut, LinRateTest)


# ---- MIL-STD-1553B remote terminal: protocol cases at a scaled bit, and 1 Mb/s (2026-12-23; SIM_BUILD=sim_build/m1553) ----
from user_peripherals.prism.m1553_tests import M1553Test, M1553RateTest

@cocotb.test()
async def test_m1553(dut):
    await run(dut, M1553Test)

@cocotb.test()
async def test_m1553_rate(dut):
    await run(dut, M1553RateTest)

@cocotb.test()
async def test_prbs(dut):
    await run(dut, PrbsTest)

@cocotb.test(skip=GATE_LEVEL)             # white-box: Peek reads the shard's state and count1
async def test_sdadc(dut):
    await run(dut, SdAdcTest)

@cocotb.test(skip=GATE_LEVEL)             # white-box: Peek reads the shard's state
async def test_sddac(dut):
    await run(dut, SdDacTest)


# ---- I2S MEMS microphone receiver (2026-12-27) ----
from user_peripherals.prism.prism_tests import I2sMicTest

@cocotb.test(skip=NO_SRAM)                # pins and registers only: runs at gate level too
async def test_i2s_mic(dut):
    await run(dut, I2sMicTest)
