# Tokei 采集器（装在远程机器上）

作用：读取这台机器上各个 AI 工具的用量记录，写进共用的 Git 仓库，让你电脑上的 Tokei 面板能把所有机器的用量合在一起看。

## 安装

对远程机器上的 Agent 说一句：

```
请安装 tokei-collector，同步仓库填 <your-repo-url>，设备名填 <server-name>
```

它只需要执行这一条命令：

```bash
curl -sL "https://raw.githubusercontent.com/<user>/tokei-sync/main/install.sh" \
  | bash -s -- --repo "git@github.com:<user>/tokei-sync.git" --name "<server-name>"
```

## 装好以后的运行过程

1. 同步仓库克隆到 `~/.tokei/sync/`。
2. 定时任务每 30 分钟（默认）执行一次 `tokei-collector.pyz --json`，扫描本机支持的所有工具。
3. 扫描结果写入 `~/.tokei/sync/<设备名>.json`。
4. 只提交这一个属于本机的文件，然后 `git fetch`、`rebase`、`push`；推送失败会自动重试，所以几台设备同时推送也不会冲突。
5. 你电脑上的 Tokei 读取同一个仓库，把各设备的数据合并显示。

## 会读取的本地记录

哪个工具装了就读哪个，没装的自动跳过：

- Claude Code：`~/.claude/`
- Codex：`~/.codex/`
- Gemini CLI：`~/.gemini/`
- Grok Build：`~/.grok/`
- Qoder 桌面版：`~/Library/Application Support/Qoder/`
- QoderWork：`~/Library/Application Support/QoderWork/`
- Qoder CLI：`~/.qoder/projects/`
- Qoder CN：`~/.qoder-cn/projects/`
- Hermes：`~/.hermes/`
- ZCode：`~/.zcode/cli/db/db.sqlite`
- MiMoCode：`~/.local/share/mimocode/`，或 `~/Library/Application Support/mimocode/`
- MiniMax Code：`~/.minimax/v2/`
- OpenClaw：`~/.openclaw/`
- Pi Coding Agent CLI：`~/.pi/agent/sessions/`
- WorkBuddy：`~/.workbuddy/projects/`
- CodeBuddy Code：`~/.codebuddy/projects/`
- DeepSeek Harness：`~/.dsh/sessions/`
- OpenCode：`~/.local/share/opencode/`
- Qwen Code：`~/.qwen/`
- Kimi Code：`${KIMI_CODE_HOME:-~/.kimi-code}/`，旧版目录 `${KIMI_SHARE_DIR:-~/.kimi}/` 也认
- Muse Code：`${TOKEI_MUSE_DIR:-~/.local/share/muse}/sessions/`
- Command Code：`${TOKEI_CMDCODE_DIR:-~/.commandcode}/projects/`
- GitHub Copilot：`${TOKEI_COPILOT_DIR:-~/.copilot}/session-state/`

## 想卸载时

```bash
crontab -l | grep -v "tokei/sync.sh" | crontab -
rm -rf "$HOME/.tokei"
```
