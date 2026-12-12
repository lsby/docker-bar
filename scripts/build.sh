#!/usr/bin/env bash
set -e

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="DockerBar"
VERSION="1.1.0"
ARCH="universal"
OUTPUT_DIR="${PROJECT_ROOT}/dist"
APP_BUNDLE="${OUTPUT_DIR}/${APP_NAME}.app"

echo "🔨 开始构建 ${APP_NAME} v${VERSION} (${ARCH})..."

mkdir -p "${OUTPUT_DIR}"
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

# 编译 Swift 源码：分别编 Apple 芯片和 Intel 两份，再合成通用二进制
# 最低系统定在 macOS 13，否则会默认跟随编译机的系统版本，老电脑打不开
MIN_MACOS="13.0"
BUILD_TMP="$(mktemp -d)"
for TARGET_ARCH in arm64 x86_64; do
    swiftc -O -target "${TARGET_ARCH}-apple-macos${MIN_MACOS}" \
        -o "${BUILD_TMP}/${APP_NAME}-${TARGET_ARCH}" "${PROJECT_ROOT}/src/main.swift"
done
lipo -create -output "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" \
    "${BUILD_TMP}/${APP_NAME}-arm64" "${BUILD_TMP}/${APP_NAME}-x86_64"
rm -rf "${BUILD_TMP}"

# 生成 Info.plist
cat << PLIST > "${APP_BUNDLE}/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>com.lsby.DockerBar</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "📦 打包发布产物..."
ZIP_NAME="${APP_NAME}-v${VERSION}-macOS-${ARCH}.zip"
cd "${OUTPUT_DIR}"
rm -f "${ZIP_NAME}"
zip -r -q -y "${ZIP_NAME}" "${APP_NAME}.app"

echo "✅ 构建完成！"
echo "产物路径: ${OUTPUT_DIR}/${ZIP_NAME}"
echo "应用路径: ${APP_BUNDLE}"
