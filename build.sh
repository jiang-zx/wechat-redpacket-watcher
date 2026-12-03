#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="WeChatRedPacketWatcher"
APP_BUNDLE="${APP_NAME}.app"
MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
RESOURCES_DIR="${APP_BUNDLE}/Contents/Resources"

# 如果目录下存在 icon.png / icon.jpg / icon.jpeg，自动生成 AppIcon.icns
ICON_SRC=""
for candidate in icon.png icon.jpg icon.jpeg; do
  if [ -f "${candidate}" ]; then
    ICON_SRC="${candidate}"
    break
  fi
done

if [ -n "${ICON_SRC}" ]; then
  echo "🎨 检测到图标源文件 ${ICON_SRC}，正在生成 AppIcon.icns..."
  swift - "${ICON_SRC}" "AppIcon.icns" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

let srcPath = CommandLine.arguments[1]
let dstPath = CommandLine.arguments[2]

guard let nsImg = NSImage(contentsOfFile: srcPath),
      let srcCG = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("无法读取图标源文件: \(srcPath)\n", stderr)
    exit(1)
}

func renderPNG(from image: CGImage, size: Int) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    let outCG = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: outCG)
    return rep.representation(using: .png, properties: [:])!
}

// Apple ICNS 支持 PNG 的标准 OSType 映射
let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 64),
    ("icp6", 64),
    ("ic07", 128),
    ("ic12", 256),
    ("ic08", 256),
    ("ic13", 512),
    ("ic09", 512),
    ("ic14", 1024),
    ("ic10", 1024)
]

var body = Data()
for (ostype, px) in entries {
    let png = renderPNG(from: srcCG, size: px)
    var chunk = Data(ostype.utf8)
    var len = UInt32(8 + png.count).bigEndian
    chunk.append(Data(bytes: &len, count: 4))
    chunk.append(png)
    body.append(chunk)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
icns.append(Data(bytes: &totalLen, count: 4))
icns.append(body)

try icns.write(to: URL(fileURLWithPath: dstPath))
SWIFT
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

swiftc -O \
  -framework AppKit \
  -framework ServiceManagement \
  -framework UserNotifications \
  -lsqlite3 \
  main.swift \
  -o "${MACOS_DIR}/${APP_NAME}"

cp Info.plist "${APP_BUNDLE}/Contents/Info.plist"
if [ -f "AppIcon.icns" ]; then
  cp AppIcon.icns "${RESOURCES_DIR}/AppIcon.icns"
fi
codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true

echo "✅ 已打包完成: $(pwd)/${APP_BUNDLE}"
