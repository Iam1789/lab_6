#!/usr/bin/env bash
# prebuild.sh — stage a ZCode CLI agent environment on top of the node-lang
# runtime overlay so the on-target smoke can drive a real model turn.
#
# Layers, in order:
#   1. node-lang/prebuild.sh   node + musl/.so closure + ICU data
#   2. ZCode CLI bundle        /usr/bin/zcode.cjs + /usr/bin/provider/zcode-builtin.json
#                              (release asset pinned by URL + sha256 below)
#   3. /usr/bin/zcode wrapper  selects the bundled + personal provider configs
#   4. personal provider       generated from $DEEPSEEK_API_KEY at build time
#   5. run_zcode_smoke.sh      the on-target gate invoked by qemu-x86_64.toml
#
# Env from the app runner: STARRY_ARCH, STARRY_ROOTFS, STARRY_STAGING_ROOT,
# STARRY_OVERLAY_DIR, STARRY_APP_DIR. Extra knobs:
#   ZCODE_BUNDLE_PATH   use an already-downloaded bundle (offline/local runs)
#   ZCODE_BUNDLE_URL    override the release asset URL
#   ZCODE_BUNDLE_SHA256 override the expected checksum
#   ZCODE_DL_ROOT       bundle download cache root (default <workspace>/download/zcode)
#   DEEPSEEK_API_KEY    when set, a DeepSeek personal provider is baked in;
#                       when empty the smoke degrades to --version/doctor only.
set -euo pipefail

app_dir="${STARRY_APP_DIR:?prebuild: STARRY_APP_DIR required}"
arch="${STARRY_ARCH:?prebuild: STARRY_ARCH required}"
overlay_dir="${STARRY_OVERLAY_DIR:?prebuild: STARRY_OVERLAY_DIR required}"
workspace="${STARRY_WORKSPACE:-$(cd "$app_dir/../../.." && pwd)}"
node_lang_dir="$(cd "$app_dir/../node-lang" && pwd)"

zcode_version="0.18.4"
bundle_file="zcode-cli-${zcode_version}-x86_64.tar.gz"
bundle_url="${ZCODE_BUNDLE_URL:-https://github.com/Iam1789/lab_6/releases/download/zcode-bundle-v${zcode_version}/${bundle_file}}"
bundle_sha256="${ZCODE_BUNDLE_SHA256:-89a3f5b6a31ea715982b4bde372960df70a535ed634e79d3ed5d3dc7ecfe0cf4}"

# 1) Node runtime: reuse the node-lang prebuild against this app's overlay so the
#    guest gets exactly the runtime ZCode is validated against.
STARRY_APP_DIR="$node_lang_dir" bash "$node_lang_dir/prebuild.sh"

# download <url> <output>
download() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --retry-delay 2 -o "$2" "$1"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$2" "$1"
    else
        echo "prebuild: neither curl nor wget is available" >&2
        return 1
    fi
}

# 2) Fetch + verify the ZCode CLI bundle.
resolve_bundle() {
    if [[ -n "${ZCODE_BUNDLE_PATH:-}" ]]; then
        [[ -f "$ZCODE_BUNDLE_PATH" ]] || {
            echo "prebuild: ZCODE_BUNDLE_PATH not a file: $ZCODE_BUNDLE_PATH" >&2
            exit 7
        }
        printf '%s\n' "$ZCODE_BUNDLE_PATH"
        return 0
    fi
    local cache_dir="${ZCODE_DL_ROOT:-$workspace/download/zcode}"
    mkdir -p "$cache_dir"
    local cached="$cache_dir/$bundle_file"
    if [[ ! -f "$cached" ]]; then
        echo "prebuild: downloading ZCode $zcode_version bundle from $bundle_url" >&2
        download "$bundle_url" "$cached.part" || {
            echo "prebuild: failed to download $bundle_url" >&2
            exit 7
        }
        mv "$cached.part" "$cached"
    fi
    printf '%s\n' "$cached"
}

bundle="$(resolve_bundle | tail -n 1)"
if ! printf '%s  %s\n' "$bundle_sha256" "$bundle" | sha256sum -c - >/dev/null 2>&1; then
    echo "prebuild: checksum mismatch for ZCode bundle $bundle" >&2
    exit 8
fi

install -d "$overlay_dir/usr/bin"
tar -xzf "$bundle" -C "$overlay_dir/usr/bin"
[[ -f "$overlay_dir/usr/bin/zcode.cjs" ]] || {
    echo "prebuild: bundle has no zcode.cjs" >&2
    exit 9
}
[[ -f "$overlay_dir/usr/bin/provider/zcode-builtin.json" ]] || {
    echo "prebuild: bundle has no provider/zcode-builtin.json" >&2
    exit 9
}
chmod 0755 "$overlay_dir/usr/bin/zcode.cjs"

# 3) Guest entry point.
cat > "$overlay_dir/usr/bin/zcode" <<'WRAPPER'
#!/bin/sh
# zcode — bundled ZCode CLI agent on the StarryOS guest node runtime.
: "${ZCODE_BUILTIN_PROVIDER_CONFIG_FILE:=/usr/bin/provider/zcode-builtin.json}"
: "${ZCODE_PERSONAL_PROVIDER_CONFIG_FILE:=/root/.zcode/v2/provider_config.json}"
export ZCODE_BUILTIN_PROVIDER_CONFIG_FILE ZCODE_PERSONAL_PROVIDER_CONFIG_FILE
exec /usr/bin/node /usr/bin/zcode.cjs "$@"
WRAPPER
chmod 0755 "$overlay_dir/usr/bin/zcode"

# 4) Personal provider. Baked into the image so the API key never reaches the
#    serial console or the CI log.
if [[ -n "${DEEPSEEK_API_KEY:-}" ]]; then
    install -d -m 0700 "$overlay_dir/root/.zcode/v2"
    sed "s|__DEEPSEEK_API_KEY__|${DEEPSEEK_API_KEY}|" \
        "$app_dir/zcode/provider_config.template.json" \
        > "$overlay_dir/root/.zcode/v2/provider_config.json"
    chmod 0600 "$overlay_dir/root/.zcode/v2/provider_config.json"
    echo "prebuild: staged DeepSeek personal provider config"
else
    echo "prebuild: DEEPSEEK_API_KEY unset; smoke will verify --version/doctor only"
fi

# 5) On-target smoke.
install -Dm0755 "$app_dir/zcode/run_zcode_smoke.sh" \
    "$overlay_dir/usr/bin/run_zcode_smoke.sh"

echo "prebuild: ZCode $zcode_version + node runtime staged for $arch"
