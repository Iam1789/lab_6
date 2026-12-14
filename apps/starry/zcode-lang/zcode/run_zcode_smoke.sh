#!/bin/sh
# run_zcode_smoke.sh — on-target gate: does the ZCode agent actually run on
# StarryOS and complete a model turn with a tool call?
#
# Hard checks (when a personal provider config is present):
#   1. `/usr/bin/zcode --version` prints a version
#   2. one prompt turn returns rc=0
#   3. the agent's file tool created /tmp/zcode_hello.txt with the exact content
# Without a provider config (fork PRs have no secrets) the model turn is skipped
# and only the CLI wiring is exercised.
set -u

export HOME=/root
cd /tmp || exit 1

version="$(/usr/bin/zcode --version 2>&1 | tr -d '\r' | head -n 1)"
echo "ZCODELANG zcode version: ${version:-<none>}"
case "$version" in
    *[0-9].[0-9]*) : ;;
    *)
        echo "ZCODELANG: zcode --version did not report a version"
        echo "TEST FAILED"
        exit 1
        ;;
esac

# Informational only: doctor inspects the host wiring and is not the gate.
/usr/bin/zcode doctor --json > /tmp/zcode_doctor.json 2>&1 || true

# The interactive TUI is a separate payload (@zcode/tui + a Zig renderer built
# for musl). Importing it pulls in opentui -> koffi -> libopentui.so, so this
# single check covers the module graph, the FFI trampolines and the shared
# object, without having to boot the full-screen renderer.
if [ -f /usr/bin/node_modules/@zcode/tui/dist/index.js ] && \
   [ -f /usr/bin/node_modules/@mbears/opentui-core-linux-x64/libopentui.so ]; then
    tui_log="$(timeout 300 /usr/bin/node --input-type=module -e \
        "const m = await import('/usr/bin/node_modules/@zcode/tui/dist/index.js'); console.log('TUI_RUNTIME_OK', typeof m.runTui)" 2>&1)"
    tui_rc=$?
    printf '%s\n' "$tui_log" | tail -n 5
    if [ "$tui_rc" -ne 0 ] || ! printf '%s\n' "$tui_log" | grep -q 'TUI_RUNTIME_OK function'; then
        echo "ZCODELANG: TUI runtime failed to load (rc=$tui_rc)"
        echo "TEST FAILED"
        exit 1
    fi
    echo "ZCODELANG: TUI runtime loaded (opentui + koffi + musl libopentui.so)"
else
    echo "ZCODELANG: TUI runtime not present in this build; skipping the TUI check"
fi

if [ ! -f /etc/terminfo/x/xterm-256color ]; then
    echo "ZCODELANG: note: /etc/terminfo/x/xterm-256color is missing"
fi

if [ ! -f /root/.zcode/v2/provider_config.json ]; then
    echo "ZCODELANG: no personal provider config on this build; model turn skipped"
    echo "TEST PASSED"
    exit 0
fi

rm -f /tmp/zcode_hello.txt
timeout 600 /usr/bin/zcode -p \
    'Create the file /tmp/zcode_hello.txt containing exactly the single line: hello from zcode. Then reply with the single word DONE.' \
    --no-color > /tmp/zcode_turn.log 2>&1
rc=$?
cat /tmp/zcode_turn.log

if [ "$rc" -ne 0 ]; then
    echo "ZCODELANG: zcode -p exited rc=$rc"
    echo "TEST FAILED"
    exit 1
fi

if [ ! -f /tmp/zcode_hello.txt ]; then
    echo "ZCODELANG: the agent did not create /tmp/zcode_hello.txt"
    echo "TEST FAILED"
    exit 1
fi

if ! grep -qx 'hello from zcode' /tmp/zcode_hello.txt; then
    echo "ZCODELANG: unexpected /tmp/zcode_hello.txt content"
    cat /tmp/zcode_hello.txt
    echo "TEST FAILED"
    exit 1
fi

echo "ZCODELANG: model turn completed and the file tool wrote /tmp/zcode_hello.txt"
echo "TEST PASSED"
