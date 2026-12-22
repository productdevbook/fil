#!/bin/zsh
# Build, sign and notarize Fil.app and the fil CLI, and write the release archives to dist/:
# fil-X.Y.Z-arm64.tar.gz (the CLI) and Fil-X.Y.Z-arm64.zip (the app), each with a .sha256.
#
#   scripts/release.sh 0.1.0
#
# Needs a "Developer ID Application" identity in the keychain and notary credentials: either an
# App Store Connect API key (FIL_NOTARY_KEY = path to the .p8, FIL_NOTARY_KEY_ID, FIL_NOTARY_ISSUER),
# as in .github/workflows/release.yml, or a notarytool keychain profile (FIL_NOTARY_PROFILE,
# default "fil-notary"), created once with `xcrun notarytool store-credentials`.
# Publishing (GitHub release, Homebrew cask) is done by the release workflow.
set -euo pipefail

VERSION=${1:?usage: scripts/release.sh <version>}
if [[ -n "${FIL_NOTARY_KEY:-}" ]]; then
  NOTARY_AUTH=(--key "$FIL_NOTARY_KEY" --key-id "${FIL_NOTARY_KEY_ID:?}" --issuer "${FIL_NOTARY_ISSUER:?}")
else
  NOTARY_AUTH=(--keychain-profile "${FIL_NOTARY_PROFILE:-fil-notary}")
fi
ROOT=${0:A:h:h}
DIST="$ROOT/dist"
NAME="fil-$VERSION-arm64"
APPZIP="Fil-$VERSION-arm64"
STAGE="$DIST/$NAME"

cd "$ROOT"
grep -q "^let version = \"$VERSION\"$" Sources/fil/main.swift \
  || { echo "Sources/fil/main.swift does not declare version $VERSION" >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "working tree is not clean" >&2; exit 1; }

# The same certificate can appear several times in the keychain list; sign by its hash.
IDENTITY=${FIL_SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
  | awk '/"Developer ID Application/ { print $2; exit }')}
[[ -n "$IDENTITY" ]] || { echo "no Developer ID Application identity found" >&2; exit 1; }

swift build -c release --arch arm64   # all products: fil and FilApp
BIN="$(swift build -c release --arch arm64 --show-bin-path)/fil"

rm -rf -- "$STAGE" && mkdir -p "$STAGE"
cp "$BIN" "$STAGE/fil"
codesign --force --options runtime --timestamp --sign "$IDENTITY" \
  --identifier com.productdevbook.fil.cli "$STAGE/fil"
codesign --verify --strict --verbose=2 "$STAGE/fil"
[[ "$("$STAGE/fil" --version)" == "fil $VERSION" ]] || { echo "version check failed" >&2; exit 1; }

# Completions come from the signed binary itself, so they match what ships; the zsh one is named _fil
# because zsh looks that name up on fpath. The man page is a source file.
mkdir -p "$STAGE/completions" "$STAGE/man"
"$STAGE/fil" completion zsh > "$STAGE/completions/_fil"
"$STAGE/fil" completion bash > "$STAGE/completions/fil.bash"
"$STAGE/fil" completion fish > "$STAGE/completions/fil.fish"
for f in _fil fil.bash fil.fish; do
  [[ -s "$STAGE/completions/$f" ]] || { echo "completions/$f is empty" >&2; exit 1; }
done
cp man/fil.1 "$STAGE/man/fil.1"

# The app embeds the CLI signed above (build-app.sh does not re-sign a CLI given with --cli), so
# Contents/Helpers/fil is byte-identical to the tarball's.
"$ROOT/scripts/build-app.sh" --cli "$STAGE/fil" --identity "$IDENTITY" --out "$DIST"
cmp -s "$STAGE/fil" "$DIST/Fil.app/Contents/Helpers/fil" \
  || { echo "the app's fil differs from the tarball's" >&2; exit 1; }

# One notarization for the app; its ticket covers every signed code inside, Helpers/fil included, so the
# tarball's fil (same code signature) is covered too. notarytool takes a zip.
ditto -c -k --keepParent "$DIST/Fil.app" "$DIST/Fil-notarize.zip"
# A rejected submission stops here with Apple's reasons, not later at stapling. notarytool's exit status
# alone is not trusted; the status in its JSON answer decides.
RESULT=$(xcrun notarytool submit "$DIST/Fil-notarize.zip" "${NOTARY_AUTH[@]}" --wait --output-format json) || true
rm -f -- "$DIST/Fil-notarize.zip"
STATUS=$(print -r -- "$RESULT" | plutil -extract status raw -o - - 2>/dev/null) || STATUS=unknown
if [[ "$STATUS" != Accepted ]]; then
  print -r -- "$RESULT" >&2
  echo "notarization status: $STATUS" >&2
  ID=$(print -r -- "$RESULT" | plutil -extract id raw -o - - 2>/dev/null) || ID=
  [[ -z "$ID" ]] || xcrun notarytool log "$ID" "${NOTARY_AUTH[@]}" >&2 || true
  exit 1
fi

# Staple the app, then check what Gatekeeper will check.
xcrun stapler staple "$DIST/Fil.app"
xcrun stapler validate "$DIST/Fil.app"
spctl --assess --type execute --verbose=2 "$DIST/Fil.app"

# A bare Mach-O cannot be stapled, Gatekeeper checks the ticket online. "Accepted" comes minutes before
# that lookup finds the ticket; a release published earlier is killed on first run. Wait until it is visible.
for i in {1..40}; do
  codesign -v --check-notarization -R=notarized "$STAGE/fil" 2>/dev/null && break
  (( i == 40 )) && { echo "notarization ticket not visible after 20 minutes" >&2; exit 1; }
  sleep 30
done

# Archives. The app zip is made after stapling, so the ticket is inside it.
tar -C "$STAGE" -czf "$DIST/$NAME.tar.gz" fil completions man
ditto -c -k --keepParent "$DIST/Fil.app" "$DIST/$APPZIP.zip"

# Relative names, one file each, so `cd dist && shasum -c` works.
(cd "$DIST" && shasum -a 256 "$NAME.tar.gz") | tee "$DIST/$NAME.tar.gz.sha256"
(cd "$DIST" && shasum -a 256 "$APPZIP.zip") | tee "$DIST/$APPZIP.zip.sha256"
(cd "$DIST" && shasum -a 256 -c "$NAME.tar.gz.sha256" "$APPZIP.zip.sha256")
