#!/bin/bash
# Build the co-simulation server (Verilator model of axi_core_hw + socket front end)
set -e
cd "$(dirname "$0")"

# Locate Verilator (module load verilator/5.024, or fall back to the vbuild path)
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

# Overridable for A/B comparisons of RTL revisions:
#   RTL=/path/to/other/rtl OUT=sim_server_old ./build_sim_server.sh
OBJ=obj_dir_${OUT:-sim_server}
RTL=${RTL:-../rtl}
OUT=${OUT:-sim_server}
rm -rf "$OBJ"
# plic_stub.sv only exists in newer RTL revisions
[ -f "$RTL/plic_stub.sv" ] && PLIC="$RTL/plic_stub.sv" || PLIC=""

echo "Building sim_server..."
# TRACE=1: in-simulation pipeline trace (see SIM_TRACE in sim_server.cpp)
EXTRA=""
[ "${TRACE:-0}" = 1 ] && EXTRA="--public-flat-rw -CFLAGS -DSIM_TRACE"
verilator --cc --exe --build --trace $EXTRA -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
    --top-module axi_core_hw -I$RTL \
    $RTL/alu.sv $RTL/regfile.sv $RTL/decoder.sv $RTL/multiplier.sv $RTL/divider.sv \
    $RTL/dmem.sv $PLIC $RTL/cpu_logger.sv $RTL/bus_sniffer.sv \
    $RTL/bus64to32.sv $RTL/riscv_soc.sv $RTL/axi_core_hw.sv \
    "$PWD/sim_server.cpp" \
    -CFLAGS "-std=c++17 -O2 -I$PWD/../host/include" \
    --Mdir "$OBJ" -o "$OUT" > "$OBJ.log" 2>&1 || { tail -30 "$OBJ.log"; exit 1; }

cp "$OBJ/$OUT" "$OUT"
echo "Built tb/$OUT"
