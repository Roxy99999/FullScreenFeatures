#!/bin/bash
# 手工组装 rootless deb：Theos 只负责编译，这里精确控制每个文件的位置。
set -u

ROOT="$(pwd)"
STAGE="$ROOT/final_stage"
JB="$STAGE/var/jb"
DLIB_DIR="$JB/Library/MobileSubstrate/DynamicLibraries"
BUNDLE_DIR="$JB/Library/PreferenceBundles"
LOADER_DIR="$JB/Library/PreferenceLoader/Preferences"

rm -rf "$STAGE"
mkdir -p "$DLIB_DIR" "$BUNDLE_DIR" "$LOADER_DIR" "$STAGE/DEBIAN"

# 1) 主 tweak
DYLIB="$ROOT/.theos/obj/debug/FullScreenFeatures.dylib"
if [ ! -f "$DYLIB" ]; then echo "::error::missing dylib: $DYLIB"; exit 1; fi
RPATHS=$(otool -l "$DYLIB" 2>/dev/null | awk '/LC_RPATH/{f=1} f&&/path /{print $2; f=0}')
echo "dylib rpath: $RPATHS"
if ! echo "$RPATHS" | grep -q "/var/jb/usr/lib"; then
  echo "::error::dylib missing LC_RPATH /var/jb/usr/lib"
  exit 1
fi
echo "=== dylib 架构 ==="
lipo -info "$DYLIB" 2>&1 | while IFS= read -r line; do echo "::notice::[ARCH] $line"; done
if ! lipo -info "$DYLIB" 2>/dev/null | grep -q "arm64e"; then
  echo "::error::dylib missing arm64e slice — will NOT inject into A14 SpringBoard."
  exit 1
fi
cp "$DYLIB" "$DLIB_DIR/" || exit 1
cp "$ROOT/FullScreenFeatures.plist" "$DLIB_DIR/" || exit 1

# 2) 设置面板 bundle
BUNDLE="$ROOT/.theos/obj/debug/FullScreenFeaturesPrefs.bundle"
if [ ! -d "$BUNDLE" ]; then echo "::error::missing bundle: $BUNDLE"; exit 1; fi
BUNDLE_SRC_EXEC="$BUNDLE/FullScreenFeaturesPrefs"
if [ ! -f "$BUNDLE_SRC_EXEC" ]; then echo "::error::missing bundle executable: $BUNDLE_SRC_EXEC"; exit 1; fi
echo "=== bundle 架构 ==="
lipo -info "$BUNDLE_SRC_EXEC" 2>&1 | while IFS= read -r line; do echo "::notice::[BUNDLE_ARCH] $line"; done
if ! lipo -info "$BUNDLE_SRC_EXEC" 2>/dev/null | grep -q "arm64e"; then
  echo "::error::bundle missing arm64e slice — 设置页会报已损坏。Check prefs/Makefile ARCHS."
  exit 1
fi
cp -R "$BUNDLE" "$BUNDLE_DIR/" || exit 1

# 3) PreferenceLoader 入口
cp "$ROOT/layout/Library/PreferenceLoader/Preferences/FullScreenFeatures.plist" "$LOADER_DIR/" || exit 1

# 4) control
cp "$ROOT/control" "$STAGE/DEBIAN/control" || exit 1
printf '\n' >> "$STAGE/DEBIAN/control"

# 5) 权限
chmod 0755 "$DLIB_DIR/FullScreenFeatures.dylib"
chmod 0755 "$BUNDLE_DIR/FullScreenFeaturesPrefs.bundle/FullScreenFeaturesPrefs"

# 6) 打包
cd "$STAGE"
dpkg-deb -Zgzip -b . "$ROOT/FullScreenFeatures.deb" || exit 1
echo "DEB: $ROOT/FullScreenFeatures.deb ($(stat -f%z "$ROOT/FullScreenFeatures.deb" 2>/dev/null || stat -c%s "$ROOT/FullScreenFeatures.deb") bytes)"
