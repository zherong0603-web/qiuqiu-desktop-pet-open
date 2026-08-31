#!/bin/zsh
set -euo pipefail
umask 077

SCRIPT_DIR=${0:A:h}
DIST="$SCRIPT_DIR/dist"
PACKAGE_NAME="球球桌面宠物-2.0-Air迁移包"
PACKAGE="$DIST/$PACKAGE_NAME"
# Keep the extracted folder name friendly for Finder, but use a stable ASCII
# filename for browser/WeChat downloads.
ZIP_NAME="qiuqiu-desktop-pet-2.0.0-build203-beginner-macOS.zip"
ZIP="$DIST/$ZIP_NAME"
QA_SOURCE="$SCRIPT_DIR/../artifacts/qiuqiu-qq-pet-v2-run"

# The full visual-QA archive is intentionally kept out of the public source
# release because it contains generation paths and personal references. When
# it is present (for a maintainer checkout), validate it; otherwise the
# reproducible in-app atlas/self-tests below remain the release gate.
if [[ -d "$QA_SOURCE" ]]; then
  QA_REPORTS=(
    "$QA_SOURCE/final/validation-extended.json"
    "$QA_SOURCE/qa/chroma-despill-extended.json"
    "$QA_SOURCE/qa/direction-blind-validation.json"
    "$QA_SOURCE/qa/direction-semantics.json"
    "$QA_SOURCE/qa/final-visual-qa.json"
  )
  for report in "${QA_REPORTS[@]}"; do
    [[ -f "$report" ]] || { print -u2 "缺少发布 QA：$report"; exit 1; }
    [[ "$(/usr/bin/plutil -extract ok raw "$report")" == "true" ]] || {
      print -u2 "发布 QA 未通过：$report"
      exit 1
    }
  done
  [[ "$(/usr/bin/shasum -a 256 "$QA_SOURCE/final/spritesheet-extended.webp" | /usr/bin/awk '{print $1}')" == \
     "$(/usr/bin/shasum -a 256 "$SCRIPT_DIR/Resources/qiuqiu-v2.webp" | /usr/bin/awk '{print $1}')" ]] || {
    print -u2 "应用图集与已验收 QA 图集不一致"
    exit 1
  }
fi

"$SCRIPT_DIR/build-app.sh"
APP_BUILD=$(/usr/bin/plutil -extract CFBundleVersion raw "$SCRIPT_DIR/build/球球陪伴.app/Contents/Info.plist")
APP_VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$SCRIPT_DIR/build/球球陪伴.app/Contents/Info.plist")
SUMMARY_BUILD=$(/usr/bin/plutil -extract buildNumber raw "$SCRIPT_DIR/Packaging/release-summary.json")
SUMMARY_VERSION=$(/usr/bin/plutil -extract appVersion raw "$SCRIPT_DIR/Packaging/release-summary.json")
[[ "$APP_BUILD" == "$SUMMARY_BUILD" && "$APP_VERSION" == "$SUMMARY_VERSION" ]] || {
  print -u2 "应用版本（$APP_VERSION/$APP_BUILD）与 release summary（$SUMMARY_VERSION/$SUMMARY_BUILD）不一致"
  exit 1
}

# Build a tiny Universal 2 AppKit launcher for non-technical users. The
# launcher owns the install scripts as resources, runs them without opening a
# Terminal window, and presents native Chinese confirmation/result dialogs.
INSTALLER_BUILD="$SCRIPT_DIR/build/球球安装器.app"
INSTALLER_MACOS="$INSTALLER_BUILD/Contents/MacOS"
INSTALLER_RESOURCES="$INSTALLER_BUILD/Contents/Resources"
if [[ -d "$INSTALLER_BUILD" ]]; then /usr/bin/find "$INSTALLER_BUILD" -depth -delete; fi
/bin/mkdir -p "$INSTALLER_MACOS" "$INSTALLER_RESOURCES"
/bin/cp "$SCRIPT_DIR/Installer/Info.plist" "$INSTALLER_BUILD/Contents/Info.plist"
/bin/cp "$SCRIPT_DIR/Resources/qiuqiu-idle.png" "$INSTALLER_RESOURCES/AppIcon.png"
INSTALLER_ARCH="$SCRIPT_DIR/build/installer-architectures"
if [[ -d "$INSTALLER_ARCH" ]]; then /usr/bin/find "$INSTALLER_ARCH" -depth -delete; fi
/bin/mkdir -p "$INSTALLER_ARCH"
for A in arm64 x86_64; do
  xcrun swiftc \
    -swift-version 5 \
    -O \
    -target "$A-apple-macos13.0" \
    -framework AppKit \
    "$SCRIPT_DIR/Installer/QiuqiuInstaller.swift" \
    -o "$INSTALLER_ARCH/QiuqiuInstaller-$A"
done
/usr/bin/lipo -create \
  "$INSTALLER_ARCH/QiuqiuInstaller-arm64" \
  "$INSTALLER_ARCH/QiuqiuInstaller-x86_64" \
  -output "$INSTALLER_MACOS/QiuqiuInstaller"
/bin/chmod 755 "$INSTALLER_MACOS/QiuqiuInstaller"
/usr/bin/plutil -lint "$INSTALLER_BUILD/Contents/Info.plist" >/dev/null
[[ "$(/usr/bin/plutil -extract CFBundleVersion raw "$INSTALLER_BUILD/Contents/Info.plist")" == "$APP_BUILD" ]]
[[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$INSTALLER_BUILD/Contents/Info.plist")" == "$APP_VERSION" ]]

if [[ -d "$PACKAGE" ]]; then /usr/bin/find "$PACKAGE" -depth -delete; fi
[[ -f "$ZIP" ]] && /usr/bin/find "$ZIP" -delete

# Keep the extracted package root intentionally simple: a novice sees one
# app and one short text file. The migration payload, scripts, CLI, docs and
# QA evidence live inside the installer's Resources and are still checksummed.
/bin/mkdir -p "$PACKAGE"
/usr/bin/ditto "$INSTALLER_BUILD" "$PACKAGE/球球安装器.app"
INSTALLER_RESOURCES="$PACKAGE/球球安装器.app/Contents/Resources"
/bin/mkdir -p "$INSTALLER_RESOURCES/Payload" "$INSTALLER_RESOURCES/Tools" "$INSTALLER_RESOURCES/QA"
/usr/bin/ditto "$SCRIPT_DIR/build/球球陪伴.app" "$INSTALLER_RESOURCES/Payload/球球陪伴.app"
/bin/cp "$SCRIPT_DIR/Tools/qiuqiu-companionctl" "$INSTALLER_RESOURCES/Tools/qiuqiu-companionctl"
/bin/cp "$SCRIPT_DIR/install-local.sh" "$INSTALLER_RESOURCES/安装球球2.0.command"
/bin/cp "$SCRIPT_DIR/rollback-local.sh" "$INSTALLER_RESOURCES/回滚球球2.0.command"
/bin/cp "$SCRIPT_DIR/Air使用说明.md" "$INSTALLER_RESOURCES/使用说明.md"
/bin/cp "$SCRIPT_DIR/Packaging/release-summary.json" "$INSTALLER_RESOURCES/QA/release-summary.json"
/bin/cp "$SCRIPT_DIR/开始使用.txt" "$PACKAGE/开始使用.txt"
/bin/chmod 700 "$INSTALLER_RESOURCES/安装球球2.0.command" \
  "$INSTALLER_RESOURCES/回滚球球2.0.command" \
  "$INSTALLER_RESOURCES/Tools/qiuqiu-companionctl"

(
  cd "$PACKAGE"
  # The outer launcher's executable and its CodeResources are produced or
  # changed by codesign itself. Exclude only those two generated paths so the
  # remaining payload has a stable, checkable relative hash list.
  /usr/bin/find . -type f ! -name SHA256SUMS.txt \
    ! -path './球球安装器.app/Contents/MacOS/QiuqiuInstaller' \
    ! -path './球球安装器.app/Contents/_CodeSignature/CodeResources' \
    | LC_ALL=C /usr/bin/sort | while IFS= read -r file; do
    /usr/bin/shasum -a 256 "$file"
  done > "$INSTALLER_RESOURCES/QA/SHA256SUMS.txt"
)

# Sign the outer launcher after every user-visible resource (including the
# hash list) is in place. This is still an ad-hoc/private signature, but it
# gives Finder a structurally valid bundle; public distribution should replace
# it with Developer ID + notarization.
/usr/bin/codesign --force --sign - "$PACKAGE/球球安装器.app"
/usr/bin/codesign --verify --strict "$PACKAGE/球球安装器.app"
"$PACKAGE/球球安装器.app/Contents/MacOS/QiuqiuInstaller" --self-test

/usr/bin/ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent "$PACKAGE" "$ZIP"

/usr/bin/tar -tf "$ZIP" | LC_ALL=C /usr/bin/awk -v expected="$PACKAGE_NAME" '
  BEGIN { bad = 0 }
  {
    if ($0 ~ /^\// || $0 ~ /(^|\/)\.\.($|\/)/ || $0 ~ /(^|\/)\._/ || $0 ~ /(^|\/)__MACOSX($|\/)/) bad = 1
    split($0, parts, "/")
    if (parts[1] != expected) bad = 1
  }
  END { exit bad }
' || { print -u2 "ZIP 路径或 AppleDouble 元数据校验失败"; exit 1; }

VERIFY_DIR=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/qiuqiu-air-verify.XXXXXX")
cleanup_verify() {
  [[ -d "$VERIFY_DIR" ]] && /usr/bin/find "$VERIFY_DIR" -depth -delete 2>/dev/null || true
}
trap cleanup_verify EXIT
/usr/bin/ditto -x -k "$ZIP" "$VERIFY_DIR"
(
  cd "$VERIFY_DIR/$PACKAGE_NAME"
  /usr/bin/shasum -a 256 -c "球球安装器.app/Contents/Resources/QA/SHA256SUMS.txt" >/dev/null
)
cleanup_verify
trap - EXIT
print "$ZIP"
