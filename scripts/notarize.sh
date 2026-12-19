#!/bin/zsh
set -euo pipefail

# 用法：
# 1. 首次先保存一次 Apple 公证凭证（只需配置一次，存在本机钥匙串中）：
#    xcrun notarytool store-credentials "MacDiskGuard-Notary" \
#      --apple-id "你的AppleID邮箱" \
#      --team-id "NE6YJ9DJU5" \
#      --password "你的App专用密码（在 appleid.apple.com 生成）"
#
# 2. 运行公证并自动装订票据：
#    ./scripts/notarize.sh dist/PhotoShrink-1.0.0-Universal.dmg

DMG_PATH="${1:-}"
PROFILE_NAME="${NOTARY_PROFILE:-MacDiskGuard-Notary}"

if [[ -z "$DMG_PATH" || ! -f "$DMG_PATH" ]]; then
  echo "用法：$0 <DMG文件路径>"
  echo "示例：$0 dist/PhotoShrink-1.0.0-Universal.dmg"
  exit 1
fi

echo "==> 1. 上传至 Apple 公证服务（Profile: $PROFILE_NAME）..."
xcrun notarytool submit "$DMG_PATH" \
  --keychain-profile "$PROFILE_NAME" \
  --wait

echo "==> 2. 装订苹果公证票据到 DMG..."
xcrun stapler staple "$DMG_PATH"

echo "==> 3. 最终校验 Gatekeeper 放行状态..."
spctl --assess --type open --context context:primary-signature -v "$DMG_PATH"

echo ""
echo "✅ 公证与装订完成！现在可以直接上传到 GitHub Releases 供所有人免弹窗下载安装了。"
