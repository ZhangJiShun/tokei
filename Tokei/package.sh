#!/bin/bash
# 构建并打包成 .app + .dmg(无需 Xcode,仅 SwiftPM)。
set -e
cd "$(dirname "$0")"

VERSION="$(sed -nE 's/.*releaseTag = "v([^"]+)".*/\1/p' Sources/Tokei/Updater.swift | head -n 1)"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "无法从 Updater.swift 读取版本号" >&2
    exit 1
fi

# 只记录本次打包日期，不把它混入正式版本号或 CFBundleVersion。
# 允许测试和可复现打包显式指定日期。
BUILD_DATE="${TOKEI_BUILD_DATE:-$(date '+%Y.%m.%d')}"
if [[ ! "$BUILD_DATE" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]]; then
    echo "构建日期格式无效，应为 YYYY.MM.DD: $BUILD_DATE" >&2
    exit 1
fi

# 本地验证时显式设置 TOKEI_LOCAL_BUILD=1，避免更新到尚未包含本地修复的线上包。
case "${TOKEI_LOCAL_BUILD:-0}" in
    0) LOCAL_BUILD=false ;;
    1) LOCAL_BUILD=true ;;
    *) echo "TOKEI_LOCAL_BUILD 必须是 0 或 1" >&2; exit 1 ;;
esac

# 更新提示查哪个 GitHub 仓库的发布页（换仓库时用 TOKEI_UPDATE_REPO 覆盖）。
UPDATE_REPO="${TOKEI_UPDATE_REPO:-ZhangJiShun/tokei}"
if [[ ! "$UPDATE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "TOKEI_UPDATE_REPO 必须是 owner/repo 形式: $UPDATE_REPO" >&2
    exit 1
fi

# Command Line Tools 27 的 SwiftUI SDK 会引用 SwiftUIMacros.StateMacro，
# 但部分 CLT 安装并未包含对应插件。此时使用同一工具链自带的 26.x SDK。
if [[ -z "${SDKROOT:-}" ]]; then
    DEVELOPER_PATH="$(xcode-select -p 2>/dev/null || true)"
    DEFAULT_SDK="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
    SWIFTUI_CORE_MODULES="$DEFAULT_SDK/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules"
    SWIFTUI_MACROS_PLUGIN="$DEVELOPER_PATH/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"

    if [[ "$DEVELOPER_PATH" == */CommandLineTools ]] \
        && [[ -d "$SWIFTUI_CORE_MODULES" ]] \
        && grep -Rqs 'type: "StateMacro"' "$SWIFTUI_CORE_MODULES" \
        && [[ ! -f "$SWIFTUI_MACROS_PLUGIN" ]]; then
        COMPATIBLE_SDK="$DEVELOPER_PATH/SDKs/MacOSX26.sdk"
        if [[ ! -d "$COMPATIBLE_SDK" ]]; then
            echo "当前 Command Line Tools 缺少 SwiftUIMacros，请安装完整 Xcode 后重试" >&2
            exit 1
        fi
        export SDKROOT="$COMPATIBLE_SDK"
        echo "Command Line Tools 缺少 SwiftUIMacros，使用兼容 SDK: $SDKROOT"
    fi
fi

# 通用二进制：Apple 芯片和 Intel 各编一份再用 lipo 合成（issue #13）。
# 不走 `--arch arm64 --arch x86_64`：那条路要完整 Xcode 的 xcbuild，
# 只装 Command Line Tools 的机器编不了。本地只想快点验证时可设 TOKEI_ARCHS=arm64。
ARCHS="${TOKEI_ARCHS:-arm64 x86_64}"
BUILD_JOBS="${TOKEI_BUILD_JOBS:-2}"
[[ "$BUILD_JOBS" =~ ^[1-9][0-9]*$ ]] || { echo "TOKEI_BUILD_JOBS 必须是正整数" >&2; exit 1; }
for arch in $ARCHS; do
    case "$arch" in
        arm64|x86_64) ;;
        *) echo "TOKEI_ARCHS 只支持 arm64 / x86_64: $arch" >&2; exit 1 ;;
    esac
    # Swift Build can share Products/Release across architectures within one scratch directory.
    swift build -c release --arch "$arch" --scratch-path ".build/package-$arch" --jobs "$BUILD_JOBS"
done

# .app 放哪里：TOKEI_LOCAL_BUILD=0 留在 Tokei/ 下；TOKEI_LOCAL_BUILD=1 默认放缓存目录，
# 否则项目里会多一份 Tokei.app，被 Spotlight/启动台收录成"第二个 Tokei"。可用 TOKEI_APP_DIR 覆盖。
if [ -n "${TOKEI_APP_DIR:-}" ]; then
    APP_DIR="$TOKEI_APP_DIR"
elif [ "$LOCAL_BUILD" = true ]; then
    APP_DIR="$HOME/Library/Caches/tokei-package"
else
    APP_DIR="$(pwd)"
fi
mkdir -p "$APP_DIR"
APP="$APP_DIR/Tokei.app"
PROJ_DIR="$(dirname "$(pwd)")"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

# 二进制
merge_arches() {
    local product="$1" output="$2" slices=() arch
    for arch in $ARCHS; do
        slices+=("$(swift build -c release --arch "$arch" --scratch-path ".build/package-$arch" --show-bin-path)/$product")
    done
    lipo -create "${slices[@]}" -output "$output"
    for arch in $ARCHS; do
        lipo "$output" -verify_arch "$arch" || { echo "$product 缺少 $arch" >&2; exit 1; }
    done
}
merge_arches Tokei "$APP/Contents/MacOS/Tokei"
merge_arches TokeiGrokBotHelper "$APP/Contents/Helpers/TokeiGrokBotHelper"
chmod 755 "$APP/Contents/MacOS/Tokei" "$APP/Contents/Helpers/TokeiGrokBotHelper"

if [ "$LOCAL_BUILD" = true ]; then
    # 仅本地开发装机瘦身：SwiftPM release 构建目录已有原始副本，这里只对合并后的两个二进制安全剥离调试与局部符号；
    # TOKEI_LOCAL_BUILD=0 时保留符号。
    strip -S -x "$APP/Contents/MacOS/Tokei" "$APP/Contents/Helpers/TokeiGrokBotHelper"
fi

# 打包采集器和配置到 Resources：App 直接跑 collector 包目录（字节码缓存在 ~/.tokei，不进包）；
# tokei-collector.pyz 是同一份代码的单文件版，App 启动时装到 ~/.tokei 供命令行和其他设备用。
rm -rf "$APP/Contents/Resources/collector"
(cd "$PROJ_DIR" && find collector -name '*.py' | sort | while IFS= read -r f; do
    mkdir -p "$APP/Contents/Resources/$(dirname "$f")"
    cp "$f" "$APP/Contents/Resources/$f"
done)
"$PROJ_DIR/scripts/build-collector.sh" "$APP/Contents/Resources/tokei-collector.pyz" >/dev/null
cp "$PROJ_DIR/doubaowork-quota.js" "$APP/Contents/Resources/"
# 「账号」页的会话同步脚本：必须随包带上，否则别人的电脑上这一块会显示「不可用」
cp "$PROJ_DIR/scripts/sync-claude-sessions" "$APP/Contents/Resources/"
chmod 755 "$APP/Contents/Resources/sync-claude-sessions"
[ -f "$PROJ_DIR/pricing.json" ] && cp "$PROJ_DIR/pricing.json" "$APP/Contents/Resources/"
[ -f "$PROJ_DIR/pricing_overrides.json" ] && cp "$PROJ_DIR/pricing_overrides.json" "$APP/Contents/Resources/"
[ -f "AppIcon.icns" ] && cp "AppIcon.icns" "$APP/Contents/Resources/"
[ -d "Sources/Tokei/Resources/sit" ] && cp -R "Sources/Tokei/Resources/sit" "$APP/Contents/Resources/"
[ -f "Sources/Tokei/Resources/github-mark.png" ] && cp "Sources/Tokei/Resources/github-mark.png" "$APP/Contents/Resources/"
# 菜单栏动态显示用的工具图标（LobeHub，MIT）：只带运行时用的 PNG 和许可证，不带 source/ 里的 SVG
if [ -d "Sources/Tokei/Resources/icons" ]; then
    mkdir -p "$APP/Contents/Resources/icons"
    cp Sources/Tokei/Resources/icons/*.png Sources/Tokei/Resources/icons/LICENSE.txt "$APP/Contents/Resources/icons/"
fi

# Info.plist
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Tokei</string>
    <key>CFBundleDisplayName</key><string>Tokei</string>
    <key>CFBundleIdentifier</key><string>com.tokei.app</string>
    <key>CFBundleVersion</key><string>${VERSION}</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>TokeiBuildDate</key><string>${BUILD_DATE}</string>
    <key>TokeiUpdateRepo</key><string>${UPDATE_REPO}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>Tokei</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
    <key>CFBundleLocalizations</key>
    <array><string>zh-Hans</string></array>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# A stable local signing identity keeps macOS Keychain ACLs valid across
# rebuilds. Prefer Developer ID, then Apple Development; CI can force ad-hoc
# signing with TOKEI_CODESIGN_IDENTITY=-.
# 注意：自动探测只服务本地开发；要不带个人证书打包时传 TOKEI_CODESIGN_IDENTITY=-。
CODESIGN_IDENTITY="${TOKEI_CODESIGN_IDENTITY:-auto}"
if [ "$CODESIGN_IDENTITY" = "auto" ]; then
    CODESIGN_IDENTITY=""
    if command -v security &>/dev/null; then
        IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
        CODESIGN_IDENTITY="$(echo "$IDENTITIES" \
            | sed -nE 's/^[[:space:]]*[0-9]+\) [0-9A-F]+ "(Developer ID Application:[^"]+)".*/\1/p' \
            | head -n 1)"
        if [ -z "$CODESIGN_IDENTITY" ]; then
            CODESIGN_IDENTITY="$(echo "$IDENTITIES" \
                | sed -nE 's/^[[:space:]]*[0-9]+\) [0-9A-F]+ "(Apple Development:[^"]+)".*/\1/p' \
                | head -n 1)"
        fi
    fi
    [ -n "$CODESIGN_IDENTITY" ] || CODESIGN_IDENTITY="-"
fi

if [ "$CODESIGN_IDENTITY" = "-" ]; then
    echo "未找到稳定签名证书，使用 ad-hoc 签名；后续重编译可能需要重新保存 Provider 密钥"
else
    echo "使用代码签名: $CODESIGN_IDENTITY"
fi
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"
xattr -cr "$APP" 2>/dev/null || true
echo "Built: $APP"

# 打包 DMG（含自定义背景 + 图标布局）。本地开发只要 .app 时设 TOKEI_SKIP_DMG=1 跳过
# （scripts/dev-install.sh 就是这样用的）：DMG 这一步要弹 Finder 窗口、多花十几秒。
if [ "${TOKEI_SKIP_DMG:-0}" != "1" ] && command -v hdiutil &>/dev/null; then
    DMG="Tokei.dmg"
    rm -f "$DMG"

    # 生成背景图
    BG_IMG="dmg_background.png"
    if [ ! -f "$BG_IMG" ] && command -v python3 &>/dev/null; then
        python3 dmg_bg.py 2>/dev/null || true
    fi

    TMP_DMG="/tmp/tokei_rw_$$.dmg"
    MOUNT_DIR="/tmp/tokei_mount_$$"
    DEVICE=""

    cleanup_dmg() {
        if [ -n "${DEVICE:-}" ]; then
            hdiutil detach -force "$DEVICE" >/dev/null 2>&1 || true
            DEVICE=""
        fi
        rm -rf "${MOUNT_DIR:-}" "${TMP_DMG:-}" 2>/dev/null || true
    }
    trap cleanup_dmg EXIT INT TERM

    # 创建可读写 DMG
    mkdir -p "$MOUNT_DIR"
    cp -R "$APP" "$MOUNT_DIR/"
    ln -s /Applications "$MOUNT_DIR/Applications"

    # 安装说明（可复制的 xattr 命令）
    cat > "$MOUNT_DIR/安装说明.txt" <<'INSTALL'
Tokei 安装说明
==============

1. 将 Tokei.app 拖入 Applications 文件夹

2. 首次打开如被 macOS 拦截，请在终端运行:

   sudo xattr -rd com.apple.quarantine /Applications/Tokei.app

3. 重新打开 Tokei.app 即可

更多信息: https://github.com/ZhangJiShun/tokei
INSTALL

    # 复制背景图到隐藏目录
    if [ -f "$BG_IMG" ]; then
        mkdir -p "$MOUNT_DIR/.background"
        cp "$BG_IMG" "$MOUNT_DIR/.background/bg.png"
    fi

    hdiutil create -volname "Tokei" -srcfolder "$MOUNT_DIR" -ov -format UDRW "$TMP_DMG" 2>/dev/null
    rm -rf "$MOUNT_DIR"

    # 挂载并用 AppleScript 设置窗口样式
    ATTACH_OUTPUT="$(hdiutil attach -readwrite -noverify "$TMP_DMG")"
    DEVICE="$(echo "$ATTACH_OUTPUT" | awk '/^\/dev\/disk/ {print $1; exit}')"
    VOLUME_PATH="$(echo "$ATTACH_OUTPUT" | sed -n 's|^.*\(/Volumes/.*\)$|\1|p' | head -n 1)"
    if [ -z "$DEVICE" ]; then
        echo "无法识别已挂载 DMG 的设备" >&2
        exit 1
    fi
    sleep 1

    # 新版 hdiutil 可能只附加设备而不返回 /Volumes 挂载点；窗口装饰是可选项。
    if [ -n "$VOLUME_PATH" ] && [ -d "$VOLUME_PATH" ]; then
        [ -d "$VOLUME_PATH/.background" ] \
            && SetFile -a V "$VOLUME_PATH/.background" 2>/dev/null || true
        [ -d "$VOLUME_PATH/.fseventsd" ] \
            && SetFile -a V "$VOLUME_PATH/.fseventsd" 2>/dev/null || true
    fi

    if [ "${TOKEI_SKIP_DMG_STYLE:-0}" != 1 ] && [ -n "$VOLUME_PATH" ] && [ -f "$VOLUME_PATH/.background/bg.png" ]; then
        osascript <<'APPLE' || true
tell application "Finder"
    tell disk "Tokei"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set bounds of container window to {200, 120, 860, 520}
        set theViewOptions to icon view options of container window
        set arrangement of theViewOptions to not arranged
        set icon size of theViewOptions to 80
        set background picture of theViewOptions to file ".background:bg.png"
        set position of item "Tokei.app" of container window to {150, 175}
        set position of item "Applications" of container window to {510, 175}
        set position of item "安装说明.txt" of container window to {150, 310}
        close
        open
        delay 1
        close
    end tell
end tell
APPLE
    fi

    sync
    if command -v diskutil &>/dev/null; then
        EJECT_COMMAND=(diskutil eject "$DEVICE")
    else
        EJECT_COMMAND=(hdiutil detach "$DEVICE")
    fi
    EJECTED=0
    for _attempt in 1 2 3 4 5; do
        sleep 1
        if "${EJECT_COMMAND[@]}" >/dev/null 2>&1; then
            EJECTED=1
            break
        fi
    done
    if [ "$EJECTED" -ne 1 ]; then
        hdiutil detach -force "$DEVICE" 2>/dev/null || true
    fi
    DEVICE=""
    sleep 1

    # 转为压缩只读 DMG
    hdiutil convert "$TMP_DMG" -format UDZO -o "$DMG" 2>/dev/null
    rm -f "$TMP_DMG"
    trap - EXIT INT TERM
    echo "DMG: $(pwd)/$DMG"

fi
