#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="TailScreen.app"
BUILD_APP="$ROOT_DIR/build/$APP_NAME"
INSTALL_APP="/Applications/$APP_NAME"

cd "$ROOT_DIR"
CLANG_MODULE_CACHE_PATH=/tmp/clang-cache SWIFT_MODULE_CACHE_PATH=/tmp/swift-cache TMPDIR=/tmp \
  swift build -c release --disable-sandbox

BIN_PATH="$ROOT_DIR/.build/release/TailScreen"
rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

cp "$BIN_PATH" "$BUILD_APP/Contents/MacOS/TailScreen"
chmod +x "$BUILD_APP/Contents/MacOS/TailScreen"
cp "$ROOT_DIR/Resources/Info.plist" "$BUILD_APP/Contents/Info.plist"

# Generate AppIcon.icns cleanly
ICONSET="/tmp/TailScreen.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
swift -e '
import AppKit
// TailScreen icon v2: dark gray rounded square (Tailscale gray feel, not
// pure black), fewer dots with more border breathing room, white/gray dot
// mix forming a monitor outline, green status dot at center, stand dot.
// Original motif in the spirit of Tailscale dot-grid design language.
func drawIcon(size: Int, path: String) {
    let s = CGFloat(size)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let inset = s * 0.0625
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let shape = NSBezierPath(roundedRect: rect, xRadius: s * 0.195, yRadius: s * 0.195)
    NSColor(calibratedRed: 0.165, green: 0.165, blue: 0.175, alpha: 1.0).setFill()
    shape.fill()
    NSColor(calibratedRed: 0.32, green: 0.32, blue: 0.34, alpha: 1.0).setStroke()
    shape.lineWidth = max(1, s * 0.006)
    shape.stroke()

    let white = NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)
    let gray = NSColor(calibratedRed: 0.55, green: 0.55, blue: 0.57, alpha: 1.0)
    let green = NSColor(calibratedRed: 0.19, green: 0.82, blue: 0.35, alpha: 1.0)
    let stepX = s * 0.16
    let stepY = s * 0.15
    let r = s * 0.045
    let cx = s * 0.50
    let topY = s * 0.72  // AppKit origin is bottom-left; row 0 is the top
    func dot(_ x: CGFloat, _ y: CGFloat, _ color: NSColor) {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: r * 2, height: r * 2)).fill()
    }
    // Monitor outline: 4x3 dot grid, white/gray checkerboard mix,
    // hollow interior with green center dot
    for row in 0..<3 {
        for col in 0..<4 {
            let x = cx + (CGFloat(col) - 1.5) * stepX
            let y = topY - CGFloat(row) * stepY
            if row == 0 || row == 2 || col == 0 || col == 3 {
                dot(x, y, (row + col) % 2 == 0 ? white : gray)
            }
        }
    }
    dot(cx, topY - stepY, green)
    // Stand dot
    dot(cx, topY - 3 * stepY, gray)
    img.unlockFocus()

    if let tiff = img.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
    }
}
for (sz, name) in [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")
] {
    drawIcon(size: sz, path: "/tmp/TailScreen.iconset/\(name)")
}
' || true

if command -v iconutil >/dev/null 2>&1; then
  iconutil -c icns "$ICONSET" -o "$BUILD_APP/Contents/Resources/AppIcon.icns" || true
fi

codesign --force --deep --sign - "$BUILD_APP"
echo "Built: $BUILD_APP"

rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"
codesign --force --deep --sign - "$INSTALL_APP"
echo "Installed: $INSTALL_APP"
