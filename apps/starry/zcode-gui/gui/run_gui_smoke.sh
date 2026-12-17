#!/bin/sh
# run_gui_smoke.sh — on-target GUI gate for `zcode-gui`.
#
# Boots weston on the virtio-gpu DRM output, starts the Electron probe app
# (/opt/gapp), and checks that:
#   1. the page finishes loading (`DID_FINISH_LOAD` in /tmp/gapp-diag.txt);
#   2. the offscreen capture produced a non-empty frame (`CAPTURED empty=false`);
#   3. the renderer survives the post-load settle window (no `RENDERER_GONE`)
#      — this is the window where the orphan-PTE bug used to kill it ~15s
#      after load;
#   4. the browser process is still alive when the window ends.
#
# Renderer startup under TCG is slow and occasionally stalls before the page
# loads (the network service aborts its mojo channel after 15s), so the launch
# is retried up to three times.  A renderer crash is never retried: it fails
# the check immediately.
set -u

DIAG=/tmp/gapp-diag.txt
ATTEMPTS=3
LOAD_TICKS=12   # 12 × 25s = 300s per launch
SETTLE=45       # seconds the renderer must stay healthy after the load
STATUS=0

fail() {
    echo "GUI_SMOKE_FAIL: $*"
    STATUS=1
}

export XDG_RUNTIME_DIR=/run/user/0 LIBSEAT_BACKEND=noop
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
rm -f "$XDG_RUNTIME_DIR"/wayland-0* "$DIAG" /tmp/weston.log /tmp/weston.out \
    /tmp/electron.log

echo "GUI_SMOKE_BEGIN"
/usr/bin/weston --backend=drm-backend.so --renderer=pixman \
    --config=/etc/xdg/weston/weston.ini --socket=wayland-0 --idle-time=0 \
    --log=/tmp/weston.log > /tmp/weston.out 2>&1 &
WPID=$!
sleep 6
if ! kill -0 "$WPID" 2>/dev/null; then
    fail "weston exited before the first client"
    tail -n 20 /tmp/weston.log 2>/dev/null
fi
echo "GUI_WESTON_STARTED"

export WAYLAND_DISPLAY=wayland-0
export GDK_PIXBUF_MODULE_FILE=/opt/gdesktop/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache

attempt=0
loaded=0
while [ "$attempt" -lt "$ATTEMPTS" ] && [ "$loaded" -eq 0 ] && [ "$STATUS" -eq 0 ]; do
    attempt=$((attempt + 1))
    echo "GUI_ATTEMPT $attempt/$ATTEMPTS"
    rm -f "$DIAG"
    rm -rf /root/.config/starry-probe
    LD_LIBRARY_PATH=/opt/gdesktop/lib FONTCONFIG_PATH=/etc/fonts \
        /opt/gdesktop/bin/electron /opt/gapp --no-sandbox \
        --ozone-platform=wayland --in-process-gpu --disable-gpu \
        --disable-gpu-compositing --disable-dev-shm-usage \
        --disable-software-rasterizer=0 --enable-logging=stderr --v=0 \
        > /tmp/electron.log 2>&1 &
    EPID=$!
    echo "GUI_CLIENT_LAUNCHED electron pid=$EPID"

    # The renderer's V8/PartitionAlloc init is slow and highly variable under
    # TCG (50s to several minutes), so poll condition-driven and stop as soon
    # as the page has loaded (or the browser dies).
    i=0
    while [ "$i" -lt "$LOAD_TICKS" ]; do
        i=$((i + 1))
        sleep 25
        if ! kill -0 "$EPID" 2>/dev/null; then
            echo "GUI_TICK $((i*25))s alive=no"
            break
        fi
        echo "GUI_TICK $((i*25))s alive=yes"
        grep -q 'DID_FINISH_LOAD' "$DIAG" 2>/dev/null && break
    done

    if grep -q 'DID_FINISH_LOAD' "$DIAG" 2>/dev/null; then
        loaded=1
        break
    fi

    # No load yet: make sure the renderer did not already crash, then retry.
    if grep -q 'RENDERER_GONE' "$DIAG" 2>/dev/null; then
        fail "renderer crashed before the page finished loading: $(grep -a 'RENDERER_GONE' "$DIAG" | tail -n 1)"
    else
        echo "GUI_ATTEMPT_NOLOAD $attempt"
    fi
    kill -9 "$EPID" 2>/dev/null
    sleep 5
done

if [ "$loaded" -eq 0 ] && [ "$STATUS" -eq 0 ]; then
    fail "page did not finish loading after $ATTEMPTS launches"
fi

if [ "$loaded" -eq 1 ]; then
    echo "GUI_LOADED"
    # The DOM finishes loading well before the compositor's first frame reaches
    # the scanout; keep the app alive so a screendump can see the painted page
    # and so a post-load renderer crash has time to surface.
    sleep "$SETTLE"
    if grep -q 'RENDERER_GONE' "$DIAG" 2>/dev/null; then
        fail "renderer died after load: $(grep -a 'RENDERER_GONE' "$DIAG" | tail -n 1)"
    elif ! grep -q 'CAPTURED empty=false' "$DIAG" 2>/dev/null; then
        fail "no non-empty offscreen capture was produced"
    elif ! kill -0 "$EPID" 2>/dev/null; then
        fail "electron exited during the post-load settle window"
    else
        echo "GUI_SETTLED"
    fi
fi

echo "--- app diagnostics ---"
head -n 30 "$DIAG" 2>/dev/null
echo "--- electron errors ---"
grep -aE 'Check failed|FATAL|NOTREACHED|OOM' /tmp/electron.log 2>/dev/null | tail -n 10
echo "GUI_PROBE_END"

if [ "$STATUS" -eq 0 ]; then
    echo "TEST PASSED"
else
    echo "TEST FAILED"
fi
