# 账号管理接入 Tokei · 交接（2026-10-26）

目标：把 cockpit-tools（jlcodes99/cockpit-tools，CC BY-NC-SA 4.0，用户仅自用）里的账号管理接进 Tokei 底部标签栏。分三阶段：1 Codex 账号保存/切换，2 Codex 5 小时唤醒，3 Claude 一键切换并重开。

## 位置
- 工作树：`/Users/jason/Documents/项目/Tokei/.claude/worktrees/account-management-integration-46467f`
- 分支：`claude/account-management-glass`，基于主目录 `glass-redesign` 的已提交版本 `7396031`（不是 main）。主目录里 glass-redesign 另有未提交改动（Model/PanelView/QuotaDial/QuotaHistoryView），合并时 `PanelView.swift` 可能要手解小冲突（本分支只改了 PanelMode 和标签栏各几行）。
- 全部改动**尚未提交**。
- 效果图（已获用户确认，"没问题，可以执行"）：`docs/ui-mockups/accounts-prototype.html`。真实面板渲染图：`docs/ui-mockups/accounts-*.png`。

## 已完成（阶段 1 主体）
- `Tokei/Sources/Tokei/CodexAccounts.swift`：读 `~/.codex/auth.json`，存档到 `~/.tokei/codex_accounts/<id>.json`（0600，目录 0700）+ 索引 `~/.tokei/codex_accounts.json`；切换前先把活的令牌写回存档（更新时间更晚才写）、备份 `auth.json.tokei-bak`、覆盖后读回核对；当前账号未保存则拒绝切换。令牌存文件而非钥匙串（临时签名构建会让钥匙串条目失效），已告知用户。
- `CodexAccountsView.swift`、`PanelView.swift`（PanelMode 加 `.accounts`，标签栏加「账号」）、`Localization/en.lproj`（22 条）、`main.swift`（`--mode accounts`、`--accounts-sample a|b|unsaved` 仅供截图）。
- 测试：`tests/swift/CodexAccountsCheck.swift` + `tests/test_codex_accounts.py`；全套 732 个通过。真机已保存一次当前登录（Plus），auth.json 未被改动。
- **真机切换还没验证**：需要用户在 Codex 登录第二个账号。

## 用户已确认的设计决定
1. Codex 切换后提供「重启 Codex」按钮；2. 唤醒默认「额度重置时」（另有每天/每隔N小时/开机时）；3. Claude 切换前弹确认（会中断会话）；4. Claude 额度用「登录窗口」实时读；5. 标签栏「账号」在「项目」与「设置」之间。

## 待做（按优先级）
1. 阶段 1 收尾：每个账号的真实额度条（wham/usage，用各账号自己的 access token；刷新令牌是一次性的，Tokei 自己不主动刷新，过期则标「读数过期」）；「重启 Codex」按钮；去掉界面里的示例草稿数据路径（`CodexAccountsModel.Draft`/`sampleVariant` 只用于截图，可保留）。
2. 阶段 2 唤醒：Swift 内定时器；用该账号自己的登录放进独立 `CODEX_HOME` 跑 `codex exec --skip-git-repo-check "hi"`（模型 gpt-5.6-luna、低推理），跑完把新令牌回写存档；当前账号直接用真实 `~/.codex`；「额度重置时」= 已知重置时间已过且上次唤醒更早；记录最近 N 次。参考 cockpit：`codex_wakeup.rs`、`codex_wakeup_scheduler.rs`。
3. 阶段 3 Claude：Electron 登录小窗口（首次下载官方 Electron，SHA256 固定）读 claude.ai 用量；桌面版切换 = 退出 Claude → 换 `~/Library/Application Support/Claude` 里的 Cookies/Local Storage/IndexedDB/Session Storage 等登录相关项 + `config.json` 的 `oauth:tokenCache` → `open -b` 重开；命令行换钥匙串 `Claude Code-credentials`。**先做小验证**：登录窗口拿到的凭证能否被桌面版识别（两者 Cookie 加密密钥不同）；不行则退回「存档快照」方案。动用户 Claude 数据前先整份备份并列清单让用户确认。参考 cockpit：`claude_account_desktop_auth.rs`、`claude_account_desktop_profile.rs`、`scripts/claude-desktop-auth-helper.cjs`。cockpit 代码在本机临时目录，已不依赖：重新 `git clone --depth 1 https://github.com/jlcodes99/cockpit-tools` 即可。

## 约束
- 凭据类操作（读写 auth.json、动 Claude 登录数据）要先给用户列清单；不提交、不推送，除非用户要求。
- 含 cockpit 代码移植的文件应独立成文件并在文件头注明来源与协议，便于日后公开前剥离。
