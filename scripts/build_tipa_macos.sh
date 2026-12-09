#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${ROOT_DIR}/build_ios"
APP_DIR="${BUILD_DIR}/Payload/AutoAgent.app"
DIST_DIR="${ROOT_DIR}/dist"

rm -rf "${BUILD_DIR}" "${DIST_DIR}"
mkdir -p "${APP_DIR}" "${DIST_DIR}"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
CXX_IOS="xcrun --sdk iphoneos clang++"
COMMON_FLAGS="-arch arm64 -isysroot ${SDK_PATH} -miphoneos-version-min=15.0 -std=c++20 -fobjc-arc -O3 -Wall -Wextra -Wno-deprecated-declarations -I${ROOT_DIR}/src"

echo "[1/4] Compiling background autonomous daemon (autoagentd)..."
${CXX_IOS} ${COMMON_FLAGS} \
    "${ROOT_DIR}/src/core/AgentProtocol.cpp" \
    "${ROOT_DIR}/src/ios/SpiDynamic.mm" \
    "${ROOT_DIR}/src/ios/ScreenCapture.mm" \
    "${ROOT_DIR}/src/ios/HidInjector.mm" \
    "${ROOT_DIR}/src/ios/AppLauncher.mm" \
    "${ROOT_DIR}/src/ios/AutoAgentDaemon.mm" \
    -framework Foundation \
    -framework UIKit \
    -framework QuartzCore \
    -framework CoreGraphics \
    -framework ImageIO \
    -framework IOSurface \
    -o "${APP_DIR}/autoagentd"

chmod 755 "${APP_DIR}/autoagentd"

echo "[2/4] Compiling TrollStore controller UI app (AutoAgent)..."
${CXX_IOS} ${COMMON_FLAGS} \
    "${ROOT_DIR}/src/ios/SpiDynamic.mm" \
    "${ROOT_DIR}/src/ios/AutoAgentApp.mm" \
    -framework Foundation \
    -framework UIKit \
    -framework QuartzCore \
    -framework CoreGraphics \
    -framework IOSurface \
    -o "${APP_DIR}/AutoAgent"

chmod 755 "${APP_DIR}/AutoAgent"

echo "[3/4] Copying Info.plist & signing binaries with TrollStore CoreTrust entitlements..."
cp "${ROOT_DIR}/ios_resources/Info.plist" "${APP_DIR}/Info.plist"

if command -v ldid >/dev/null 2>&1; then
    ldid -S"${ROOT_DIR}/ios_resources/entitlements.plist" "${APP_DIR}/autoagentd"
    ldid -S"${ROOT_DIR}/ios_resources/entitlements.plist" "${APP_DIR}/AutoAgent"
else
    codesign --force --sign - --entitlements "${ROOT_DIR}/ios_resources/entitlements.plist" "${APP_DIR}/autoagentd"
    codesign --force --sign - --entitlements "${ROOT_DIR}/ios_resources/entitlements.plist" "${APP_DIR}/AutoAgent"
fi

echo "[4/4] Packaging AutoAgent.tipa & AutoAgent.ipa..."
(
    cd "${BUILD_DIR}"
    zip -qry "${DIST_DIR}/AutoAgent.tipa" Payload
    cp "${DIST_DIR}/AutoAgent.tipa" "${DIST_DIR}/AutoAgent.ipa"
)

ls -lh "${DIST_DIR}"
