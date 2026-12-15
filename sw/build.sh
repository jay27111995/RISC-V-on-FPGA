#!/bin/bash
# Build script for RISC-V SoC programs

set -e

# RISC-V toolchain - GNU toolchain if present, otherwise LLVM (clang + ld.lld)
TOOLCHAIN_KIND=gnu
if [ -d "/opt/ALTERA/quartuspro/25.3.1/riscfree/toolchain/riscv32-unknown-elf/bin" ]; then
    TOOLCHAIN=/opt/ALTERA/quartuspro/25.3.1/riscfree/toolchain/riscv32-unknown-elf/bin
    CROSS=riscv32-unknown-elf-
    export PATH=$TOOLCHAIN:$PATH
elif [ -d "$HOME/riscv-tools/bin" ]; then
    TOOLCHAIN=$HOME/riscv-tools/bin
    CROSS=riscv64-unknown-elf-
    export PATH=$TOOLCHAIN:$PATH
elif command -v clang &> /dev/null && command -v ld.lld &> /dev/null &&
    clang --print-targets 2>/dev/null | grep -q riscv32; then
    TOOLCHAIN_KIND=llvm
else
    echo "Error: No RISC-V toolchain found (need GNU riscv*-elf-gcc, or clang with riscv32 + ld.lld)"
    exit 1
fi

CFLAGS="-march=rv32ima -mabi=ilp32 -O2 -nostdlib -ffreestanding -Ilib"
LDFLAGS="-T src/link.ld -nostdlib"

if [ "$TOOLCHAIN_KIND" = llvm ]; then
    CC="clang --target=riscv32-unknown-elf"
    CFLAGS="$CFLAGS -Wno-unused-command-line-argument"
    link() { ld.lld -T src/link.ld -nostdlib "$@"; }
    OBJDUMP=llvm-objdump
    SIZE=llvm-size
else
    CC="${CROSS}gcc"
    CFLAGS="$CFLAGS -nostartfiles"
    link() { ${CC} $CFLAGS $LDFLAGS "$@"; }
    OBJDUMP=${CROSS}objdump
    SIZE=${CROSS}size
fi

if [ $# -lt 1 ]; then
    echo "Usage: $0 <source.c>"
    echo "       $0 examples/hello_sum.c"
    exit 1
fi

SRC=$1
NAME=$(basename "$SRC" .c)

echo "=== Building $NAME ==="

# Build directory
mkdir -p build

# Compile startup
$CC $CFLAGS -c src/start.S -o build/start.o

# Compile source
$CC $CFLAGS -c "$SRC" -o build/${NAME}.o

# Link
link build/start.o build/${NAME}.o -o build/${NAME}.elf

# Disassemble
$OBJDUMP -d build/${NAME}.elf > build/${NAME}.dis

# Size
echo ""
$SIZE build/${NAME}.elf

echo ""
echo "=== Build complete ==="
echo "  ELF: build/${NAME}.elf"
echo ""
echo "=== To Run ==="
echo "  cd ~/risc-v-on-fpga"
echo "  sudo host/bin/elf_loader sw/build/${NAME}.elf 0000:b1:00.0 12"
echo "  sudo host/bin/uart_console 0000:b1:00.0 12"
