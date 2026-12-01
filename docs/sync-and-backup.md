# Tokei 仓库同步、备份与签名手册

本文件承接原 `AGENTS.md` 中的低频运维、上游同步、备份恢复、签名证书和历史同步记录；日常高频命令与触发语仍在根目录 `AGENTS.md`。

---

## 1. 仓库与分支

- `origin` = `ZhangJiShun/tokei`（Jason 的 fork，**公开**；GitHub 不允许把公开 fork 改成私有）。**只通过 `scripts/publish-public.sh` 往它推送 `glass-redesign`**（只快进、不强推、不动它的 `main`），朋友从它的发布页下载安装包。
- `private` = `ZhangJiShun/tokei-glass`（**私有**，非 fork，2026-10-01 新建，作为重构成果的备份）。
- `upstream` = `cclank/tokei`（只读，拿上游更新用）。
- 日常开发分支：`glass-redesign`（跟踪 `private/glass-redesign`）；`main` 停在 `f381f62`（重构之前），不要动。

---

## 2. 同步上游步骤与冲突原则

### 冲突原则（界面取本地，功能取上游）

- 上游新增的可见改动，按玻璃皮肤重做。
- 上游的 `.font(.system(size: …, design: .monospaced))` 换成本地的 `.num(...)`（标识符、路径除外）。
- 上游若又改了 `MenuBarStyle.swift`：该文件已拆成 `MenuBarQuota.swift`（数据）+ `MenuBarIdle.swift`（绘制），把逻辑移植过去，不要恢复旧样式。
- 上游的顶栏入口（如「额度曲线」按钮）在本地是底部标签栏，对应文案按本地取舍。
- **纯中文策略（ADR-003）**：本 fork 仅保留简体中文，不维护 `Tokei/Localization/{en,fr,ja,ko}.lproj`。合并上游时遇到 `Tokei/Localization/` 改动直接删除，保留 `L10n.swift` 纯中文透传实现，最后跑 `test_localization`。
- 不引入 `windows/`、Linux 打包、Windows/Linux CI 与 Windows 专属测试；不取上游读其他进程环境变量拿口令的做法；保留本地账本保护和已保留的功能（如额外重置提醒，本地已扩到四家）。

### 同步上游的 6 个步骤（用户说「同步上游」时执行）

1. `git status` 确认工作区干净：我改的先按一条龙提交并备份；有别的工具留下、不归我管的改动就停下问，不要带着未提交的改动去合并。
2. `git fetch upstream`，`git log HEAD..upstream/main --oneline` 看上游多了什么，汇报给用户（几个提交、改了哪些文件）。
3. `git switch glass-redesign && git merge upstream/main`；有冲突按上面的冲突原则逐个解决。
4. 跑全部测试和 `swift build -c release`，再用离屏截图（`--shot`，必要时用 `--usage` 喂过期/空态数据）看一眼受影响的页面。
5. 提交合并，在本文档末尾的「同步记录」表追加一行（日期、上游版本和提交、本地提交、做了什么），再提交一次。
6. 装机并推送 `private` 备份（同一条龙），再汇报：合并了什么、哪些冲突怎么解的、哪些**未验证**。

---

## 3. 备份范围与换电脑恢复

### 什么在 git 里、什么不在

| 东西 | 在哪里 | 怎么保住 |
|---|---|---|
| 代码、测试、`AGENTS.md`、脚本 | `glass-redesign` 分支 | 推到 `private` |
| 别的工具留下的 `.workbuddy/`、`redesign/` | 仅本机，未入库 | 不重要，不备份 |
| 效果图 HTML（`~/Downloads/tokei-redesign-*.html`，源码在会话临时目录，会丢） | 仅本机 | 需要长期保留的定稿，复制到 `docs/design/` 并提交（先问用户） |
| 已安装 App 的旧版本 | `~/.tokei-dev-backups/` | 只在本机；需要时 `scripts/dev-install.sh --rollback` |
| 本地签名证书「Tokei Local Dev」 | 登录钥匙串 | **只在本机**；丢了就按第 4 节重建（重建后第一次安装要重存 Provider 密钥一次）。想保住可在钥匙串访问里右键证书「导出」成 `.p12` 并设密码，**由用户自己保管，不要放进仓库** |
| 用户的用量数据与设置 | `~/.tokei/`、App 偏好设置 | 不属于仓库，不备份 |

### 从备份恢复（新电脑或重装系统后）

```bash
gh auth login                       # 用 ZhangJiShun 账号登录
git clone -o private https://github.com/ZhangJiShun/tokei-glass.git Tokei && cd Tokei
git remote add origin https://github.com/ZhangJiShun/tokei.git
git remote add upstream https://github.com/cclank/tokei.git
git switch glass-redesign           # 默认分支就是它
git config core.hooksPath scripts/hooks
scripts/dev-install.sh              # 先按第 4 节重建「Tokei Local Dev」证书，否则用 ad-hoc 签名
```

> 2026-11-28 公开前改写过一次历史：作者邮箱统一成 GitHub 匿名邮箱、历史里的示例邮箱换成占位地址，提交编号随之变化（下表已按新编号更正；更早写下的编号以 `git log` 为准）。改写前的完整历史留在本机分支 `backup/before-email-rewrite-20261128`（不推送）。

---

## 4. 本地签名证书（已建好）

证书名 **`Tokei Local Dev`**（自签名、代码签名类型；`security find-identity -p codesigning` 里会显示 `CSSMERR_TP_NOT_TRUSTED`，这是自签名的正常状态，不影响本地签名）。

`scripts/dev-install.sh` 会自动用它签名，签名要求固定为 `identifier "com.tokei.app" and certificate leaf = H"0a713c4b…"`，所以重装后钥匙串里存的 Provider 密钥不用重新保存。

没有这个证书时脚本退回 ad-hoc 签名（每次重编译签名都变，可能要重存密钥）。重建证书步骤：钥匙串访问 → 证书助理 → 创建证书，名称 `Tokei Local Dev`，身份类型「自签名根证书」，证书类型「代码签名」。

---

## 5. 同步记录（每次同步后追加一行）

| 日期 | 上游版本 | 本地提交 | 说明 |
|---|---|---|---|
| 2026-10-01 | v1.0.45（`ebd197f`，领先 12 个提交） | `6c00971` 重构 → `e6afbea` 合并 | 11 个文件冲突已解决；上游「过期读数保留 / 已重置写 —」移植进 `MenuBarQuota`/`MenuBarIdle`；`QuotaHistoryProjection.dailyConsumption` 补了显式类型（上游原写法在本机 swiftc 下类型检查超时） |
| 2026-10-09 | v1.0.46（`6da2b5d`，领先 19 个提交，含 PR #112/#113/#114） | `d7c8d75` 合并 | 10 个文件冲突已解决，界面取本地；采纳采集器提速、速度/首字数据层、Pi/WorkBuddy 口径、多设备 Claude 额度、Usage 大栈解码修复；面板跟随锚点移植到 NSPanel；表头检查更新按钮不做（有新版本时提示，由人工叫我同步）；底部文字精简（未检测行移到设置「数据」，表盘图例改悬停提示）；暂缓：卡片速度/首字展示、首页高度按最长页签、Grok Bot 重新授权提示（待效果图）。681 个测试通过，swift build 通过，未做截图与真机验证 |
| 2026-10-09 | 无（未同步上游，仍为 v1.0.46） | `7d12898` 账本校验修复 → `1a3fc9e` 项目页切换优化 | 修复项目页空白：账本保护校验接受 OpenCode、Hermes、Devin、Grok 的按项目分桶明细（此前每轮刷新 LedgerReadError）；项目页列表改为按需构建、排序只做一次、日期格式器复用，切回项目页从约 0.9 秒降到 0.12 秒即显示（3 次 AppleScript 截图，人工判断，非精确计时）。682 个测试通过，swift build 通过。删除仓库内旧构建 `Tokei/Tokei.app`（1.0.45，已被忽略、未跟踪） |
| 2026-10-17 | v1.0.47（`6116c6b`，领先 13 个提交） | 见 `git log` 的合并提交 | 不引入 `windows/`、Windows CI 和 Windows 专属测试（下次同步这些文件会显示「本地已删、上游改动」，直接删除即可）；保留本地账本保护（按项目分桶校验、加锁失败不写入）；采纳 Pi 速率口径、Grok 日志内容校验、Grok Bot 额度缓存修复、指标网格稳定标识；卡片速度/首字展示仍暂缓；`test_localization` 的采集器解析器保留 ast 版并支持传入源码。721 个测试通过，swift build 通过，真实数据跑 `--json`/`--projects` 无报错，截图核对总览 |
| 2026-10-27 | v1.0.48（`d4054e4`，领先 75 个提交） | 见 `git log` 的合并提交 | 不引入 `windows/` 与 Windows 专属测试；不移植 `PopoverAnchor`（本地用 NSPanel，上游的「菜单栏自动收起时面板不跟着跑」「切 Space/拔屏幕关闭面板」未做）；采纳「本周期已花」（总览额度行 + 额度页周期卡 + 过去周期金额，多账号按账号找周期，采集器给账号周期补 `cost`/`window`）、月额度周期、「最近回满」提示、Cursor/z.ai/Grok Bot 分享图复制、GitHub Copilot（仅输出）、额度耗尽后降频复查、Antigravity/Grok Bot 修复、定价自动更新。**捡回上游又删掉的「Codex 额外重置动态」**（`f8797d7` 版本，Codex 卡底部，默认开，每 10 分钟请求 `aihot.news`，设置可关；下次同步会显示「上游已删、本地有」，保留即可）。滚动输出速度未取。自动检查更新间隔 6 小时 → 1 小时。912 个测试通过，swift build 通过，离屏截图核对总览（单账号/双账号假数据）和额度页 |
| 2026-10-29 | v1.0.49（`c8b10a8`，领先 3 个提交） | `04957ba` 合并 | 全是修复：不再在后台弹 Grok Bot 和其他服务的系统授权窗口、已授权助手保留授权、跳过没打开的额度查询。不引入 `windows/` 与 Windows CI（本地已删，直接删除上游的改动）；Grok Bot 卡上的「重新授权」提示仍不做（本地没有这个视图，上游改过的那块取本地），设置里的 Grok Bot 说明采用上游新文案、保留本地字号；词表取并集后删掉 4 条不再使用的词条。927 个测试通过，swift build 通过，离屏截图核对设置页；未在真机上验证后台不再弹窗 |
| 2026-10-30 | v1.0.50（`af32945`，领先 3 个提交） | `6b06319` 合并 | 新增豆包工作（本机缓存会话统计 + 默认关的官网额度连接）。不引入 `windows/`、Windows CI 与 Windows 专属测试（下次同步显示「本地已删」直接删除）；不取上游的「紧凑弹窗/箭头」改动（本地用 NSPanel）。豆包卡片、设置块按玻璃皮肤重做（效果图 `~/Downloads/tokei-redesign-豆包工作-v2.html`）；菜单栏「参与的工具」加入豆包（`ActivityTool.doubaowork`，监听 `Application Support/DoubaoWork/IndexedDB` 的 `.log` 写入；连了额度画剩余 %，没连只画图标 + 今日新建会话数；图标从本机 `DoubaoWork.app` 裁出）。**新增外部服务依赖：豆包官网额度查询，默认关**。豆包不进表盘、额度页、额度轨迹。955 个测试通过，swift build 通过，离屏截图核对卡片四态与设置页；**未验证**：真实使用豆包时菜单栏能否及时切换、登录连接流程 |
| 2026-11-09 | v1.0.52（`a22bcf0`，领先 17 个提交） | `86e74f1` 合并 | 采纳 Claude Code 辅助模型（Haiku 等）补采、按模型行的「搜索 ×N / 网页读取 ×N」标记（效果图 `~/Downloads/tokei-redesign-按模型搜索标记-v1.html`）、Copilot 每日费用进同步快照、登录项死锁修复；菜单栏过期读数加深（图标 0.62、文字 0.55）。不引入 `windows/`、Linux 打包与 `.github/workflows/linux.yml`（下次同步显示「本地已删」直接删除）；不取弹窗箭头衔接与菜单栏两列样式选项（本地已无这些）；`MenuBarStyle.swift` 仍保持删除。1054 个测试中 2 个 `test_ledger_protection` 失败，合并前的本地提交上同样失败（与同步无关，待查）；swift build 通过，真实数据 `--json` 里 Haiku 5.5 已出现，离屏截图核对标记。**未验证**：浅色菜单栏真实观感、辅助模型补采后的费用与旧版逐项对账 |
| 2026-11-20 | v1.0.53（`3fee305`，领先 6 个提交） | 见 `git log` 的合并提交 | 采纳采集器修复（DeepSeek Harness 无 App 平台直接流式读 zstd、SQLite 工具退出后读被 checkpoint 的 WAL、Grok Bot 用量说明、Gemini 今日用量并入 Gemini CLI、Gemini 4 价格映射）和 **Antigravity 额度历史**（周额度池分窗口记录、额度页新增 Antigravity 轨迹与周期卡，按本地多账号界面合并）。**不取菜单栏「显示用量」**（`MenuBarTokens.swift`、`MenuBarContent` 等设置，与本地环形菜单栏冲突，用户决定不做；下次同步会显示「本地已删」，保留即可）；不引入 `windows/`；Grok Bot「重新授权」提示仍不做、卡片速度/首字文案不取。`QuotaHistoryStoreCheck` 补了「写盘有节流，重读前先 flushNow」和工具列表含 Antigravity。1081 个测试通过，swift build 通过，真实数据 `--json` 无报错，离屏截图核对额度页。**未验证**：真机上 Antigravity 额度历史（没有 Antigravity 额度读数时看不到）、Antigravity 周期卡的显示 |
| 2026-11-26 | v1.0.55（`e23aff0`，领先 5 个提交） | 见 `git log` 的合并提交 | 上游两个版本：Antigravity Hub 额度修复、卡片滚动更流畅。**Antigravity 不取上游做法**（上游读别的进程环境变量拿口令，本地 2026-11-23 起刻意不读），保留本地 `hub_<端口>.json` 兜底，并删掉上游依赖环境变量的 3 个测试；采集器版本号取 19。**滚动优化不取**：后台合并多设备数据、额度历史节流写盘本地早已有，卡片按需生成也有，本地没有 `EqualHeightGrid` 和卡片悬停放大；界面与存储冲突文件全取本地。不引入 `windows/`。`Updater.releaseTag` 改 v1.0.55。1162 个测试通过（跳过 10），swift build 通过。**未验证**：真机 Hub 版 Antigravity 额度能否读到 |
| 2026-11-27 | v1.0.56（`4ea46c0`，领先 17 个提交） | 见 `git log` 的合并提交 | **采纳**：Claude Code 重复统计修复（`[1m]` 后缀合并、跨文件续接沿用累计值，`5b97953` 单独打补丁）、价格更新结果与多设备同步提示跟随界面语言（词表取并集）、菜单栏额度新增 Antigravity 的 Claude/GPT 5h、Claude/GPT 周、Gemini 4 Argon 周三项（默认关，环旁标 C/G 5h、C/G 周、Argon）。**不取**：T3 Code 会话去重与保留历史（`1932c25`，改的是账本合并，本地账本有保护，且本地已支持读 T3 会话目录）、Antigravity Hub 守护文件新逻辑（上游那段仍夹带读环境变量路径，与本地不读别的进程环境变量的方针冲突）、点图标收起面板（上游改的是已删的 `PopoverAnchor`；本地面板由 `PanelController` 管，**未在真机上验证**点图标能否收起）、菜单栏「显示用量」相关词条、Claude 缓存额度条色与「已重置」（待对照本地表盘）、`windows/`。采集器版本号 20。1168 个测试通过 |
| 2026-12-01 | v1.0.59 + 修复 `21b6006`（`22da325`，领先 10 个提交） | 见 `git log` 的合并提交 | **采纳**：OpenCode Go / Go Plus 额度（默认关；开关放在设置「AI 工具」OpenCode 行的二级设置，并进「隐私与网络」联网一览；卡片按玻璃样式接在 token 下方，额度显示剩余与本地其他工具一致，不取上游的「已用 %」；表盘、过期标记同步加入 OpenCode）、OpenCode 输出速度与首字时间（数据层，本地卡片原本就显示）、Devin 按会话复用与额度缓存过期提示、推理档后缀模型按基础模型计价、Grok Bot 大批量补录降级。**不取**：菜单栏「额度模式没数据时不再回退今日 token 总量」（上游配合它的独立 token 模式，本地没有该模式，保留回退）、`windows/`、多语言词表。`ProviderCredentialStore` 的配置路径沿用 `TokeiPaths.configFile`。1225 个测试通过（跳过 10），release 编译通过，真实数据 `--json` 无报错，离屏截图核对 OpenCode 卡三态（深浅色）。**未验证**：真机上开启 Go 额度查询后能否读到（本机没有 Go 订阅时只能看到失败提示） |
