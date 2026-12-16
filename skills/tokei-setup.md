# Tokei 多设备同步：一步步配置

引导用户把多台设备的 Tokei 用量汇到同一处。

## 什么时候用

用户说「setup tokei」「配置 tokei 同步」「tokei sync setup」「设置用量同步」之类的话时使用。

## 先了解一下结构

- 每台设备各自运行 `tokei-collector.pyz`，把本机 AI 用量写成 `<device_id>.json`。
- 所有设备共用一个**私有 Git 仓库**，本机路径固定是 `~/.tokei/sync/`，各设备的 json 都放在里面。
- Mac 上由 Tokei.app 汇总并展示所有设备的数据；Linux 或远程服务器靠 crontab 定时采集并推送。
- 采集器是发布页附件，地址 `https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz`。

## 操作步骤

逐步检查，已经完成的直接跳过。

### 1. 看看环境齐不齐

```bash
which git >/dev/null 2>&1 && echo "✅ git" || echo "❌ git"
which python3 >/dev/null 2>&1 && echo "✅ python3" || echo "❌ python3"
which gh >/dev/null 2>&1 && echo "✅ gh CLI" || echo "⚠️ gh CLI 未安装(可选，手动配置也行)"
[ -d ~/.tokei/sync/.git ] && echo "✅ 同步仓库已存在" || echo "⏳ 同步仓库未配置"
[ -f ~/.tokei/config.json ] && echo "✅ 本机配置存在" || echo "⏳ 本机未配置"
crontab -l 2>/dev/null | grep -q tokei && echo "✅ crontab 已配置" || echo "⏳ crontab 未配置"
```

缺 git 或 python3 就先请用户装好，再继续。

### 2. 下载采集器

```bash
mkdir -p ~/.tokei
curl -fsSL https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz -o ~/.tokei/tokei-collector.pyz \
  && echo "✅ 采集脚本已安装" || echo "❌ 下载采集脚本失败，检查网络后重试，不要继续后面的步骤"
```

### 3. 准备同步仓库

先判断是哪种情况。

**情况 A：这是第一台设备，仓库还没有。**

```bash
# 装了 gh 的话
gh repo create tokei-sync --private
git clone $(gh repo view tokei-sync --json sshUrl -q .sshUrl) ~/.tokei/sync

# 没装 gh：请用户先在 GitHub 上手动建一个私有仓库 tokei-sync，然后
git clone git@github.com:<用户名>/tokei-sync.git ~/.tokei/sync
```

然后做第一次提交并推送：

```bash
cd ~/.tokei/sync
git add -A && git commit -m "init" && git push -u origin main
```

**情况 B：别的设备已经建好了仓库，这台来加入。**

问用户要仓库地址，然后克隆：

```bash
git clone <仓库地址> ~/.tokei/sync
```

### 4. 写本机配置

```bash
DEVICE_NAME=$(hostname -s)
cat > ~/.tokei/config.json <<EOF
{
  "device_id": "$DEVICE_NAME",
  "sync_dir": "~/.tokei/sync",
  "auto_sync": false,
  "sync_interval": 30
}
EOF
echo "✅ 本机配置完成: $DEVICE_NAME"
```

### 5. 设置定时采集（仅 Linux / 远程服务器）

Mac 由 Tokei.app 负责采集，这一步直接跳过。

```bash
(crontab -l 2>/dev/null; echo '*/30 * * * * cd ~/.tokei/sync && python3 ~/.tokei/tokei-collector.pyz --json >/dev/null && git pull -q && git add -A && git diff --cached --quiet || git commit -qm sync && git push -q') | crontab -
echo "✅ crontab 已配置，每 30 分钟自动采集并同步"
```

### 6. 跑一遍验证

```bash
# 先采集一次
cd ~/.tokei/sync && python3 ~/.tokei/tokei-collector.pyz --json >/dev/null 2>&1

# 确认本机的数据文件生成了
DEVICE_NAME=$(cat ~/.tokei/config.json | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["device_id"])')
[ -f ~/.tokei/sync/${DEVICE_NAME}.json ] && echo "✅ 数据文件已生成" || echo "❌ 数据文件未找到"

# 提交并推送
cd ~/.tokei/sync && git add -A && git diff --cached --quiet || git commit -m "sync $DEVICE_NAME" && git push
echo ""
echo "═══ 完成 ═══"
echo "  本机: $DEVICE_NAME"
ls ~/.tokei/sync/*.json 2>/dev/null | while read f; do
    name=$(basename "$f" .json)
    echo "  📱 $name"
done
```

### 7. 告诉用户接下来怎么做

- **Mac**：Tokei 菜单栏 → 设置 → 多设备同步 → 打开开关。
- **其他设备**：重复第 1–6 步，克隆同一个仓库就加入了。

## 对话方式

- 每步动手前，先说一句要做什么，用户同意再执行。
- 已完成的步骤不重复做，只标 ✅。
- 先问清是第一台设备，还是加入已有仓库。
- 先问清平台：Mac 跳过 crontab，Linux 需要。
- 出错时直接给出具体的修复办法。
- 说话简短，每步一行结果，像命令行安装向导，不写长段解释。
