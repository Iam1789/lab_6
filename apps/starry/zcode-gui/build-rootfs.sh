#!/usr/bin/env bash
# build-rootfs.sh — publish the GUI-enabled guest rootfs for `zcode-gui`.
#
# App-owned rootfs builder: the harness passes the destination image in
# STARRY_ROOTFS and expects this script to create it.
#
# The GUI layer (weston 14 + pixman DRM backend, the libgbm stub, the glibc
# Electron runtime under /opt/gdesktop and the probe app under /opt/gapp) is a
# prebuilt Alpine image; it is not rebuilt here. Sources, in order:
#
#   1. $ZCODE_GUI_IMAGE                                 explicit local path
#   2. $STARRY_ROOTFS (already there)                   cached/pulled copy
#   3. $STARRY_WORKSPACE/../.local/zcode-guest-rootfs-*.img   dev checkout
#   4. `tg-xtask image pull rootfs-x86_64-zcode-gui.img` using
#      $TGOS_IMAGE_REGISTRY (CI: an image registry entry, as for node-x86_64)
#
# The probe app and the smoke script are then injected from this directory so
# the run always executes the versions checked into the repository.
set -euo pipefail

app_dir="${STARRY_APP_DIR:?build-rootfs: STARRY_APP_DIR required}"
workspace="${STARRY_WORKSPACE:?build-rootfs: STARRY_WORKSPACE required}"
rootfs="${STARRY_ROOTFS:?build-rootfs: STARRY_ROOTFS required}"
image_name="$(basename "$rootfs")"

die() {
    echo "build-rootfs: $*" >&2
    exit 1
}

ensure_host_tools() {
    local missing=()
    command -v debugfs >/dev/null 2>&1 || missing+=(e2fsprogs)
    if [[ ${#missing[@]} -gt 0 ]]; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update && apt-get install -y --no-install-recommends "${missing[@]}"
        else
            die "missing host tools: ${missing[*]}"
        fi
    fi
}

pull_registry_image() {
    local xtask="${workspace}/target/debug/tg-xtask"
    [[ -x "$xtask" ]] || return 1
    [[ -n "${TGOS_IMAGE_REGISTRY:-}" ]] || return 1
    "$xtask" image pull \
        --registry "$TGOS_IMAGE_REGISTRY" \
        --download-dir "${TGOS_IMAGE_DOWNLOAD_DIR:-/tmp/tgosimages}" \
        --extract-dir "$(dirname "$rootfs")" \
        "$image_name" >&2 || return 1
    [[ -f "$rootfs" ]]
}

resolve_source() {
    local candidate
    if [[ -n "${ZCODE_GUI_IMAGE:-}" ]]; then
        [[ -f "${ZCODE_GUI_IMAGE}" ]] || die "ZCODE_GUI_IMAGE is not a file: ${ZCODE_GUI_IMAGE}"
        printf '%s\n' "${ZCODE_GUI_IMAGE}"
        return 0
    fi
    if [[ -f "${rootfs}" ]]; then
        printf '%s\n' "${rootfs}"
        return 0
    fi
    candidate="$(ls -1t "${workspace}/../.local"/zcode-guest-rootfs-*.img 2>/dev/null | head -n 1 || true)"
    if [[ -n "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    if pull_registry_image; then
        printf '%s\n' "${rootfs}"
        return 0
    fi
    die "no GUI guest image: set ZCODE_GUI_IMAGE, put one at .local/zcode-guest-rootfs-*.img, or point TGOS_IMAGE_REGISTRY at a registry that publishes ${image_name}"
}

ensure_host_tools
source_image="$(resolve_source)"

if [[ "$source_image" != "$rootfs" ]]; then
    if [[ ! -f "$rootfs" \
        || "$source_image" -nt "$rootfs" \
        || "$(stat -c %s "$source_image")" != "$(stat -c %s "$rootfs")" ]]; then
        mkdir -p "$(dirname "$rootfs")"
        rm -f "$rootfs"
        cp --reflink=auto --sparse=always "$source_image" "$rootfs" 2>/dev/null \
            || cp "$source_image" "$rootfs"
    fi
fi

# Inject the repository's probe app + smoke script. Keep the debugfs command
# list in a file so one process writes everything and the image is not opened
# again for every file.
cmdfile="$(mktemp)"
trap 'rm -f "$cmdfile"' EXIT
cat > "$cmdfile" <<CMDS
rm /opt/gapp/main.js
write ${app_dir}/gui/gapp-main.js /opt/gapp/main.js
rm /usr/bin/run_gui_smoke.sh
write ${app_dir}/gui/run_gui_smoke.sh /usr/bin/run_gui_smoke.sh
CMDS
if ! debugfs -w -f "$cmdfile" "$rootfs" >/dev/null 2>&1; then
    die "debugfs failed to inject the GUI smoke into ${rootfs}"
fi

# Drop a stale QMP socket; qemu-x86_64.toml binds it for screen recording.
rm -f /tmp/zcode-gui-qmp.sock

echo "build-rootfs: published ${rootfs} from ${source_image}"
