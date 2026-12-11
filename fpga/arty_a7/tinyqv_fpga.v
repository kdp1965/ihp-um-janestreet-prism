// TinyQV's four technology-dependent files with SIM undefined, so each
// takes its plain branch: latch_reg.v the edge-triggered registers (its
// `else`, as on the iCE40 builds) instead of the simulated clock gate and
// latch, register.v / counter.v / time.v a direct assignment instead of the
// #1 delay buffers.  The build defines SIM for the PRISM files, whose SIM
// branches are the behavioural latches Vivado maps to LDCE cells.
`undef SIM
`include "tinyQV/cpu/latch_reg.v"
`include "tinyQV/cpu/register.v"
`include "tinyQV/cpu/counter.v"
`include "tinyQV/cpu/time.v"
