#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/照片缩小.app"
MACOS="$APP/Contents/MacOS"
RES="$APP/Contents/Resources"
VERSION="1.0.0"

PACKAGE=false
UNIVERSAL=false
for arg in "$@"; do
  case "$arg" in
    --package) PACKAGE=true; UNIVERSAL=true ;;
    --universal) UNIVERSAL=true ;;
  esac
done

rm -rf "$APP"
mkdir -p "$MACOS" "$RES"

cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
echo -n "APPL????" > "$APP/Contents/PkgInfo"

if [[ -f "$ROOT/AppIcon.icns" ]]; then
  cp "$ROOT/AppIcon.icns" "$RES/AppIcon.icns"
fi

SDK="$(xcrun --sdk macosx --show-sdk-path)"
FRAMEWORKS=(
  -framework SwiftUI
  -framework AppKit
  -framework UniformTypeIdentifiers
  -framework ImageIO
  -framework CoreGraphics
  -framework CoreImage
  -framework Vision
)

compile_arch() {
  local arch="$1"
  local out="$2"
  swiftc -O -parse-as-library \
    -target "${arch}-apple-macosx13.0" \
    -sdk "$SDK" \
    "${FRAMEWORKS[@]}" \
    "$ROOT/PhotoShrink.swift" \
    -o "$out"
}

if [[ "$UNIVERSAL" == true ]]; then
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  compile_arch arm64 "$TMP_DIR/app_arm64"
  compile_arch x86_64 "$TMP_DIR/app_x86_64"
  lipo -create -output "$MACOS/照片缩小" "$TMP_DIR/app_arm64" "$TMP_DIR/app_x86_64"
else
  ARCH="$(uname -m)"
  compile_arch "$ARCH" "$MACOS/照片缩小"
fi

chmod +x "$MACOS/照片缩小"
codesign --force --deep -s - "$APP"
echo "已生成：$APP"

if [[ "$PACKAGE" == true ]]; then
  DIST="$ROOT/dist"
  mkdir -p "$DIST"
  ZIP="$DIST/PhotoShrink-macOS-universal-v${VERSION}.zip"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  echo "已打包：$ZIP"
fi
