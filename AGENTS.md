# Tokei（知度）项目规则

全局规则（`~/.agents/GLOBAL_RULES.md`）优先；本文件只写高频规则与导航，不放宽全局「先问清单」。
> `CLAUDE.md` 是指向本文件的软链接，**只改 `AGENTS.md`**，不要替换成实体副本。

---

## 1. 项目概况与文档导航

- **定位**：macOS 菜单栏 AI 用量工具，**Python 采集器**（`usage.30s.py`）+ **SwiftPM 界面**（`Tokei/`，不依赖 Xcode，最低 **macOS 13**）。它是 `cclank/tokei` 的个人 fork，界面整体重做、功能与上游同步；上游未声明许可证，不公开分发带改动的安装包（只按触发语给朋友发版）。
- **代码分层**：`Tokei/Sources/TokeiCore/`（纯 Foundation 零 UI 目标）+ `Tokei/Sources/Tokei/`（严格无环应用层）。完整文件职责与架构决策见：
  - 术语与四大单一真相源：`CONTEXT.md`
  - 代码地图与依赖边界：`docs/architecture/ARCHITECTURE_MAP.md`、`docs/architecture/ADR.md`
  - **代码审查清单（提交前中/深档必读）**：`REVIEW.md`
  - 上游同步、备份恢复、签名证书与同步记录：`docs/sync-and-backup.md`
  - 界面演进、相对上游新增功能与设计细则：`docs/fork-features.md`
  - 外部副作用登记、采集兜底与离屏截图完整参数：`docs/runtime-side-effects.md`
  - 返工与回滚复盘账：`docs/incidents.md`

---

## 2. 高频命令

- **快速回归**（纯 Python，约 35s）：`scripts/test-fast.sh`（只跑 Swift：`scripts/test-fast.sh --swift`）
- **全量测试**（提交前必全绿）：`python3 -m unittest discover -s tests`
- **发布编译**：`swift build -c release`（在 `Tokei/` 下）
- **离屏截图**（不启动完整 App，完整参数见 `docs/runtime-side-effects.md`）：`Tokei --shot out.png --mode cards|quota|dashboard|projects|tools|settings --scheme light|dark`
- **本地装机与回退**：
  - `scripts/dev-install.sh`（编译 → 退出旧版 → 备份到 `~/.tokei-dev-backups/` → 替换 `/Applications/Tokei.app` → 重开；不启动时加 `--no-launch`）
  - `scripts/dev-install.sh --rollback`（退回上一版）
- **本地签名证书**：固定使用钥匙串证书 **`Tokei Local Dev`**（避免重装后重存 Provider 密钥；重建步骤见 `docs/sync-and-backup.md`）。

---

## 3. 仓库操作与改完一条龙

日常开发在 `glass-redesign`（备份到私有仓 `private` = `ZhangJiShun/tokei-glass`），`main` 不动；公开仓 `origin`（`ZhangJiShun/tokei`）**只通过 `scripts/publish-public.sh` 更新，不手敲 `git push origin`**。

| 用户说 | 我做什么 |
|---|---|
| 「提交」 | 在 `glass-redesign` 只提交本次改动的文件（排除 `.workbuddy/`、`redesign/`、`docs/tokei-redesign-design-tokens.md`），中文说明改了什么和为什么，末尾带协作署名。 |
| 「备份」 | 先「提交」，再 `git push private glass-redesign`；推前核对 `gh api repos/ZhangJiShun/tokei-glass --jq .visibility` 为 `private`，推后 `git ls-remote private` 核对一致。 |
| 「公开」 | 确认已备份到 `private` 后跑 `scripts/publish-public.sh`（经安全检查快进推 `origin`）。 |
| 「发版」 | **仅用户明确说才执行**：跑 `scripts/publish-public.sh --auto`（当天急发加 `--now`）。影响 App 的提交标题写给使用者看，不写内部文件名/脚本名。 |
| 「同步上游」 | 按 `docs/sync-and-backup.md` 的 6 步合并 `upstream/main`、解冲突、验证、追加同步记录并走一条龙。 |
| 「装」/「回退」 | `scripts/dev-install.sh` / `scripts/dev-install.sh --rollback`。 |

**改完一条龙（主动做，不问）**：一批改动完成后，`python3 -m unittest discover -s tests` 全绿、`swift build` 通过：
1. **按风险独立审查**：符合 `REVIEW.md` 中/深档条件的改动（含 Codex 交回模块），先开全新上下文对照 `REVIEW.md` 审一遍；命中高危红线区补安全审查。纯文档/测试/脚本改动跳过第 2 步装机。
2. **装机**：改动影响 App 时跑 `scripts/dev-install.sh` 并确认新版本启动；失败即停，不提交。
3. **提交并备份**：提交本次文件 → 推 `private` 并核对远端。一条龙到备份为止，**不自动公开、不自动发版**。

**装机前三条**（多个会话/工具共用同一个 `/Applications/Tokei.app`，后装的会盖掉先装的）：
1. 自己的改动先提交并推到 `private` 再装机；没提交的改动随时会被别人的装机盖掉。
2. 从哪个分支装都先合并最新 `glass-redesign`；PR 合并后改从 `glass-redesign` 装，不从 PR 分支装。
3. 暂停后恢复的装机任务，重新核对前两条再装。`scripts/dev-install.sh` 会自动拦截缺主线提交（`TOKEI_ALLOW_STALE=1` 跳过）和其他工作目录有未提交改动（`TOKEI_ALLOW_DIRTY_OTHERS=1` 跳过），被拦时先解决，别直接跳过。

**仍要先问**：推到 `origin`/`private` 以外的远程、改写历史、动 `main`、同步上游、发版。

---

## 4. 禁止项与未测试化的硬坑点

- **绝对禁止**：不要运行上游的 `release.sh`；不要为验证启动完整 App（会发心跳/检查更新，看界面用离屏截图，真机看走 `scripts/dev-install.sh`）；不读改 `.env`，不 `git reset --hard`。
- **界面改动流程**：凡涉及页面改造、页面设计、页面 UI 调整，先出可交互的单文件 HTML 效果图放 `~/Downloads/`（新文件名不覆盖旧稿）→ 用户确认 → 再改 Swift（仅小的细节文字、排版微调除外）。效果图必须按当前真实 Tokei 面板的完整结构、现有样式（含浅/深色）和周边元素还原，把改动放进真实面板里展示，不凭空另画示意框架；重构界面不删原有功能，离屏看不到的项（真实毛玻璃、动画手感、悬停卡片、输入框）如实标「未验证」。
- **系统硬坑**：
  - macOS 26/27 状态栏窗口收不到 `NSTrackingArea` 和 toolTip，悬停卡片必须保留全局 `NSEvent.addGlobalMonitorForEvents(.mouseMoved)`。
  - 依赖 `fittingSize` 量尺寸的视图（如悬停卡片）不能设 `NSHostingView.sizingOptions = []`（会变 0）。
  - FSEvents 回调路径必须走 `realpath` 或只按文件名比较，不要把 `/private/var/...` 直接和 `/var/...` 前缀比。
  - 新增纯核心 Swift 单测统一复用 `tests/_swift_harness.py`，不要手写临时目录冷编 `swiftc`。

---

## 5. 已有机械守卫（由全量测试自动执行，不重复写长规矩）

- 架构与边界：`tests/test_architecture_boundaries.py`（0 循环依赖、`TokeiCore` 零 UI、禁 `as? AppDelegate`、统一基础设施原语、`dlsym`、macOS 13 API 禁令、`0o700` 权限、`APP_PATHS`、禁 `.agents/` 路径、全仓 `bash -n`、`CLAUDE.md` 软链接）。
- 真相源与契约：`tests/test_ssot_invariants.py`、`tests/test_infra_concurrency.py`、`tests/test_collector_contracts.py`、`tests/test_sync_safety.py`、`tests/test_updater_security.py`。
- 界面与规则：`tests/test_panel_typography.py`、`tests/test_liquid_dark_surfaces.py`、`tests/test_motion.py`、`tests/test_settings_links.py`、`tests/test_localization.py`、`tests/test_project_rules.py`、`tests/test_reset_layout.py`（重置胶囊不撑宽标题栏、工具行数字不换行）。
- 本地提交前防呆：`scripts/hooks/pre-commit`（经 `git config core.hooksPath scripts/hooks` 生效）。

---

## 6. 已知未验证 / 待办

- 真实窗口里的毛玻璃模糊与阴影、真实菜单栏下的顶角观感、动画手感（需用户装包后确认）。
- 悬停卡片在真实菜单栏上的表现、不抢焦点的面板里设置页输入框能否打字。
- 项目页在连接鼠标时系统滚动条槽可能是白底。
- 备份：公开 fork 仅经 `scripts/publish-public.sh` 更新，重构成果长期备份在私有仓 `private`（`ZhangJiShun/tokei-glass`）。

---

## 7. 跨账号交接约定

- 开工前先读 `docs/handoff/LATEST.md`，再核实仓库和分支的实际状态（`git log`、分支、在开 PR）；两者不一致时以实际状态为准，并告诉用户差异。
- 交接文档不得写入任何密钥、令牌、Cookie、个人隐私（含个人邮箱、本机用户路径）。
- 每个会话在独立分支上工作；交接文档的更新通过 PR 合并进 `glass-redesign`，不直接推送到主分支。
- 「交出」和「接手」的具体提示词见 `docs/handoff/PROMPTS.md`。
