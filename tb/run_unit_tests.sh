#!/bin/bash
#=============================================================================
# run_unit_tests.sh - Build and run every standalone Verilator testbench
#
# Usage:
#   ./run_unit_tests.sh              # all testbenches
#   ./run_unit_tests.sh tb_dmem      # just one (name without .cpp)
#   ./run_unit_tests.sh -v ...       # show full output of each bench
#
# Each bench is built into its own obj dir (obj_dir_<name>/) so they never
# clash with each other or with sim_server. Pass = exit code 0.
#=============================================================================
set -u
cd "$(dirname "$0")"

if ! command -v verilator &> /dev/null; then
    VB=/app/vbuild/RHEL8-x86_64/verilator/5.024
    if [ -x "$VB/bin/verilator" ]; then
        export PATH="$VB/bin:$PATH"
        export VERILATOR_ROOT="$VB/share/verilator"
    else
        echo "Error: verilator not found (module load verilator/5.024)"
        exit 1
    fi
fi

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

RTL=../rtl
CORE="$RTL/alu.sv $RTL/regfile.sv $RTL/decoder.sv $RTL/multiplier.sv $RTL/divider.sv \
      $RTL/dmem.sv $RTL/plic_stub.sv $RTL/cpu_logger.sv $RTL/riscv_soc.sv"
FULL="$CORE $RTL/bus_sniffer.sv $RTL/bus64to32.sv $RTL/axi_core_hw.sv"

# bench -> "top_module|sources"
declare -A BENCH=(
    [tb_dmem]="dmem|$RTL/dmem.sv"
    [tb_plic_stub]="plic_stub|$RTL/plic_stub.sv"
    [tb_bus64to32]="bus64to32|$RTL/bus64to32.sv"
    [tb_bus_sniffer]="bus_sniffer|$RTL/bus_sniffer.sv"
    [tb_cpu_logger]="cpu_logger|$RTL/cpu_logger.sv"
    [tb_riscv_soc]="riscv_soc|$CORE"
    [tb_pipeline]="riscv_soc|$CORE"
    [tb_csr_test]="riscv_soc|$CORE"
    [tb_atomic]="riscv_soc|$CORE"
    [tb_atomic_comprehensive]="riscv_soc|$CORE"
    [tb_rv32im_comprehensive]="riscv_soc|$CORE"
    [tb_store_load_hostwr]="riscv_soc|$CORE"
    [tb_axi_core]="axi_core_hw|$FULL"
    [tb_host_sim]="axi_core_hw|$FULL"
)
# Extra run-time arguments (paths relative to the obj dir)
declare -A ARGS=(
    [tb_csr_test]="../../sw/build/csr_test.elf"
)
ORDER="tb_dmem tb_plic_stub tb_bus64to32 tb_bus_sniffer tb_cpu_logger tb_riscv_soc tb_pipeline
       tb_csr_test tb_atomic tb_atomic_comprehensive tb_rv32im_comprehensive tb_store_load_hostwr
       tb_axi_core tb_host_sim"

VERBOSE=0
if [ "${1:-}" = "-v" ]; then VERBOSE=1; shift; fi
[ $# -gt 0 ] && ORDER="$*"

pass=0
fail=0
failed=()
for tb in $ORDER; do
    spec=${BENCH[$tb]:-}
    if [ -z "$spec" ]; then
        echo -e "${RED}unknown bench $tb${NC}"
        exit 1
    fi
    top=${spec%%|*}
    srcs=${spec#*|}
    obj=obj_dir_$tb
    rm -rf "$obj"
    # --public-flat-rw: tb_csr_test peeks at internal signals
    if ! verilator --cc --exe --build --trace --public-flat-rw -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
        --top-module "$top" -I$RTL $srcs "$PWD/$tb.cpp" \
        -CFLAGS "-std=c++17 -O1 -I$PWD/../host/include" --Mdir "$obj" -o "$tb" > "$obj.build.log" 2>&1; then
        echo -e "${RED}FAIL $tb (build failed, see tb/$obj.build.log)${NC}"
        fail=$((fail + 1))
        failed+=("$tb")
        continue
    fi
    if (cd "$obj" && timeout 300 "./$tb" ${ARGS[$tb]:-}) > "$obj.run.log" 2>&1; then
        echo -e "${GREEN}PASS${NC} $tb"
        pass=$((pass + 1))
    else
        echo -e "${RED}FAIL $tb${NC} (see tb/$obj.run.log)"
        tail -8 "$obj.run.log" | sed 's/^/    | /'
        fail=$((fail + 1))
        failed+=("$tb")
    fi
    [ $VERBOSE = 1 ] && sed 's/^/    | /' "$obj.run.log"
done

echo ""
echo "========================================"
echo -e "Unit tests: ${GREEN}$pass passed${NC}, ${RED}$fail failed${NC}"
[ $fail -gt 0 ] && echo "Failed: ${failed[*]}"
[ $fail -eq 0 ]
