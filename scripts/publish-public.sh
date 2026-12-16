#!/bin/bash
# 把本地 glass-redesign 同步到公开仓库 origin（ZhangJiShun/tokei）；加 --release 时再打安装包、发一个带安装包的发布页版本，
# 朋友的 App 每小时查这个发布页，查到更高的版本就在面板上提示（见 Updater.swift 的 updateRepo / releaseTag）。
#
# 用法：
#   scripts/publish-public.sh              只同步源码（快进推送，不强推，不动 main）
#   scripts/publish-public.sh --auto       需要发版时用这个（只在用户说「发版」时运行，改完不自动跑）：同步源码；这一批改动影响 App 的话，自动把 releaseTag 的末位加 1（v2.0.0 → v2.0.1）、
#                                          提交、备份到私有仓库，再打包并发布（朋友的 App 会提示并一键升级）；
#                                          只改了文档 / 测试 / 脚本就只同步源码，不发版
#   scripts/publish-public.sh --auto --now 同上，但忽略「每天最多发一次」（今天已经发过也再发一次）
#   scripts/publish-public.sh --release    同步源码 + 打包 + 发布页（标签 = Updater.swift 的 releaseTag，如 v2.0.1）；不自动加版本号
#   scripts/publish-public.sh --dry-run    只检查、只打印要做什么，什么都不推
#
# 前提：当前在 glass-redesign；私有仓库 private 已经备份到同一个提交（先备份、再公开）。
# 公开之前会拦住：密钥特征、个人邮箱、不是匿名邮箱的新提交、.env / 证书文件。
set -euo pipefail
cd "$(dirname "$0")/.."

BRANCH=glass-redesign
PUBLIC_REPO=ZhangJiShun/tokei
PRIVATE_REPO=ZhangJiShun/tokei-glass
RELEASE=0
DRY=0
AUTO=0
NOW=0
for arg in "$@"; do
    case "$arg" in
        --release) RELEASE=1 ;;
        --auto) AUTO=1 ;;
        --now) NOW=1 ;;
        --dry-run) DRY=1 ;;
        *) echo "未知参数: ${arg}（可用 --auto / --now / --release / --dry-run）" >&2; exit 2 ;;
    esac
done
die() { echo "停止: $*" >&2; exit 1; }

# ---------- 1. 前提 ----------
[ "$(git rev-parse --abbrev-ref HEAD)" = "$BRANCH" ] || die "当前不在 $BRANCH 分支"
case "$(git remote get-url origin)" in
    https://github.com/$PUBLIC_REPO|https://github.com/$PUBLIC_REPO.git) ;;
    *) die "origin 不是 $PUBLIC_REPO" ;;
esac

# ---------- 1.5 --auto：这一批改动影响 App 吗？影响就自动加发布序号并备份 ----------
UPDATER=Tokei/Sources/Tokei/Updater.swift
APP_PATHS=(Tokei/Sources Tokei/Package.swift Tokei/package.sh Tokei/AppIcon.icns \
           collector scripts/build-collector.sh pricing.json pricing_overrides.json doubaowork-quota.js scripts/sync-claude-sessions)
if [ "$AUTO" = 1 ]; then
    CUR_TAG="$(sed -nE 's/.*static let releaseTag = "(v[^"]+)".*/\1/p' "$UPDATER" | head -n 1)"
    [[ "$CUR_TAG" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "读不到 Updater.swift 里的 releaseTag"
    NEXT_TAG="v${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"
    LAST_TAG="$(gh api "repos/$PUBLIC_REPO/releases/latest" --jq .tag_name 2>/dev/null || true)"
    LAST_SHA=""
    [ -z "$LAST_TAG" ] || LAST_SHA="$(gh api "repos/$PUBLIC_REPO/commits/$LAST_TAG" --jq .sha 2>/dev/null || true)"
    NEED=1
    if [ -n "$LAST_SHA" ] && git cat-file -e "$LAST_SHA^{commit}" 2>/dev/null; then
        # 注意 git diff --quiet：没有差别返回 0
        if git diff --quiet "$LAST_SHA" HEAD -- "${APP_PATHS[@]}"; then NEED=0; fi
    fi
    # 每天最多发一次：今天（本机日期）已经发过就先攒着，等下一次改完再一起发；--now 可忽略
    if [ "$NEED" = 1 ] && [ "$NOW" != 1 ] && [ -n "$LAST_TAG" ]; then
        PUBLISHED_AT="$(gh api "repos/$PUBLIC_REPO/releases/latest" --jq .published_at 2>/dev/null || true)"
        if [ -n "$PUBLISHED_AT" ]; then
            LAST_DAY="$(date -r "$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$PUBLISHED_AT" +%s)" +%F)"
            if [ "$LAST_DAY" = "$(date +%F)" ]; then
                NEED=2
            fi
        fi
    fi
    if [ "$NEED" = 0 ]; then
        echo "上次发版（${LAST_TAG}）之后没有影响 App 的改动：只同步源码，不发版"
    elif [ "$NEED" = 2 ]; then
        echo "今天已经发过版（${LAST_TAG}）：这批改动先攒着，只同步源码，下一次改完（隔天起）一起发版；急着发就加 --now"
    else
        RELEASE=1
        if gh release view "$CUR_TAG" --repo "$PUBLIC_REPO" >/dev/null 2>&1; then
            [ "$DRY" = 1 ] && { echo "（--dry-run）会把 releaseTag 从 $CUR_TAG 改成 $NEXT_TAG 并提交"; } || {
                git diff --quiet -- "$UPDATER" || die "$UPDATER 有未提交的改动，先处理再发版"
                sed -i '' "s/static let releaseTag = \"$CUR_TAG\"/static let releaseTag = \"$NEXT_TAG\"/" "$UPDATER"
                git commit -q -m "发版 $NEXT_TAG

Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>" -- "$UPDATER"
                git push -q private "$BRANCH"
            }
        fi
    fi
fi

HEAD_SHA="$(git rev-parse HEAD)"
PRIVATE_SHA="$(git ls-remote private "refs/heads/$BRANCH" | cut -f1)"
[ "$PRIVATE_SHA" = "$HEAD_SHA" ] || die "私有仓库还没备份到当前提交（先推 private 再公开）"
[ "$(gh api "repos/$PRIVATE_REPO" --jq .visibility)" = "private" ] || die "$PRIVATE_REPO 不是私有仓库"
[ "$(gh api "repos/$PUBLIC_REPO" --jq .visibility)" = "public" ] || die "$PUBLIC_REPO 不是公开仓库，确认过目标再改脚本"

# ---------- 2. 公开前的安全检查（只看这次新公开的提交 + 整棵树） ----------
git fetch -q origin
NEW_COMMITS="$(git rev-list HEAD --not --remotes=origin)"
NEW_COUNT="$(printf '%s' "$NEW_COMMITS" | grep -c . || true)"
echo "这次会公开 $NEW_COUNT 个新提交"

if [ "$NEW_COUNT" -gt 0 ]; then
    # 只放行 GitHub 匿名邮箱；其他邮箱要写进本机 .git/info/publish-allowed-emails（每行一个，不入库、不公开）才放行
    ALLOWED_FILE="$(git rev-parse --git-path info/publish-allowed-emails)"
    BAD_EMAIL=""
    while read -r sha author_email committer_email; do
        ok=1
        for e in "$author_email" "$committer_email"; do
            case "$e" in
                *@users.noreply.github.com|noreply@github.com) ;;
                *) if [ -f "$ALLOWED_FILE" ] && grep -qxF "$e" "$ALLOWED_FILE"; then :; else ok=0; fi ;;
            esac
        done
        [ "$ok" = 1 ] || BAD_EMAIL="$BAD_EMAIL$sha $author_email $committer_email"$'\n'
    done < <(printf '%s\n' "$NEW_COMMITS" | xargs -n1 git log -1 --format='%h %ae %ce')
    [ -z "$BAD_EMAIL" ] || die "新提交里有未放行的邮箱，会泄露:
${BAD_EMAIL}（确认可以公开的话，写进 ${ALLOWED_FILE}）"
    SECRET_HITS="$(printf '%s\n' "$NEW_COMMITS" | xargs git log --no-walk -p \
        -G'((^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|BEGIN (RSA |OPENSSH |EC )?PRIVATE KEY|BEGIN (DSA) PRIVATE KEY)' \
        --format='%h' 2>/dev/null | grep -E '^[0-9a-f]{7,}$' || true)"
    [ -z "$SECRET_HITS" ] || die "新提交里有疑似密钥: $SECRET_HITS"
fi
FILE_HITS="$(git ls-files | grep -E '(^|/)\.env($|\.)|\.p12$|\.pem$|\.mobileprovision$' || true)"
[ -z "$FILE_HITS" ] || die "仓库里有证书 / 环境变量文件: $FILE_HITS"
MAIL_HITS="$(git grep -n -I -i -E '[A-Za-z0-9._%+-]+@(gmail|qq|163|outlook|icloud|hotmail)\.com' -- . ':!tests' ':!Tokei/Sources/TokeiUpdateSecurity' || true)"
[ -z "$MAIL_HITS" ] || die "文件里有个人邮箱:
$MAIL_HITS"
PATH_HITS="$(git grep -c -I '/Users/jason' -- . ':!tests' | wc -l | tr -d ' ')"
[ "$PATH_HITS" = "0" ] || echo "提示: $PATH_HITS 个文件里写着本机用户名路径 /Users/jason（只有用户名，没有邮箱，不拦）"

# ---------- 3. 要发布的版本号（先算好，免得推完才发现标签已存在） ----------
TAG="$(sed -nE 's/.*static let releaseTag = "(v[^"]+)".*/\1/p' Tokei/Sources/Tokei/Updater.swift | head -n 1)"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "读不到 Updater.swift 里的 releaseTag"
if [ "$RELEASE" = 1 ]; then
    # --auto 已经处理好版本号（需要时加 1），这里只给手动 --release 防止标签重复
    if [ "$AUTO" != 1 ] && gh release view "$TAG" --repo "$PUBLIC_REPO" >/dev/null 2>&1; then
        die "发布页 $TAG 已经存在：先把 Updater.swift 里的 releaseTag 加 1、提交、备份，再发版"
    fi
    echo "将发布: ${TAG}（带 Apple 芯片安装包）"
else
    # 源码里的 install.sh、README、Linux 配置命令都从最新发布页下载 tokei-collector.pyz；
    # 最新发布页还没有这个附件时只推源码，别人照说明装会下载失败，必须连发布页一起发
    LATEST_ASSETS="$(gh release view --repo "$PUBLIC_REPO" --json assets --jq '.assets[].name' 2>/dev/null || true)"
    printf '%s\n' "$LATEST_ASSETS" | grep -qx 'tokei-collector.pyz' \
        || die "最新发布页还没有 tokei-collector.pyz，只推源码会让安装说明下载失败：加 --release 一起发版"
fi

if [ "$DRY" = 1 ]; then
    echo "（--dry-run）检查通过，没有推送任何东西。"
    exit 0
fi

# ---------- 4. 推送源码（只快进，不强推） ----------
git push origin "$BRANCH"
[ "$(git ls-remote origin "refs/heads/$BRANCH" | cut -f1)" = "$HEAD_SHA" ] || die "推送后远端提交和本地不一致"
echo "源码已同步到 https://github.com/$PUBLIC_REPO/tree/$BRANCH"
[ "$RELEASE" = 1 ] || exit 0

# ---------- 5. 打包：从提交快照导出，在不含用户名的目录里编译，避免用户名写进二进制 ----------
WORK="$(mktemp -d /private/tmp/tokei-publish.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src"
git archive "$HEAD_SHA" | tar -x -C "$WORK/src"
(cd "$WORK/src/Tokei" && TOKEI_UPDATE_REPO="$PUBLIC_REPO" TOKEI_LOCAL_BUILD=1 TOKEI_ARCHS=arm64 \
    TOKEI_CODESIGN_IDENTITY=- TOKEI_APP_DIR="$WORK/app" ./package.sh > "$WORK/build.log" 2>&1) \
    || { tail -20 "$WORK/build.log" >&2; die "打包失败"; }
DMG_SRC="$WORK/src/Tokei/Tokei.dmg"
[ -f "$DMG_SRC" ] || die "没有生成 DMG"
# 扫个人信息：用户名、中文名、个人邮箱、本机证书名。唯一放行的是公开仓库名 ZhangJiShun/tokei（更新地址，有意写进去的）。
LEAKS="$(python3 - "$WORK/app/Tokei.app" <<'PY'
import os, re, sys
pat = re.compile(rb"(?i)(jason|zhangjishun(?!/tokei)|\xe5\xbc\xa0\xe7\xba\xaa\xe9\xa1\xba|[a-z0-9._%+-]+@(gmail|qq|163|126|outlook|icloud|hotmail|foxmail)\.com|moleGUI)")
for root, _, files in os.walk(sys.argv[1]):
    for name in files:
        path = os.path.join(root, name)
        if os.path.islink(path): continue
        m = pat.search(open(path, "rb").read())
        if m: print(f"{os.path.relpath(path, sys.argv[1])}: {m.group(0)[:40]!r}")
PY
)"
[ -z "$LEAKS" ] || die "安装包里发现个人信息，已中止（没有发布）:
$LEAKS"
DMG="$WORK/Tokei-Glass-$TAG-arm64.dmg"   # 文件名只用英文：GitHub 会把中文字符吞掉
cp "$DMG_SRC" "$DMG"

# ---------- 6. 发布页 ----------
PREV="$(gh release list --repo "$PUBLIC_REPO" --limit 1 --json tagName --jq '.[0].tagName' 2>/dev/null || true)"
# 更新内容 = 上次发版之后、影响 App 的提交标题（去掉「发版」这类内部提交）。所以提交标题要写给使用者看。
PREV_SHA=""
[ -z "$PREV" ] || PREV_SHA="$(gh api "repos/$PUBLIC_REPO/commits/$PREV" --jq .sha 2>/dev/null || true)"
if [ -n "$PREV_SHA" ] && git cat-file -e "$PREV_SHA^{commit}" 2>/dev/null; then
    CHANGES="$(git log "$PREV_SHA..HEAD" --no-merges --format='- %s' -- "${APP_PATHS[@]}" | grep -v -E '^- 发版 ' || true)"
else
    CHANGES="$(git log -15 --no-merges --format='- %s' -- "${APP_PATHS[@]}" | grep -v -E '^- 发版 ' || true)"
fi
[ -n "$CHANGES" ] || CHANGES="- 其他改进和修复"
{
    echo "## 这个版本改了什么"
    echo "$CHANGES"
    echo
    echo "## 怎么装"
    echo "下载下面的 .dmg，把 Tokei 拖进「应用程序」。第一次打开如果被拦，到「系统设置 → 隐私与安全性」点「仍要打开」。只支持 Apple 芯片的 Mac。"
} > "$WORK/notes.md"

# 单文件采集器随发布页一起放：其他设备开同步时从 releases/latest/download/ 下载它
COLLECTOR_PYZ="$WORK/app/Tokei.app/Contents/Resources/tokei-collector.pyz"
[ -f "$COLLECTOR_PYZ" ] || die "安装包里没有 tokei-collector.pyz"
gh release create "$TAG" "$DMG" "$COLLECTOR_PYZ" --repo "$PUBLIC_REPO" --target "$BRANCH" \
    --title "$TAG" --notes-file "$WORK/notes.md" --latest
LATEST="$(gh api "repos/$PUBLIC_REPO/releases/latest" --jq .tag_name)"
[ "$LATEST" = "$TAG" ] || die "发布后最新版本是 ${LATEST}，不是 ${TAG}"
echo "已发布: https://github.com/$PUBLIC_REPO/releases/tag/$TAG"
