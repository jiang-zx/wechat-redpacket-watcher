#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="WeChatRedPacketWatcher"
APP_BUNDLE="${APP_NAME}.app"
INSTALL_PATH="/Applications/${APP_BUNDLE}"
DEFAULT_LOCAL_CERT="WeChatRedPacketWatcher Local"
MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
RESOURCES_DIR="${APP_BUNDLE}/Contents/Resources"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

INSTALL_APP=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --install)
      INSTALL_APP=1
      shift
      ;;
    -h|--help)
      cat <<EOF
用法: ./build.sh [--install]

选项:
  --install   停掉旧进程后，将编译好的 .app 移入 /Applications 覆盖安装、刷新 LaunchServices 并启动
  -h, --help  显示帮助信息

环境变量:
  CODESIGN_IDENTITY  指定代码签名证书名称（未设置时若存在 "${DEFAULT_LOCAL_CERT}" 将自动选用，否则使用 ad-hoc）
EOF
      exit 0
      ;;
    *)
      echo "❌ 未知参数: $1（使用 --help 查看用法）" >&2
      exit 1
      ;;
  esac
done

# 1. 增量生成 AppIcon.icns（仅在图标缺失或源文件更新时重生成）
ICON_SRC=""
for candidate in icon.png icon.jpg icon.jpeg; do
  if [ -f "${candidate}" ]; then
    ICON_SRC="${candidate}"
    break
  fi
done

if [ -n "${ICON_SRC}" ]; then
  if [ ! -f "AppIcon.icns" ] || [ "${ICON_SRC}" -nt "AppIcon.icns" ]; then
    echo "🎨 检测到图标源文件 ${ICON_SRC} 更新，正在生成 AppIcon.icns..."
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
  else
    echo "🎨 AppIcon.icns 已是最新，跳过图标生成"
  fi
fi

# 2. 使用 SwiftPM 编译 release 可执行文件
echo "🔨 正在编译 ${APP_NAME} (release)..."
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"

if [ ! -x "${BIN_PATH}" ]; then
  echo "❌ 未找到编译产物: ${BIN_PATH}" >&2
  exit 1
fi

# 3. 组装 .app Bundle
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp Info.plist "${APP_BUNDLE}/Contents/Info.plist"
if [ -f "AppIcon.icns" ]; then
  cp AppIcon.icns "${RESOURCES_DIR}/AppIcon.icns"
fi

# 4. 代码签名（优先使用指定/本地固定自签名证书，避免重编后丢失 TCC 与通知权限）
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="${CODESIGN_IDENTITY}"
  echo "🔏 使用环境变量指定证书签名: ${SIGN_IDENTITY}"
elif security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${DEFAULT_LOCAL_CERT}\""; then
  SIGN_IDENTITY="${DEFAULT_LOCAL_CERT}"
  echo "🔏 已检测到本地证书，自动使用固定签名: ${SIGN_IDENTITY}"
else
  SIGN_IDENTITY="-"
  echo "🔏 使用临时签名（ad-hoc）；建议在钥匙串创建名为「${DEFAULT_LOCAL_CERT}」的代码签名证书以重编保留所有权限"
fi

codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"

# 5. 安装到 /Applications 并保证单副本运行
if [ "${INSTALL_APP}" -eq 1 ]; then
  echo "📦 正在安装到 ${INSTALL_PATH}..."
  pkill -x "${APP_NAME}" 2>/dev/null || true
  wait_count=0
  while pgrep -x "${APP_NAME}" >/dev/null 2>&1 && [ "${wait_count}" -lt 20 ]; do
    sleep 0.1
    wait_count=$((wait_count + 1))
  done

  rm -rf "${INSTALL_PATH}"
  mv "${APP_BUNDLE}" "${INSTALL_PATH}"
  if [ -x "${LSREGISTER}" ]; then
    "${LSREGISTER}" -f "${INSTALL_PATH}" >/dev/null 2>&1 || true
  fi

  echo "🚀 正在通过 LaunchServices 启动应用..."
  open "${INSTALL_PATH}"
  echo "✅ 已安装并启动: ${INSTALL_PATH}"
else
  echo "✅ 已打包完成: $(pwd)/${APP_BUNDLE}"
  if [ -d "${INSTALL_PATH}" ]; then
    echo "💡 检测到 ${INSTALL_PATH} 已存在，建议使用 ./build.sh --install 覆盖安装以避免双副本冲突"
  fi
fi
