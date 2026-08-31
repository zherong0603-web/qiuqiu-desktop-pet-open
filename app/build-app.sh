#!/bin/zsh
set -euo pipefail
SCRIPT_DIR=${0:A:h}
BUILD_ROOT="$SCRIPT_DIR/build"
APP_DIR="$BUILD_ROOT/球球陪伴.app"
MACOS="$APP_DIR/Contents/MacOS"
RES="$APP_DIR/Contents/Resources"
ARCH="$BUILD_ROOT/architectures"

if [[ -d "$BUILD_ROOT" ]]; then
  /usr/bin/find "$BUILD_ROOT" -depth -delete
fi
mkdir -p "$MACOS" "$RES" "$ARCH"
SOURCES=("$SCRIPT_DIR"/Sources/*.swift)
[[ ${#SOURCES[@]} -gt 0 ]] || { print -u2 "没有找到 Swift 源码"; exit 1; }

ATLAS="$SCRIPT_DIR/Resources/qiuqiu-v2.webp"
ATLAS_MANIFEST="$SCRIPT_DIR/Resources/qiuqiu-v2.json"
ATLAS_SHA="53b279c2985dabec34138272b376a6d3a5d3ee553ec8c934c4e71eb8c220b893"
[[ -f "$ATLAS" ]] || { print -u2 "缺少已验收的 v2 动画图集"; exit 1; }
[[ -f "$ATLAS_MANIFEST" ]] || { print -u2 "缺少 v2 动画图集清单"; exit 1; }
[[ "$(/usr/bin/shasum -a 256 "$ATLAS" | /usr/bin/awk '{print $1}')" == "$ATLAS_SHA" ]] || {
  print -u2 "v2 动画图集校验失败"
  exit 1
}
[[ "$(/usr/bin/plutil -extract spriteVersionNumber raw "$ATLAS_MANIFEST")" == "2" ]]
[[ "$(/usr/bin/plutil -extract spritesheetPath raw "$ATLAS_MANIFEST")" == "qiuqiu-v2.webp" ]]

for A in arm64 x86_64; do
  xcrun swiftc \
    -swift-version 5 \
    -O \
    -target "$A-apple-macos13.0" \
    -framework AppKit \
    -framework CoreGraphics \
    -framework ImageIO \
    -framework QuartzCore \
    -framework ServiceManagement \
    "${SOURCES[@]}" \
    -o "$ARCH/QiuqiuCompanion-$A"
done
/usr/bin/lipo -create "$ARCH/QiuqiuCompanion-arm64" "$ARCH/QiuqiuCompanion-x86_64" -output "$MACOS/QiuqiuCompanion"
/bin/cp "$SCRIPT_DIR/Packaging/Info.plist" "$APP_DIR/Contents/Info.plist"
/bin/cp "$SCRIPT_DIR/Resources/qiuqiu-idle.png" "$RES/qiuqiu-idle.png"
/bin/cp "$ATLAS" "$RES/qiuqiu-v2.webp"
/bin/cp "$ATLAS_MANIFEST" "$RES/qiuqiu-v2.json"
/usr/bin/plutil -lint "$APP_DIR/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$APP_DIR"
/usr/bin/codesign --verify --strict --verbose=1 "$APP_DIR"
[[ "$(/usr/bin/lipo -archs "$MACOS/QiuqiuCompanion")" == *arm64* && "$(/usr/bin/lipo -archs "$MACOS/QiuqiuCompanion")" == *x86_64* ]]
"$MACOS/QiuqiuCompanion" --self-test --atlas "$RES/qiuqiu-v2.webp"
print "$APP_DIR"
