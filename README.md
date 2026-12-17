<p align="center">
  <img src="https://img.shields.io/badge/macOS-13+-black?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Swift-5.9+-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.9+">
  <img src="https://img.shields.io/badge/Python-3.9+-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 3.9+">
  <a href="https://github.com/ZhangJiShun/tokei/releases"><img src="https://img.shields.io/github/v/release/ZhangJiShun/tokei?style=flat-square&color=blue" alt="最新版本"></a>
</p>

<h1 align="center">Tokei 知度</h1>

<p align="center">
  <strong>住在 Mac 菜单栏里的 AI 编程用量表</strong><br>
  <sub>用了多少、花了多少、额度还剩多少，抬眼就知道。</sub><br><br>
  <a href="https://github.com/ZhangJiShun/tokei/releases/latest">下载最新版</a> · <a href="#english">English</a>
</p>

---

## 这是什么

如果你同时用好几个 AI 编程工具（Claude Code、Codex、Gemini……），很难说清每天到底用了多少、按官方价折算值多少钱、订阅额度还剩几成。Tokei 把这些数放进 Mac 菜单栏：

- **用量**：每个工具今天、本周、本月……各用了多少 token（AI 计费的基本单位，大约一个汉字或半个英文单词算一个）。
- **成本**：按各家公开的接口价格折算成美元。这是“如果按量付费要花多少”，不是你实际付的订阅费。
- **额度**：订阅套餐的 5 小时、每周额度用了百分之几，什么时候重置。

用量和成本都是从你电脑上各工具自己留下的记录里算出来的，不需要登录，也不会上传。额度要问各家的服务器：Codex、Kimi 的实时额度和 Antigravity、Devin（只读本机信息）默认就查，其余的要你打开对应开关后才查。

## 主要功能

- **菜单栏一眼看**：正在用的工具显示剩余额度的圆环，快用完时变橙、变红；可以只留一个图标，也可以同时显示两个额度。
- **工具卡片**：每个工具一张卡，有 token、成本、缓存命中率（重复内容被缓存后会便宜很多，命中率越高越省钱）、常用模型和单价。
- **统计页**：每日成本曲线、按周的热力图、各工具和各模型的占比。
- **时间范围**：今天、昨天、本周、上周、本月、今年、全部，随时切换。
- **项目足迹**：按项目文件夹看每个项目花了多少。
- **额度轨迹**：记录额度随时间的变化，估算“按现在的用法，一整个周期大约能用多少”。
- **多账号**：Claude 有多个账号时分开记账、一键切换。
- **多设备同步**：通过你自己的私有 Git 仓库，把几台电脑（包括 Linux 服务器）的用量合在一起看。
- **年度回顾**：一年的总用量、最忙的一天、最常用的工具和模型。
- **资讯页**：AI 圈的热点榜和日报。
- **贴心小功能**：久坐提醒、防止电脑休眠。

## 支持哪些工具

| 工具 | 能看到什么 |
|---|---|
| Claude Code | token、成本、模型、项目；订阅额度（5 小时 / 每周） |
| Codex（命令行和桌面版） | token、成本、模型、项目；订阅额度、重置卡、备用额度（Reserve） |
| Gemini CLI / Antigravity | token、思考量、成本、模型；Antigravity 额度 |
| Grok Build | token、成本、模型、项目、响应速度；额度（可选） |
| Grok Bot | 会话活动；授权后显示官方给出的 token、模型、成本和额度 |
| Kimi Code | token、模型、项目；额度（5 小时 / 订阅周期） |
| Qwen Code | token、思考量、成本、模型 |
| OpenCode | token、成本、模型；OpenCode Go 额度（可选） |
| GitHub Copilot | 输出 token（含推理）、高级请求次数、模型、项目（只统计能核实的输出，详见下文） |
| Devin | token、成本、模型；每日 / 每周额度和套餐 |
| MiniMax Code | token、成本、模型、项目；填入 Key 后可查额度 |
| DeepSeek Harness | token、成本（官方直连按人民币分时段计价）、模型、项目 |
| WorkBuddy / WorkBuddy 国际版 | token、成本、缓存命中率、模型、项目 |
| CodeBuddy Code | token、产品自己的点数、模型、项目 |
| Hermes、Pi、Prime Agent、OpenClaw | token、成本、模型（OpenClaw 另有任务数） |
| ZCode、MiMoCode、Muse Code、Command Code | token、成本、模型 |
| Qoder（桌面版、QoderWork、命令行、国内版） | 调用次数、会话、时长；有记录的显示 token 和点数 |
| 豆包工作（Doubao Work） | 新建的 Agent 会话数；连接账号后可查额度（暂时没有 token 和成本） |
| Cursor、Zed、Sub2API、z.ai / GLM、千问办公 | 只看额度和账号信息（默认关闭，打开后才查） |

## 安装

1. 到 [发布页](https://github.com/ZhangJiShun/tokei/releases/latest) 下载最新的 `Tokei.dmg`。
2. 打开后把 Tokei 拖进“应用程序”文件夹。
3. 第一次打开如果被 macOS 拦下（安装包没有经过苹果公证），在“终端”里运行下面这行再打开：

   ```bash
   sudo xattr -rd com.apple.quarantine /Applications/Tokei.app
   ```

Tokei 每小时看一次发布页有没有新版本，有的话在面板顶部提示，你点了才会下载安装。

<details>
<summary>从源码自己构建</summary>

需要 macOS 13 以上和 Swift 5.9 以上（装命令行工具即可，不需要完整的 Xcode）。

```bash
git clone https://github.com/ZhangJiShun/tokei.git
cd tokei/Tokei && TOKEI_LOCAL_BUILD=1 bash package.sh && open Tokei.app
```

本机有开发者证书时会自动用它签名，这样存在钥匙串里的密钥在重新构建后还能读到；没有证书就用临时签名。想指定签名方式：`TOKEI_CODESIGN_IDENTITY=-` 强制临时签名，`TOKEI_CODESIGN_IDENTITY="证书名称"` 指定证书。发布页上的安装包一律是临时签名。

</details>

## 多设备同步

几台电脑共用一个**你自己的私有 Git 仓库**，每台机器只往里写自己那一份用量快照，Tokei 读的时候再合起来。仓库里只有用量数字，没有对话内容和账号凭据。

**Mac：** 设置 → 多设备同步 → 打开，选一个 Git 仓库所在的文件夹。

**装在远程 Linux 服务器上：**

```bash
git clone "<你的私有仓库>" ~/.tokei/sync
# 下载失败就停在这里，不写配置、不装定时任务
if curl -fsSL https://github.com/ZhangJiShun/tokei/releases/latest/download/tokei-collector.pyz -o ~/.tokei/tokei-collector.pyz; then
printf '{"sync_dir":"~/.tokei/sync","device_id":"%s","auto_sync":true,"sync_interval":30}\n' "$(hostname -s)" > ~/.tokei/config.json
cat > ~/.tokei/tokei-sync.sh <<'TOKEI_SYNC_SCRIPT_EOF'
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
chmod 755 ~/.tokei/tokei-sync.sh
# 登记定时任务：每 30 分钟采集并同步一次，输出追加到 ~/.tokei/sync.log
{ crontab -l 2>/dev/null | grep -v 'tokei-sync.sh' || true; echo '*/30 * * * * ~/.tokei/tokei-sync.sh >> ~/.tokei/sync.log 2>&1'; } | crontab -
else
  echo "下载采集器失败，检查网络后重新运行这段命令" >&2
fi
```

## 隐私和联网

- **本机算**：token、成本、项目统计全部在你电脑上完成，Tokei 不收集、不上报任何使用数据，也没有自己的服务器。
- **只读记录**：Tokei 只读各工具的用量记录，不读对话正文；需要缓存的地方只存数字和打乱过的编号。
- **联网都有开关**：每一处要联网的地方（查额度、核对模型价格、资讯页、检查更新、多设备同步）都列在 **设置 → 隐私与网络** 里，写明连哪里、用什么身份，大多可以随时关掉。目前只有 Kimi 的实时额度还不能在界面里关，可以用环境变量 `TOKEI_KIMI_LIVE_QUOTA=0` 关掉。
- **额度查询默认能不查就不查**：Cursor、Zed、Sub2API、z.ai、千问办公、MiniMax、OpenCode Go、豆包工作的额度默认关闭；需要密钥的（Sub2API、z.ai、MiniMax）存在 macOS 钥匙串里，不写进配置文件。复用别的工具登录状态的（Cursor、Zed、Codex、Kimi），Tokei 只读不改，不会替它们刷新登录。
- **额度不进同步**：各家额度和账号信息只留在本机，不写进多设备同步的仓库。

## 数据从哪来

想核对某个数是怎么来的，可以对照这张表找到原始记录。路径里的 `~` 指你的用户主目录。

| 工具 | Tokei 读的位置 |
|---|---|
| Claude Code | `~/.claude/projects/` 下的会话记录（含子代理） |
| Codex | `~/.codex/sessions/` 和归档目录 `~/.codex/archived_sessions/` |
| Gemini CLI / Antigravity | `~/.gemini/` 下各客户端的 `conversations/` 会话库 |
| Grok Build | `~/.grok/logs/unified.jsonl` 和 `~/.grok/sessions/` |
| Grok Bot | `~/Library/Application Support/Grok Bot/sand-client-persistence/` |
| Kimi Code | `~/.kimi-code/`（旧版 `~/.kimi/`）下的会话记录 |
| Qwen Code | `~/.qwen/` 下的用量记录 |
| OpenCode | `~/.local/share/opencode/` 的数据库（旧版的 `storage/message/`） |
| GitHub Copilot | `~/.copilot/` 下的会话记录和数据库 |
| Devin | `~/.local/share/devin/cli/sessions.db`；额度读桌面端缓存的套餐信息 |
| MiniMax Code | `~/.minimax/v2/sqlite/runtime-state.sqlite` 和同目录的运行日志 |
| DeepSeek Harness | `~/.dsh/sessions/` 下的压缩会话 |
| WorkBuddy / 国际版 / CodeBuddy | `~/.workbuddy/projects/`、`~/.workbuddy-ai/projects/`、`~/.codebuddy/projects/` |
| Hermes | `~/.hermes/state.db` 和各 profile 下的 `state.db` |
| Pi / Prime Agent | `~/.pi/agent/sessions/`（含 oh-my-pi 的 `~/.omp/`）、`~/.prime/agent/` |
| OpenClaw | `~/.openclaw/state/openclaw.sqlite` 和任务库 |
| ZCode | `~/.zcode/cli/db/db.sqlite`（SQLite 数据库） |
| MiMoCode | `~/.local/share/mimocode/` 或 `~/Library/Application Support/mimocode/` 的数据库 |
| Muse Code | `~/.local/share/muse/sessions/` |
| Command Code | `~/.commandcode/projects/` |
| Qoder 系列 | QoderWork：`~/Library/Application Support/QoderWork/data/agents.db`；桌面版：`~/Library/Application Support/Qoder/SharedClientCache/cache/db/local.db`（默认不读）；命令行：`~/.qoder/projects/`，国内版 `~/.qoder-cn/projects/` |
| 豆包工作 | `~/Library/Application Support/DoubaoWork/` 下的本地缓存 |

大多数位置都能用 `TOKEI_` 开头的环境变量改到别处，逐个工具的细节见 [docs/collector-spec/](docs/collector-spec/)。

## 成本是怎么算的

简单说：**token 数 × 各家公开的单价**。输入、输出、缓存读、缓存写各有各的价，缓存读通常只有输入价的一成左右，有的更低。

- 工具自己记了花费的（比如 Hermes、Pi、OpenCode 部分记录），直接用它记的数。
- 安装包里附带一份起始价格表，由 `scripts/build_pricing.py` 从 OpenAI、Anthropic、Google、xAI、DeepSeek、MiniMax 的官方价格页生成，官方页上没有的模型沿用公开的模型价格目录（OpenRouter），每个模型都标着价格出处。
- App 运行后每天在后台核对一次价格（设置里可以关）：你电脑上那份价格表会按 OpenRouter 目录整份刷新，目录里有的模型改用目录价；OpenAI 的模型另外按 OpenAI 官网核对，以官网为准。已经装过 Tokei 的电脑一直用自己那份，不会被新安装包替换。
- 价格表里找不到的新模型，先找同一系列的上一版，再按名字里的系列粗估；估算的模型会注明“参照了哪个模型”。
- 想用自己的价格：在 `~/.tokei/pricing_overrides.json` 里写上，它的优先级最高。

完整规则（各工具怎么数 token、缓存命中率怎么算、额度周期怎么对）见 [CALCULATION.md](CALCULATION.md)，用到的名词见 [CONTEXT.md](CONTEXT.md)。

### 关于 GitHub Copilot 的数字

Copilot 的本地记录里，只有“输出 token（含推理）”和“高级请求次数”能确定口径，输入和缓存到底怎么算官方还没说清（见 [SDK issue #2834](https://github.com/github/copilot-sdk/issues/2834)）。所以 Copilot 卡片标着 **Output only**，只显示输出和高级请求次数，不估成本，也不猜剩余额度。

## 版本记录

每个版本改了什么，见[发布页](https://github.com/ZhangJiShun/tokei/releases)。

---

<a id="english"></a>

## English

Tokei is a macOS menu bar app that shows how much you use your AI coding tools — Claude Code, Codex, Gemini / Antigravity, Grok, Kimi Code, OpenCode, Copilot and about twenty more.

- **Usage and cost** are computed on your Mac from each tool's local usage records, priced at the vendors' public API rates. Nothing is uploaded.
- **Subscription quotas** (5-hour / weekly windows, reset times) are queried only for the tools you turn on, reusing their existing local sign-in or a key you store in the macOS Keychain.
- **Also included:** daily cost charts, per-project breakdowns, quota history, multi-device sync through your own private Git repository, a yearly recap, sit reminders and keep-awake.

Download the latest build from [Releases](https://github.com/ZhangJiShun/tokei/releases/latest). Every network call is listed, with its switch, under Settings → Privacy & Network.

## 致谢

Tokei 最初基于 [cclank/tokei](https://github.com/cclank/tokei)。Cursor、Zed、Sub2API、z.ai 和 Antigravity 的额度查询参考了 [CodexBar](https://github.com/steipete/CodexBar) 的做法，按 Tokei 自己的方式重新实现。
