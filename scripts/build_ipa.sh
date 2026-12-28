#!/usr/bin/env bash
# 在 macOS 上（本机 Mac / GitHub Actions / 云 Mac）生成无签名 IPA
# 用法: ./scripts/build_ipa.sh
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="ResidentialSwitcher"
BUILD_DIR="build"
OUT_IPA="$BUILD_DIR/${APP_NAME}-unsigned.ipa"

echo "==> 1/4 生成 Xcode 工程"
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate
else
  echo "缺少 xcodegen，先执行: brew install xcodegen"
  exit 1
fi

echo "==> 2/4 编译（无签名）"
xcodebuild \
  -project "${APP_NAME}.xcodeproj" \
  -scheme "${APP_NAME}" \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP_PATH="$BUILD_DIR/DerivedData/Build/Products/Release-iphoneos/${APP_NAME}.app"
if [ ! -d "$APP_PATH" ]; then
  echo "找不到产物: $APP_PATH"
  exit 1
fi

echo "==> 3/4 打包 Payload"
rm -rf "$BUILD_DIR/ipa"
mkdir -p "$BUILD_DIR/ipa/Payload"
cp -R "$APP_PATH" "$BUILD_DIR/ipa/Payload/"
rm -f "$OUT_IPA"
(
  cd "$BUILD_DIR/ipa"
  zip -qry "../$(basename "$OUT_IPA")" Payload
)

echo "==> 4/4 完成"
ls -lh "$OUT_IPA"
echo "把这个 ipa 传到手机上，用全能签 / Sideloadly 导入并签名安装。"
