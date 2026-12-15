#!/bin/bash
#=============================================================================
# check.sh - Code quality checks for RISC-V on FPGA
#
# Usage:
#   ./check.sh           # Run all checks (format, lint, build)
#   ./check.sh format    # Check formatting only (used by the pre-commit hook)
#   ./check.sh lint      # Compiler warnings (-Wall -Wextra -Werror) + verible lint (advisory)
#   ./check.sh build     # Build host tools and SW
#   ./check.sh fix       # Auto-format everything in place
#
# Formatters:
#   C / C++  (host/, tb/*.cpp)   clang-format  (style: .clang-format)
#   SystemVerilog (rtl/*.sv)     verible-verilog-format (flags: .verible-format)
#   Python   (run_tests.py)      syntax + trailing whitespace
#=============================================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

ERRORS=0

# Tools: use PATH, fall back to the site install
VERIBLE_DIR=/app/vbuild/RHEL8-x86_64/verible/0.0-3752-g8b64887e/bin
if ! command -v verible-verilog-format &> /dev/null && [ -d "$VERIBLE_DIR" ]; then
    export PATH="$VERIBLE_DIR:$PATH"
fi
VERILATOR_DIR=/app/vbuild/RHEL8-x86_64/verilator/5.024
if ! command -v verilator &> /dev/null && [ -x "$VERILATOR_DIR/bin/verilator" ]; then
    export PATH="$VERILATOR_DIR/bin:$PATH"
    export VERILATOR_ROOT="$VERILATOR_DIR/share/verilator"
fi

need() {
    if ! command -v "$1" &> /dev/null; then
        echo -e "${RED}  $1 not found${NC} ($2)"
        ERRORS=$((ERRORS + 1))
        return 1
    fi
}

# Verible flags live in one place so check and fix always agree
VERIBLE_FLAGS=$(grep -v '^\s*#' .verible-format 2>/dev/null | xargs)

c_files() {
    find host/src host/include tb -maxdepth 1 \( -name "*.c" -o -name "*.cpp" -o -name "*.h" \) 2>/dev/null | sort
}
sv_files() {
    find rtl -maxdepth 1 -name "*.sv" | sort
}
text_files() {
    { c_files; sv_files; echo run_tests.py; find . -maxdepth 2 -name "*.sh" -not -path "./riscv-arch-test/*"; } | sort -u
}

#=============================================================================
# Format check (C / C++)
#=============================================================================
check_format_c() {
    echo -e "${YELLOW}Checking C/C++ formatting (clang-format)...${NC}"
    need clang-format "install clang-tools" || return
    local bad=""
    for f in $(c_files); do
        clang-format --dry-run --Werror "$f" > /dev/null 2>&1 || bad="$bad $f"
    done
    if [ -n "$bad" ]; then
        echo -e "${RED}  Format issues in:${NC}$bad"
        echo "  Run './check.sh fix' to auto-format"
        ERRORS=$((ERRORS + 1))
    else
        echo -e "${GREEN}  C/C++ formatting OK${NC}"
    fi
}

#=============================================================================
# Format check (SystemVerilog)
#=============================================================================
check_format_sv() {
    echo -e "${YELLOW}Checking SystemVerilog formatting (verible)...${NC}"
    need verible-verilog-format "module load verible/0.0-3752-g8b64887e" || return
    local bad=""
    for f in $(sv_files); do
        # shellcheck disable=SC2086
        verible-verilog-format $VERIBLE_FLAGS --verify "$f" > /dev/null 2>&1 || bad="$bad $f"
    done
    if [ -n "$bad" ]; then
        echo -e "${RED}  Format issues in:${NC}$bad"
        echo "  Run './check.sh fix' to auto-format"
        ERRORS=$((ERRORS + 1))
    else
        echo -e "${GREEN}  SystemVerilog formatting OK${NC}"
    fi

    # Verible can join compiler directives onto one line (e.g.
    # "`timescale 1 ps / 1 ps `default_nettype none"). That is token-equal but
    # breaks Verilator and Quartus, because directives are line-based. Protect
    # such lines with "// verilog_format: off/on".
    local joined
    joined=$(grep -nE '`(timescale|default_nettype|define|include|ifdef|ifndef|elsif|else|endif|undef|resetall)\b.*`(timescale|default_nettype|include|ifdef|ifndef|elsif|else|endif|undef|resetall)\b' $(sv_files))
    if [ -n "$joined" ]; then
        echo -e "${RED}  Compiler directives joined on one line:${NC}"
        echo "$joined" | sed 's/^/    /'
        ERRORS=$((ERRORS + 1))
    fi

    # The formatted RTL must still elaborate (catches any formatter breakage)
    if need verilator "module load verilator/5.024"; then
        # shellcheck disable=SC2046
        if verilator --lint-only -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
            --top-module axi_core_hw -Irtl $(sv_files) > /tmp/check_verilator.log 2>&1; then
            echo -e "${GREEN}  RTL elaborates (verilator --lint-only)${NC}"
        else
            echo -e "${RED}  RTL does not elaborate:${NC}"
            grep -m10 "%Error" /tmp/check_verilator.log | sed 's/^/    /'
            ERRORS=$((ERRORS + 1))
        fi
    fi
}

#=============================================================================
# Whitespace / Python syntax
#=============================================================================
check_text() {
    echo -e "${YELLOW}Checking whitespace and Python syntax...${NC}"
    local bad=""
    for f in $(text_files); do
        if grep -q '[[:space:]]$' "$f"; then bad="$bad $f"; fi
    done
    if [ -n "$bad" ]; then
        echo -e "${RED}  Trailing whitespace in:${NC}$bad"
        ERRORS=$((ERRORS + 1))
    fi
    if ! python3 -m py_compile run_tests.py 2> /tmp/check_py.log; then
        echo -e "${RED}  run_tests.py does not compile${NC}"
        cat /tmp/check_py.log
        ERRORS=$((ERRORS + 1))
    fi
    [ -z "$bad" ] && echo -e "${GREEN}  Whitespace / Python OK${NC}"
}

#=============================================================================
# Compiler warnings (host C) + verible lint (RTL)
#=============================================================================
check_warnings() {
    echo -e "${YELLOW}Checking host compile warnings (-Wall -Wextra -Werror)...${NC}"
    local bad=""
    for f in host/src/*.c; do
        gcc -std=gnu11 -Wall -Wextra -Werror -Ihost/include -fsyntax-only "$f" 2> /dev/null || bad="$bad $f"
    done
    if [ -n "$bad" ]; then
        echo -e "${RED}  Warnings in:${NC}$bad"
        echo "  See: gcc -Wall -Wextra -Ihost/include -fsyntax-only <file>"
        ERRORS=$((ERRORS + 1))
    else
        echo -e "${GREEN}  No host compile warnings${NC}"
    fi

    echo -e "${YELLOW}Running verible lint on RTL...${NC}"
    need verible-verilog-lint "module load verible/0.0-3752-g8b64887e" || return
    # shellcheck disable=SC2046
    # Advisory: findings are printed but do not fail the check
    if verible-verilog-lint --rules_config=.verible-lint $(sv_files) > /tmp/check_lint.log 2>&1; then
        echo -e "${GREEN}  RTL lint OK${NC}"
    else
        echo -e "${YELLOW}  RTL lint findings (advisory, $(wc -l < /tmp/check_lint.log)):${NC}"
        sed 's/^/    /' /tmp/check_lint.log | head -20
    fi
}

#=============================================================================
# Build test
#=============================================================================
check_build() {
    echo -e "${YELLOW}Testing host build...${NC}"
    if (cd host && ./build.sh) > /tmp/check_build.log 2>&1; then
        echo -e "${GREEN}  Host build OK${NC}"
    else
        echo -e "${RED}  Host build FAILED${NC}"
        cat /tmp/check_build.log
        ERRORS=$((ERRORS + 1))
    fi
    echo -e "${YELLOW}Testing SW build...${NC}"
    if (cd sw && ./build_all.sh) > /tmp/check_sw.log 2>&1 && grep -q " 0 failed" /tmp/check_sw.log; then
        echo -e "${GREEN}  SW build OK${NC}"
    else
        echo -e "${RED}  SW build FAILED${NC}"
        tail -5 /tmp/check_sw.log
        ERRORS=$((ERRORS + 1))
    fi
}

#=============================================================================
# Auto-fix formatting
#=============================================================================
fix_format() {
    echo -e "${YELLOW}Formatting C/C++ (clang-format)...${NC}"
    if need clang-format "install clang-tools"; then
        for f in $(c_files); do clang-format -i "$f"; done
    fi
    echo -e "${YELLOW}Formatting SystemVerilog (verible)...${NC}"
    if need verible-verilog-format "module load verible/0.0-3752-g8b64887e"; then
        # shellcheck disable=SC2046,SC2086
        verible-verilog-format $VERIBLE_FLAGS --inplace $(sv_files)
    fi
    echo -e "${YELLOW}Removing trailing whitespace...${NC}"
    for f in $(text_files); do sed -i 's/[[:space:]]*$//' "$f"; done
    echo -e "${GREEN}Done${NC} - review with 'git diff', then re-run the tests"
}

finish() {
    echo ""
    if [ $ERRORS -eq 0 ]; then
        echo -e "${GREEN}All checks passed!${NC}"
        exit 0
    fi
    echo -e "${RED}$ERRORS check(s) failed${NC}"
    exit 1
}

#=============================================================================
# Main
#=============================================================================
case "${1:-all}" in
    all)
        echo "=========================================="
        echo "Running all code checks..."
        echo "=========================================="
        check_format_c
        check_format_sv
        check_text
        check_warnings
        check_build
        finish
        ;;
    format)
        check_format_c
        check_format_sv
        check_text
        finish
        ;;
    lint | warnings)
        check_warnings
        finish
        ;;
    build)
        check_build
        finish
        ;;
    fix)
        fix_format
        ;;
    *)
        echo "Usage: $0 [all|format|lint|build|fix]"
        exit 1
        ;;
esac
