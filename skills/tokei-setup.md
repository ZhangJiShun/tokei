# 配置 Tokei 多设备同步

这份说明给 AI 助手用：用户想把几台电脑（或服务器）的 AI 用量合并到同一个 Tokei 面板时，照着一步步带他做。

## 触发场景

用户提到「setup tokei」「配置 tokei 同步」「tokei sync setup」「设置用量同步」，或意思相近的话。

## 原理，先心里有数

- 每台设备跑一份采集器 `tokei-collector.pyz`，把本机的 AI 用量写成一个以设备名命名的 json 文件。
- 这些 json 都放进同一个**私有** Git 仓库。本机上这个仓库固定放在 `~/.tokei/sync/`。
- Mac 上由 Tokei.app 读取仓库并汇总显示；Linux 和远程服务器没有 App，靠 crontab 定时采集、定时推送。
- 采集器从发布页下载：`https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz`

## 带用户做的步骤

每一步先检查，已经做完的就跳过。

### 第 1 步：检查环境

```bash
command -v git >/dev/null && echo "✅ git" || echo "❌ git"
command -v python3 >/dev/null && echo "✅ python3" || echo "❌ python3"
command -v gh >/dev/null && echo "✅ gh CLI" || echo "⚠️ 没装 gh CLI（可选，不装就手动建仓库）"
[ -d ~/.tokei/sync/.git ] && echo "✅ 同步仓库已在本机" || echo "⏳ 同步仓库还没配置"
[ -f ~/.tokei/config.json ] && echo "✅ 本机配置已存在" || echo "⏳ 本机还没配置"
crontab -l 2>/dev/null | grep -q tokei && echo "✅ 已有定时任务" || echo "⏳ 还没有定时任务"
```

没有 git 或 python3，先让用户装好再继续。

### 第 2 步：下载采集器

```bash
mkdir -p "$HOME/.tokei"
curl -fsSL https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz -o ~/.tokei/tokei-collector.pyz \
  && echo "✅ 采集器已下载" || echo "❌ 下载失败：请先检查网络，成功之前不要做后面的步骤"
```

### 第 3 步：准备同步仓库

先问清是哪种情况。

**情况 A：用户的第一台设备，还没有同步仓库**

```bash
# 已装 gh：
gh repo create tokei-sync --private --clone=false
gh repo clone tokei-sync ~/.tokei/sync

# 没装 gh：让用户先在 GitHub 网页上新建私有仓库 tokei-sync，再执行
git clone "git@github.com:<用户名>/tokei-sync.git" ~/.tokei/sync
```

随后做首次提交并推上去：

```bash
git -C ~/.tokei/sync add -A
git -C ~/.tokei/sync commit -m "初始化同步仓库"
git -C ~/.tokei/sync push -u origin main
```

**情况 B：其他设备已经建好仓库，这台只是加入**

向用户要仓库地址后克隆：

```bash
git clone "<仓库地址>" ~/.tokei/sync
```

### 第 4 步：写本机配置

```bash
DEVICE_NAME="$(hostname -s)"
printf '{\n  "device_id": "%s",\n  "sync_dir": "~/.tokei/sync",\n  "auto_sync": false,\n  "sync_interval": 30\n}\n' "$DEVICE_NAME" > ~/.tokei/config.json
echo "✅ 配置已写好，设备名：$DEVICE_NAME"
```

### 第 5 步：登记定时任务（只有 Linux 和远程服务器需要）

Mac 上由 Tokei.app 负责采集，直接跳过这一步。

```bash
(crontab -l 2>/dev/null; echo '*/30 * * * * cd ~/.tokei/sync && python3 ~/.tokei/tokei-collector.pyz --json >/dev/null && git pull -q && git add -A && git diff --cached --quiet || git commit -qm sync && git push -q') | crontab -
echo "✅ 定时任务已登记：每 30 分钟采集并推送一次"
```

### 第 6 步：手动跑一遍确认

```bash
# 先采集一次
cd ~/.tokei/sync && python3 ~/.tokei/tokei-collector.pyz --json >/dev/null 2>&1

# 看本机的数据文件有没有生成
DEVICE_NAME=$(python3 -I -c 'import json,os;print(json.load(open(os.path.expanduser("~/.tokei/config.json")))["device_id"])')
[ -f ~/.tokei/sync/${DEVICE_NAME}.json ] && echo "✅ 数据文件已生成" || echo "❌ 没找到数据文件"

# 提交并推送
cd ~/.tokei/sync && git add -A && git diff --cached --quiet || git commit -m "同步 $DEVICE_NAME" && git push
printf '\n═══ 配置完成 ═══\n  本机: %s\n' "$DEVICE_NAME"
for f in ~/.tokei/sync/*.json; do
    [ -e "$f" ] && echo "  📱 $(basename "$f" .json)"
done
```

### 第 7 步：告诉用户后面怎么用

- **Mac**：打开 Tokei 菜单栏 → 设置 → 多设备同步，把开关打开。
- **其他设备**：把第 1 到第 6 步再做一遍，克隆同一个仓库就算加入。

## 沟通方式

- 动手前先用一句话说这一步要做什么，用户点头再执行。
- 已经完成的步骤不重做，只标一个 ✅。
- 一开始就问清两件事：这是第一台设备还是加入已有仓库？是 Mac 还是 Linux（Mac 不用定时任务）？
- 出错就直接给出能照做的修复办法。
- 话要短：每步一行结果，像命令行里的安装向导，不写大段解释。
