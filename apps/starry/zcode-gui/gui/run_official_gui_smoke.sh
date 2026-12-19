#!/bin/sh
# run_official_gui_smoke.sh — on-target gate for the official ZCode Desktop app.
#
# Boots weston on the virtio-gpu DRM output, launches the official
# /opt/zcode-desktop build (@zcode/desktop, Electron), drives it through the
# in-guest CDP driver (/usr/bin/official_gui_drive.mjs), and verifies a real
# DeepSeek model turn:
#   1. official UI starts and reaches the main composer (welcome + onboarding
#      screens are skipped through the product UI);
#   2. the prompt is sent and the permission dialog is approved;
#   3. the agent creates /tmp/zcode_gui_api.txt with the exact expected line;
#   4. the official timeline shows the assistant reply DONE.
#
# The personal provider config (/root/.zcode/v2/provider_config.json) is baked
# into the guest image at build-rootfs time from DEEPSEEK_API_KEY. Without it
# the smoke fails early; it never prints the key.
set -u

export HOME=/root
export XDG_RUNTIME_DIR=/run/user/0 LIBSEAT_BACKEND=noop
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
rm -f "$XDG_RUNTIME_DIR"/wayland-0* /tmp/weston.log /tmp/weston.out \
    /tmp/zcode-desktop.log /tmp/official-drive.log /tmp/zcode_gui_api.txt

fail() {
    echo "GUI_SMOKE_FAIL: $*"
    echo "GUI_SMOKE_END"
    echo "TEST FAILED"
    exit 1
}

echo "GUI_SMOKE_BEGIN"
[ -x /opt/zcode-desktop/zcode-preview ] || \
    fail "official desktop launcher missing: /opt/zcode-desktop/zcode-preview"
[ -f /opt/zcode-desktop/resources/app.asar ] || \
    fail "official desktop app.asar missing: /opt/zcode-desktop/resources/app.asar"
[ -s /root/.zcode/v2/provider_config.json ] || \
    fail "personal provider config missing (build-rootfs must inject DEEPSEEK_API_KEY)"
if grep -q '__DEEPSEEK_API_KEY__' /root/.zcode/v2/provider_config.json 2>/dev/null; then
    fail "personal provider config still contains the __DEEPSEEK_API_KEY__ placeholder"
fi

/usr/bin/weston --backend=drm-backend.so --renderer=pixman \
    --config=/etc/xdg/weston/weston.ini --socket=wayland-0 --idle-time=0 \
    --log=/tmp/weston.log > /tmp/weston.out 2>&1 &
WPID=$!
sleep 6
if ! kill -0 "$WPID" 2>/dev/null; then
    tail -n 20 /tmp/weston.log 2>/dev/null
    fail "weston exited before the first client"
fi
echo "GUI_WESTON_STARTED"

export WAYLAND_DISPLAY=wayland-0
export LD_LIBRARY_PATH=/opt/gdesktop/lib
export FONTCONFIG_PATH=/etc/fonts
export GDK_PIXBUF_MODULE_FILE=/opt/gdesktop/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache
export ELECTRON_DISABLE_SANDBOX=1

/opt/zcode-desktop/zcode-preview --no-sandbox --no-zygote \
    --ozone-platform=wayland --in-process-gpu --disable-gpu \
    --disable-gpu-compositing --disable-dev-shm-usage \
    --disable-setuid-sandbox --remote-debugging-port=9222 \
    --remote-allow-origins=* --enable-logging=stderr --v=0 \
    > /tmp/zcode-desktop.log 2>&1 &
EPID=$!
echo "GUI_CLIENT_LAUNCHED official-zcode-desktop pid=$EPID"

PROMPT='Create the file /tmp/zcode_gui_api.txt containing exactly the single line: hello from official zcode gui. Then reply with the single word DONE.'
ELECTRON_RUN_AS_NODE=1 /opt/zcode-desktop/zcode-preview \
    /usr/bin/official_gui_drive.mjs \
    --prompt "$PROMPT" \
    --result-file /tmp/zcode_gui_api.txt \
    --expected 'hello from official zcode gui' \
    --timeout 1800000 > /tmp/official-drive.log 2>&1 &
DPID=$!
echo "GUI_DRIVER_LAUNCHED pid=$DPID"

i=0
DRIVER_RC=""
while [ "$i" -lt 186 ]; do
    i=$((i + 1))
    sleep 10
    if ! kill -0 "$DPID" 2>/dev/null; then
        wait "$DPID" 2>/dev/null
        DRIVER_RC=$?
        break
    fi
    if ! kill -0 "$EPID" 2>/dev/null; then
        echo "GUI_APP_EXITED"
        kill -9 "$DPID" 2>/dev/null
        wait "$DPID" 2>/dev/null
        DRIVER_RC=1
        break
    fi
    if [ $((i % 3)) -eq 0 ]; then
        echo "GUI_DRIVER_WAIT $((i * 10))s app_alive=yes drive_alive=yes"
        tail -n 2 /tmp/official-drive.log 2>/dev/null | cut -c1-240
    fi
done

if [ -z "$DRIVER_RC" ]; then
    echo "GUI_DRIVER_TIMEOUT"
    kill -9 "$DPID" 2>/dev/null
    wait "$DPID" 2>/dev/null
    DRIVER_RC=124
fi
echo "GUI_DRIVER_RC=$DRIVER_RC"

echo "--- official driver log ---"
tail -n 100 /tmp/official-drive.log 2>/dev/null
echo "--- app errors ---"
grep -aE 'Check failed|FATAL|NOTREACHED|OOM' /tmp/zcode-desktop.log 2>/dev/null | tail -n 10

RESULT_OK=0
if [ -f /tmp/zcode_gui_api.txt ]; then
    RESULT_TEXT="$(tr -d '\r\n' < /tmp/zcode_gui_api.txt)"
    echo "GUI_RESULT_FILE=$RESULT_TEXT"
    if [ "$RESULT_TEXT" = "hello from official zcode gui" ]; then
        RESULT_OK=1
    fi
else
    echo "GUI_RESULT_FILE_MISSING"
fi

if [ "$DRIVER_RC" -eq 0 ] && [ "$RESULT_OK" -eq 1 ] && \
   grep -q 'OFFICIAL_DRIVE: OFFICIAL_GUI_API_OK' /tmp/official-drive.log 2>/dev/null && \
   grep -q 'OFFICIAL_DRIVE: assistant replied DONE in official UI' /tmp/official-drive.log 2>/dev/null; then
    echo "GUI_SMOKE_END"
    echo "TEST PASSED"
    exit 0
fi

echo "--- app log tail ---"
tail -c 3000 /tmp/zcode-desktop.log 2>/dev/null
echo ""
echo "--- internal log tail ---"
tail -c 3000 /root/.zcode/v2/logs/*.log 2>/dev/null
echo ""
echo "--- processes ---"
ps 2>/dev/null | head -n 20
echo "GUI_SMOKE_END"
echo "TEST FAILED"
exit 1
