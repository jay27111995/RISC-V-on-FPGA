#!/bin/bash
#=============================================================================
# install-hooks.sh - Install git pre-commit hook (runs ./check.sh format)
#=============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK_PATH="$SCRIPT_DIR/.git/hooks/pre-commit"

cat > "$HOOK_PATH" << 'EOF'
#!/bin/bash
# Pre-commit hook: formatting checks (C/C++, SystemVerilog, whitespace)

echo "Running pre-commit checks..."

./check.sh format
if [ $? -ne 0 ]; then
    echo ""
    echo "Pre-commit check failed!"
    echo "Run './check.sh fix' to auto-format, then 'git add' the fixed files."
    exit 1
fi

echo "Pre-commit checks passed."
EOF

chmod +x "$HOOK_PATH"
echo "Installed pre-commit hook to $HOOK_PATH"
echo ""
echo "The hook will check formatting before each commit."
echo "Run './check.sh fix' to auto-format files."
