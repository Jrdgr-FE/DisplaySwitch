#!/usr/bin/env zsh
set -euo pipefail

# Builds and tests locally. Never installs, restarts an app, or changes a display.
case "$#:${1:-}" in
  0:|1:--build-only) PACKAGE=0 ;;
  1:--package) PACKAGE=1 ;;
  *) echo "Usage: zsh build.sh [--build-only|--package]" >&2; exit 2 ;;
esac
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo "Build on an Apple Silicon Mac using a native arm64 terminal." >&2
  exit 1
fi

PROJECT_DIR="${0:A:h}"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/DisplaySwitch.app"
BUILD_APP="$DIST_DIR/DisplaySwitch.app.building"
CONTENTS_DIR="$BUILD_APP/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
APP_VERSION="6.5.0"
APP_BUILD="43"

mkdir -p "$DIST_DIR"
rm -rf "$BUILD_APP"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
TEST_CLI="$DIST_DIR/.display-switch-test-$$"
trap 'rm -rf "$BUILD_APP"; rm -f "$TEST_CLI"' EXIT

SWIFT_SOURCES=("$PROJECT_DIR"/Sources/*.swift "$PROJECT_DIR"/Tests/*.swift)

FRAMEWORKS=(
  -framework AppKit
  -framework ApplicationServices
  -framework ColorSync
  -framework CoreAudio
  -framework SwiftUI
  -framework CoreGraphics
  -framework Carbon
  -framework ServiceManagement
  -framework IOKit
  -framework QuartzCore
)

echo "==> [1/4] 编译轻量原生物理屏幕管家二进制 (arm64-apple-macos13.0, -O)..."
swiftc \
  -O \
  -file-prefix-map "$PROJECT_DIR=." \
  -swift-version 5 \
  -target arm64-apple-macos13.0 \
  -import-objc-header "$PROJECT_DIR/Sources/DisplayPrivateBridge.h" \
  "${SWIFT_SOURCES[@]}" \
  "${FRAMEWORKS[@]}" \
  -o "$MACOS_DIR/DisplaySwitch"

echo "==> [2/4] 生成应用图标 (AppIcon.icns) 与 Info.plist..."
(
  ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
  rm -rf "$ICONSET_DIR"
  mkdir -p "$ICONSET_DIR"

  swift -e '
import AppKit

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = s * 0.08
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.22, yRadius: s * 0.22)
    let grad = NSGradient(starting: NSColor(calibratedRed: 0.14, green: 0.52, blue: 0.98, alpha: 1.0),
                          ending: NSColor(calibratedRed: 0.08, green: 0.18, blue: 0.52, alpha: 1.0))!
    grad.draw(in: path, angle: -90)

    // Two overlapping screens, drawn at the target resolution.
    let unit = s / 100
    NSColor.white.setStroke()
    func outline(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        let frame = NSRect(x: x * unit, y: y * unit, width: width * unit, height: height * unit)
        let line = NSBezierPath(roundedRect: frame, xRadius: 4 * unit, yRadius: 4 * unit)
        line.lineWidth = 4 * unit
        line.stroke()
    }
    func stand(_ x: CGFloat, _ y: CGFloat) {
        let p = NSBezierPath()
        p.lineWidth = 4 * unit
        p.lineCapStyle = .round
        p.move(to: NSPoint(x: x * unit, y: y * unit))
        p.line(to: NSPoint(x: x * unit, y: (y - 6) * unit))
        p.move(to: NSPoint(x: (x - 8) * unit, y: (y - 6) * unit))
        p.line(to: NSPoint(x: (x + 8) * unit, y: (y - 6) * unit))
        p.stroke()
    }
    outline(20, 40, 45, 32)
    stand(35, 40)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: NSRect(x: 42 * unit, y: 24 * unit, width: 42 * unit, height: 36 * unit),
                 xRadius: 7 * unit, yRadius: 7 * unit).addClip()
    grad.draw(in: path, angle: -90)
    NSGraphicsContext.restoreGraphicsState()
    outline(47, 31, 33, 24)
    stand(63.5, 31)
    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(filename)"))
    }
}
' "$ICONSET_DIR"

  iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
  rm -rf "$ICONSET_DIR"
)
cp "$PROJECT_DIR/LICENSE" "$RESOURCES_DIR/LICENSE"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>屏幕管家 Pro</string>
    <key>CFBundleExecutable</key>
    <string>DisplaySwitch</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.Jrdgr-FE.DisplaySwitch</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DisplaySwitch</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "==> [3/4] Sign and verify the local bundle"
# Ad-hoc by default. An explicit signing identity is optional for local developers.
SIGN_ID="${CODESIGN_IDENTITY:--}"
codesign --force --sign "$SIGN_ID" "$BUILD_APP"
codesign --verify --deep --strict "$BUILD_APP"

echo "==> 运行离线回归测试..."
"$MACOS_DIR/DisplaySwitch" --unit-test
ln -s "$MACOS_DIR/DisplaySwitch" "$TEST_CLI"
if [[ "$("$TEST_CLI" --help)" != *"DisplaySwitch v$APP_VERSION)"* ]]; then
  echo "❌ 软链接 CLI 版本校验失败，未替换原程序。" >&2
  exit 1
fi
rm -f "$TEST_CLI"

# Only replace last-known-good dist/DisplaySwitch.app AFTER compile + codesign verification succeed!
rm -rf "$APP_BUNDLE"
mv "$BUILD_APP" "$APP_BUNDLE"

if [[ "$PACKAGE" == 1 ]]; then
  echo "==> [4/4] Package and verify the extracted application"
  ARCHIVE="DisplaySwitch-$APP_VERSION-macos-arm64.zip"
  cd "$DIST_DIR"
  VERIFY_DIR="$(mktemp -d "$DIST_DIR/check.XXXXXXXX")"
  trap 'rm -rf "$VERIFY_DIR"' EXIT
  ditto -c -k --keepParent --norsrc --noextattr --noacl DisplaySwitch.app "$VERIFY_DIR/$ARCHIVE"
  ditto -x -k "$VERIFY_DIR/$ARCHIVE" "$VERIFY_DIR"
  codesign --verify --deep --strict "$VERIFY_DIR/DisplaySwitch.app"
  cmp "$APP_BUNDLE/Contents/MacOS/DisplaySwitch" "$VERIFY_DIR/DisplaySwitch.app/Contents/MacOS/DisplaySwitch"
  mv "$VERIFY_DIR/$ARCHIVE" "$ARCHIVE"
  shasum -a 256 "$ARCHIVE" > "$ARCHIVE.sha256"
  shasum -a 256 -c "$ARCHIVE.sha256"
fi
echo "DisplaySwitch v$APP_VERSION ($APP_BUILD)  $APP_BUNDLE"
