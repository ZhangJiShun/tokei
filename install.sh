#!/usr/bin/env bash
# Tokei Collector — 远程设备一键部署
# 用法: curl -sL <url>/install.sh | bash -s -- --repo <git-repo-url> --name <device-name>
set -e

REPO=""
NAME=""
INTERVAL=30
SCRIPT_URL=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --repo) REPO="$2"; shift 2 ;;
        --name) NAME="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        *) echo "未知参数: $1"; exit 1 ;;
    esac
done

if ! [[ "$INTERVAL" =~ ^[0-9]+$ ]] || [ "$INTERVAL" -lt 1 ] || [ "$INTERVAL" -gt 59 ]; then
    echo "同步间隔必须是 1 到 59 分钟" >&2
    exit 1
fi

if [ -z "$REPO" ]; then
    echo "用法: install.sh --repo <git-repo-url> --name <device-name>"
    echo "  --repo      同步 Git 仓库地址(必填)"
    echo "  --name      设备名(默认: hostname)"
    echo "  --interval  同步间隔分钟(默认: 30)"
    exit 1
fi

[ -z "$NAME" ] && NAME=$(hostname -s)

echo "=== Tokei Collector 安装 ==="
echo "  仓库: $REPO"
echo "  设备: $NAME"
echo "  间隔: ${INTERVAL}m"
echo ""

# 1. 创建目录
TOKEI_DIR="$HOME/.tokei"
SYNC_DIR="$TOKEI_DIR/sync"
mkdir -p "$TOKEI_DIR"

# 2. 克隆同步仓库
if [ -d "$SYNC_DIR/.git" ]; then
    echo "[✓] 同步仓库已存在"
    git -C "$SYNC_DIR" pull -q   # 不 cd 进去：后面的 python3 不能在同步仓库里运行（会导入别的设备推上来的同名模块）
else
    echo "[·] 克隆同步仓库..."
    git clone "$REPO" "$SYNC_DIR"
fi

# 3. 下载采集器（发布页附件，单文件），价格文件有就带上（没有时采集器用内置价）
echo "[·] 下载采集器..."
curl -fsSL https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz -o "$TOKEI_DIR/tokei-collector.pyz"
echo "[✓] tokei-collector.pyz"
for fname in pricing.json pricing_overrides.json; do
    dst="$TOKEI_DIR/$fname"
    if [ -f "$dst" ]; then
        echo "[✓] $fname 已存在"
    elif [ -f "$SYNC_DIR/$fname" ]; then
        cp "$SYNC_DIR/$fname" "$dst"
        echo "[✓] $fname 从同步仓库复制"
    elif [ -f "$(dirname "$0")/$fname" ]; then
        cp "$(dirname "$0")/$fname" "$dst"
        echo "[✓] $fname 从本地复制"
    else
        echo "[!] 请手动复制 $fname 到 $dst"
    fi
done

# 4. 检测现有解码能力；安装器不修改系统 Python 或安装包。
# 不用 -I：zstandard 可能装在用户目录里，-I 会看不到它；改为自己先把当前目录移出搜索路径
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
    echo "[!] 缺少 zstd 解码器：OpenClaw 压缩事件暂时跳过"
    echo "    可使用 Python 3.14+，或手动创建隔离环境："
    echo "    python3 -m venv \"$TOKEI_DIR/venv\""
    echo "    \"$TOKEI_DIR/venv/bin/python\" -m pip install zstandard"
    echo "    安装后请用该隔离解释器运行采集器，并相应调整同步脚本的 python3。"
fi

# 5. 写配置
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

# 6. 创建同步脚本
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
echo "[✓] 同步脚本: $SYNC_SCRIPT"

# 7. 添加 crontab
CRON_LINE="*/$INTERVAL * * * * $SYNC_SCRIPT >/dev/null 2>&1"
(crontab -l 2>/dev/null | grep -v "tokei/sync.sh"; echo "$CRON_LINE") | crontab -
echo "[✓] Cron 已配置: 每 ${INTERVAL} 分钟同步"

echo ""
echo "=== 安装完成 ==="
echo "  首次同步: bash $SYNC_SCRIPT"
echo "  查看状态: cat $SYNC_DIR/$NAME.json | python3 -m json.tool | head -5"
echo ""

# 8. 立即执行一次
bash "$SYNC_SCRIPT" && echo "[✓] 首次同步成功" || echo "[!] 首次同步失败,请检查 Git 权限"
