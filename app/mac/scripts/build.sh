#!/usr/bin/env bash
# Builds dist/Chronicle.app, a native window around `python -m chronicle serve`.
#
#   app/mac/scripts/build.sh                 dev build: runs the engine from this repo's .venv
#   app/mac/scripts/build.sh --release       self-contained build: bundles Python and the engine, then makes a DMG
#   app/mac/scripts/build.sh --sign -        force ad hoc signing
#   app/mac/scripts/build.sh --sign "Developer ID Application: Name (TEAMID)"
#   app/mac/scripts/build.sh --release --notarize PROFILE
#                                            notarize and staple with a `xcrun notarytool store-credentials` profile
#
# Sign with a real identity when you can: macOS ties Screen Recording and Accessibility grants to the signature,
# and an ad hoc signature changes on every build, so each rebuild would ask for permission again.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
MAC="$ROOT/app/mac"
APP="$ROOT/dist/Chronicle.app"
PYTHON_VERSION="${CHRONICLE_PYTHON:-3.13}"
IDENTITY=""
RELEASE=0
NOTARY_PROFILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sign) IDENTITY="$2"; shift ;;
    --release) RELEASE=1 ;;
    --notarize) NOTARY_PROFILE="$2"; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -oE '"(Developer ID Application|Apple Development): [^"]*"' | head -1 | tr -d '"' || true)"
  IDENTITY="${IDENTITY:--}"
fi
if [[ -n "$NOTARY_PROFILE" && ( $RELEASE == 0 || $IDENTITY != "Developer ID Application:"* ) ]]; then
  echo "--notarize needs --release and a Developer ID Application identity" >&2
  exit 2
fi

VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/pyproject.toml" | head -1)"
BUILD="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
ARCH="$(uname -m)"
echo "==> Chronicle $VERSION ($BUILD, $ARCH, $([[ $RELEASE == 1 ]] && echo release || echo dev))"

(cd "$MAC" && swift build -c release --disable-keychain)
BIN="$(cd "$MAC" && swift build -c release --disable-keychain --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Chronicle" "$APP/Contents/MacOS/Chronicle"
if [[ $RELEASE == 1 ]]; then
  ENGINE_ENV=""
else
  ENGINE_ENV="<key>CHRONICLE_REPO</key><string>$ROOT</string>"
fi
sed -e "s|__VERSION__|$VERSION|" -e "s|__BUILD__|$BUILD|" -e "s|<!--ENGINE_ENV-->|$ENGINE_ENV|" \
  "$MAC/Info.plist" > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
printf 'APPL????' > "$APP/Contents/PkgInfo"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/AppIcon.iconset"
for size in 16 32 128 256 512; do
  sips -z $size $size "$ROOT/docs/assets/icon.png" --out "$WORK/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$ROOT/docs/assets/icon.png" --out "$WORK/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

if [[ $RELEASE == 1 ]]; then
  # A python-build-standalone interpreter from uv is relocatable, so it can live inside the bundle.
  echo "==> bundling Python $PYTHON_VERSION and the engine"
  command -v uv >/dev/null || { echo "release builds need uv (https://docs.astral.sh/uv/)" >&2; exit 1; }
  uv python install "$PYTHON_VERSION" >/dev/null
  PY_SRC="$(uv python find --no-project --managed-python "$PYTHON_VERSION")"
  PY_HOME="$(cd "$(dirname "$PY_SRC")/.." && pwd -P)"
  ENGINE="$APP/Contents/Resources/engine"
  cp -R "$PY_HOME" "$ENGINE"
  rm -rf "$ENGINE/share" "$ENGINE/lib/python$PYTHON_VERSION/test" "$ENGINE/lib/python$PYTHON_VERSION/idlelib" \
    "$ENGINE/lib/python$PYTHON_VERSION/tkinter" "$ENGINE/lib/python$PYTHON_VERSION/turtledemo"
  rm -f "$ENGINE/lib/python$PYTHON_VERSION/EXTERNALLY-MANAGED"
  (cd "$WORK" && uv build --wheel --out-dir "$WORK/wheel" "$ROOT" >/dev/null 2>&1)
  WHEEL="$(ls "$WORK"/wheel/*.whl)"
  uv pip install --quiet --python "$ENGINE/bin/python3" --no-cache "$WHEEL[graph,llm]"
  find "$ENGINE" -name __pycache__ -type d -prune -exec rm -rf {} +
  # Precompile now: Python writing .pyc files into the bundle at runtime would break its signature.
  "$ENGINE/bin/python3" -m compileall -q -j 0 --invalidation-mode unchecked-hash "$ENGINE/lib" >/dev/null || true
  "$ENGINE/bin/python3" -c "import chronicle, fastapi, uvicorn, sklearn, openai; print('    engine', chronicle.__version__)"

  # The screen-text helper is compiled here so users never need the Command Line Tools.
  mkdir -p "$APP/Contents/Resources/bin"
  swiftc -O -o "$APP/Contents/Resources/bin/axdump" "$ROOT/chronicle/helpers/axdump.swift"
fi

echo "==> signing ($([[ $IDENTITY == "-" ]] && echo ad hoc || echo "$IDENTITY"))"
SIGN=(codesign --force --timestamp=none --sign "$IDENTITY")
[[ $IDENTITY != "-" ]] && SIGN=(codesign --force --timestamp --options runtime --sign "$IDENTITY")
sign() {
  local out
  out="$("${SIGN[@]}" "$@" 2>&1)" || { echo "$out" >&2; return 1; }
}
if [[ $RELEASE == 1 ]]; then
  # Sign nested code inside out: libraries first, then executables, then the bundle.
  while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q "Mach-O"; then sign "$file"; fi
  done < <(find "$APP/Contents/Resources" -type f \( -name "*.so" -o -name "*.dylib" \) -print0)
  while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q "Mach-O"; then sign --entitlements "$MAC/Chronicle.entitlements" "$file"; fi
  done < <(find "$APP/Contents/Resources/engine/bin" "$APP/Contents/Resources/bin" -type f -perm -u+x -print0)
fi
sign --entitlements "$MAC/Chronicle.entitlements" "$APP"
codesign --verify --deep --strict "$APP"
echo "    $APP"

if [[ $RELEASE == 1 ]]; then
  # A stable name lets the website link to releases/latest/download/ for every version.
  DMG="$ROOT/dist/Chronicle-macos-$ARCH.dmg"
  echo "==> packaging $(basename "$DMG")"
  STAGE="$WORK/dmg"
  mkdir "$STAGE"
  ditto "$APP" "$STAGE/Chronicle.app"
  ln -s /Applications "$STAGE/Applications"
  rm -f "$DMG"
  hdiutil create -quiet -volname "Chronicle" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
  [[ $IDENTITY != "-" ]] && codesign --force --timestamp --sign "$IDENTITY" "$DMG"
  if [[ -n "$NOTARY_PROFILE" ]]; then
    echo "==> notarizing"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
  fi
  shasum -a 256 "$DMG" | tee "$DMG.sha256"
fi
