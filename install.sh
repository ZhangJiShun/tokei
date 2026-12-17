#!/usr/bin/env bash
# Tokei 采集器：在另一台设备上一键部署，把它的用量快照同步进共享的 Git 仓库。
# 用法：curl -sL <地址>/install.sh | bash -s -- --repo <同步仓库地址> --name <设备名>
set -e

usage() {
    echo "用法: install.sh --repo <同步仓库地址> --name <设备名> [--interval <分钟>]"
    echo "  --repo      同步用的 Git 仓库地址（必填）"
    echo "  --name      设备名，默认取本机主机名"
    echo "  --interval  多久同步一次，单位分钟，默认 30"
}

REPO=""
NAME=""
INTERVAL=30

while [ $# -gt 0 ]; do
    case "$1" in
        --repo)     REPO="$2";     shift 2 ;;
        --name)     NAME="$2";     shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        *) echo "不认识的参数: $1" >&2; exit 1 ;;
    esac
done

case "$INTERVAL" in
    ''|*[!0-9]*) echo "同步间隔必须是 1 到 59 分钟" >&2; exit 1 ;;
esac
if [ "$INTERVAL" -lt 1 ] || [ "$INTERVAL" -gt 59 ]; then
    echo "同步间隔必须是 1 到 59 分钟" >&2
    exit 1
fi

if [ -z "$REPO" ]; then
    usage
    exit 1
fi

[ -n "$NAME" ] || NAME=$(hostname -s)

echo "=== 安装 Tokei 采集器 ==="
echo "  同步仓库: $REPO"
echo "  设备名:   $NAME"
echo "  同步间隔: ${INTERVAL} 分钟"
echo ""

# 1. 准备本地目录
TOKEI_DIR="$HOME/.tokei"
SYNC_DIR="$TOKEI_DIR/sync"
mkdir -p "$TOKEI_DIR"

# 2. 取得同步仓库：已有就更新，没有就克隆
if [ -d "$SYNC_DIR/.git" ]; then
    echo "[✓] 同步仓库已经在本机"
    # 用 -C 而不是 cd 进去：后面的 python3 不能在同步仓库里运行，
    # 否则别的设备推上来的同名模块会被导入执行
    git -C "$SYNC_DIR" pull -q
else
    echo "[·] 正在克隆同步仓库..."
    git clone "$REPO" "$SYNC_DIR"
fi

# 3. 下载采集器（发布页上的单文件包）；价格文件有现成的就带上，没有则用采集器内置价
echo "[·] 正在下载采集器..."
curl -fsSL https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz -o "$TOKEI_DIR/tokei-collector.pyz"
echo "[✓] 采集器已下载: tokei-collector.pyz"
for fname in pricing.json pricing_overrides.json; do
    dst="$TOKEI_DIR/$fname"
    if [ -f "$dst" ]; then
        echo "[✓] $fname 本机已有，保留"
    elif [ -f "$SYNC_DIR/$fname" ]; then
        cp "$SYNC_DIR/$fname" "$dst"
        echo "[✓] $fname 取自同步仓库"
    elif [ -f "$(dirname "$0")/$fname" ]; then
        cp "$(dirname "$0")/$fname" "$dst"
        echo "[✓] $fname 取自安装脚本所在目录"
    else
        echo "[!] 没找到 $fname，请手动复制到 $dst"
    fi
done

# 4. 探测 zstd 解码能力（只探测，不改系统 Python，也不装包）。
# 不能用 -I：zstandard 可能装在用户目录，-I 会看不见它；
# 所以先自己把当前目录从模块搜索路径里去掉，再导入。
if python3 - >/dev/null 2>&1 <<'PY'
import sys
sys.path[:] = [p for p in sys.path if p not in ("", ".")]
try:
    from compression import zstd
except ImportError:
    import zstandard
PY
then
    echo "[✓] zstd 解码已可用"
else
    echo "[!] 本机没有 zstd 解码器，OpenClaw 的压缩事件暂时跳过"
    echo "    可以改用 Python 3.14 以上，或者手动建一个独立环境："
    echo "    python3 -m venv \"$TOKEI_DIR/venv\""
    echo "    \"$TOKEI_DIR/venv/bin/python\" -m pip install zstandard"
    echo "    装好后用这个解释器运行采集器，并把同步脚本里的 python3 换成它。"
fi

# 5. 写入配置文件
python3 -I - "$SYNC_DIR" "$NAME" "$INTERVAL" > "$TOKEI_DIR/config.json" <<'PY'
import json
import sys

json.dump({
    "sync_dir": sys.argv[1],
    "device_id": sys.argv[2],
    "auto_sync": True,
    "sync_interval": int(sys.argv[3]),
}, sys.stdout, ensure_ascii=False, indent=2)
print()
PY
echo "[✓] 配置已写入 $TOKEI_DIR/config.json"

# 6. 生成同步脚本
SYNC_SCRIPT="$TOKEI_DIR/sync.sh"
cat > "$SYNC_SCRIPT" <<'SYNCEOF'
#!/usr/bin/env bash
# 只提交本机快照；同步仓库里有任何其他改动就停下，不上传、不覆盖。
set -euo pipefail
TOKEI="$HOME/.tokei"
cd "$TOKEI/sync"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$TOKEI/sync.lock"
    flock -n 9 || exit 0
fi
device_id=$(python3 -I -c 'import json,os;print(json.load(open(os.path.expanduser("~/.tokei/config.json"))).get("device_id",""))')
[ -n "$device_id" ] || { echo "Tokei sync: config.json 缺少 device_id" >&2; exit 1; }
device_file="$device_id.json"
stop_if_other_changes() {
    local others
    others=$(git -c core.quotePath=false status --porcelain=v1 --untracked-files=all -- . ":(exclude,literal)$device_file")
    if [ -n "$others" ]; then
        echo "Tokei sync: 同步仓库有本机快照以外的改动，已停止（未提交、未覆盖）：" >&2
        echo "$others" >&2
        exit 1
    fi
}
stop_if_other_changes
python3 "$TOKEI/tokei-collector.pyz" --json >/dev/null
[ -f "$device_file" ] || { echo "Tokei sync: 没有生成本机快照 $device_file" >&2; exit 1; }
stop_if_other_changes
git add -- ":(literal)$device_file"
git diff --cached --quiet || git commit -q --only -m "tokei sync $device_id" -- ":(literal)$device_file"
for attempt in 1 2 3; do
    git fetch -q origin main
    if ! git rebase -q origin/main; then
        git rebase --abort 2>/dev/null || true
        exit 1
    fi
    git push -q origin HEAD:main && exit 0
    sleep "$attempt"
done
exit 1
SYNCEOF
chmod +x "$SYNC_SCRIPT"
echo "[✓] 同步脚本已生成: $SYNC_SCRIPT"

# 7. 登记定时任务（先去掉旧的同名任务，再加新的）
CRON_LINE="*/$INTERVAL * * * * $SYNC_SCRIPT >/dev/null 2>&1"
(crontab -l 2>/dev/null | grep -v "tokei/sync.sh"; echo "$CRON_LINE") | crontab -
echo "[✓] 定时任务已设置：每 ${INTERVAL} 分钟同步一次"

echo ""
echo "=== 安装完成 ==="
echo "  手动同步: bash $SYNC_SCRIPT"
echo "  查看快照: cat $SYNC_DIR/$NAME.json | python3 -m json.tool | head -5"
echo ""

# 8. 马上同步一次，确认权限和网络没问题
if bash "$SYNC_SCRIPT"; then
    echo "[✓] 首次同步成功"
else
    echo "[!] 首次同步失败，请检查 Git 权限"
fi
