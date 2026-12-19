#!/usr/bin/env bash
# build-rootfs.sh — publish the GUI-enabled guest rootfs for `zcode-gui`.
#
# App-owned rootfs builder: the harness passes the destination image in
# STARRY_ROOTFS and expects this script to create it.
#
# The GUI layer (weston 14 + pixman DRM backend, the libgbm stub, the glibc
# Electron runtime under /opt/gdesktop and the official ZCode Desktop build
# under /opt/zcode-desktop) is a prebuilt Alpine image; it is not rebuilt here.
# Sources, in order:
#
#   1. $ZCODE_GUI_IMAGE                                 explicit local path
#   2. $STARRY_ROOTFS (already there)                   cached/pulled copy
#   3. $STARRY_WORKSPACE/../.local/zcode-official-gui*.img  dev checkout
#      (or zcode-guest-rootfs-*.img as a legacy fallback; it must contain the
#       official app)
#   4. `tg-xtask image pull rootfs-x86_64-zcode-gui.img` using
#      $TGOS_IMAGE_REGISTRY (CI: an image registry entry, as for node-x86_64)
#
# The official-app CDP driver, the smoke script and the DeepSeek personal
# provider config (from DEEPSEEK_API_KEY or ZCODE_PROVIDER_CONFIG) are then
# injected from this directory so every run executes the repository versions.
set -euo pipefail

app_dir="${STARRY_APP_DIR:?build-rootfs: STARRY_APP_DIR required}"
workspace="${STARRY_WORKSPACE:?build-rootfs: STARRY_WORKSPACE required}"
rootfs="${STARRY_ROOTFS:?build-rootfs: STARRY_ROOTFS required}"
image_name="$(basename "$rootfs")"

die() {
    echo "build-rootfs: $*" >&2
    exit 1
}

image_has_path() {
    local image="$1" path="$2"
    debugfs -R "stat ${path}" "$image" 2>/dev/null | grep -q '^Inode:'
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
    # A stale/corrupt cached image at the destination must not be "kept" by the
    # image puller's unchanged-archive fast path; remove it so extraction runs.
    rm -f "$rootfs"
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
    if [[ -f "${rootfs}" ]] \
        && image_has_path "${rootfs}" /opt/zcode-desktop/zcode-preview; then
        printf '%s\n' "${rootfs}"
        return 0
    fi
    candidate="$(ls -1t "${workspace}/../.local"/zcode-official-gui*.img 2>/dev/null | head -n 1 || true)"
    if [[ -z "$candidate" ]]; then
        candidate="$(ls -1t "${workspace}/../.local"/zcode-guest-rootfs-*.img 2>/dev/null | head -n 1 || true)"
    fi
    if [[ -n "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    if pull_registry_image; then
        printf '%s\n' "${rootfs}"
        return 0
    fi
    die "no GUI guest image: set ZCODE_GUI_IMAGE, put an official GUI image at .local/zcode-official-gui*.img, or point TGOS_IMAGE_REGISTRY at a registry that publishes ${image_name}"
}

ensure_host_tools
source_image="$(resolve_source)"

if [[ "$source_image" != "$rootfs" ]]; then
    if [[ ! -f "$rootfs" ]] \
        || [[ "$source_image" -nt "$rootfs" ]] \
        || [[ "$(stat -c %s "$source_image")" != "$(stat -c %s "$rootfs")" ]] \
        || ! image_has_path "$rootfs" /opt/zcode-desktop/zcode-preview; then
        mkdir -p "$(dirname "$rootfs")"
        rm -f "$rootfs"
        cp --reflink=auto --sparse=always "$source_image" "$rootfs" 2>/dev/null \
            || cp "$source_image" "$rootfs"
    fi
fi

# The official ZCode Desktop app and its Electron runtime must already live in
# the GUI rootfs; the image registry / dev checkout owns those large binaries.
for required in \
    /opt/zcode-desktop/zcode-preview \
    /opt/zcode-desktop/resources/app.asar \
    /opt/gdesktop/lib \
    /usr/bin/weston \
    /root/.zcode/v2; do
    if ! image_has_path "$rootfs" "$required"; then
        die "GUI guest image ${rootfs} is missing ${required}; the official ZCode Desktop smoke needs a GUI rootfs with /opt/zcode-desktop (see .local/zcode-official-gui*.img or publish rootfs-x86_64-zcode-gui.img with the official app)"
    fi
done

# The personal provider config carries the DeepSeek API key needed for the
# real model turn. It is injected here (never stored in git) and the key is
# never echoed to the build log.
provider_cfg_host="$(mktemp)"
cmdfile="$(mktemp)"
trap 'rm -f "$cmdfile" "$provider_cfg_host"' EXIT
chmod 600 "$provider_cfg_host"
provider_template="${app_dir}/gui/provider_config.template.json"
[[ -f "$provider_template" ]] || die "missing provider config template: ${provider_template}"
if [[ -n "${DEEPSEEK_API_KEY:-}" ]]; then
    sed "s|__DEEPSEEK_API_KEY__|${DEEPSEEK_API_KEY}|g" \
        "$provider_template" > "$provider_cfg_host"
    echo "build-rootfs: staged DeepSeek personal provider config from DEEPSEEK_API_KEY"
elif [[ -n "${ZCODE_PROVIDER_CONFIG:-}" ]]; then
    [[ -f "${ZCODE_PROVIDER_CONFIG}" ]] || die "ZCODE_PROVIDER_CONFIG is not a file: ${ZCODE_PROVIDER_CONFIG}"
    cp "${ZCODE_PROVIDER_CONFIG}" "$provider_cfg_host"
    echo "build-rootfs: staged DeepSeek personal provider config from ZCODE_PROVIDER_CONFIG"
else
    die "DEEPSEEK_API_KEY (or ZCODE_PROVIDER_CONFIG) is required: the official ZCode Desktop smoke verifies a real DeepSeek API turn"
fi
if grep -q '__DEEPSEEK_API_KEY__' "$provider_cfg_host"; then
    die "provider config still contains the __DEEPSEEK_API_KEY__ placeholder"
fi

# Inject the repository's official GUI driver, smoke script and provider
# config. Keep the debugfs command list in a file so one process writes
# everything and the image is not opened again for every file.
cat > "$cmdfile" <<CMDS
rm /usr/bin/official_gui_drive.mjs
write ${app_dir}/gui/official_gui_drive.mjs /usr/bin/official_gui_drive.mjs
sif /usr/bin/official_gui_drive.mjs mode 0100644
rm /usr/bin/run_official_gui_smoke.sh
write ${app_dir}/gui/run_official_gui_smoke.sh /usr/bin/run_official_gui_smoke.sh
sif /usr/bin/run_official_gui_smoke.sh mode 0100755
rm /root/.zcode/v2/provider_config.json
write ${provider_cfg_host} /root/.zcode/v2/provider_config.json
sif /root/.zcode/v2/provider_config.json mode 0100600
CMDS
if ! debugfs -w -f "$cmdfile" "$rootfs" >/dev/null 2>&1; then
    die "debugfs failed to inject the official GUI smoke into ${rootfs}"
fi
for injected in \
    /usr/bin/official_gui_drive.mjs \
    /usr/bin/run_official_gui_smoke.sh \
    /root/.zcode/v2/provider_config.json; do
    if ! image_has_path "$rootfs" "$injected"; then
        die "official GUI smoke injection did not create ${injected} in ${rootfs}"
    fi
done

# Drop a stale QMP socket; qemu-x86_64.toml binds it for screen recording.
rm -f /tmp/zcode-gui-qmp.sock

echo "build-rootfs: published ${rootfs} from ${source_image}"
