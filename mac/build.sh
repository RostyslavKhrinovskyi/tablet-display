#!/bin/sh
set -e
cd "$(dirname "$0")"
mkdir -p .build
swiftc -O -o .build/tabletdisplay -import-objc-header Sources/shim.h Sources/*.swift \
  -framework AppKit -framework CoreGraphics -framework ScreenCaptureKit -framework VideoToolbox -framework CoreMedia
