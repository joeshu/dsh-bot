#!/usr/bin/env bash
# Archive and verify the native iOS app for re-signing with a sideloading tool.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${DSBOT_OUT_DIR:-$ROOT/dist}"
REPO="${DSBOT_REPOSITORY:-joeshu/dsh-bot}"
COMMIT="${DSBOT_COMMIT:-$(git -C "$ROOT" rev-parse HEAD)}"
ISH_OUT="${DSBOT_ISH_OUT_DIR:-$ROOT/dist/ish-arm64-ios}"
ISH_ROOTFS="${DSBOT_ISH_ROOTFS_DIR:-$ISH_OUT/rootfs}"
ISH_INCLUDE="${DSBOT_ISH_INCLUDE_DIR:-$ISH_OUT/include}"
ISH_INTERNAL_INCLUDE="${DSBOT_ISH_INTERNAL_INCLUDE_DIR:-$ISH_OUT/include/ish}"
ISH_LIBRARY="${DSBOT_ISH_LIBRARY_DIR:-$ISH_OUT/libraries/device}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

if [[ "$(node --version)" != "v24.22.3" || "$(npm --version)" != "11.9.0" ]]; then
  echo "Build requires Node v24.22.3 with npm 11.9.0" >&2
  exit 1
fi
if [[ -z "${DSBOT_ISH_ROOTFS_DIR:-}" && \
      ( ! -f "$ISH_ROOTFS/alpine-rootfs.zip" || ! -f "$ISH_LIBRARY/libish.a" || ! -f "$ISH_OUT/runtime-manifest.json" ) ]]; then
  DSBOT_ISH_OUT_DIR="$ISH_OUT" bash "$ROOT/scripts/build-ish-arm64-ios.sh"
fi
if [[ -z "${DSBOT_ISH_ROOTFS_DIR:-}" ]]; then
  python3 "$ROOT/scripts/verify-ish-arm64-artifact.py" "$ISH_OUT"
fi
npm --prefix "$ROOT/kernel/runtime" ci --ignore-scripts --omit=optional --no-audit --no-fund
python3 "$ROOT/scripts/prepare-dsh-runtime.py"
python3 "$ROOT/scripts/prepare-python-runtime.py"
python3 "$ROOT/scripts/prepare-node-mobile-ios.py"
python3 "$ROOT/scripts/prepare-quickjs.py"
PYTHON_NATIVE_ENABLED="${DSBOT_PYTHON_NATIVE_ENABLED:-1}"
PYTHON_BUILD_ARGS=()
if [[ "$PYTHON_NATIVE_ENABLED" == "1" ]]; then
  python3 "$ROOT/scripts/prepare-python-xcframework.py"
  PYTHON_BUILD_ARGS=(
    DSBOT_PYTHON_NATIVE_ENABLED=1
    DSBOT_PYTHON_SWIFT_CONDITIONS=DSBOT_PYTHON_NATIVE_ENABLED
    DSBOT_PYTHON_FRAMEWORK_DIR='$(SRCROOT)/Vendor/Python.xcframework/ios-arm64'
    DSBOT_PYTHON_INCLUDE_DIR='$(SRCROOT)/Vendor/Python.xcframework/ios-arm64/Python.framework/Headers'
    "DSBOT_PYTHON_LINK_FLAGS=-framework Python -lbz2"
  )
fi
for required in \
  "$ISH_ROOTFS/alpine-rootfs.zip" \
  "$ISH_ROOTFS/rootfs-manifest.json" \
  "$ISH_ROOTFS/THIRD-PARTY-NOTICES.txt" \
  "$(dirname "$ISH_ROOTFS")/licenses/LICENSE.md" \
  "$(dirname "$ISH_ROOTFS")/licenses/LICENSE.IOS" \
  "$ISH_INCLUDE/ish/ish.h" \
  "$ISH_LIBRARY/libish.a" \
  "$ISH_LIBRARY/libish_emu.a" \
  "$ISH_LIBRARY/libfakefs.a" \
  "$ISH_LIBRARY/libish_aot.a"; do
  if [[ ! -f "$required" ]]; then
    echo "Missing required iSH ARM64 release input: $required" >&2
    echo "Build it first with scripts/build-ish-arm64-ios.sh." >&2
    exit 1
  fi
done
ISH_LINK_FLAGS="${DSBOT_ISH_LINK_FLAGS:--lish_emu -lish -lfakefs -force_load $ISH_LIBRARY/libish_aot.a}"
cd "$ROOT/ios"
xcodegen generate --spec project.yml
xcodebuild archive \
  -project DSBotStandalone.xcodeproj \
  -scheme DSBotStandalone \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$BUILD/DSBotStandalone.xcarchive" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  DSBOT_ISH_RUNTIME_ENABLED=1 \
  DSBOT_ISH_SWIFT_CONDITIONS=DSBOT_ISH_RUNTIME_ENABLED \
  DSBOT_ISH_INCLUDE_DIR="$ISH_INCLUDE" \
  DSBOT_ISH_INTERNAL_INCLUDE_DIR="$ISH_INTERNAL_INCLUDE" \
  DSBOT_ISH_LIBRARY_DIR="$ISH_LIBRARY" \
  DSBOT_ISH_LINK_FLAGS="$ISH_LINK_FLAGS" \
  DSBOT_ISH_ROOTFS_DIR="$ISH_ROOTFS" \
  "${PYTHON_BUILD_ARGS[@]}" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" CODE_SIGN_ENTITLEMENTS="" DEVELOPMENT_TEAM=""

shopt -s nullglob
apps=("$BUILD"/DSBotStandalone.xcarchive/Products/Applications/*.app)
if [[ ${#apps[@]} != 1 ]]; then
  echo "Expected exactly one .app in the archive" >&2
  exit 1
fi
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${apps[0]}/Info.plist")"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Invalid app version" >&2
  exit 1
fi
IPA="DS-Bot-iOS-Standalone-v${VERSION}-unsigned.ipa"

mkdir -p "$BUILD/Payload" "$BUILD/candidate"
cp -pR "${apps[0]}" "$BUILD/Payload/"
STAGED_APP="$BUILD/Payload/$(basename "${apps[0]}")"
# D1: Sign the 68 BeeWare Python lib-dynload .so extension modules so iOS dlopen
# never fails with "missing code signature" (main app & NodeMobile stay unsigned
# for sideloading tools; if DSBOT_RESIGN_PROFILE + DSBOT_RESIGN_IDENTITY are set,
# scripts/resign-ios-ipa.sh is also invoked below to re-sign the full IPA).
if [[ -d "$STAGED_APP/Frameworks/Python.framework/lib/python3.15/lib-dynload" ]]; then
  find "$STAGED_APP/Frameworks/Python.framework/lib/python3.15/lib-dynload" -type f -name '*.so'     -exec /usr/bin/codesign --force --sign - --timestamp=none {} +
  find "$STAGED_APP/Frameworks/Python.framework/lib/python3.15/lib-dynload" -type f -name '*.so'     -exec /usr/bin/codesign --verify --strict {} +
fi
(cd "$BUILD" && /usr/bin/zip -qry -9 "candidate/$IPA" Payload)
python3 "$ROOT/scripts/verify-unsigned-ipa.py" "$BUILD/candidate/$IPA" \
  --release-dir "$BUILD/candidate" --repo "$REPO" --commit "$COMMIT"
# Full re-sign is manual-only: no signing identity is configured in this repo
# (the unsigned IPA is the shipped artifact). To produce a signed IPA, invoke
# this script with DSBOT_RESIGN_PROFILE + DSBOT_RESIGN_IDENTITY set; CI never
# sets them, so this branch is intentionally dormant there.
if [[ -n "${DSBOT_RESIGN_PROFILE:-}" && -n "${DSBOT_RESIGN_IDENTITY:-}" ]]; then
  SIGNED_IPA="DS-Bot-iOS-Standalone-v${VERSION}-signed.ipa"
  bash "$ROOT/scripts/resign-ios-ipa.sh"     "$BUILD/candidate/$IPA" "$DSBOT_RESIGN_PROFILE" "$DSBOT_RESIGN_IDENTITY" "$BUILD/candidate/$SIGNED_IPA"
  mv "$BUILD/candidate/$SIGNED_IPA" "$OUT_DIR/$SIGNED_IPA"
fi
for name in "$IPA" ipa-report.json source.json SHA256SUMS.txt; do
  mv "$BUILD/candidate/$name" "$OUT_DIR/$name"
done
echo "Verified unsigned IPA at $OUT_DIR/$IPA"
