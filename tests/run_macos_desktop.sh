#!/bin/bash
set -euo pipefail

if [[ $# -lt 1 || ! -x "$1" ]]; then
    echo "Usage: bash tests/run_macos_desktop.sh build/flux-inputsource-check [--apple-pinyin]" >&2
    exit 2
fi
executable=$1
shift
temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/flux-desktop.XXXXXX")
trap 'rm -rf "$temp_dir"' EXIT
app="$temp_dir/FluxPinyinDesktopCheck.app"
mkdir -p "$app/Contents/MacOS"
cp "$executable" "$app/Contents/MacOS/flux-inputsource-check"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.astkaasa.FluxPinyinDesktopCheck</string>
    <key>CFBundleName</key><string>Flux Pinyin Desktop Check</string>
    <key>CFBundleExecutable</key><string>flux-inputsource-check</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
launch_status=0
open -n -W --stdout "$temp_dir/stdout" --stderr "$temp_dir/stderr" "$app" \
    --args --status-file "$temp_dir/status" "$@" || launch_status=$?
if [[ -f "$temp_dir/stdout" ]]; then cat "$temp_dir/stdout"; fi
if [[ -f "$temp_dir/stderr" ]]; then cat "$temp_dir/stderr" >&2; fi
if [[ "$launch_status" -ne 0 ]]; then exit "$launch_status"; fi
if [[ ! -f "$temp_dir/status" ]]; then
    echo "Desktop test terminated before reporting its result" >&2
    exit 1
fi
read -r result < "$temp_dir/status"
exit "$result"
