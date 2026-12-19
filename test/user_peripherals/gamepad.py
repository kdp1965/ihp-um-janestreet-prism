# SPDX-License-Identifier: Apache-2.0
# The Gamepad Pmod receiver (user peripheral 5): 24 bits on ui_in[6] at the
# rising edges of ui_in[5], a latch pulse on ui_in[4].

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

from tqv import TinyQV

PERIPHERAL_NUM = 5
LATCH, CLK, DATA, IDLE = 0x10, 0x20, 0x40, 0x80      # ui_in[7] is the UART rx: idle high


async def send(dut, value, bits=24, latch=True, half=5):
    for i in reversed(range(bits)):
        d = DATA if (value >> i) & 1 else 0
        dut.ui_in_base.value = IDLE | d
        await ClockCycles(dut.clk, half)
        dut.ui_in_base.value = IDLE | d | CLK
        await ClockCycles(dut.clk, half)
    dut.ui_in_base.value = IDLE
    await ClockCycles(dut.clk, half)
    if latch:
        dut.ui_in_base.value = IDLE | LATCH
        await ClockCycles(dut.clk, half)
        dut.ui_in_base.value = IDLE
        await ClockCycles(dut.clk, half)


@cocotb.test()
async def test_gamepad(dut):
    clock = Clock(dut.clk, 16.666, units="ns")
    cocotb.start_soon(clock.start())

    tqv = TinyQV(dut, PERIPHERAL_NUM)
    await tqv.reset(initial_ui_in=IDLE)

    checks = 0
    assert await tqv.read_word_reg(0) == 0x00ffffff       # nothing received yet
    checks += 1

    rnd = random.Random(1)
    values = [0x000000, 0x000001, 0x800000, 0xa5c33c, 0xfff000, 0x000fff] + \
             [rnd.getrandbits(24) for _ in range(8)]
    last = 0xffffff
    for v in values:
        await send(dut, v, latch=False)
        assert await tqv.read_word_reg(0) == last, "changed before the latch pulse"
        dut.ui_in_base.value = IDLE | LATCH
        await ClockCycles(dut.clk, 5)
        dut.ui_in_base.value = IDLE
        await ClockCycles(dut.clk, 5)
        got = await tqv.read_word_reg(0)
        assert got == v, "sent %06x, read %06x" % (v, got)
        assert await tqv.read_word_reg(0x3c) == v           # any offset of the slot
        last = v
        checks += 3

    # The data wire is taken at the clock's rising edge only
    await send(dut, 0x123456, half=2)
    dut.ui_in_base.value = IDLE | DATA
    await ClockCycles(dut.clk, 8)
    dut.ui_in_base.value = IDLE
    await ClockCycles(dut.clk, 8)
    assert await tqv.read_word_reg(0) == 0x123456
    checks += 1

    # More than 24 bits: the last 24 stay
    await send(dut, 0xabcdef987654, bits=48)
    assert await tqv.read_word_reg(0) == 0x987654
    checks += 1

    dut._log.info("%d checks, 0 failures" % checks)
