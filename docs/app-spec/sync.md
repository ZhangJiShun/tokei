# 多设备同步：行为规格

这份规格按 2026-12 时现有的行为整理，是 App 同步层（`Tokei/Sources/Tokei/Sync/`）照行为重写时依据的事实。
文件格式、`~/.tokei/config.json` 的字段、Git 调用的安全参数都**必须保持兼容**：已经在用同步的设备
升级以后，不需要任何操作就继续正常同步。

同步分两头：
- **快照写入**由 Python 采集器负责（`collector` 的 `--write-sync`，见 `docs/collector-spec/shell-sync-pricing.md`），不在本层。
- **App 同步层**负责：读写同步配置、读其他设备的快照、把多台设备的用量合成「全部设备」、
  在同步仓库里跑一次「生成快照 → 提交 → 拉取 → 变基 → 推送」的 Git 事务。

---

## 1. 配置文件 `~/.tokei/config.json`

路径来自 `TokeiPaths.configFile`；写入时的锁文件是同目录的 `config.lock`（`TokeiPaths.configLockFile`）。
这个文件同时被 Python 采集器读、被几个设置开关写，所以同步层**只改自己负责的键，其它键原样保留**。

同步用到的字段：

| 字段 | 类型 | 含义 |
| --- | --- | --- |
| `device_id` | 字符串 | 本机设备名，也是本机快照文件名（`<device_id>.json`） |
| `sync_dir` | 字符串 | 同步仓库路径，支持 `~`；去掉首尾空白后为空时用默认 `~/.tokei/sync` |
| `auto_sync` | 布尔，可缺省 | 是否自动同步 |
| `sync_interval` | 整数（分钟），可缺省 | 自动同步间隔，只认 30 / 60 / 120，其它值或缺省都按 30 |

读配置：文件不存在、不是合法 JSON、缺 `device_id` / `sync_dir` 时视为「没有同步配置」。读出来的
`device_id` 去掉首尾空白。

写同步配置（`saveConfig`）：
1. 设备名先去首尾空白，再按第 2 节校验，不合法直接拒绝。
2. 在 `config.lock` 上加排它锁（`lockf`，锁文件权限 0600），**锁内重新读一遍磁盘**。
3. 设备名一旦绑定就不能被改：磁盘上已有合法的 `device_id`，或者内存里已加载了合法的
   `device_id`，新值与它不同就拒绝，磁盘一个字节都不动。这样多个 Tokei 进程也改不掉已绑定的设备名。
4. 写入 `device_id`、`sync_dir`；`auto_sync`、`sync_interval` 有值就写，为空就删掉这个键。
5. 其它键（各工具开关、未知键）全部保留。

其它开关的写入（同一把锁、同样保留其它键）：
- `qoder_ide_enabled`、`grok_live_quota_enabled`、`qwenwork_quota_enabled`、`doubaowork_quota_enabled`：布尔。
- `<工具>_quota_enabled`：工具只限 `cursor`、`grok_bot`、`zed`、`sub2api`、`zai`、`antigravity`、
  `devin`、`minimax`、`opencode_go`，其它名字一律拒绝。
- 文字设置只限 `sub2api_base_url`、`zai_region`、`zai_usage_scope`、`zai_organization`、`zai_project`：
  去首尾空白，空值就删键；读取时也去空白，空值当作没有。
- 磁盘上的文件存在但不是 JSON 对象时，开关写入失败，不覆盖原文件。

写盘统一用 `AtomicFileStore.writePrivate`（先写临时文件再原子替换，权限 0600），JSON 带缩进、键排序。

## 2. 设备名

- 合法设备名：去首尾空白后非空；不是 `.` 或 `..`；不超过 128 个字符；不含控制字符（码位 < 32）、
  `/`、`\`、NUL。中文和空格都可以（例：`办公室 Mac`）。
- 本机快照文件就是 `<device_id>.json`，放在同步仓库**根目录**。
- 判断「是不是本机的文件」时**不分大小写**（macOS 默认文件系统不分大小写）。

## 3. 同步仓库与快照文件

同步仓库是一个普通 Git 仓库（工作树根目录下有 `.git` 目录），分支 `main`，远端 `origin`。
仓库根目录下每台设备一个 `<设备名>.json`。

快照是一个 JSON 对象，顶层既有用量字段（和采集器 `--json` 的输出同构，`claude`、`codex`……），
也有以下划线开头的元数据：

| 键 | 必需 | 含义 |
| --- | --- | --- |
| `_ts` | 是 | 写入时刻，Unix 秒，整数 |
| `_device` | 否 | 写入设备名（App 以文件名为准，不读它） |
| `_range_bounds` | 否 | 各统计区间在写入设备上的日期边界：`{"today": {"start": "2026-12-15", "end": "2026-12-16"}, …, "all": {"start": null, "end": null}}` |
| `_dashboard` | 否 | 数据页用：`{"daily": [...], "wrapped": {"all": …, "1d": …}}` |
| `_ledger`、`_quota_anchors`、`_pricing`、`_errors` | 否 | 采集器自己用，App 不读 |

读其他设备快照（`loadPeers`）：
- 没有同步配置 → 返回一条「配置」问题；同步目录不存在 → 一条「读取」问题；目录列不出来 → 一条「读取」问题。
- 按文件名排序，只看 `.json` 结尾的文件，跳过本机文件（不分大小写）。
- 每个文件独立判断，一个坏文件不影响别的文件，问题按文件、按阶段记下来：
  读取失败 → `读取`；不是 JSON 或顶层不是对象 → `JSON`；没有整数 `_ts` → `时间戳`；
  去掉所有 `_` 开头的键后解不成用量结构 → `用量结构`。以上任一失败，这台设备不计入。
- `_dashboard`、`_range_bounds` 解不开时各记一条问题，但设备照样计入（数据页 / 区间对齐退化）。
- 没有 `_range_bounds`（老版本快照）时，用 `_ts` 那一刻在**本机日历**上算出的区间边界代替。
- 缓存：按「文件路径 + 修改时间 + 文件大小」缓存上一轮的解析结果（含问题），文件没变就直接复用，
  不再重读、重解码；本轮没再出现的文件从缓存里清掉。读不到修改时间或大小的文件不缓存。

## 4. 区间对齐

统计区间：今日、昨日、本周（周一起）、上周、本月、本年、全部。每个区间的边界是
`[start, end)` 两个 `yyyy-MM-dd` 字符串（按当前日历和时区，`en_US_POSIX` 格式），「全部」两端都为空。

合并某台设备时，按「对方区间的边界 == 本机哪个区间的边界」把对方的区间映射到本机：
- 对方「全部」总是并进本机「全部」。
- 对方其它区间只有边界和本机某个区间**完全相等**才合并，对不上就丢弃。
  例：对方快照是昨天写的，它的「今日」边界等于本机的「昨日」，就并进本机「昨日」；它的「今日」不会被算进本机「今日」。
- 对方没有某个区间的边界，这个区间不合并。

## 5. 合并规则（全部设备 = 本机 + 每台对端依次并入）

合并不修改输入。token 相加与对端的先后无关；额度择优在「更新时间相同、过期状态也相同」时保留先拿到的那份。

### 5.1 token 类区间：逐项相加

按第 4 节的映射，每对区间做：
- 计数类字段相加：输入、输出、缓存读、缓存写、推理、费用、会话数、积分、人民币费用等（各工具有的字段）。
- 命中率重算：
  - Claude / Hermes / OpenClaw / 通用 token 工具：缓存读 ÷（缓存读 + 输入 + 缓存写）× 100；
  - Codex / Gemini：缓存 ÷（缓存 + 输入）× 100；
  - Qoder 系列：缓存读 ÷（输入 + 缓存读 + 缓存写）× 100。
  分母为 0 时命中率为 0。
- 速度统计 `perf` 用 `SpeedReading.merged` 合并（每个带 `perf` 的区间都要合并）。
- 通用 token 工具（`TokenUsageSpan`）的 `tokens`、`requests` 两个字段**不相加**，保留本机的值（沿用现有行为）。
- 模型列表按模型合并后按费用从高到低排序：
  - Claude 模型按名字对齐；`web_searches`、`web_fetches` 只要一边有值就相加（缺的一边当 0），两边都没有保持为空。
  - Gemini 模型按名字对齐，输入 / 输出 / 缓存 / 思考 / 费用相加。
  - 通用 token 模型：有 `model_id` 的按 `model_id` 对齐，没有的按名字对齐（只和同样没有 `model_id` 的对齐）；
    各计数相加；本机这一行没有单价（输入、输出单价都是 0）而对端有，就整组采用对端的单价
    （输入、输出、缓存读、参考模型）；本机名字是「未知」而对端有名字，就用对端的名字。
- Grok：除相加外，
  - `usage_available` 取或；合并后有真实用量时 `tokens` = 输入 + 输出 + 缓存读 + 缓存写 + 推理；否则 `tokens` 直接相加；
  - `turns`、`tools`、`duration`、`ctx_used`、`ctx_window`、`errors`、`cancellations` 缺省当 0 相加，结果总有值（两边都缺时为 0）；
  - `ttft`、`response` 按各自权重（max(turns, sessions)，用合并前的值）整数加权平均，总权重为 0 时为 0；
  - 上下文占比 `ctx` = ctx_used ÷ ctx_window × 100，窗口为 0 时为 0。
- Qoder（qoderwork / qodercli / qodercli_cn / grok_bot 的 token 区间）：另外相加积分、调用数、子代理、轮次、时长、工具数、估算数；
  `usage_available` 取或；`ctx` 按会话数加权平均。
- Qoder IDE（qoder）：相加输入、输出、缓存、会话、子代理、调用、消息、时长，`ctx` 按会话数加权平均（无命中率、无模型、无速度）。
- OpenClaw：另外相加任务数、完成数、失败数。
- 豆包办公（doubaowork）：区间用 `DoubaoWorkSpan.merged(with:)`（会话 ID 完整时取并集，否则取较大的会话数）；
  对端 `updated` 更新时，采用对端的 `updated` 和 `source`。
- Codex 的 Reserve 区间：对端有才合并；本机没有时先补一组全零区间再并入。

参与相加的工具：claude、codex（含 reserve）、gemini、grok、grok_bot（只合并区间）、qoderwork、qoder、qodercli、
qodercli_cn、hermes、zcode、mimocode、openclaw、pi、prime_agent、workbuddy、workbuddy_ai、codebuddy、
deepseek_harness、opencode（只合并会话用量，OpenCode Go 额度属于本机账号）、qwencode、kimicode、musecode、
cmdcode、copilot、devin、minimax。

### 5.2 模型名字段

grok、qoderwork、qoder、qodercli、qodercli_cn 的 `model` 是逗号分隔的名字列表：两边拆开、去空白、去重、保持先后，
再用 `", "` 连起来；都为空时为空。

### 5.3 额度：整组择优，不相加

额度属于账号，不能相加，只能挑一份最可信的整组采用。

**Claude 额度**（q5 / q7 / qf 及其 reset、stale，加 q_updated，共 10 个字段为一组）：
1. 先按「现在」重算对端的过期标记（快照可能是几小时前写的）：某个窗口有值时，
   `QuotaPolicy.isWindowStale(updated: q_updated, reset: 该窗口 reset, now: 现在)` 为真就算过期——
   即数据超过 30 分钟（`QuotaPolicy.standardStaleTTL`）、`q_updated` 缺失、时间超前超过容忍值、或 reset 时刻已过；
   没有值的窗口一律不算过期。
2. 对端三个窗口都没有值 → 不采用。本机三个都没有值 → 采用。
3. 都有值：比 `q_updated`（缺省当 0），对端更新就采用；相等时只在「本机任一窗口过期、对端都没过期」时采用。
4. 采用就 10 个字段整组替换，不和本机字段混用。

**Grok Bot 额度、Antigravity 额度**（`ProviderQuotaReport`）：
1. 「有数据」= available 或有 usage 或有窗口或有明细。对端没数据 → 不采用；本机没数据 → 采用。
2. 「有当前额度」= available 且至少一个窗口 `usage_known`、有 `used_pct`、reset 未过（没有 reset 当作未过）。
   两边这一点不同时，谁有当前额度用谁。
3. 否则比 `updated`（缺省当 0）：对端更新就采用；相等时只在本机 stale、对端不 stale 时采用。

其它账号类额度（cursor、zed、sub2api、zai、kimicode 额度、Devin/MiniMax/OpenCode 额度、Codex 账号）
采集器本来就不写进快照，合并时保持本机的。

## 6. Git 同步事务

一次同步 = 在同步仓库里跑一段 zsh 事务脚本，由 App 后台线程启动，结果回到主线程。

### 6.1 启动前（App 内）
- 没有配置 → `invalidConfiguration`「同步配置不可用」；设备名不合法 → `invalidConfiguration`「设备名不合法」。
- 同步目录下没有 `.git` **目录**（例如 `.git` 是文件的子模块 / 工作树）→ `invalidRepository`。
- 互斥锁：`<仓库>/.git/tokei-sync.lock`。拿不到锁立刻放弃，报 `busy`（退出码 75），快照不生成。
  - 采集器命令带监督进程（`supervisorExecutable`，即 Python）时：由监督脚本用 `flock` 非阻塞加锁、
    把事务放进新的进程组运行、超时（`transactionTimeout`，夹在 1～3600 秒，默认 240）或收到 TERM/INT 时
    先 TERM 整个进程组、3 秒后 KILL，再等最多 3 秒，退出码 30（`timedOut`）。进程组组长先退出、
    组里还剩忽略 TERM 的孙进程，也要被 KILL 掉。
  - 没有监督进程时：`/usr/bin/lockf -k -t 0 <锁> …`。
- 事务用 `/bin/zsh -f -c`（`-f` 不读任何 zsh 启动文件，防 `ZDOTDIR` 下的 `.zshenv` 改环境）。
- 工作目录 = 同步目录；标准输入接空设备；标准输出和错误合并成结果文字。
- 环境变量清理：去掉所有会把 Git 重定向到别的仓库或改 Git 配置的变量——
  `GIT_DIR`、`GIT_WORK_TREE`、`GIT_COMMON_DIR`、`GIT_INDEX_FILE`、`GIT_OBJECT_DIRECTORY`、
  `GIT_ALTERNATE_OBJECT_DIRECTORIES`、`GIT_NAMESPACE`、`GIT_PREFIX`、`GIT_EXEC_PATH`、`GIT_SHALLOW_FILE`、
  `GIT_GRAFT_FILE`、`GIT_QUARANTINE_PATH`、`GIT_CEILING_DIRECTORIES`、`GIT_DISCOVERY_ACROSS_FILESYSTEM`、
  `GIT_CONFIG`、`GIT_CONFIG_GLOBAL`、`GIT_CONFIG_SYSTEM`、`GIT_CONFIG_NOSYSTEM`、`GIT_CONFIG_PARAMETERS`、
  `GIT_CONFIG_COUNT`、`GIT_CONFIG_KEY_*`、`GIT_CONFIG_VALUE_*`、`GIT_ASKPASS`、`SSH_ASKPASS`、
  `GIT_SSH_VARIANT`、`ZDOTDIR`，以及 `TOKEI_OPENCODE_GO_API_KEY`。
- 再设定成「绝不交互」：`GIT_TERMINAL_PROMPT=0`、`GIT_ASKPASS=/usr/bin/false`、`SSH_ASKPASS=/usr/bin/false`、
  `SSH_ASKPASS_REQUIRE=never`、`GCM_INTERACTIVE=Never`、`GIT_EDITOR=true`、`GIT_SEQUENCE_EDITOR=true`、
  `GIT_NO_REPLACE_OBJECTS=1`、`GIT_SSH_VARIANT=ssh`、
  `GIT_SSH_COMMAND=/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15 -o ConnectionAttempts=2 -o ServerAliveInterval=15 -o ServerAliveCountMax=2`、
  `TOKEI_OPENCODE_GO_QUOTA=0`（同步快照不去查 OpenCode Go 额度）。

### 6.2 事务里每条 Git 命令都带的参数
`/usr/bin/git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgSign=false
-c rebase.updateRefs=false -c rebase.autoStash=false -c push.gpgSign=false -c push.followTags=false
-c remote.origin.mirror=false …`：不跑任何钩子（pre-push、reference-transaction……）、不签名、不跟推标签、
变基不顺带改别的分支、不自动暂存、不镜像推送。

### 6.3 事务步骤与退出码

| 退出码 | 结果 | 何时 |
| --- | --- | --- |
| 0 | `success` | 推送成功，或远端已经包含本机提交 |
| 20 | `invalidRepository` | 不是 Git 仓库；工作树根目录和当前目录不是同一个（`core.worktree` 指向别处）；没有 `origin` |
| 21 | `foreignOperation` | 有未完成的 rebase / merge / cherry-pick / revert / bisect / sequencer，或有未解决冲突，或 Tokei 恢复标记异常 |
| 22 | `detachedHead` | 不在分支上，或不在 `main` |
| 23 | `dirtyRepository` | 工作区或待推送历史不安全（见下） |
| 24 | `snapshotFailed` | 采集器生成快照失败，或本机快照缺失 / 有大小写重名 |
| 25 | `fetchFailed` | 拉取 `origin main` 失败或拉完没有 `origin/main` |
| 26 | `commitFailed` | 暂存或提交本机快照失败 |
| 27 | `rebaseFailed` | 变基失败 |
| 28 | `recoveryFailed` | 写不了变基恢复标记 |
| 29 | `pushFailed` | 推送失败且不是竞争（认证、权限），或三次重试都失败 |
| 30 | `timedOut` | 监督进程超时或被信号中断 |
| 75 | `busy` | 拿不到仓库锁 |
| 其它 | `unknown` | — |

步骤（任一步失败就按上表退出，**之前的检查失败时快照命令根本不会运行**）：
1. 仓库自检：能解析 git 目录和工作树根目录，工作树根目录（解析符号链接后）就是当前目录。
2. 遗留状态：
   - `.git/rebase-merge` 或 `.git/rebase-apply` 存在 → 21。无论有没有 Tokei 的恢复标记都**保留现场、不自动 abort**
     （提示文字区分「上次 Tokei 遗留」和「外部 rebase」）。
   - 只有恢复标记 `.git/tokei-sync-rebase`、没有 rebase 目录：标记格式合法且当前在 `main` → 删掉标记继续；否则 → 21。
   - `MERGE_HEAD`、`CHERRY_PICK_HEAD`、`REVERT_HEAD`、`BISECT_START`、`sequencer` 目录、`ls-files -u` 有冲突 → 21。
3. 分支：必须在 `main`（`symbolic-ref`），否则 22。
4. 有 `origin` 远端（否则 20），`fetch origin main` 成功且有 `origin/main`（否则 25）。
5. 工作区检查：
   - 其他设备的快照（根目录 `*.json`，排除本机文件，不分大小写）相对 HEAD 有任何改动（已暂存或未暂存）→ 23，
     提示里列出文件名，文件不动。
   - 除本机快照和 `.DS_Store`（不分大小写）以外，有任何未提交改动或未跟踪文件 → 23。
6. 审计本地待推送历史（`origin/main..HEAD` 的每个提交）：必须只有一个父提交（没有 merge、没有根提交）、
   必须改了本机快照、不能改本机快照以外的任何文件，否则 23。审计时把提交列表写到 `.git/tokei-sync-audit.<进程号>`，
   审计结束删掉；审计前后 HEAD 变了 → 23。
7. 运行快照命令（采集器把 `<设备名>.json` 写进仓库），失败 → 24。
8. 本机快照必须恰好一个文件（已跟踪或未跟踪且未被忽略；大小写重名算多个）→ 否则 24。
   再查一遍：除本机快照和 `.DS_Store` 外不能有改动 → 否则 23。
9. 只暂存本机快照；有改动才提交，`commit --no-gpg-sign --only -m "tokei sync <设备名>" -- <本机快照>`。
   提交后除 `.DS_Store` 外工作区必须干净 → 否则 23。
10. 推送循环，最多 3 次：
    1. 若 `origin/main` 不是 HEAD 的祖先就变基：先写恢复标记，`rebase --merge origin/main`；成功删标记；
       失败且 rebase 目录还在 → 保留现场退出 27；失败但没有 rebase 目录 → 删标记退出 27。
    2. 再审计一遍 `origin/main..HEAD`（同第 6 步）；记下审计过的提交号；确认仍在 `main`、工作区干净、HEAD 没变。
    3. 推送**审计过的那个提交号**：`push origin <提交号>:refs/heads/main`（不推 `HEAD`，防审计后 HEAD 被别人挪走）。
       成功后 HEAD 若已变 → 23（提示检查外部 Git 操作），否则成功。
    4. 推送失败：重新 fetch（失败 25）；HEAD 变了 → 23；远端已包含审计过的提交 → 成功；
       远端没有新提交（`origin/main` 是它的祖先）→ 29（认证或权限问题，不重试）；
       第 3 次了 → 29；否则等 1 秒、2 秒再试，并输出「正在重试 n/3」。

恢复标记 `.git/tokei-sync-rebase` 格式（v2，权限 0600，先写临时文件再改名）：
```
tokei-sync-rebase-v2
refs/heads/main
<变基前 HEAD>
origin/main
<变基目标提交，40 或 64 位小写十六进制>
pid=<进程号>
started_at=<UTC 时间 YYYY-MM-DDTHH:MM:SSZ>
```
合法 = 第 1、2、4 行如上，第 5 行是 40 或 64 位小写十六进制。

### 6.4 结果与提示
- 结果文字 = 事务的全部输出（去首尾空白）；为空时：成功「GitHub 已同步」、忙「另一同步任务正在运行」、
  其它「同步失败，退出码 N」。失败时脚本输出以 `Tokei sync error:` 开头的一行中文原因。
- 回调总在主线程。
- 界面（`AppStore.doSync`，不在本层）：成功显示「已同步 时:分」并清零连续失败次数，复用新鲜的本机结果或重新刷新；
  `busy` 显示「同步任务已在运行」，不算失败；其它失败累计连续失败次数，第二次起显示「同步失败（连续 N 次）」，
  结果文字作为详情。

## 7. 自动同步时机（`AppStore` / `AppDelegate`，不在本层，记录在此便于对照）
- 启动时 `sync_interval` 不在 30/60/120 里就纠正成 30 并写回配置。
- 开启了同步且 `auto_sync == true` 才自动同步：启动后 5 秒同步一次，之后每隔 `sync_interval` 分钟一次。
- 后台暂停期间不同步；恢复时按「上次开始同步的时间 + 间隔」补算下一次。
- 离线模式不同步；同一时间只有一个同步（`syncing` 标志 + 仓库锁双保险）。
