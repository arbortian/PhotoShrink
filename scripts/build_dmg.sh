#!/bin/zsh
set -euo pipefail

APP_NAME="PhotoShrink"
APP_VERSION="${APP_VERSION:-1.0.0}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
DMG_NAME="${APP_NAME}-${APP_VERSION}-Universal.dmg"
FINAL_DMG="$ROOT_DIR/dist/${DMG_NAME}"
BG_IMAGE="$ROOT_DIR/Resources/dmg-background.tiff"
VOL_NAME="${APP_NAME} ${APP_VERSION}"

# 若还未编译 App 或指定 REBUILD_APP=1，先编译通用架构 App
if [[ ! -d "$APP_BUNDLE" || "${REBUILD_APP:-0}" == "1" ]]; then
  "$ROOT_DIR/scripts/build_app.sh"
fi

if [[ ! -f "$BG_IMAGE" ]]; then
  echo "❌ 未找到 DMG 背景图：$BG_IMAGE"
  exit 1
fi

STAGING_DIR="$(mktemp -d /tmp/PhotoShrinkDMG.XXXXXX)"
RW_DMG="/tmp/${APP_NAME}-rw-$$.dmg"
MOUNT_DIR="/Volumes/${VOL_NAME}"

cleanup() {
  if [[ -d "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$STAGING_DIR" "$RW_DMG"
}
trap cleanup EXIT

echo "==> 1. 准备 DMG 临时目录..."
cp -R "$APP_BUNDLE" "$STAGING_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGING_DIR/Applications"
mkdir -p "$STAGING_DIR/.background"
cp "$BG_IMAGE" "$STAGING_DIR/.background/background.tiff"

ICON_SRC="$ROOT_DIR/Resources/AppIcon.icns"
if [[ ! -f "$ICON_SRC" && -f "$ROOT_DIR/AppIcon.icns" ]]; then
  ICON_SRC="$ROOT_DIR/AppIcon.icns"
fi
if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "$STAGING_DIR/.VolumeIcon.icns"
fi

# 计算足够容纳 App 与资源的镜像大小（约 App 大小 + 40 MB 余量）
APP_SIZE_MB=$(du -sm "$STAGING_DIR" | awk '{print $1}')
DMG_SIZE_MB=$((APP_SIZE_MB + 40))

echo "==> 2. 创建可读写临时 DMG（${DMG_SIZE_MB} MB）..."
hdiutil create \
  -srcfolder "$STAGING_DIR" \
  -volname "$VOL_NAME" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -format UDRW \
  -size "${DMG_SIZE_MB}m" \
  "$RW_DMG" >/dev/null

echo "==> 3. 挂载并应用 Finder 拖拽窗口排版..."
# 若已有同名挂载卷先卸载
if [[ -d "$MOUNT_DIR" ]]; then
  hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
fi

DEVICE=$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" | awk '/Apple_HFS/ {print $1; exit}')
sleep 2

# 启用自定义卷图标（如存在 SetFile）
if [[ -f "$MOUNT_DIR/.VolumeIcon.icns" ]] && command -v SetFile >/dev/null 2>&1; then
  SetFile -c icnC "$MOUNT_DIR/.VolumeIcon.icns" 2>/dev/null || true
  SetFile -a C "$MOUNT_DIR" 2>/dev/null || true
fi

# 使用 AppleScript 精确设置 Finder 窗口尺寸、背景图与图标坐标
osascript <<EOF
tell application "Finder"
  tell disk "${VOL_NAME}"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 140, 860, 540}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 108
    set text size of viewOptions to 13
    set background picture of viewOptions to file ".background:background.tiff"
    set position of item "${APP_NAME}.app" of container window to {175, 198}
    set position of item "Applications" of container window to {485, 198}
    close
    open
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF

sync
sleep 1
hdiutil detach "$DEVICE" >/dev/null

echo "==> 4. 压缩生成只读发布版 DMG..."
rm -f "$FINAL_DMG"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$FINAL_DMG" >/dev/null

echo "==> 5. 对 DMG 进行 Developer ID 签名..."
SIGN_HASH="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application/ {print $2; exit}')}"
if [[ -n "$SIGN_HASH" ]]; then
  codesign --force --timestamp --sign "$SIGN_HASH" "$FINAL_DMG"
  codesign --verify --verbose=2 "$FINAL_DMG"
else
  echo "⚠️  未找到 Developer ID Application 证书，已跳过 DMG 签名"
fi

echo ""
echo "✅ 发布版 DMG 制作完成：$FINAL_DMG"
echo "   文件大小：$(du -h "$FINAL_DMG" | awk '{print $1}')"
echo "   双击预览：open \"$FINAL_DMG\""
echo "   提交公证：./scripts/notarize.sh \"$FINAL_DMG\""
