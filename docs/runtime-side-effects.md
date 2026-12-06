# Tokei 外部副作用、采集兜底与离屏验收参考

本文件记录外部副作用与权限登记、采集器/账本兜底约定、离屏截图完整参数和本地分发打包细节。改动相关能力时按需查阅并同步更新。

---

## 1. 外部副作用与权限登记（改动时保持说明准确）

- **统一自动唤醒与后台刷额度**（`WakeCore.swift` + `WakeOrchestrator.swift` + `ClaudeWakeProvider.swift` + `CodexWakeProvider.swift` + `WakeSectionView.swift`）：
  - **Claude**：默认开；动态管理 `~/.tokei/claude-acct1`、`claude-acct2`… 独立配置目录，定时探测 `claude auth status`（识别 `loggedIn: false` 与 `loginExpiresAt`，提前 3 天预警、过期立刻停发并通知，一键 `claude auth login --claudeai --email` 重登且 FSEvents 自愈），后台刷额度与自动唤醒解耦（关唤醒默认保留每 30 分钟只读 `/usage` 刷新，35 分钟宽限防边界闪烁），唤醒沿用最小化 Haiku 请求（约 800 token）。
  - **Codex**：默认开；5 小时窗口结束 2 分钟后本机没用过 Codex，用 `~/.codex` 执行 `codex exec --ephemeral --ignore-user-config -s read-only "Reply with the single word: ok"`（不写会话记录、不进用量统计），同时感知采集器 401/403 `auth_expired` 与 `codex login status`。统一日志 `~/.tokei/wake.log`，状态 `~/.tokei/wake_state.json`（首次自动迁移旧 `autowake_state.json` / `codex_autowake_state.json`）。
- **Grok Bot 额度**：授权时会改写 Grok Bot 自己的钥匙串项「Grok Bot Safe Storage」的访问控制，把 Tokei 的 helper 加进信任名单；撤销要在「钥匙串访问」里手动删掉该信任项。
- **更新检查**：本地验证版（`TokeiLocalBuild`）每小时只查 GitHub Releases 的版本号，不连 `dl.lanshuagent.com`、不下载；正式版仍两处都查。查哪个仓库由安装包里的 `TokeiUpdateRepo` 决定：`scripts/dev-install.sh` 写 `cclank/tokei`（提醒同步上游）；`package.sh` 默认写 `ZhangJiShun/tokei`（发给朋友的包：面板出现升级箭头，点「升级」下载、校验 SHA-256、替换并自动重启，版本号 = 上游版本.`Updater.forkRevision`）。
- **联网开关总表**（`privacyNetworkItems`）：设置在「AI 工具」各工具行 +「隐私与网络」一览——Codex 实时额度（`codexLiveQuotaEnabled` → `TOKEI_CODEX_LIVE_QUOTA=0`）、Codex 订阅到期日、四家额外重置提醒（Codex / Gemini·Antigravity / Claude / Grok Bot → `aihot.news`）、Grok 实时额度、Grok Bot 额度、豆包额度、千问办公额度（只连本机）、OpenCode Go 额度（`openCodeGoQuotaEnabled` → 写 `~/.tokei/config.json` 的 `opencode_go_quota_enabled: true`，采集器只认 JSON 里明确的 `true`）；模型价格自动核对（`autoPricingEnabled` → `TOKEI_AUTO_PRICING=0`）、应用活跃统计和资讯（`aihotNewsEnabled`）在「隐私与网络 › Tokei 自己」。**新增联网查询必须加入 `privacyNetworkItems`**。Kimi 实时额度目前只有环境变量开关。
- **资讯页（AIHOT 热点榜与日报）**（`NewsStore.swift` + `AIHotClient.swift`，默认开，`aihotNewsEnabled` 可关；关掉后底栏不显示「资讯」）：只在资讯页开着且面板可见时联网，匿名读 `https://aihot.news/api/v1` 公开接口——热点榜每 10 分钟一次（`If-None-Match`，没变 304；在资讯页点顶部刷新按钮额外遵守 60 秒最短间隔）、日报目录 30 分钟一次且只在还没拿到北京时间今天那期时拉、某一期日报只在要显示时拉一次（另外看着某一期时预拉它的前后一天，已有缓存的不拉，预拉失败不标失败）、热点榜前 10 名的摘要在页面开着时依次预取（同一时间只有一条摘要请求，连续预取合并防抖写盘；热点出现 ≥ 30 分钟新进展时按需保鲜更新）；任一请求 `429`、`566`/`567`（每小时超限封 1 小时）或带 `Retry-After` 的 `503`，整页按退避时长停（最长 1 小时；和重置提醒各自退避，不共享限流状态）；摘要断网 / 普通 5xx 没拿到的 2 分钟后自动补拉，404 记成「没有摘要」；离屏截图（`NewsStore.networkDisabled`）一律不联网。和额外重置提醒共用 `AIHotRequest`（只许 `aihot.news:443`、不带 cookie/凭据、跳转每一跳重新校验、正文 2MB 上限）。缓存 `~/.tokei/aihot_news_cache.json`（最多 14 期日报、60 条摘要及拉取时间戳），看过的热点 id 记在偏好 `aihotNewsSeenHotIDs`（只用来标「新」）。AIHOT 条款：个人非商用免费，对外商用需书面授权。
- **OpenCode Go 额度**（默认关）：开启后先读 OpenCode 自己登记的本机服务 `~/.local/state/opencode/service.json`（必须属当前用户、权限 0600、只接受回环地址），用里面的口令问本机服务要额度；读不到再从 OpenCode 的 `auth.json` / 数据库取已配置的 Go 密钥，经系统 `curl` 的标准输入请求 `opencode.ai` 官方额度接口。Tokei 不保存密钥，额度只留本机（同步快照剔除 `opencode.quota` 和 `opencode_go_quota` 错误）。
- **重启程序坞**（小工具页「程序坞」卡，`ToolsDockSectionView`）：只在用户点「重启」时执行 `/usr/bin/killall Dock`（不需要管理员权限，系统会立刻自动重新拉起程序坞），不改任何系统设置。
- **目录权限**：App 启动时把 `~/.tokei` 收紧到 `0700`（`AppDelegate.restrictTokeiDirectory`，由 `tests/test_architecture_boundaries.py` 守卫）。
- **上游匿名安装心跳**：App 默认向 `tokei-ops.lanshuagent.com` 发送匿名安装心跳（安装 ID、版本号、系统版本，不含用量数据），设置里 `shareBasicActivity` 可关闭。

---

## 2. 采集器与账本兜底约定

- 账本 `~/.tokei/ledger.json` 写盘前轮转备份成 `ledger.json.bak.1~3`（最新一份不到 1 小时不轮转）。账本读不出来时采集器只读日志、输出 `_errors.ledger`、不写账本，也不自动用备份恢复，恢复由用户决定。
- 扫描锁最多等 60 秒（`_LOCK_WAIT_SECONDS`），超时不加锁继续并输出 `_errors.scan_lock`；供应商额度查询整体限时 30 秒。**这两个值都必须小于 App 端的采集超时（`DataLoader.routineScanTimeout`）**。
- App 端采集器超时：先 `SIGTERM`，2 秒后 `SIGKILL`，再等 5 秒读管道就放弃，保证排队锁一定放开。
- **同步快照脱敏**（`_sync_safe_usage_payload`）：不带任何账号身份；新增带邮箱、组织 ID 的字段时，必须同步在这里剔除并补测试（`tests/test_sync_safety.py`）。

---

## 3. 离屏截图与本地打包参数

### 离屏截图（不启动完整 App）

- `Tokei --shot out.png --mode cards|quota|dashboard|news|projects|tools|settings --scheme light|dark [--settings-page appearance|menubar|aiTools|privacy|sync|data] [--settings-open 折叠行名,…] [--expand claude,codex]`
- `Tokei --panel-shape --scheme dark --shot out.png`：按真实窗口轮廓裁出面板，看四角。
- `Tokei --shot out.png --menubar-sample` / `Tokei --shot out.png --menubar-idle-sample`：菜单栏「在用」/「空闲」各种状态（必须带 `--shot`，省略会启动完整 App）。
- `Tokei --shot out.png --usage /path/usage.json`：不跑采集器，直接渲染假数据（看过期、空态；同样须带 `--shot`）；额度页另支持 `TOKEI_QUOTA_DETAIL_FILE`、`TOKEI_QUOTA_HISTORY_FILE`、`TOKEI_CLAUDE_ACCOUNTS_FILE`；亮度弹层支持 `TOKEI_BRIGHTNESS_DEMO=1`、`TOKEI_BRIGHTNESS_SHOT=open`；重置公告支持 `--reset-feed [<slug>=]<json>`（可写多次）和 `TOKEI_RESET_SHOT=open`（四家一览展开）；资讯页支持 `--news-fixture <目录>`（目录里放 AIHOT 原样的 `hot.json`、`dailies.json`、`daily-<日期>.json`、`story-<id>.json`）、`--news-section hot|daily`、`--news-new 6,8`（这几名标「新」）、`--news-offline`。
- **皮肤**：不加 `--skin` 时自动按当前已装 Tokei 的 `panelSkin` 画（`defaults read com.tokei.app panelSkin`，只读）；要看别的皮肤才显式加 `--skin`。
- 离屏渲染画不出 AppKit 原生控件（下拉、输入框显示黄色禁止图标）、真实毛玻璃模糊和动画——这些必须如实标成「未验证，需要用户装包后看」。

### 滚动性能测量（不启动完整 App）

- `Tokei --scroll-perf [--mode cards|dashboard|quota|news|accounts] [--expand claude,codex] [--perf-seconds 6] [--perf-speed 1500] [--perf-hover] [--perf-flick]`（`ScrollPerfHarness.swift`）：在主屏右上角开一个真实面板（毛玻璃、皮肤背景层、圆角蒙版齐全，读真实数据和已装 Tokei 的设置；设置只读，但页面本身的加载照常发生，例如 `--mode quota` 会像真机一样跑一次额度详情查询并写额度详情缓存），跟着屏幕刷新逐帧送触控板滚动事件，打印每帧主线程耗时和掉帧。不走 AppDelegate（不发心跳、不检查更新）。
- `--perf-hover` 把光标挪到面板中间并让面板接收鼠标；不加时会先把光标挪到主屏左下角（两种都会移动真实光标）。`--perf-flick` 模拟触控板甩动 + 松手后的惯性滑行。
- 对照：`TOKEI_PERF_VARIANT=nomask,noblur,nobackdrop,noanim,nohit,nocardhover`（逗号分隔）关掉对应的层再量；`nohit` 让页面内容不参与命中检测，`nocardhover` 让卡片不挂悬停跟踪区域。
- 「App 准备画面」的真实耗时以 Instruments 的 Animation Hitches 为准：先启动测量版，再 `xcrun xctrace record --template 'Animation Hitches' --attach <PID>`。**不要用 `--launch`**：它会去启动 `/Applications/Tokei.app` 里装好的正式版。

### 本地装机与可分发 DMG

- `scripts/dev-install.sh` 在 `~/Library/Caches/tokei-dev-build` 编译，默认 `TOKEI_ARCHS=arm64`、`TOKEI_SKIP_DMG=1`；旧版本备份到 `~/.tokei-dev-backups/`（默认留 10 个，`TOKEI_BACKUP_KEEP`）。攒一批改动验证过再装一次，不用每个小改动都装。
- 本地验证用 DMG：`TOKEI_LOCAL_BUILD=1 TOKEI_ARCHS=arm64 ./Tokei/package.sh`（或在 `Tokei/` 目录下跑 `./package.sh`），产物复制到 `~/Downloads/` 用新文件名。本地构建的 `.app` 落在 `~/Library/Caches/tokei-package/`（不进项目目录）。**不要在 `Tokei/Tokei.app` 和 `~/Downloads/` 留 `.app`**（会被 Spotlight/启动台收录成第二个 Tokei）。
