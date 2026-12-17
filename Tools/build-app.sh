#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
mkdir -p "$DIST"
STAGE="$(mktemp -d "$DIST/.motif-build.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
DERIVED="$STAGE/DerivedData"
APP="$STAGE/MotifCode.app"
BRIDGE_SRC="$ROOT/Tools/source-bridge"
npm ci --omit=dev --ignore-scripts --prefer-offline --no-audit --no-fund --prefix "$BRIDGE_SRC/runtime"

# 1. Generate MotifCode.icns from Resources/planet.svg if missing
if [ ! -f "$ROOT/Resources/MotifCode.icns" ]; then
  TMP_ICON_MAKER="$STAGE/motif-icon-maker"
  /usr/bin/clang -fobjc-arc -Os -framework AppKit "$ROOT/Tools/make-icon.m" -o "$TMP_ICON_MAKER"
  "$TMP_ICON_MAKER" "$ROOT/Resources/planet.svg" "$ROOT/Resources/MotifCode.icns"
  rm -f "$TMP_ICON_MAKER"
fi

# 2. Ensure MotifCode.xcodeproj is up to date
python3 "$ROOT/Tools/generate-xcodeproj.py"

# 3. Build Release MotifCode.app via xcodebuild
xcodebuild \
  -project "$ROOT/MotifCode.xcodeproj" \
  -scheme MotifCode \
  -configuration Release \
  -derivedDataPath "$DERIVED" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES \
  build >/tmp/motif-xcode-release.log

cp -R "$DERIVED/Build/Products/Release/MotifCode.app" "$APP"

# 4. Bundle built-in LGPL-2.1+ FFmpeg & FFprobe 9.1 + notices
if [ -x "$ROOT/dist/ffmpeg/bin/ffmpeg" ] && [ -x "$ROOT/dist/ffmpeg/bin/ffprobe" ]; then
  mkdir -p "$APP/Contents/Resources/ffmpeg/bin" "$APP/Contents/Resources/licenses/FFmpeg"
  cp "$ROOT/dist/ffmpeg/bin/ffmpeg" "$APP/Contents/Resources/ffmpeg/bin/ffmpeg"
  cp "$ROOT/dist/ffmpeg/bin/ffprobe" "$APP/Contents/Resources/ffmpeg/bin/ffprobe"
  for doc in COPYING.LGPLv2.1 BUILD_INFO.json THIRD_PARTY_NOTICES.md; do
    if [ -f "$ROOT/third_party/ffmpeg/$doc" ]; then
      cp "$ROOT/third_party/ffmpeg/$doc" "$APP/Contents/Resources/licenses/FFmpeg/$doc"
    fi
  done
fi

# 5. Ad-hoc sign inner binaries then outer .app
SIGN_ID="${MOTIF_CODESIGN_IDENTITY:--}"
for bin in "$APP/Contents/Resources/ffmpeg/bin/ffmpeg" "$APP/Contents/Resources/ffmpeg/bin/ffprobe"; do
  if [ -f "$bin" ]; then
    /usr/bin/codesign --force --sign "$SIGN_ID" --timestamp=none "$bin"
  fi
done
/usr/bin/codesign --force --deep --sign "$SIGN_ID" --timestamp=none "$APP"

/usr/bin/codesign --verify --deep --strict "$APP"
cmp "$BRIDGE_SRC/bridge.cjs" "$APP/Contents/Resources/source-bridge/bridge.cjs"
cmp "$ROOT/Tools/motif-mcp-stdio.mjs" "$APP/Contents/Resources/mcp/motif-mcp-stdio.mjs"

# 6. Only publish the verified bundle. RENAME_SWAP leaves the previous app in the staging directory.
rm -rf "$DERIVED"
trap - EXIT
python3 - "$APP" "$DIST/MotifCode.app" <<'PY'
import ctypes
import os
import sys
from pathlib import Path

candidate, destination = map(Path, sys.argv[1:])
if destination.is_symlink():
    raise SystemExit(f"Refusing to replace a symlink at {destination}")
if destination.exists():
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    RENAME_SWAP = 0x00000002
    if rename(os.fsencode(candidate), os.fsencode(destination), RENAME_SWAP) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), destination)
    print(f"Previous app preserved at {candidate}")
else:
    candidate.rename(destination)
    candidate.parent.rmdir()
PY
APP="$DIST/MotifCode.app"
echo "Built native Swift app: $APP"
shasum -a 256 "$BRIDGE_SRC/bridge.cjs" "$APP/Contents/Resources/source-bridge/bridge.cjs"
du -sh "$APP"
