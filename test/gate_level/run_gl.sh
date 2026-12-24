#!/bin/bash
# The gate-level suites on test/gate_level_netlist.v (= local_build/nl, the netlist of the
# submitted layout): the basic TinyQV / UART tests, then the PRISM suite.  Logs and the
# cocotb results next to this script.  Takes about 4.5 hours on an M-series Mac under
# Rosetta (x86 Icarus + cocotb 1.9.2); GitHub's 6-hour job limit is why the gds
# workflow has no gl_test job.
#   PATH must hold cocotb-config and iverilog; PDK_ROOT the IHP PDK (SRAM behavioural models).
cd "$(dirname "$0")/.." || exit 1
OUT=gate_level
rm -f results.xml
GATES=yes make -f test_basic.mk > $OUT/gl_basic.log 2>&1; echo "BASIC EXIT $?" >> $OUT/gl_basic.log
cp results.xml $OUT/gl_basic_results.xml 2>/dev/null; rm -f results.xml
GATES=yes MODULE=user_peripherals.prism.test make -f test_basic.mk > $OUT/gl_prism.log 2>&1; echo "PRISM EXIT $?" >> $OUT/gl_prism.log
cp results.xml $OUT/gl_prism_results.xml 2>/dev/null; rm -f results.xml
echo "GL RUN DONE $(date -u +%Y-%m-%dT%H:%MZ)" >> $OUT/gl_prism.log
