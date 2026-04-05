#!/bin/bash
set -euo pipefail

IDENTIFIER="com.bixu.zfs.import-watcher"
VERSION="1.0"
BINARY="zfs-import-watcher"
PLIST="com.bixu.zfs.import-watcher.plist"
PKG_NAME="zfs-import-watcher-${VERSION}.pkg"
BUILD_DIR="build"

echo "==> Checking for compiled binary..."
if [ ! -f "$BINARY" ]; then
  echo "    Compiling $BINARY..."
  swiftc -framework DiskArbitration -framework Foundation \
    zfs-import-watcher.swift -o "$BINARY"
else
  echo "    Found existing binary: $BINARY"
fi

echo "==> Staging payload..."
rm -rf "$BUILD_DIR/payload"
mkdir -p "$BUILD_DIR/payload/usr/local/bin"
mkdir -p "$BUILD_DIR/payload/Library/LaunchDaemons"

cp "$BINARY" "$BUILD_DIR/payload/usr/local/bin/"
cp "$PLIST"  "$BUILD_DIR/payload/Library/LaunchDaemons/"

echo "==> Building $PKG_NAME..."
pkgbuild \
  --root "$BUILD_DIR/payload" \
  --scripts installer/scripts \
  --identifier "$IDENTIFIER" \
  --version "$VERSION" \
  --ownership recommended \
  "$PKG_NAME"

echo ""
echo "Built: $PKG_NAME"
echo ""
echo "Install:    sudo installer -pkg $PKG_NAME -target /"
echo "Or double-click $PKG_NAME in Finder."
