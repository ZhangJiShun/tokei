# Antigravity 额度

`collector/quotas/antigravity.py`（入口、进程识别、直连、合并表）+ `collector/quotas/antigravity_probe.py`
（`agy -p /usage` 探测、状态文件、在用判断、孤儿进程回收）。默认开，`TOKEI_ANTIGRAVITY_QUOTA` /
`antigravity_quota_enabled` 可关。结果放顶层 `antigravity`，出错记 `errors.antigravity_quota`。

## 1. 三个来处

1. **直连**本机已经在跑的语言服务，问额度摘要和账号（第 2 节）；
2. 直连不了时，在 agy 运行或在用期间跑 agy 自带的只读命令 **`agy -p /usage --output-format json`**
   （不耗额度、不新建会话；第 4 节）；
3. **合并表**里的旧读数（第 3 节）。最终输出总是由合并表生成。

`TOKEI_FORCE_QUOTA_REFRESH=1`（手动刷新）：不用“90 秒内列过进程没找到”的结论、不用直连缓存、
探测只要求离上次尝试 15 秒以上。

## 2. 找进程与直连

### 列进程

- `/bin/ps -ax -o pid=,command=`，限时 2 秒；失败当没有进程（这时不记“没找到”）。
- 认法（只看命令行第一个词的程序名，`zsh -c "agy …"` 这种包装不算）：
  - `ide`：命令行里有 `language_server`（或 `language-server-…`）程序，且带 `--app_data_dir … antigravity`
    或路径含 `antigravity.app/`、`/gemini.app/`、`antigravity ide.app/`（桌面版 / IDE）；
  - 程序名是 `agy`：第一个参数 `acp` → `acp`；有 `-p` / `-p=…` → `print`；否则 `cli`（交互式）。
  - `print` 且参数里连续出现 `-p /usage --output-format json` → 标为探测进程（我们自己起的那种）。
- 从命令行取 `--csrf_token`、`--extension_server_port`（1–65535）、`--extension_server_csrf_token`、
  `--gemini-dir`（非 ide）。
- 一个都没找到时写 `antigravity_scan_cache.json` `{"empty_at": 秒}`，90 秒内不再列进程；找到就删掉它。

### daemon 文件（桌面版 2.x 的 hub 模式命令行里已不带口令）

- `~/.gemini/{antigravity,antigravity-ide,antigravity-backup}/daemon/` 下的 `ls_*.json` 与 `hub_*.json`
  （合在一起按路径排序）：`pid`、`csrfToken`、`httpsPort`、`httpPort`。
- pid 活着（`kill(pid, 0)`，无权限也算活着）且其中某个端口确实在听（`lsof`）才用；ps 没认出这个 pid
  就补一个 `ide` 进程。口令只在内存里用，不写进任何文件。
- 监听端口：`/usr/sbin/lsof`（或 `/usr/bin/lsof`）`-nP -iTCP -sTCP:LISTEN -a -p <pid>`，取 `:端口 (LISTEN)`。

### 直连

- 只直连 `acp`，以及有口令或 daemon 端口的 `ide`。交互式 agy 和 `agy -p` 的口令只在它内存里，
  直连必然 401，还会在它日志里留 TLS 错误，所以不碰。
- 先查缓存：`provider_quota_cache.json` 的 `antigravity` 项，指纹 =
  `marker("antigravity", "quota-summary-v5", sha256(账号) 或空)`（账号取最近一次存下的结果里的），
  300 秒内直接用，**不**因“用满”放宽到一小时（本机服务随时能问，放宽会越过在用时 600 秒的过期线）。
  命中缓存时不并表，输出仍从合并表来。
- 地址顺序：扩展端口（先扩展口令、再主口令，都带口令头）→ daemon 端口 → 其余监听端口，每个端口先 http
  后 https，去重；上次成功的协议（`agy_probe_state.json` 的 `last_scheme`）排前面。
- 请求：`POST <协议>://127.0.0.1:<端口>/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary`，
  体 `{"forceRefresh": true}`；头 `Connect-Protocol-Version: 1`、`Content-Type: application/json`，
  有口令时加 `X-Codeium-Csrf-Token`。本机 https 不校验证书。
- 摘要得出窗口后，再在同一地址 `POST …/GetUserStatus`，体
  `{"metadata": {"ideName": "antigravity", "extensionName": "antigravity", "ideVersion": "unknown", "locale": "en"}}`，
  失败不影响结果。账号 = `userStatus.email`；套餐 = `userTier.name`，没有就依次用 `planStatus.planInfo` 的
  `planName / planDisplayName / displayName / productName / planShortName`。
- 时间预算：ps 2 秒；直连全部合计 5 秒（每次请求最多 1 秒，每个进程查端口最多 2 秒）；
  探测见第 4 节。最坏情况加起来小于整轮 30 秒。
- 成功：存缓存（指纹按这次的账号），记 `last_scheme`。全部失败时记住最值得报的错误：
  401/403 > 超时 > 其他。

### 摘要 → 读数

`response.groups`（或顶层 `groups`）里每组按 `displayName` 归类：含 gemini 且含 argon → `gemini-argon`；
含 gemini → `gemini`；含 claude / gpt / third → `3p`；其他组不要。组内每个桶看 `window bucketId displayName`
（小写、`_` 换 `-`）：含 weekly / week / 7d → 周；含 5h / 5-hour / five hour / five-hour / session → 5 小时；
都不是不要。`gemini-argon-5h` 不要；同组同档只取第一个。

- 剩余比例：`remainingFraction`，或老格式 `remaining.remainingFraction` / `{case: "remainingFraction", value}`，
  限制到 0–1；重置时间 `resetTime`。
- `disabled: true`（周额度用光后官方把 5 小时档停用、给 1 和空重置时间）→ 记成停用，不当剩 100%。
- 不同组落到同一窗口时取剩余更少的。

## 3. 合并表 `antigravity_quota_table.json`

`{"version": 1, "windows": {窗口: {remaining, reset, observed_at, source, pending, disabled?}},
"last_reading_at", "last_source", "account", "plan", "direct": {account, plan, at, resets}}`，权限 0600。

一个窗口的新读数并进旧记录：

- 读不出数（剩余为空）：旧读数还有效（有数且没过重置时刻）就保留旧的；
- 旧记录没数或已过重置时刻 → 直接用新的；
- 新的重置时间比旧的晚 120 秒以上 = 新窗口，直接用；但若旧窗口还剩不到 100%、离重置还超过 120 秒，
  而新读数是 100% 且离重置差不多整个周期（≥ 周期 − 300 秒）→ 当作“占位”，先挂起确认；
- 新的重置时间早 120 秒以上：还没到期 → 挂起确认（纠偏）；已到期 → 过时读数，不要；
- 新读数没有重置时间时沿用旧的；剩余不升（≤ 旧值）→ 直接用；
- 5 小时窗口 100% 且离重置还超过 4 小时 55 分（刚开始、真没用过）→ 直接用；
- 同一来处、回升不超过 0.02 → 直接用（抖动）；其余回升 → 挂起确认。
- **挂起确认**：`pending = {remaining, reset, first_seen, placeholder?}`。同一候选（同类型；
  非占位要求重置时间差 ≤ 120 秒，占位要求不早于候选 120 秒以上）从 `first_seen` 起持续 300 秒后才接受，
  之前表里维持原值；候选变了重新计时。
- 停用的窗口直接记 `{remaining: null, reset: null, disabled: true}`。

其他规则：

- 直连拿到的账号和表里记的不同 → 先清空所有窗口（换号了）。`direct` 记下这次直连的账号、套餐和各窗口重置时间。
- `/usage` 不带账号：沿用 `direct.account/plan`，除非两边都还有效的窗口里有重置时间差超过 120 秒（不是同一账号）。
- 表里还没有窗口（刚升级）：用 `provider_quota_cache.json` 里最近一次 Antigravity 结果（不论指纹）打底，
  `observed_at` = 它的 `updated`。
- 清理：重置后超过一天的窗口、没有重置时间且 7 天没更新的窗口删掉。

### 合并表 → 输出

- 固定出四行：Gemini 5h、Gemini 周、Claude/GPT 5h、Claude/GPT 周；Gemini 4 Argon 周有记录且没停用时加在最后，
  标 `scope: "model"`（只限这一个模型，不参与“用满就放宽缓存”）。行 id `antigravity-<窗口>`。
- 已用 = (1 − 剩余) × 100；读不出写“暂时无法读取”、停用写“周额度用完，暂不适用”，`usage_known` 为假。
  每行另有 `cadence`（5h / week）、`group`（gemini / 3p）、`updated`（该窗口读数时刻）。
- 过了重置时刻的窗口照样带原 `reset` 输出（界面显示“已重置”）。
- 最新读数离现在超过阈值（在用 600 秒、空闲 2400 秒）→ 整体 `stale: true`、`source: "cache"`；
  整体不过期但某个窗口超过阈值 → 那一行 `stale: true`。
- `source` 平时是最近一次来处：`antigravity-local`（直连）或 `antigravity-cli-usage`（探测）。
- 表里没有能输出的窗口：直连有错误就抛出（记进 errors），否则返回空字典。

## 4. `/usage` 探测

### 什么时候跑

“有可探的 agy”= 有不是探测进程的 `cli` / `print` / `acp`，或拿不到口令的 `ide`。只在直连没拿到结果
（缓存命中不算）时考虑：

- 退避或未登录暂停期间（`next_allowed` 未到）不跑；既没有可探的 agy、也不在用 → 不跑；
- 手动刷新：离上次尝试 ≥ 15 秒就跑；
- 在用：最新读数 ≤ 180 秒不跑；刚从空闲转为在用立刻跑；否则离上次尝试 ≥ 180 秒才跑；
- 空闲：最新读数 ≤ 1800 秒不跑；离上次尝试 ≥ 1800 秒才跑。

### 在用 / 空闲（会话库 WAL）

会话目录 = `~/.gemini/antigravity-cli/conversations`、`~/.gemini/antigravity/conversations`、
`~/.gemini/antigravity-ide/conversations`、`~/.t3/userdata/providers/antigravity/*/antigravity-acp/conversations`
+ 学到的目录 + `TOKEI_ANTIGRAVITY_DIR`。每轮记下各 `*.db-wal` 的大小和修改时间（`wal_stamps`）。
非空且大小变了、或修改时间前进了、或已有基线后新出现且 5 分钟内改过 → 算写过，`last_growth_at = 现在`；
离 `last_growth_at` 不超过 300 秒 = 在用。兼容老格式 `wal_sizes`（只记大小，读到后换成新格式）。

### 学到的会话目录 `antigravity_dirs.json`

`{"dirs": [...], "updated": 秒}`：固定目录（存在或名字是 conversations 的）+ 以前学到的 + 运行中
`agy … --gemini-dir X` 的 `X/conversations`（以及存在的 `X/antigravity-acp/conversations`），去重；
内容没变且文件已在就不写。菜单栏和下一轮用量扫描都读它。

### 怎么跑

- agy 位置：`TOKEI_AGY_BIN`（必须是可执行文件，否则不探）；否则 `~/.local/bin/agy`、`/opt/homebrew/bin/agy`、
  `/usr/local/bin/agy`、PATH 里的 `agy`。
- 单飞：非阻塞抢 `agy_probe.lock`（`flock`），抢不到直接放弃（别的采集器正在探），不等。
- 版本门槛 1.1.11（更低的版本会把 `/usage` 当成一句提问、耗额度）：`agy --version`（限时 3 秒）读出
  `x.y.z`；按 (真实路径, 修改时间 ns, 大小) 缓存在 `version_cache`，二进制没换不重跑。读不出版本不探。
- 沙箱：`~/.tokei/agy-probe/work` 当工作目录（0700）；`~/.tokei/agy-probe/bin` 里放一定失败的
  `open` / `xdg-open` 并排在 PATH 最前，`BROWSER=/usr/bin/false`，`AGY_CLI_DISABLE_AUTO_UPDATE=true`——
  没登录的 agy 想弹浏览器也弹不出来。
- 子进程：新会话（`start_new_session`，进程组号 = pid），标准输入接空，输出合计上限 1 MiB，
  硬超时 12 秒。超时或超量 → 整组 SIGTERM，1 秒后还在就 SIGKILL；正常退出后也清一遍这个组，不留孙进程。
  起来后立刻把 `{pid, pgid, started}` 写进状态文件的 `probe`，结束后清掉。
- 结果：没超时、没超量，输出 JSON 的 `status` 为空或 `SUCCESS`，`command.data.groups` 换算后
  （`id → bucketId`、`name → displayName`、`remaining_fraction`、`reset_time`、`disabled`，规则同第 2 节）
  至少有一个读得出数或停用的窗口 → 成功：`failures = 0`、`next_allowed = 0`、`reason = null`、`last_success`。
- 失败：`failures + 1`；输出（含超时时已有的输出）里有登录字样（not logged in / logged out / sign in / log in）
  → `reason = logged_out`，暂停 6 小时；否则 `reason` = `timeout` / `status:<状态>` / `failed`，
  按失败次数退避 60、120、240、480、600 秒（之后一直 600）。

### 状态文件 `agy_probe_state.json`（权限 0600，不含口令）

`last_scheme`、`wal_stamps`、`wal_primed`、`last_growth_at`、`was_in_use`、`version_cache`、`last_attempt`、
`last_success`、`failures`、`next_allowed`、`reason`、`probe`。

## 5. 杀进程：只杀自己起的探测进程（高风险）

- 超时清理只对 spawn 自己起的那个子进程的进程组下手（新会话保证组里只有它和它的子孙）。
- **孤儿回收**（App 强杀采集器后，它起的探测进程会变成孤儿）：每轮开头看状态文件里的 `probe` 记录，
  以下**全部**满足才整组 SIGTERM → 1 秒 → SIGKILL：
  1. 记录里 `pid`、`pgid`、`started` 都有效；
  2. 已起超过 20 秒（20 秒内可能是另一个采集器正在跑的探测，不碰，记录也保留）；
  3. 这个进程组还活着；
  4. `getpgid(pid) == pgid`（pid 还在原来的组里）；
  5. `ps -o command= -p <pid>` 的命令行里连续出现 `-p /usage --output-format json`。
- 记录无效、组已不在、pid 换了组或命令行不对（pid 被系统复用给了别的程序）→ 只删记录，不杀。
- 不认别的来源的 pid：daemon 文件、ps 列表里的进程只读不杀。
- 测试里查进程、杀进程、起进程都由 `antigravity_probe.System` 提供，样本回放换成假的
  （`tests/collector/quota_hooks/antigravity.py`），杀进程组记成一条 `<kill-group>` 命令参与新旧比较；
  录样本时从不真的跑 `agy -p /usage`。

## 6. 只支持 macOS

旧脚本里 Windows 的进程列表（PowerShell）、监听端口、进程存活判断与“Windows 不探测”分支不搬。
