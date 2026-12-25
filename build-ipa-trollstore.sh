#!/bin/bash
# 暗夜象牙主题移除后的 IPA 构建脚本（TrollStore 安装，无需签名）
# 用法：在 macOS 终端执行  bash build-ipa-trollstore.sh
set -e

ROOT="$(cd "$(dirname "$0")" && pwd)"
IOS="$ROOT/platforms/ios"
DD="${DD:-$ROOT/build-dd}"
OUT="${OUT:-$ROOT/dist}"
export TMPDIR="${TMPDIR:-/tmp}"
export SWIFTPM_DISABLE_SANDBOX="${SWIFTPM_DISABLE_SANDBOX:-1}"
# 每次构建使用全新模块缓存，避免上次写坏 clang module 文件导致 swift-frontend 崩溃。
CLANG_CACHE="$TMPDIR/ClangModuleCache.$(date +%s)"
mkdir -p "$CLANG_CACHE"

echo "==> 清理旧产物"
rm -rf "$DD" "$OUT"
mkdir -p "$OUT"

echo "==> 编译 Release / iphoneos（无签名）"
cd "$IOS"
xcodebuild -project MotoGPS.xcodeproj \
  -scheme MotoGPS \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  -IDEPackageSupportDisableManifestSandbox=YES \
  -IDEPackageSupportDisablePluginExecutionSandbox=YES \
  ENABLE_USER_SCRIPT_SANDBOXING=NO \
  CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" \
  build

# 工程产物名是 rounddisplay.app（target 名 MotoGPS，PRODUCT_NAME=rounddisplay），
# 自动探测，避免写死名字后换配置就找不到。
APP="$(ls -d "$DD/Build/Products/Release-iphoneos/"*.app 2>/dev/null | head -n 1)"
[ -n "$APP" ] && [ -d "$APP" ] || { echo "未找到 Release-iphoneos 下的 .app"; exit 1; }
BIN="$(basename "$APP" .app)"

echo "==> 校验：包内不应再有象牙主题资源"
if strings "$APP/$BIN" 2>/dev/null | grep -q "暗夜象牙"; then
  echo "警告：二进制中仍含「暗夜象牙」字符串"
else
  echo "OK：二进制无「暗夜象牙」字符串"
fi

echo "==> 打包 IPA"
rm -rf "$OUT/Payload"
mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
cd "$OUT"
zip -qry "MotoGPS-noivory.ipa" Payload
rm -rf Payload

echo "==> 完成"
ls -lh "$OUT/MotoGPS-noivory.ipa"
echo "用 TrollStore 直接安装：$OUT/MotoGPS-noivory.ipa"
