#!/bin/bash
# Release regression probe for NotchPanel animator() paths (snap-back, edge dock/undock,
# ⇧⌘P pin/unpin, floating frame animation, placeAtNotch animation).
# Runs against a committed revision (default HEAD) or WORKTREE in an isolated temp directory.
# Never touches /Applications/NotchNotes.app, real notes, real preferences, clipboard, or focus.
#
# Usage:
#   Scripts/snapback-release.sh [revision|WORKTREE] [count]
# Env:
#   SNAPPROBE_UNIVERSAL=1       Build universal (arm64 + x86_64) instead of native arch
#   SNAPPROBE_MALLOC_SCRIBBLE=0 Disable MallocScribble/MallocGuardEdges (enabled by default)
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

rev="${1:-HEAD}"
count="${2:-200}"
root=$(mktemp -d /tmp/NotchSnap.XXXXXXXX)
bid="local.snapprobe.$(uuidgen)"
cleanup() {
    defaults delete "${bid}.prefs" 2>/dev/null || true
    defaults delete "${bid}" 2>/dev/null || true
    rm -f "$HOME/Library/Preferences/${bid}.prefs.plist" "$HOME/Library/Preferences/${bid}.plist"
    rm -rf "$root"
}
trap cleanup EXIT

if [[ "$rev" == "WORKTREE" ]]; then
    tar -cf - Package.swift Package.resolved Vendor Sources Tests | tar -xf - -C "$root"
else
    git archive "$rev" Package.swift Package.resolved Vendor Sources Tests | tar -xf - -C "$root"
fi
cp Scripts/snapback-release.swift "$root/Sources/NotchNotes/main.swift"

cd "$root"
if [[ "${SNAPPROBE_UNIVERSAL:-0}" == "1" ]]; then
    swift build -c release --arch arm64 --arch x86_64
    bin=".build/apple/Products/Release/NotchNotes"
else
    swift build -c release
    bin=".build/release/NotchNotes"
fi

app="$root/SnapProbe.app/Contents"
mkdir -p "$app/MacOS" "$root/data"
cp "$bin" "$app/MacOS/SnapProbe"
cat > "$app/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>${bid}</string>
<key>CFBundleExecutable</key><string>SnapProbe</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST

if [[ "${SNAPPROBE_MALLOC_SCRIBBLE:-1}" == "1" ]]; then
    CFFIXED_USER_HOME="$root/data" HOME="$root/data" TMPDIR="$root/data/" \
        MallocScribble=1 MallocGuardEdges=1 \
        "$app/MacOS/SnapProbe" "$count"
else
    CFFIXED_USER_HOME="$root/data" HOME="$root/data" TMPDIR="$root/data/" \
        "$app/MacOS/SnapProbe" "$count"
fi
