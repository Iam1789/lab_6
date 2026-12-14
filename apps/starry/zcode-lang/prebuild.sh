#!/usr/bin/env bash
# prebuild.sh — stage a ZCode CLI agent environment on top of the node-lang
# runtime overlay so the on-target smoke can drive a real model turn.
#
# Layers, in order:
#   1. node-lang/prebuild.sh   node + musl/.so closure + ICU data
#   2. ZCode CLI bundle        /usr/bin/zcode.cjs + /usr/bin/provider/zcode-builtin.json
#                              (release asset pinned by URL + sha256 below)
#   2b. ZCode TUI runtime      /usr/bin/node_modules/@zcode/tui + the renderer
#                              native library rebuilt for musl, plus terminfo
#   3. /usr/bin/zcode wrapper  selects the bundled + personal provider configs
#   4. personal provider       generated from $DEEPSEEK_API_KEY at build time
#   5. run_zcode_smoke.sh      the on-target gate invoked by qemu-x86_64.toml
#
# Env from the app runner: STARRY_ARCH, STARRY_ROOTFS, STARRY_STAGING_ROOT,
# STARRY_OVERLAY_DIR, STARRY_APP_DIR. Extra knobs:
#   ZCODE_BUNDLE_PATH / ZCODE_TUI_PATH   use already-downloaded archives
#   ZCODE_BUNDLE_URL  / ZCODE_TUI_URL    override the release asset URLs
#   ZCODE_BUNDLE_SHA256 / ZCODE_TUI_SHA256  override the expected checksums
#   ZCODE_DL_ROOT       download cache root (default <workspace>/download/zcode)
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

# The interactive TUI is a separate payload: the CLI bundle keeps `@zcode/tui`
# external, and the renderer is a Zig library that ships only as a glibc build
# upstream. This asset carries the same tree rebuilt for musl plus the terminfo
# entry the guest image lacks.
tui_file="zcode-tui-${zcode_version}-x86_64.tar.gz"
tui_url="${ZCODE_TUI_URL:-https://github.com/Iam1789/lab_6/releases/download/zcode-bundle-v${zcode_version}/${tui_file}}"
tui_sha256="${ZCODE_TUI_SHA256:-bc0e58c8fb270bee1253a10a6e2b4a50e2cd61523cd8121a894aa5fe3c66e391}"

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

# 2) Fetch + verify the ZCode CLI bundle and the TUI runtime.
#    resolve_asset <local path override> <url> <file name> <sha256>
resolve_asset() {
    local override="$1" url="$2" file="$3" sha="$4"
    local path
    if [[ -n "$override" ]]; then
        [[ -f "$override" ]] || {
            echo "prebuild: override is not a file: $override" >&2
            exit 7
        }
        path="$override"
    else
        local cache_dir="${ZCODE_DL_ROOT:-$workspace/download/zcode}"
        mkdir -p "$cache_dir"
        path="$cache_dir/$file"
        if [[ ! -f "$path" ]]; then
            echo "prebuild: downloading $file from $url" >&2
            download "$url" "$path.part" || {
                echo "prebuild: failed to download $url" >&2
                exit 7
            }
            mv "$path.part" "$path"
        fi
    fi
    if ! printf '%s  %s\n' "$sha" "$path" | sha256sum -c - >/dev/null 2>&1; then
        echo "prebuild: checksum mismatch for $path" >&2
        exit 8
    fi
    printf '%s\n' "$path"
}

bundle="$(resolve_asset "${ZCODE_BUNDLE_PATH:-}" "$bundle_url" "$bundle_file" "$bundle_sha256" | tail -n 1)"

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

# 2b) TUI runtime: publishes usr/bin/node_modules/** (the CLI resolves
#     `@zcode/tui` from there) plus etc/terminfo/** for the terminal UI.
tui="$(resolve_asset "${ZCODE_TUI_PATH:-}" "$tui_url" "$tui_file" "$tui_sha256" | tail -n 1)"
tar -xzf "$tui" -C "$overlay_dir"
[[ -f "$overlay_dir/usr/bin/node_modules/@zcode/tui/dist/index.js" ]] || {
    echo "prebuild: TUI asset has no @zcode/tui entry" >&2
    exit 9
}
[[ -f "$overlay_dir/usr/bin/node_modules/@mbears/opentui-core-linux-x64/libopentui.so" ]] || {
    echo "prebuild: TUI asset has no libopentui.so" >&2
    exit 9
}
echo "prebuild: staged TUI runtime (@zcode/tui + musl libopentui.so + terminfo)"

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
