#!/bin/zsh
# Assemble dist/Fil.app (docs/design/09-app.md section 13).
# Usage: scripts/build-app.sh [--cli PATH] [--identity ID] [--out DIR]
#   --cli PATH      use an already built (and signed) fil CLI instead of building one
#   --identity ID   Developer ID Application identity (hash or name): hardened runtime + timestamp.
#                   FIL_SIGN_IDENTITY is read when the flag is absent. Without either: ad-hoc signature.
#   --out DIR       output directory, default dist/
set -euo pipefail

ROOT="${0:A:h:h}"
OUT="$ROOT/dist"
CLI=""
IDENTITY="${FIL_SIGN_IDENTITY:-}"

while (( $# )); do
  case "$1" in
    --cli) CLI="${2:?--cli needs a path}"; shift 2 ;;
    --identity) IDENTITY="${2:?--identity needs a value}"; shift 2 ;;
    --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "usage: scripts/build-app.sh [--cli PATH] [--identity ID] [--out DIR]" >&2; exit 2 ;;
  esac
done

cd "$ROOT"
VERSION="$(sed -n 's/^let version = "\(.*\)"$/\1/p' Sources/fil/main.swift)"
[[ -n "$VERSION" ]] || { echo "no version in Sources/fil/main.swift" >&2; exit 1; }

# 1. Build
swift build -c release --arch arm64 --product FilApp
CLI_GIVEN="$CLI"
[[ -n "$CLI" ]] || swift build -c release --arch arm64 --product fil
BIN="$(swift build -c release --arch arm64 --show-bin-path)"
[[ -n "$CLI" ]] || CLI="$BIN/fil"
[[ -x "$CLI" ]] || { echo "CLI not found: $CLI" >&2; exit 1; }

# 2. Assemble
APP="$OUT/Fil.app"
C="$APP/Contents"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
rm -rf -- "$APP"
mkdir -p "$C/MacOS" "$C/Helpers" "$C/Resources/tr.lproj" "$C/Resources/completions" "$C/Resources/man"

cp "$BIN/FilApp" "$C/MacOS/Fil"
cp -R "$BIN/Fil_FilApp.bundle" "$C/Resources/Fil_FilApp.bundle"
cp "$CLI" "$C/Helpers/fil"
sed "s/@VERSION@/$VERSION/g" packaging/app/Info.plist.in > "$C/Info.plist"
cp packaging/app/tr.lproj/InfoPlist.strings "$C/Resources/tr.lproj/InfoPlist.strings"
cp man/fil.1 "$C/Resources/man/fil.1"

# Icon (13.3): SVG -> 1024 PNG -> iconset -> icns. A missing or blank render must fail the build.
sips -s format png branding/fil-icon.svg --out "$TMP/icon_1024.png" >/dev/null
SIPS="$(sips -g pixelWidth -g hasAlpha "$TMP/icon_1024.png")"
[[ "$SIPS" == *"pixelWidth: 1024"* && "$SIPS" == *"hasAlpha: yes"* ]] \
  || { echo "icon render is not a 1024 px PNG with alpha" >&2; exit 1; }
SET="$TMP/Fil.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns -o "$C/Resources/Fil.icns" "$SET"

# Completions come from the CLI itself; the zsh one is named _fil because zsh looks that name up on fpath.
"$C/Helpers/fil" completion zsh > "$C/Resources/completions/_fil"
"$C/Helpers/fil" completion bash > "$C/Resources/completions/fil.bash"
"$C/Helpers/fil" completion fish > "$C/Resources/completions/fil.fish"
for f in _fil fil.bash fil.fish; do
  [[ -s "$C/Resources/completions/$f" ]] || { echo "completions/$f is empty" >&2; exit 1; }
done

# 3. Sign inside out, never --deep
if [[ -n "$IDENTITY" ]]; then
  SIGN=(--force --options runtime --timestamp --sign "$IDENTITY")
else
  echo "no identity given: signing ad hoc (local use only)" >&2
  SIGN=(--force --sign -)
fi
# A CLI given with --cli is already signed (release.sh): re-signing would change its bytes.
[[ -n "$CLI_GIVEN" ]] || codesign "${SIGN[@]}" --identifier com.productdevbook.fil.cli "$C/Helpers/fil"
# Only the app carries the Apple Events entitlement (10 section 5.4); the CLI helper has none.
codesign "${SIGN[@]}" --entitlements packaging/app/Fil.entitlements "$APP"

# 4. Checks
codesign --verify --strict --verbose=2 "$APP"
plutil -lint "$C/Info.plist"
[[ "$("$C/Helpers/fil" --version)" == "fil $VERSION" ]] || { echo "CLI version check failed" >&2; exit 1; }
[[ "$(plutil -extract CFBundleShortVersionString raw "$C/Info.plist")" == "$VERSION" ]] \
  || { echo "Info.plist version check failed" >&2; exit 1; }
echo "built $APP ($VERSION)"
