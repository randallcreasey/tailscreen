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
func drawIcon(size: Int, path: String) {
    let s = CGFloat(size)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let rect = NSRect(x: s*0.06, y: s*0.06, width: s*0.88, height: s*0.88)
    let pathShape = NSBezierPath(roundedRect: rect, xRadius: s*0.2, yRadius: s*0.2)
    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.11, green: 0.36, blue: 0.88, alpha: 1.0),
        NSColor(calibratedRed: 0.08, green: 0.16, blue: 0.42, alpha: 1.0)
    ])!
    grad.draw(in: pathShape, angle: -65)

    // Display frame
    let screenRect = NSRect(x: s*0.20, y: s*0.28, width: s*0.60, height: s*0.44)
    let screenPath = NSBezierPath(roundedRect: screenRect, xRadius: s*0.05, yRadius: s*0.05)
    NSColor(calibratedWhite: 0.98, alpha: 0.95).setStroke()
    screenPath.lineWidth = max(2, s*0.045)
    screenPath.stroke()

    // Tailscale-style 3x3 dots inside screen
    let dotR = s * 0.036
    let cx = s * 0.50
    let cy = s * 0.50
    let step = s * 0.11
    for row in -1...1 {
        for col in -1...1 {
            let active = (row == 0 || col == 0)
            NSColor(calibratedWhite: 1.0, alpha: active ? 0.95 : 0.35).setFill()
            let dx = cx + CGFloat(col) * step - dotR
            let dy = cy + CGFloat(row) * step - dotR
            NSBezierPath(ovalIn: NSRect(x: dx, y: dy, width: dotR*2, height: dotR*2)).fill()
        }
    }

    // Stand
    let stand = NSBezierPath()
    stand.move(to: NSPoint(x: s*0.38, y: s*0.20))
    stand.line(to: NSPoint(x: s*0.62, y: s*0.20))
    stand.lineWidth = max(2, s*0.045)
    stand.lineCapStyle = .round
    NSColor(calibratedWhite: 0.95, alpha: 0.9).setStroke()
    stand.stroke()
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
