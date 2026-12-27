/* jtag_levels: uo_out[1] (TCK), [2] (TMS), [3] (TDI) driven as plain GPIO,
   all high for 30 s, then all low for 30 s, repeating; the level printed on
   the debug UART at each change.  A meter on the JTAG header (pins 4, 2, 8)
   or at the target end shows whether the board's drivers reach it. */
#include <stdint.h>
#include <gpio.h>
#include <uart.h>
#include "tqv_prism.h"

#define RDCYCLE_PER_MS 7500u

static void dputs(const char *s) { while (*s) debug_uart_putc(*s++); }

int main(void)
{
    prism_write(PRISM_REG_CTRL, 0);
    for (int pin = 1; pin <= 3; pin++) set_gpio_func(pin, 1);      /* GPIO */
    for (;;) {
        set_outputs(get_outputs() | 0x0e);
        dputs("TCK TMS TDI = HIGH for 30 s\n");
        delay_cycles(30000 * RDCYCLE_PER_MS);
        set_outputs(get_outputs() & ~0x0eu);
        dputs("TCK TMS TDI = LOW for 30 s\n");
        delay_cycles(30000 * RDCYCLE_PER_MS);
    }
    return 0;
}
