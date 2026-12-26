#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="BlueRayPlayer"
APP_VERSION="${APP_VERSION:-0.0.1}"
ARCH="$(uname -m)"
DIST_DIR="${ROOT_DIR}/dist"
DMG_PATH="${DIST_DIR}/${APP_NAME}-${APP_VERSION}-macOS-${ARCH}.dmg"
STAGE_DIR="$(mktemp -d)"

cleanup() {
    rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

echo "==> Building ${APP_NAME} v${APP_VERSION} (${ARCH})..."
APP_VERSION="${APP_VERSION}" "${ROOT_DIR}/scripts/build_app.sh"

echo "==> Staging DMG contents..."
mkdir -p "${DIST_DIR}"
cp -R "${ROOT_DIR}/${APP_NAME}.app" "${STAGE_DIR}/${APP_NAME}.app"
ln -s /Applications "${STAGE_DIR}/Applications"

echo "==> Creating ${DMG_PATH}..."
rm -f "${DMG_PATH}"
hdiutil create \
    -volname "BlueRay Player ${APP_VERSION}" \
    -srcfolder "${STAGE_DIR}" \
    -ov \
    -format UDZO \
    "${DMG_PATH}"

echo "==> SHA-256:"
shasum -a 256 "${DMG_PATH}"
ls -lh "${DMG_PATH}"
