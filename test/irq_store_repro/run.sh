#!/bin/sh
# run.sh MODE "<instructions under test>" [vvp plusargs]
#   MODE: stock (the committed cpu.v), rtl (the working tree), gl (test/gate_level_netlist.v)
# needs riscv32-unknown-elf-gcc, iverilog and vvp on PATH; PDK_ROOT for gl
H=$(cd "$(dirname "$0")" && pwd); T=$(cd "$H/../.." && pwd)
cd $H
MODE=$1; TEST=$2; shift; shift
riscv32-unknown-elf-gcc -march=rv32ec_zicsr_zcb_zicond_zilsd -mabi=ilp32e -nostdlib -nostartfiles -Wl,-T,link.ld "-DTEST=$TEST" -o repro.elf repro.S || exit 1
riscv32-unknown-elf-objcopy -O binary repro.elf repro.bin
python3 -c "
d=open('repro.bin','rb').read(); d+=bytes(-len(d)%4)
open('repro.hex','w').write('\n'.join(' '.join('%02x'%b for b in d[i:i+4]) for i in range(0,len(d),4))+'\n')"
if [ ! -f tb_$MODE.vvp ]; then
  cd $T/test
  COMMON="../src/project.v ../src/peri*.v ../src/tinyQV/peri/uart/uart_tx.v ../src/user_peripherals/*/*.v ihp_sram/*.v"
  CPU=$(ls ../src/tinyQV/cpu/*.v | grep -v "/cpu.v")
  case $MODE in
    stock) mkdir -p $H/stockcpu; git -C $T show HEAD:src/tinyQV/cpu/cpu.v > $H/stockcpu/cpu.v
           iverilog -g2012 -o $H/tb_$MODE.vvp -s tb -DSIM -DFUNCTIONAL -DPRISM_SRAM_AW=9 -DPRISM_SRAM_FIFO=2 -DPURE_RTL -I../src $H/tb.v sim_qspi.v $COMMON $H/stockcpu/cpu.v $CPU 2>&1 | grep -i error ;;
    rtl)   iverilog -g2012 -o $H/tb_$MODE.vvp -s tb -DSIM -DFUNCTIONAL -DPRISM_SRAM_AW=9 -DPRISM_SRAM_FIFO=2 -DPURE_RTL -I../src $H/tb.v sim_qspi.v $COMMON ../src/tinyQV/cpu/cpu.v $CPU 2>&1 | grep -i error ;;
    gl)    iverilog -g2012 -o $H/tb_$MODE.vvp -s tb -DGL_TEST -DFUNCTIONAL -DSIM '-DUNIT_DELAY=#1' $H/tb.v sim_qspi.v \
             $PDK_ROOT/ihp-sg13cmos5l/libs.ref/sg13cmos5l_io/verilog/sg13cmos5l_io.v $PDK_ROOT/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v \
             gate_level_netlist.v ../macros/CFGMEM_IHP16/CFGMEM_IHP16.nl.v ../macros/CFGMEM_IHP_LEFT16/CFGMEM_IHP_LEFT16.nl.v ../macros/CFGMEM_IHP_LEFT16_SRAM/CFGMEM_IHP_LEFT16_SRAM.nl.v \
             ihp_sram/RM_IHPSG13_1P_core_behavioral_bm_bist.v ihp_sram/RM_IHPSG13_1P_2048x32_c2_bm_bist.v ihp_sram/RM_IHPSG13_1P_1024x32_c2_bm_bist.v ihp_sram/RM_IHPSG13_1P_512x32_c2_bm_bist.v 2>&1 | grep -i error ;;
  esac
  cd $H
fi
printf '%-6s %-44s ' "$MODE" "$TEST"
vvp -n tb_$MODE.vvp "$@" 2>&1 | grep -E 'HANG|OK|FAIL|PAIR|checked'
