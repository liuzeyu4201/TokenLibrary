#!/bin/sh
# Build a self-contained, locally signed installer. Only the explicit install
# action may touch the current user's Applications directory.
set -eu
case "${1:-}" in
  package|install) action=$1 ;;
  *) echo "请使用 make mac-package 或 make mac-install" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/../.."
root=$PWD
arch=$(uname -m)
out="$root/.local/releases"
mkdir -p "$out"
work=$(mktemp -d "$out/.mac-package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
installer="$work/安装 TokenLibrary.app"
contents="$installer/Contents"
resources="$contents/Resources"
binary="$contents/MacOS/Installer"
mkdir -p "$contents/MacOS" "$resources"

# Xcode reads xcconfig files before running scheme pre-actions.
sh clients/scripts/apply-app-version.sh
set -- -quiet -project clients/TokenLibrary.xcodeproj -scheme TokenLibrary-macOS \
  -configuration Release -destination "platform=macOS,arch=$arch" \
  -derivedDataPath "$root/.local/mac-build"
if [ -n "${MAC_SOURCE_PACKAGES:-}" ]; then
  set -- "$@" -clonedSourcePackagesDirPath "$MAC_SOURCE_PACKAGES" -disableAutomaticPackageResolution
fi
xcodebuild "$@" CODE_SIGNING_ALLOWED=NO build
app="$work/TokenLibrary.app"
ditto "$root/.local/mac-build/Build/Products/Release/TokenLibrary.app" "$app"
codesign --force --deep --sign - "$app"
codesign --verify --deep --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
build=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
ditto -c -k --sequesterRsrc --keepParent "$app" "$resources/TokenLibrary.zip"
cp "$app/Contents/Resources/AppIcon.icns" "$resources/Installer.icns"
xcrun swiftc -O -parse-as-library -target "$arch-apple-macos14.0" \
  clients/MacInstaller/MacInstallation.swift clients/MacInstaller/InstallerMain.swift -o "$binary"
plist="$contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string app.tokenlibrary.installer "$plist"
plutil -insert CFBundleExecutable -string Installer "$plist"
plutil -insert CFBundleName -string "安装 TokenLibrary" "$plist"
plutil -insert CFBundleIconFile -string Installer.icns "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleShortVersionString -string "$version" "$plist"
plutil -insert CFBundleVersion -string "$build" "$plist"
plutil -insert LSMinimumSystemVersion -string 14.0 "$plist"
plutil -insert LSUIElement -bool true "$plist"
codesign --force --sign - "$installer"
archive="TokenLibrary-$version-$build-macOS-$arch-Installer-$(date +%Y%m%d-%H%M%S).zip"
ditto -c -k --sequesterRsrc --keepParent "$installer" "$work/$archive"
ditto -x -k "$work/$archive" "$work/verify"
verified="$work/verify/安装 TokenLibrary.app"
codesign --verify --deep --strict "$verified"
"$verified/Contents/MacOS/Installer" --verify
mv "$work/$archive" "$out/$archive"
echo "已生成 $out/$archive"
if [ "$action" = install ]; then
  "$verified/Contents/MacOS/Installer" --install
fi
