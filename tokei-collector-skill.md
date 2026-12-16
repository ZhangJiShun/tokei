# Tokei 采集器（给远程 Agent 用）

在一台设备上读取本机各 AI 工具的用量，写进共享的 Git 仓库，让 Tokei 面板把多台设备汇总起来看。

## 怎么装

对远程机器上的 Agent 说：

```
安装 tokei-collector skill,同步仓库: <your-repo-url>,设备名: <server-name>
```

Agent 只需运行下面这条命令：

```bash
curl -sL https://raw.githubusercontent.com/<user>/tokei-sync/main/install.sh | bash -s -- \
  --repo git@github.com:<user>/tokei-sync.git \
  --name <server-name>
```

## 装完之后发生什么

1. 同步仓库被克隆到 `~/.tokei/sync/`。
2. 定时任务默认每 30 分钟运行一次 `tokei-collector.pyz --json`，采集本机所有受支持工具的用量。
3. 结果写成 `~/.tokei/sync/<设备名>.json`。
4. 只提交这一份本机文件，再用 `git fetch` + `rebase` + `push` 推送，失败会重试，这样多台设备同时推送也不会分叉。
5. 本机的 Tokei 从同一个仓库读取，自动汇总所有设备。

## 会读哪些工具的本地记录

装了就读，没装就跳过：

- Claude Code (`~/.claude/`)
- Codex (`~/.codex/`)
- Gemini CLI (`~/.gemini/`)
- Grok Build (`~/.grok/`)
- Qoder 桌面版 (`~/Library/Application Support/Qoder/`)
- QoderWork (`~/Library/Application Support/QoderWork/`)
- Qoder CLI (`~/.qoder/projects/`)
- Qoder CN (`~/.qoder-cn/projects/`)
- Hermes (`~/.hermes/`)
- ZCode (`~/.zcode/cli/db/db.sqlite`)
- MiMoCode (`~/.local/share/mimocode/` 或 `~/Library/Application Support/mimocode/`)
- MiniMax Code (`~/.minimax/v2/`)
- OpenClaw (`~/.openclaw/`)
- Pi Coding Agent CLI (`~/.pi/agent/sessions/`)
- WorkBuddy (`~/.workbuddy/projects/`)
- CodeBuddy Code (`~/.codebuddy/projects/`)
- DeepSeek Harness (`~/.dsh/sessions/`)
- OpenCode (`~/.local/share/opencode/`)
- Qwen Code (`~/.qwen/`)
- Kimi Code (`${KIMI_CODE_HOME:-~/.kimi-code}/`，兼容旧版 `${KIMI_SHARE_DIR:-~/.kimi}/`)
- Muse Code (`${TOKEI_MUSE_DIR:-~/.local/share/muse}/sessions/`)
- Command Code (`${TOKEI_CMDCODE_DIR:-~/.commandcode}/projects/`)
- GitHub Copilot (`${TOKEI_COPILOT_DIR:-~/.copilot}/session-state/`)

## 卸载

```bash
crontab -l | grep -v "tokei/sync.sh" | crontab -
rm -rf ~/.tokei/
```
