#!/bin/bash
# OneBox .app 打包脚本：SwiftPM release 构建 + Info.plist + 稳定本机签名。
# 用法：./Scripts/package-app.sh [输出目录]（默认 Scripts/build）
# 签名用 Scripts/ensure-codesign-identity.sh 维护的「OneBox Local」，避免 ad-hoc
# 每次重打包 CDHash 变化导致屏幕录制 TCC 失效。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-$REPO_ROOT/Scripts/build}"
APP_NAME="OneBox"
BUNDLE_ID="com.onebox.app"
DISPLAY_NAME="OneBox 百宝袋"
if [[ "${ONEBOX_CAPTIONS_PREVIEW:-0}" == 1 ]]; then
    APP_NAME="OneBoxCaptions"
    DISPLAY_NAME="OneBox 字幕试用"
    BUNDLE_ID="com.onebox.captions-preview"
fi
SDK_ROOT="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX15.2.sdk}"
# 强制用 CLT 工具链：避免 xcode-select 指向未同意 license 的 Xcode。
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
CODESIGN_IDENTITY="${ONEBOX_CODESIGN_IDENTITY:-}"

# 1) SwiftPM release 构建（必须用 15.2 SDK：默认 27 SDK 的 SwiftUI @State 宏在纯 CLT 下缺插件）。
cd "$REPO_ROOT"
echo "==> swift build -c release"
SDKROOT="$SDK_ROOT" swift build -c release --scratch-path "$REPO_ROOT/.build"

BIN="$REPO_ROOT/.build/release/OneBox"
if [ ! -f "$BIN" ]; then
    echo "错误：未找到构建产物 $BIN" >&2
    exit 1
fi

# 2) 组装 .app。
APP_ROOT="$OUT_DIR/$APP_NAME.app"
CONTENTS="$APP_ROOT/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
rm -rf "$APP_ROOT"
mkdir -p "$MACOS" "$RESOURCES"

cp "$BIN" "$MACOS/$APP_NAME"

# 应用图标（Resources/AppIcon.icns 由 Scripts/gen-icon.sh 从方案 A SVG 生成）
if [ -f "$REPO_ROOT/Resources/AppIcon.icns" ]; then
    cp "$REPO_ROOT/Resources/AppIcon.icns" "$RESOURCES/AppIcon.icns"
fi
# 菜单栏模板图标
if [ -f "$REPO_ROOT/Resources/MenuBarIcon.png" ]; then
    cp "$REPO_ROOT/Resources/MenuBarIcon.png" "$RESOURCES/MenuBarIcon.png"
fi
if [ -f "$REPO_ROOT/Resources/MenuBarIcon@2x.png" ]; then
    cp "$REPO_ROOT/Resources/MenuBarIcon@2x.png" "$RESOURCES/MenuBarIcon@2x.png"
fi

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$DISPLAY_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.2</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAudioCaptureUsageDescription</key>
    <string>实时字幕需要听取 Mac 系统声音，在本机识别并翻译。声音可能包含通知和通话，不保存音频或字幕。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>OneBox 在开启录屏麦克风开关时，用于录制您的语音解说。</string>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
</dict>
</plist>
PLIST

# 可选的本机推理桥接程序。只链接用户已有的运行库，不打包模型或第三方二进制。
LAB="${ONEBOX_CAPTIONS_LAB:-$HOME/Projects/local-model-lab}"
NEMO="$LAB/asr-2026-12-21/nemotron/nemo-speech-0.3.1-macos-aarch64-metal"
if [[ -f "$NEMO/include/nemo_speech/asr.h" && -f "$NEMO/lib/libnemo_speech_asr_c.dylib" ]]; then
    xcrun clang -isysroot "$SDK_ROOT" -mmacosx-version-min=15.2 -O2 -I"$NEMO/include" -L"$NEMO/lib" \
        -Wl,-rpath,"$NEMO/lib" Scripts/CaptionASR.c -lnemo_speech_asr_c -o "$MACOS/CaptionASR"
else
    echo "实时字幕未打包识别桥接程序，缺少本机 NeMo Speech 0.3.1"
fi
if [[ "$BUNDLE_ID" == com.onebox.captions-preview ]]; then
    plutil -remove NSMicrophoneUsageDescription "$CONTENTS/Info.plist"
    plutil -insert LSUIElement -bool true "$CONTENTS/Info.plist"
fi

# 3) 稳定本机签名（固定身份，屏幕录制授权可跨重打包保留）。
if [[ -z "$CODESIGN_IDENTITY" ]]; then
  CODESIGN_IDENTITY="$("$REPO_ROOT/Scripts/ensure-codesign-identity.sh")"
fi
echo "==> codesign ($CODESIGN_IDENTITY)"
if [[ -f "$MACOS/CaptionASR" ]]; then
    codesign --force --sign "$CODESIGN_IDENTITY" "$MACOS/CaptionASR"
fi
if [[ "$APP_NAME" == OneBox ]]; then
    FIXTURE="$CONTENTS/Helpers/VaultFixture.app"
    mkdir -p "$FIXTURE/Contents/MacOS"
    cat > "$FIXTURE/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.onebox.app.VaultFixture</string>
<key>CFBundleExecutable</key><string>VaultFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
    swiftc -sdk "$SDK_ROOT" -O Scripts/VaultFixture.swift -o "$FIXTURE/Contents/MacOS/VaultFixture"
    codesign --force --options runtime --sign "$CODESIGN_IDENTITY" "$FIXTURE"
fi
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP_ROOT"
codesign --verify --verbose "$APP_ROOT" >/dev/null

echo "==> 完成：$APP_ROOT"
echo "    双击运行或 open \"$APP_ROOT\""
