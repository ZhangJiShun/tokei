#!/bin/bash
# 本地开发一键安装：编译 → 打包 .app → 退出正在运行的 Tokei → 备份并替换已安装的 → 重新打开。
# 不用再手动开 DMG 拖进应用程序。
#
# 用法:
#   scripts/dev-install.sh               编译并安装（约 1 分钟，之后改动只重编译变了的部分）
#   scripts/dev-install.sh --no-launch   装好但不自动打开
#   scripts/dev-install.sh --rollback    回到上一次被替换掉的那个版本
#
# 环境变量（都有默认值，一般不用设）:
#   TOKEI_INSTALL_DIR       装到哪里，默认 /Applications
#   TOKEI_BACKUP_DIR        旧版本备份目录，默认 ~/.tokei-dev-backups
#   TOKEI_BACKUP_KEEP       备份目录里最多留几个旧版本，默认 10；多出来的（最旧的）移到废纸篓，不直接删除
#   TOKEI_DEV_BUILD_DIR     构建目录，默认 ~/Library/Caches/tokei-dev-build（保留编译缓存，不碰仓库里的 Tokei.app）
#   TOKEI_ARCHS             默认 arm64（只编 Apple 芯片，快一倍；要通用二进制设成 "arm64 x86_64"）
#   TOKEI_CODESIGN_IDENTITY 签名证书名；不设时自动找名为「Tokei Local Dev」的本地证书，找不到就 ad-hoc
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_DIR="${TOKEI_INSTALL_DIR:-/Applications}"
BACKUP_DIR="${TOKEI_BACKUP_DIR:-$HOME/.tokei-dev-backups}"
BACKUP_KEEP="${TOKEI_BACKUP_KEEP:-10}"
BUILD_DIR="${TOKEI_DEV_BUILD_DIR:-$HOME/Library/Caches/tokei-dev-build}"
IDENTITY_NAME="Tokei Local Dev"
INSTALLED="$INSTALL_DIR/Tokei.app"
LAUNCH=1
ROLLBACK=0

for arg in "$@"; do
    case "$arg" in
        --no-launch) LAUNCH=0 ;;
        --rollback) ROLLBACK=1 ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *) echo "未知参数: ${arg}（--help 看用法）" >&2; exit 1 ;;
    esac
done

# 只退出「装在 INSTALL_DIR 里的那个」Tokei：先温和地请它退出，5 秒后还在就强制结束。
quit_installed() {
    local pids
    pids="$(pgrep -f "$INSTALLED/Contents/MacOS/Tokei" || true)"
    [ -n "$pids" ] || return 0
    echo "==> 退出正在运行的 Tokei"
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sleep 0.5
        pgrep -f "$INSTALLED/Contents/MacOS/Tokei" >/dev/null || return 0
    done
    # shellcheck disable=SC2086
    kill -KILL $pids 2>/dev/null || true
    sleep 0.5
}

version_of() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$1/Contents/Info.plist" 2>/dev/null || echo "unknown"; }

# 备份目录只留最近 BACKUP_KEEP 个（按修改时间，和 --rollback 选「最近一个」的口径一致），
# 更旧的移到废纸篓：每次安装都备份一份，不清理的话会无限增长（曾攒到 150 多个、2.6G）。
prune_backups() {
    case "$BACKUP_KEEP" in ''|*[!0-9]*) echo "TOKEI_BACKUP_KEEP 必须是非负整数" >&2; return 0 ;; esac
    [ -d "$BACKUP_DIR" ] || return 0
    local trash="$HOME/.Trash" moved=0 old
    mkdir -p "$trash"
    while IFS= read -r old; do
        [ -n "$old" ] || continue
        local name dest
        name="$(basename "$old")"
        dest="$trash/$name"
        [ -e "$dest" ] && dest="$trash/${name%.app}-$$-$moved.app"
        mv "$old" "$dest"
        moved=$((moved + 1))
    done < <(ls -1dt "$BACKUP_DIR"/Tokei-*.app 2>/dev/null | tail -n +$((BACKUP_KEEP + 1)))
    [ "$moved" -eq 0 ] || echo "==> 备份目录只留最近 $BACKUP_KEEP 个，$moved 个更旧的已移到废纸篓"
}

launch_app() {
    if [ "$LAUNCH" -eq 1 ]; then
        echo "==> 打开 Tokei"
        open "$INSTALLED"
    fi
}

# ---------- 回退 ----------
if [ "$ROLLBACK" -eq 1 ]; then
    latest="$(ls -1dt "$BACKUP_DIR"/Tokei-*.app 2>/dev/null | grep -v '/Tokei-replaced-by-rollback-' | head -n 1 || true)"
    [ -n "$latest" ] || { echo "没有可回退的备份（$BACKUP_DIR 里没有 Tokei-*.app）" >&2; exit 1; }
    quit_installed
    if [ -d "$INSTALLED" ]; then
        mkdir -p "$BACKUP_DIR"
        mv "$INSTALLED" "$BACKUP_DIR/RolledBack-$(version_of "$INSTALLED")-$(date +%Y%m%d-%H%M%S).app"
    fi
    mv "$latest" "$INSTALLED"
    echo "==> 已回退到 $(version_of "$INSTALLED")（来自 ${latest}）"
    prune_backups
    launch_app
    exit 0
fi

# ---------- 编译 ----------
echo "==> 同步源码到构建目录: $BUILD_DIR"
mkdir -p "$BUILD_DIR"
rsync -a --delete \
    --exclude .build --exclude Tokei.app --exclude Tokei.dmg --exclude latest.json --exclude dmg_background.png \
    "$REPO/Tokei/" "$BUILD_DIR/Tokei/"
cp "$REPO/pricing.json" "$REPO/pricing_overrides.json" "$REPO/usage.30s.py" "$REPO/doubaowork-quota.js" "$BUILD_DIR/"
# package.sh 会把会话同步脚本打进安装包（Contents/Resources），这里要一起带过去。
mkdir -p "$BUILD_DIR/scripts"
cp "$REPO/scripts/sync-claude-sessions" "$BUILD_DIR/scripts/"

# 签名：有稳定的本地证书就用它——这样每次重编译签名不变，钥匙串里存的 Provider 密钥不用重新保存；
# 没有就退回 ad-hoc（每次编译签名都会变，可能要重新保存密钥）。
if [ -z "${TOKEI_CODESIGN_IDENTITY:-}" ]; then
    if security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY_NAME\""; then
        export TOKEI_CODESIGN_IDENTITY="$IDENTITY_NAME"
    else
        export TOKEI_CODESIGN_IDENTITY="-"
        echo "!! 没找到「${IDENTITY_NAME}」证书，用 ad-hoc 签名：每次重装后可能要重新保存 Provider 密钥。"
        echo "   一次性解决办法见 AGENTS.md 的「本地签名证书」。"
    fi
fi
echo "==> 编译并打包（签名: ${TOKEI_CODESIGN_IDENTITY}，架构: ${TOKEI_ARCHS:-arm64}）"
(cd "$BUILD_DIR/Tokei" && TOKEI_UPDATE_REPO="${TOKEI_UPDATE_REPO:-cclank/tokei}" TOKEI_LOCAL_BUILD=1 TOKEI_APP_DIR="$BUILD_DIR/Tokei" TOKEI_SKIP_DMG=1 TOKEI_ARCHS="${TOKEI_ARCHS:-arm64}" ./package.sh)

NEW_APP="$BUILD_DIR/Tokei/Tokei.app"
[ -d "$NEW_APP" ] || { echo "没有生成 ${NEW_APP}，打包失败" >&2; exit 1; }
codesign --verify --deep --strict "$NEW_APP"

# ---------- 安装（旧版本先备份；备份超过 BACKUP_KEEP 个时最旧的移到废纸篓） ----------
quit_installed
backup=""
if [ -d "$INSTALLED" ]; then
    mkdir -p "$BACKUP_DIR"
    backup="$BACKUP_DIR/Tokei-$(version_of "$INSTALLED")-$(date +%Y%m%d-%H%M%S).app"
    mv "$INSTALLED" "$backup"
    echo "==> 旧版本已备份到 $backup"
fi
mkdir -p "$INSTALL_DIR"
if ! ditto "$NEW_APP" "$INSTALLED"; then
    echo "!! 安装失败，正在恢复旧版本" >&2
    if [ -e "$INSTALLED" ]; then
        mkdir -p "$HOME/.Trash"
        mv "$INSTALLED" "$HOME/.Trash/Tokei-failed-$$.app" 2>/dev/null || true
    fi
    if [ -n "$backup" ] && [ -d "$backup" ]; then
        mv "$backup" "$INSTALLED"
    fi
    exit 1
fi
[ -z "$backup" ] || prune_backups
xattr -cr "$INSTALLED" 2>/dev/null || true
codesign --verify --deep --strict "$INSTALLED"
echo "==> 已安装 Tokei $(version_of "$INSTALLED") 到 $INSTALLED"
echo "    回退: scripts/dev-install.sh --rollback"
launch_app
