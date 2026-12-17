#!/bin/bash
# 把 Tokei 编成 .app，并（默认）封成 .dmg。只用 SwiftPM，不需要 Xcode。
#
# 环境变量：
#   TOKEI_ARCHS            要编的架构，默认 "arm64 x86_64"（合成通用二进制）
#   TOKEI_BUILD_JOBS       编译并行数，默认 2
#   TOKEI_BUILD_DATE       写进包里的打包日期（YYYY.MM.DD），默认今天
#   TOKEI_LOCAL_BUILD      1 = 本地开发包（剥符号、.app 放进缓存目录）；默认 0
#   TOKEI_APP_DIR          .app 的输出目录
#   TOKEI_UPDATE_REPO      更新提示查哪个 GitHub 仓库的发布页（owner/repo）
#   TOKEI_CODESIGN_IDENTITY 签名证书；"-" 表示 ad-hoc，不设则自动找本机证书
#   TOKEI_SKIP_DMG / TOKEI_SKIP_DMG_STYLE  跳过 DMG / 只跳过 DMG 的窗口排版
set -o errexit
cd -- "$(dirname -- "$0")"

die() { echo "$1" >&2; exit 1; }

# ---------- 参数检查 ----------

VERSION="$(sed -nE 's/^.*releaseTag = "v([^"]+)".*$/\1/p' Sources/Tokei/Updater.swift | head -n 1)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "无法从 Updater.swift 读取版本号"

# 打包日期单独记一个字段，不混进正式版本号或 CFBundleVersion；测试可以显式指定。
BUILD_DATE="${TOKEI_BUILD_DATE:-$(date +%Y.%m.%d)}"
[[ "$BUILD_DATE" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]] || die "构建日期格式无效，应为 YYYY.MM.DD: $BUILD_DATE"

# 本地验证必须显式声明，免得更新提示把本地包换成还没带上修复的线上包。
local_flag="${TOKEI_LOCAL_BUILD:-0}"
if [[ "$local_flag" == 1 ]]; then
    LOCAL_BUILD=true
elif [[ "$local_flag" == 0 ]]; then
    LOCAL_BUILD=false
else
    die "TOKEI_LOCAL_BUILD 必须是 0 或 1"
fi

UPDATE_REPO="${TOKEI_UPDATE_REPO:-ZhangJiShun/tokei}"
[[ "$UPDATE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "TOKEI_UPDATE_REPO 必须是 owner/repo 形式: $UPDATE_REPO"

# 通用二进制：两种架构各编一份再用 lipo 合并。不用 `--arch arm64 --arch x86_64`，
# 那条路要完整 Xcode 的 xcbuild，只装了命令行工具的机器走不通。只想快速验证时设 TOKEI_ARCHS=arm64。
readonly ARCHS="${TOKEI_ARCHS:-arm64 x86_64}"
JOBS="${TOKEI_BUILD_JOBS:-2}"
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "TOKEI_BUILD_JOBS 必须是正整数"
read -r -a ARCH_LIST <<< "$ARCHS"
for arch in "${ARCH_LIST[@]}"; do
    [[ "$arch" == "arm64" || "$arch" == "x86_64" ]] || die "TOKEI_ARCHS 只支持 arm64 / x86_64: $arch"
done

# ---------- SDK 兼容 ----------

# 命令行工具 27 的 SwiftUI SDK 引用了 SwiftUIMacros.StateMacro，可有的安装里没有对应插件；
# 碰到这种情况就改用同一工具链里自带的 26.x SDK。
pick_compatible_sdk() {
    [[ -z "${SDKROOT:-}" ]] || return 0
    local developer_dir default_sdk core_modules macros_plugin fallback
    developer_dir="$(xcode-select -p 2>/dev/null || true)"
    default_sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
    core_modules="$default_sdk/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules"
    macros_plugin="$developer_dir/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"

    [[ "$developer_dir" == */CommandLineTools ]] || return 0
    [[ -d "$core_modules" ]] || return 0
    grep -Rqs 'type: "StateMacro"' "$core_modules" || return 0
    [[ ! -f "$macros_plugin" ]] || return 0

    fallback="$developer_dir/SDKs/MacOSX26.sdk"
    [[ -d "$fallback" ]] || die "当前 Command Line Tools 缺少 SwiftUIMacros，请安装完整 Xcode 后重试"
    export SDKROOT="$fallback"
    echo "Command Line Tools 缺少 SwiftUIMacros，使用兼容 SDK: $SDKROOT"
}
pick_compatible_sdk

# ---------- 编译 ----------

for arch in "${ARCH_LIST[@]}"; do
    # 同一个 scratch 目录下 Products/Release 会被不同架构共用，所以每个架构单独一个目录。
    swift build -c release --arch "$arch" --jobs "$JOBS" --scratch-path ".build/package-$arch"
done

# .app 的位置：正式包留在 Tokei/ 下；本地包默认放缓存目录，
# 否则项目里多出一份 Tokei.app，会被 Spotlight 和启动台当成「第二个 Tokei」。
if [ -n "${TOKEI_APP_DIR:-}" ]; then
    APP_DIR="$TOKEI_APP_DIR"
elif [ "$LOCAL_BUILD" = true ]; then
    APP_DIR="$HOME/Library/Caches/tokei-package"
else
    APP_DIR="$(pwd)"
fi
mkdir -p "$APP_DIR"
APP="$APP_DIR/Tokei.app"
PROJ_DIR="$(dirname "$PWD")"

rm -rf -- "$APP"
for sub in MacOS Helpers Resources; do
    mkdir -p "$APP/Contents/$sub"
done

# 把各架构的同名产物合成一个通用二进制，并逐个架构确认没丢。
fuse_arch_slices() {
    local product="$1" output="$2" arch bin_dir
    local inputs=()
    for arch in "${ARCH_LIST[@]}"; do
        bin_dir="$(swift build -c release --arch "$arch" --scratch-path ".build/package-$arch" --show-bin-path)"
        inputs+=("$bin_dir/$product")
    done
    lipo -create -output "$output" "${inputs[@]}"
    for arch in "${ARCH_LIST[@]}"; do
        lipo "$output" -verify_arch "$arch" || die "$product 缺少 $arch"
    done
}
fuse_arch_slices Tokei "$APP/Contents/MacOS/Tokei"
fuse_arch_slices TokeiGrokBotHelper "$APP/Contents/Helpers/TokeiGrokBotHelper"
chmod 755 "$APP/Contents/Helpers/TokeiGrokBotHelper" "$APP/Contents/MacOS/Tokei"

if [ "$LOCAL_BUILD" = true ]; then
    # 只在本地开发装机时瘦身：对合并后的两个二进制剥掉调试和局部符号（SwiftPM 的构建目录里还留着原件）；
    # 正式包保留符号。
    strip -S -x "$APP/Contents/MacOS/Tokei" "$APP/Contents/Helpers/TokeiGrokBotHelper"
fi

# ---------- 资源 ----------

RES="$APP/Contents/Resources"

# 采集器：App 直接跑 collector 包目录（字节码缓存放 ~/.tokei，不进包）；
# tokei-collector.pyz 是同一份代码的单文件版，App 启动时装到 ~/.tokei，给命令行和其他设备用。
rm -rf "$RES/collector"
(cd "$PROJ_DIR" && find collector -name '*.py' | sort | while IFS= read -r src; do
    mkdir -p "$RES/$(dirname "$src")"
    cp "$src" "$RES/$src"
done)
"$PROJ_DIR/scripts/build-collector.sh" "$RES/tokei-collector.pyz" >/dev/null
cp "$PROJ_DIR/doubaowork-quota.js" "$RES/"
# 「账号」页的会话同步脚本一定要随包带上，否则别人电脑上这一块会显示「不可用」。
cp "$PROJ_DIR/scripts/sync-claude-sessions" "$APP/Contents/Resources/"
chmod 755 "$RES/sync-claude-sessions"

copy_if_present() {
    local src="$1" dest="$2"
    if [ -e "$src" ]; then cp -R "$src" "$dest"; fi
}
copy_if_present "$PROJ_DIR/pricing.json" "$RES/"
copy_if_present "$PROJ_DIR/pricing_overrides.json" "$RES/"
copy_if_present "AppIcon.icns" "$RES/"
copy_if_present "Sources/Tokei/Resources/sit" "$RES/"
copy_if_present "Sources/Tokei/Resources/github-mark.png" "$RES/"
# 菜单栏动态显示用的工具图标（LobeHub，MIT）：只带运行时要用的 PNG 和许可证，不带 source/ 里的 SVG。
if [ -d "Sources/Tokei/Resources/icons" ]; then
    mkdir -p "$RES/icons"
    cp Sources/Tokei/Resources/icons/*.png Sources/Tokei/Resources/icons/LICENSE.txt "$RES/icons/"
fi

# 键的顺序没有讲究：先是身份和可执行文件，再是版本，最后是系统要求和更新仓库。
plist_string() { printf '    <key>%s</key><string>%s</string>\n' "$1" "$2"; }
plist_flag() { printf '    <key>%s</key><true/>\n' "$1"; }
{
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0">'
    echo '<dict>'
    plist_string CFBundlePackageType APPL
    plist_string CFBundleExecutable Tokei
    plist_string CFBundleIdentifier com.tokei.app
    plist_string CFBundleIconFile AppIcon
    plist_string CFBundleDisplayName Tokei
    plist_string CFBundleName Tokei
    plist_string CFBundleShortVersionString "$VERSION"
    plist_string CFBundleVersion "$VERSION"
    plist_string TokeiBuildDate "$BUILD_DATE"
    plist_string CFBundleDevelopmentRegion zh-Hans
    echo '    <key>CFBundleLocalizations</key>'
    echo '    <array><string>zh-Hans</string></array>'
    plist_flag NSHighResolutionCapable
    plist_flag LSUIElement
    plist_string LSMinimumSystemVersion 13.0
    plist_string TokeiUpdateRepo "$UPDATE_REPO"
    echo '</dict>'
    echo '</plist>'
} > "$APP/Contents/Info.plist"

# ---------- 签名 ----------

# 用固定的本机证书签名，重编译后钥匙串里的授权才不会失效：先找 Developer ID，再找 Apple Development。
# 自动探测只为本地开发服务；要打不带个人证书的包，传 TOKEI_CODESIGN_IDENTITY=-（ad-hoc）。
find_signing_identity() {
    local listing found
    command -v security &>/dev/null || return 0
    listing="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    for kind in "Developer ID Application" "Apple Development"; do
        found="$(echo "$listing" \
            | sed -nE "s/^[[:space:]]*[0-9]+\) [0-9A-F]+ \"(${kind}:[^\"]+)\".*/\1/p" \
            | head -n 1)"
        if [ -n "$found" ]; then echo "$found"; return 0; fi
    done
}

: "${TOKEI_CODESIGN_IDENTITY:=auto}"
CODESIGN_IDENTITY="$TOKEI_CODESIGN_IDENTITY"
if [[ "$CODESIGN_IDENTITY" == "auto" ]]; then
    CODESIGN_IDENTITY="$(find_signing_identity)"
    CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
fi

case "$CODESIGN_IDENTITY" in
    -) echo "未找到稳定签名证书，使用 ad-hoc 签名；后续重编译可能需要重新保存 Provider 密钥" ;;
    *) echo "使用代码签名: $CODESIGN_IDENTITY" ;;
esac
sign_args=(--force --deep --sign "$CODESIGN_IDENTITY")
verify_args=(--verify --deep --strict)
codesign "${sign_args[@]}" "$APP"
codesign "${verify_args[@]}" "$APP"
xattr -c -r "$APP" 2>/dev/null || true
echo "Built: $APP"

# ---------- DMG ----------

# 带自定义背景和图标布局。只要 .app 时设 TOKEI_SKIP_DMG=1（scripts/dev-install.sh 就是这样）：
# 这一步要弹 Finder 窗口，多花十几秒。
make_dmg() {
    local dmg="Tokei.dmg" bg="dmg_background.png"
    local scratch_dmg="/tmp/tokei_rw_$$.dmg" stage="/tmp/tokei_mount_$$"
    local attach_log volume_path
    rm -f "$dmg"

    if [ ! -f "$bg" ] && command -v python3 &>/dev/null; then
        python3 dmg_bg.py 2>/dev/null || :
    fi

    DEVICE=""
    MOUNT_DIR="$stage"
    TMP_DMG="$scratch_dmg"
    trap cleanup_dmg EXIT INT TERM

    mkdir -p "$stage"
    cp -R "$APP" "$stage/"
    ln -s /Applications "$stage/Applications"

    # 可复制的解除隔离命令，放进盘里一份文字说明
    local note_lines=(
        "Tokei 安装说明"
        "=============="
        ""
        "1. 将 Tokei.app 拖入 Applications 文件夹"
        ""
        "2. 首次打开如被 macOS 拦截，请在终端运行:"
        ""
        "   sudo xattr -rd com.apple.quarantine /Applications/Tokei.app"
        ""
        "3. 重新打开 Tokei.app 即可"
        ""
        "更多信息: https://github.com/ZhangJiShun/tokei"
    )
    printf '%s\n' "${note_lines[@]}" > "$stage/安装说明.txt"

    if [ -f "$bg" ]; then
        mkdir -p "$stage/.background"
        cp "$bg" "$stage/.background/bg.png"
    fi

    hdiutil create -volname "Tokei" -srcfolder "$stage" -ov -format UDRW "$scratch_dmg" 2>/dev/null
    rm -rf "$stage"

    attach_log="$(hdiutil attach -noverify -readwrite "$scratch_dmg")"
    DEVICE="$(echo "$attach_log" | awk '/^\/dev\/disk/ {print $1; exit}')"
    volume_path="$(echo "$attach_log" | sed -n 's|^.*\(/Volumes/.*\)$|\1|p' | head -n 1)"
    [ -n "$DEVICE" ] || die "无法识别已挂载 DMG 的设备"
    sleep 1  # 给系统一点时间把卷挂稳

    # 新版 hdiutil 可能只附加设备、不返回 /Volumes 挂载点；窗口装饰只是锦上添花。
    if [ -n "$volume_path" ] && [ -d "$volume_path" ]; then
        local hidden
        for hidden in .background .fseventsd; do
            [ -d "$volume_path/$hidden" ] && SetFile -a V "$volume_path/$hidden" 2>/dev/null || true
        done
    fi

    if [ "${TOKEI_SKIP_DMG_STYLE:-0}" != 1 ] && [ -n "$volume_path" ] && [ -f "$volume_path/.background/bg.png" ]; then
        style_dmg_window
    fi

    sync
    eject_dmg
    sleep 1  # 等设备彻底释放，再转格式

    hdiutil convert "$scratch_dmg" -format UDZO -o "$dmg" 2>/dev/null
    rm -f "$scratch_dmg"
    trap - EXIT INT TERM
    echo "DMG: $(pwd)/$dmg"
}

# 用 Finder 脚本设置窗口大小、背景和三个图标的位置。失败不影响出包。
style_dmg_window() {
    osascript <<'FINDER_LAYOUT' || true
  tell application "Finder"
      tell disk "Tokei"
          open
          set toolbar visible of container window to false
          set statusbar visible of container window to false
          set current view of container window to icon view
          set bounds of container window to {200, 120, 860, 520}
          set iconOptions to icon view options of container window
          set arrangement of iconOptions to not arranged
          set icon size of iconOptions to 80
          set background picture of iconOptions to file ".background:bg.png"
          set position of item "安装说明.txt" of container window to {150, 310}
          set position of item "Tokei.app" of container window to {150, 175}
          set position of item "Applications" of container window to {510, 175}
          close
          open
          delay 1
          close
      end tell
  end tell
FINDER_LAYOUT
}

# 先客气地弹出（最多试 5 次，等 Finder 放手），不行再强制卸载。
eject_dmg() {
    local eject_cmd attempt
    eject_cmd=(hdiutil detach "$DEVICE")
    if command -v diskutil &>/dev/null; then eject_cmd=(diskutil eject "$DEVICE"); fi
    for attempt in 1 2 3 4 5; do
        sleep "1"
        if "${eject_cmd[@]}" >/dev/null 2>&1; then
            DEVICE=""
            return 0
        fi
    done
    hdiutil detach -force "$DEVICE" 2>/dev/null || true
    DEVICE=""
}

# 出错或中断时卸载设备、清掉临时文件。
cleanup_dmg() {
    if [ -n "${DEVICE:-}" ]; then
        hdiutil detach -force "$DEVICE" >/dev/null 2>&1 || true
        DEVICE=""
    fi
    rm -rf "${MOUNT_DIR:-}" "${TMP_DMG:-}" 2>/dev/null || true
}

if [ "${TOKEI_SKIP_DMG:-0}" != "1" ] && command -v hdiutil &>/dev/null; then
    make_dmg
fi
