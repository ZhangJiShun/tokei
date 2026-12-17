#! /usr/bin/env bash
# 在另一台电脑上安装 Tokei 采集器：定时把本机的用量快照推送到共用的 Git 仓库。
# 示例：curl -sL <地址>/install.sh | bash -s -- --repo <仓库地址> --name <设备名>
set -o errexit
COLLECTOR_URL="https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz"
TOKEI_DIR="$HOME/.tokei"
sync_dir="$TOKEI_DIR/sync"
sync_script="$TOKEI_DIR/sync.sh"
repo_url=""
device_name=""
minutes=30
show_usage() {
    cat <<'EOF'
用法: install.sh --repo <同步仓库地址> --name <设备名> [--interval <分钟>]
  --repo      同步用的 Git 仓库地址（必填）
  --name      设备名，不填就用本机主机名
  --interval  每隔几分钟同步一次，默认 30
EOF
}
fail_interval() { echo "同步间隔必须是 1 到 59 分钟" >&2; exit 1; }
# 读取并检查命令行参数
read_options() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --repo)     repo_url="$2";    shift 2 ;;
            --name)     device_name="$2"; shift 2 ;;
            --interval) minutes="$2";     shift 2 ;;
            *)
                echo "不认识的参数: $1" >&2
                exit 1
                ;;
        esac
    done
    [[ "$minutes" =~ ^[0-9]+$ ]] || fail_interval
    (( 10#$minutes >= 1 && 10#$minutes <= 59 )) || fail_interval
    [ -n "$repo_url" ] || { show_usage; exit 1; }
    [ -n "$device_name" ] || device_name=$(hostname -s)
}
# 同步仓库：本机已有就更新，没有就克隆
fetch_sync_repo() {
    [ -d "$sync_dir/.git" ] && {
        echo "[✓] 同步仓库已经在本机"
        # 这里用 git -C，不要先 cd 进仓库：之后运行的 python3 若在仓库目录里，
        # 会把别的设备推上来的同名文件当模块导入并执行。
        git -C "$sync_dir" pull -q
        return 0
    }
    echo "[·] 正在克隆同步仓库..."
    git clone "$repo_url" "$sync_dir"
}
# 价格文件的来源顺序：本机已有 > 同步仓库 > 脚本所在目录；都没有就提示手动放，
# 采集器会退回内置价格。
copy_price_file() {
    local file="$1"
    local target="$TOKEI_DIR/$file"
    local script_dir
    script_dir=$(dirname "$0")
    [ -f "$target" ] && { echo "[✓] $file 本机已有，保留"; return 0; }
    [ -f "$sync_dir/$file" ] && {
        cp "$sync_dir/$file" "$target"
        echo "[✓] $file 取自同步仓库"
        return 0
    }
    [ -f "$script_dir/$file" ] && {
        cp "$script_dir/$file" "$target"
        echo "[✓] $file 取自安装脚本所在目录"
        return 0
    }
    echo "[!] 没找到 $file，请手动复制到 $target"
}
install_collector() {
    echo "[·] 正在下载采集器..."
    curl -fsSL "$COLLECTOR_URL" -o "$TOKEI_DIR/tokei-collector.pyz"
    echo "[✓] 采集器已下载: tokei-collector.pyz"
    copy_price_file pricing.json
    copy_price_file pricing_overrides.json
}
write_config() {
    python3 -I - "$sync_dir" "$device_name" "$minutes" > "$TOKEI_DIR/config.json" <<'CONFIG_PY'
import json, sys

sync_dir, device_id, minutes = sys.argv[1], sys.argv[2], int(sys.argv[3])
config = dict(sync_dir=sync_dir, device_id=device_id, auto_sync=True, sync_interval=minutes)
json.dump(config, sys.stdout, ensure_ascii=False, indent=2)
sys.stdout.write("\n")
CONFIG_PY
    echo "[✓] 配置已写入 $TOKEI_DIR/config.json"
}
write_sync_script() {
    cat > "$sync_script" <<'TOKEI_SYNC_SCRIPT_EOF'
#! /usr/bin/env bash
# 只提交本机的快照文件；同步仓库里出现任何别的改动就停下，不上传也不覆盖。
set -o errexit -o nounset -o pipefail
tokei_home="$HOME/.tokei"
cd "$tokei_home/sync"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$tokei_home/sync.lock"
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
python3 "$tokei_home/tokei-collector.pyz" --json >/dev/null
[ -f "$device_file" ] || { echo "Tokei sync: 没有生成本机快照 $device_file" >&2; exit 1; }
stop_if_other_changes
git add -- ":(literal)$device_file"
git diff --cached --quiet || git commit -q --only -m "tokei sync $device_id" -- ":(literal)$device_file"
for attempt in 1 2 3
do
    git fetch -q origin main
    if ! git rebase -q origin/main; then
        git rebase --abort 2>/dev/null || true
        exit 1
    fi
    git push -q origin HEAD:main && exit 0
    sleep "$attempt"
done
echo "Tokei sync: 推送重试 3 次仍然失败" >&2
exit "1"
TOKEI_SYNC_SCRIPT_EOF
    chmod +x "$sync_script"
    echo "[✓] 同步脚本已生成: $sync_script"
}
# 登记定时任务：先清掉旧的，再写新的
register_cron() {
    local entry="*/$minutes * * * * $sync_script >/dev/null 2>&1"
    (crontab -l 2>/dev/null | grep -v "tokei/sync.sh"; echo "$entry") | crontab -
    echo "[✓] 定时任务已设置：每 ${minutes} 分钟同步一次"
}
# 立刻同步一次，确认权限和网络都通
first_sync() {
    if bash "$sync_script"; then
        echo "[✓] 首次同步成功"
    else
        echo "[!] 首次同步失败，请检查 Git 权限"
    fi
}
read_options "$@"
printf '%s\n' \
    "=== 安装 Tokei 采集器 ===" \
    "  同步仓库: $repo_url" \
    "  设备名:   $device_name" \
    "  同步间隔: ${minutes} 分钟" \
    ""
mkdir -p "$TOKEI_DIR"
fetch_sync_repo
install_collector

# 4. 检查 zstd 解码能力
# 只检查有没有 zstd 解码能力，不改系统 Python、不装任何包。
# 不加 -I，因为 zstandard 可能装在用户目录里；改为先把当前目录从搜索路径里剔除再导入。
zstd_available() {
    python3 - >/dev/null 2>&1 <<'PROBE'
import sys
sys.path[:] = [p for p in sys.path if p not in ("", ".")]
import importlib
for name in ("compression.zstd", "zstandard"):
    try:
        importlib.import_module(name)
        break
    except ImportError:
        continue
else:
    raise SystemExit(1)
PROBE
}
report_zstd() {
    if zstd_available; then
        echo "[✓] zstd 解码已可用"
        return 0
    fi
    echo "[!] 本机没有 zstd 解码器，OpenClaw 的压缩事件暂时跳过"
    echo "    可以改用 Python 3.14 以上，或者手动建一个独立环境："
    echo "    python3 -m venv \"$TOKEI_DIR/venv\""
    echo "    \"$TOKEI_DIR/venv/bin/python\" -m pip install zstandard"
    echo "    装好后用这个解释器运行采集器，并把同步脚本里的 python3 换成它。"
}
report_zstd

# 5. 写配置、同步脚本、定时任务，并立刻同步一次
write_config
write_sync_script
register_cron
printf '%s\n' \
    "" \
    "=== 安装完成 ===" \
    "  手动同步: bash $sync_script" \
    "  查看快照: cat $sync_dir/$device_name.json | python3 -m json.tool | head -5" \
    ""
first_sync
