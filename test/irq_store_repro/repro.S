# TinyQV: an interrupt during a multi-register store, judged by the pins.
# The main loop does nothing but the instructions under test (TEST) and a
# counter; in0's rising edge (ui_in[0], mie / mip bit 16) interrupts it.
# The handler clears the edge, counts, and shows the count on the GPIO
# outputs; uo_out[5:2] are the ones that are GPIO pins out of reset.  a0-a3 belong to the loop,
# a4 / a5 to the handler.
    .section .text
    .globl _start
    .option norvc
_start:
    j    reset              # 0x0: reset
    j    trap               # 0x4: trap
    j    isr                # 0x8: interrupt
    .option rvc
reset:
    li   sp, 0x1000800      # PSRAM A
    li   a0, 0x11111111
    li   a1, 0x22222222
    sw   a0, 0(sp)
    sw   a1, 4(sp)
    li   a3, 0
    li   a5, 0
    li   a4, 0x10000
    csrs mie, a4            # in0 (mstatus.MIE is set out of reset)
loop:
    TEST
    addi a3, a3, 1          # iterations
    j    loop
isr:
    li   a4, 0x10000
    csrc mip, a4            # forget the edge
    addi a5, a5, 1          # interrupts taken
    slli a4, a5, 2
    sb   a4, 0x40(tp)       # GPIO out: the count on uo_out[5:2]
    mret
trap:
    j    trap
