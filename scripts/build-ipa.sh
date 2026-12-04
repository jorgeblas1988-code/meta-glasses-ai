#!/usr/bin/env bash
# Builds an UNSIGNED .ipa on a Mac (rented cloud Mac, or CI). Sideloadly on Windows signs it later with a free Apple ID.
#   ./scripts/build-ipa.sh            -> GlassesAIFree (Bluetooth Classic stream, free-Apple-ID friendly)  [default]
#   ./scripts/build-ipa.sh GlassesAI  -> Wi-Fi flavor (needs a paid team; sign it in Xcode instead of this script)
set -euo pipefail
cd "$(dirname "$0")/.."
SCHEME="${1:-GlassesAIFree}"

echo "== Xcode =="; xcodebuild -version
major=$(xcodebuild -version | awk '/Xcode/{print $2}' | cut -d. -f1)
if [ "${major:-0}" -lt 26 ]; then
  echo "!! Meta's DAT 1.1 needs Xcode 26.4+ (which needs macOS Tahoe 26.2+). Found: $(xcodebuild -version | head -1)"; exit 1
fi

if ! command -v xcodegen >/dev/null; then
  if command -v brew >/dev/null; then brew install xcodegen
  else
    echo "== installing XcodeGen from GitHub release =="
    tmp=$(mktemp -d); curl -sL -o "$tmp/xg.zip" https://github.com/yonaskolb/XcodeGen/releases/latest/download/xcodegen.zip
    unzip -q "$tmp/xg.zip" -d "$tmp"; export PATH="$tmp/xcodegen/bin:$PATH"
  fi
fi

echo "== logic unit tests (wake word, JSON) =="; swift test || { echo "!! unit tests failed"; exit 1; }

xcodegen generate
xcodebuild -resolvePackageDependencies -project GlassesAI.xcodeproj -scheme "$SCHEME"

echo "== building $SCHEME (unsigned, Release, device) =="
rm -rf build Payload "$SCHEME-unsigned.ipa"
xcodebuild -project GlassesAI.xcodeproj -scheme "$SCHEME" -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

APP="build/Build/Products/Release-iphoneos/$SCHEME.app"
[ -d "$APP" ] || { echo "!! $APP not found"; exit 1; }

echo "== verifying app icon in $APP =="
if [ ! -f "$APP/Assets.car" ]; then
  echo "!! Assets.car missing from the app bundle"; exit 1
fi
if ! ls "$APP"/AppIcon*.png >/dev/null 2>&1; then
  echo "!! no AppIcon PNGs in the app bundle (expected AppIcon60x60@2x.png etc.)"
  ls -la "$APP" | head -80
  exit 1
fi
ls -la "$APP"/AppIcon*.png "$APP/Assets.car"
ICON_INFO=$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon json -o - "$APP/Info.plist" 2>/dev/null || true)
if [ -z "$ICON_INFO" ] || [ "$ICON_INFO" = "null" ]; then
  echo "!! Info.plist is missing CFBundleIcons/CFBundlePrimaryIcon"
  plutil -p "$APP/Info.plist" | grep -E "CFBundleIcon|Icon" || true
  exit 1
fi
echo "CFBundlePrimaryIcon: $ICON_INFO"

mkdir -p Payload && cp -R "$APP" Payload/
zip -qry "$SCHEME-unsigned.ipa" Payload
rm -rf Payload
echo "== done: $(pwd)/$SCHEME-unsigned.ipa  ($(du -h "$SCHEME-unsigned.ipa" | cut -f1)) =="
echo "Download it to the Windows PC, then open it in Sideloadly (see README step 5)."
