#!/bin/bash
# 把「合并并装机」串成一条命令：检查 → 编译 → 全量测试 → 快进合并 → 推私有备份 → 装机 → 确认跑起来。
#
# 用法:
#   scripts/land.sh <分支>             在主检出（glass-redesign）上合并 <分支> 并装机
#   scripts/land.sh --dry-run <分支>   只做检查、编译和测试，不合并、不推送、不装机
#
# 步骤（任何一步失败就停下，不会并进主线）:
#   1 主检出工作区干净（只允许未跟踪的 .claude/ 和 docs/plans/）  2 主检出在 glass-redesign
#   3 上游残留检查  4 swift build  5 全量并行测试  6 git merge --ff-only
#   7 推到私有备份 private  8 scripts/dev-install.sh  9 确认 Tokei 起来且 last_usage.json 刷新
# 第 3、4、5 步在「待合并分支的代码」上跑（临时检出到缓存目录，跑完清掉）；因为是快进合并，
# 通过后并进主线的就是同一个提交（脚本合并的是锁定的提交，不是分支名）。公开仓只走 scripts/publish-public.sh，这里不碰。
#
# 环境变量: TOKEI_LAND_WAIT 第 9 步最长等待秒数，默认 180
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
COMMON="$(git -C "$HERE" rev-parse --path-format=absolute --git-common-dir)"
MAIN="$(dirname "$COMMON")"
MAIN_BRANCH="glass-redesign"
INSTALLED_BIN="${TOKEI_INSTALL_DIR:-/Applications}/Tokei.app/Contents/MacOS/Tokei"
USAGE_JSON="$HOME/.tokei/last_usage.json"
BUILD_CACHE="$HOME/Library/Caches/tokei-land-build"
WAIT="${TOKEI_LAND_WAIT:-180}"

DRY=0
BRANCH=""
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        -*) echo "未知参数: ${arg}（--help 看用法）" >&2; exit 1 ;;
        *) [ -z "$BRANCH" ] || { echo "只能给一个分支名" >&2; exit 1; }; BRANCH="$arg" ;;
    esac
done
[ -n "$BRANCH" ] || { echo "用法: scripts/land.sh [--dry-run] <分支>" >&2; exit 1; }

STEP="准备"
TMP_WT=""
cleanup() {
    if [ -n "$TMP_WT" ] && [ -d "$TMP_WT" ]; then
        git -C "$MAIN" worktree remove --force "$TMP_WT" >/dev/null 2>&1 || true
        [ ! -d "$TMP_WT" ] || rm -rf "$TMP_WT"
        git -C "$MAIN" worktree prune >/dev/null 2>&1 || true
    fi
    TMP_WT=""
}
trap cleanup EXIT
NOTE="主线没有被改动。"
fail() {
    echo "" >&2
    echo "!! 停在${STEP}。$1" >&2
    echo "   ${NOTE}" >&2
    exit 1
}
trap 'fail "命令意外失败，往上翻看具体报错。"' ERR

[ "$DRY" -eq 1 ] && echo "==> 演习模式：只检查，不合并、不推送、不装机"
echo "==> 主检出: ${MAIN}　待合并分支: $BRANCH"

STEP="准备阶段"
git -C "$MAIN" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null \
    || fail "本地没有分支 ${BRANCH}。"
[ "$BRANCH" != "$MAIN_BRANCH" ] || fail "待合并分支不能是 ${MAIN_BRANCH} 本身；只想重装请直接运行 scripts/dev-install.sh。"
TIP="$(git -C "$MAIN" rev-parse "refs/heads/$BRANCH")"

STEP="第 1 步：检查主检出工作区"
echo "==> 1/9 检查工作区"
check_clean() {
    local out line path
    out="$(git -C "$MAIN" status --porcelain --untracked-files=all)"
    DIRTY=""
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        path="${line:3}"
        case "$line" in
            "?? "*) case "$path" in .claude/*|docs/plans/*) continue ;; esac ;;
        esac
        DIRTY="${DIRTY}     ${line}"$'\n'
    done <<< "$out"
    if [ -n "$DIRTY" ]; then
        printf '%s' "$DIRTY" >&2
        fail "主检出有别的改动（上面列出）。先提交或让它的主人处理，再重新运行。"
    fi
}
check_clean

STEP="第 2 步：检查主检出分支"
echo "==> 2/9 检查当前分支"
CUR="$(git -C "$MAIN" rev-parse --abbrev-ref HEAD)"
[ "$CUR" = "$MAIN_BRANCH" ] || fail "主检出现在在 ${CUR}，不是 ${MAIN_BRANCH}。先切回 ${MAIN_BRANCH}。"
git -C "$MAIN" merge-base --is-ancestor HEAD "$TIP" \
    || fail "$BRANCH 不是 ${MAIN_BRANCH} 的直接后续，没法快进合并。先把 ${MAIN_BRANCH} 合进 $BRANCH 再来。"

git -C "$MAIN" fetch -q private "$MAIN_BRANCH" \
    || fail "拉取 private/${MAIN_BRANCH} 失败（多半是网络），没法确认私有备份没有本地缺的提交。"
git -C "$MAIN" merge-base --is-ancestor FETCH_HEAD "$TIP" \
    || fail "private/${MAIN_BRANCH} 上有本地没有的提交，合并后推送和装机都会被拒。先把它合进来再运行。"

# 在待合并分支的代码上做检查：临时检出（分离头），不动主检出的工作区。
TMP_WT="$(mktemp -d "${TMPDIR:-/tmp}/tokei-land.XXXXXX")"
git -C "$MAIN" worktree add --detach --quiet "$TMP_WT" "$TIP"

STEP="第 3 步：上游残留检查"
echo "==> 3/9 上游残留检查"
(cd "$TMP_WT" && python3 scripts/upstream_residue.py --check) \
    || fail "上游残留变多了。把新增的上游代码改写掉；不要直接改基线。"

STEP="第 4 步：编译"
echo "==> 4/9 swift build"
mkdir -p "$BUILD_CACHE"
swift build --package-path "$TMP_WT/Tokei" --scratch-path "$BUILD_CACHE" \
    || fail "编译失败，按上面的报错修。"

STEP="第 5 步：全量测试"
echo "==> 5/9 全量并行测试"
(cd "$TMP_WT" && python3 scripts/test-parallel.py) \
    || fail "测试没全过，失败模块的报错在上面。"

cleanup  # 装机脚本会检查其他工作目录是否有未提交改动，临时检出别留到那时

if [ "$DRY" -eq 1 ]; then
    echo ""
    echo "==> 演习通过：检查、编译、测试都没问题。真正合并请去掉 --dry-run。（没有合并、推送或装机）"
    exit 0
fi

STEP="第 6 步：快进合并"
echo "==> 6/9 git merge --ff-only $BRANCH"
check_clean   # 测试期间主检出可能又被改动，合并前再查一次
git -C "$MAIN" merge --ff-only "$TIP" \
    || fail "快进合并失败。"

# 合并之后的失败：主线已经包含新代码，要说清楚。
NOTE="注意：${MAIN_BRANCH} 已经包含 ${BRANCH}（${TIP:0:7}）；要撤销请用 git revert，不要改写历史。"
STEP="第 7 步：推私有备份"
echo "==> 7/9 推到 private"
git -C "$MAIN" push -q private "$MAIN_BRANCH" \
    || fail "推 private 失败（可能是网络或私有仓有新提交）。代码已在本地主线，网络好了手动推：git push private ${MAIN_BRANCH}。"

STEP="第 8 步：装机"
echo "==> 8/9 装机"
"$MAIN/scripts/dev-install.sh" \
    || fail "装机失败。代码已合并并备份；旧版本在 ~/.tokei-dev-backups，可 scripts/dev-install.sh --rollback 回退。"

STEP="第 9 步：确认 Tokei 跑起来"
echo "==> 9/9 确认 Tokei 在运行、last_usage.json 已刷新（最多等 ${WAIT} 秒）"
STARTED="$(date +%s)"   # 装机完成之后才开始计时，刷新必须发生在这之后
DEADLINE=$((STARTED + WAIT))
UP=0
FRESH=0
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
    UP=0
    FRESH=0
    pgrep -f "$INSTALLED_BIN" >/dev/null 2>&1 && UP=1
    if [ -f "$USAGE_JSON" ] && [ "$(stat -f %m "$USAGE_JSON")" -ge "$STARTED" ]; then FRESH=1; fi
    [ "$UP" -eq 1 ] && [ "$FRESH" -eq 1 ] && break
    sleep 3
done
[ "$UP" -eq 1 ] || fail "装机后没看到 Tokei 进程。手动打开 App 看看；不行就 scripts/dev-install.sh --rollback。"
[ "$FRESH" -eq 1 ] || fail "Tokei 起来了，但 ${WAIT} 秒内 last_usage.json 没刷新。打开 App 看是否正常；不行就 scripts/dev-install.sh --rollback。"

echo ""
echo "==> 完成：$BRANCH 已并入 ${MAIN_BRANCH}、已推送 private、已装机，Tokei 正常运行。"
