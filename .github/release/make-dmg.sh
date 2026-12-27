#!/usr/bin/env bash
#
# Build the Volter disk image.
#
# Called by .github/workflows/release.yml, and runnable locally so the exact
# same image can be produced off-CI:
#
#   .github/release/make-dmg.sh <Volter.app> <output.dmg> [background.tiff]
#
# Requirements: macOS, and dmgbuild (pipx install dmgbuild).
#
# The Finder layout lives in dmgbuild_settings.py next to this script. The
# background defaults to dmg-background.tiff; pass a different filename in
# this directory for architecture-specific images.

set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "usage: $(basename "$0") <Volter.app> <output.dmg> [background.tiff]" >&2
    exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKGROUND="${3:-dmg-background.tiff}"

# Canonicalise both paths: dmgbuild resolves relative paths against the current
# working directory, which differs between a local shell and CI.
APP="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
OUT_DIR="$(cd "$(dirname "$2")" && pwd)"
OUT="$OUT_DIR/$(basename "$2")"

[ -d "$APP" ] || { echo "error: app bundle not found: $APP" >&2; exit 1; }
[ -f "$HERE/$BACKGROUND" ] || {
    echo "error: missing background: $HERE/$BACKGROUND" >&2
    exit 1
}

find_dmgbuild() {
    local c p
    for c in dmgbuild "$HOME/.local/bin/dmgbuild" \
             /opt/homebrew/bin/dmgbuild /usr/local/bin/dmgbuild; do
        if command -v "$c" >/dev/null 2>&1; then
            command -v "$c"
            return 0
        fi
    done
    # pip install --user on macOS
    for p in "$HOME"/Library/Python/*/bin/dmgbuild; do
        if [ -x "$p" ]; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

DMGBUILD="$(find_dmgbuild)" || {
    echo "error: dmgbuild not found. Install it with: pipx install dmgbuild" >&2
    exit 1
}

echo "using dmgbuild: $DMGBUILD"
echo "app:            $APP"
echo "output:         $OUT"

rm -f "$OUT"

"$DMGBUILD" \
    -s "$HERE/dmgbuild_settings.py" \
    -D "app_path=$APP" \
    -D "assets_dir=$HERE" \
    -D "background_path=$HERE/$BACKGROUND" \
    "Volter" \
    "$OUT"

# Ad-hoc sign the finished image. Not required for ad-hoc distribution, but it
# means the disk image itself carries a valid signature, and it is a
# prerequisite if this ever moves to Developer ID + notarisation.
codesign --force --sign - "$OUT"
codesign --verify --verbose=2 "$OUT" || true

echo "built: $OUT"
ls -lh "$OUT"
