# 输出外壳、同步快照、价格维护、Grok Bot 导入：行为规格

第 5 批 C。对应旧脚本 `usage.30s.py` 的 `main_json`、`write_sync_snapshot`、`_sync_safe_usage_payload`、
`_write_configured_sync_snapshot`、`_pricing_metadata`、`update_prices`、`update_unknown`、`_schedule_pricing_refresh`、
`import_grok_bot_export`。新实现分四个模块，公共文件只在 `__main__.py` 里加一次分发：

| 模块 | 内容 |
|---|---|
| `collector/shell.py` | `--json` 外壳、`--local-only`、命令分发 `dispatch(argv)` |
| `collector/sync.py` | 同步快照（去账号信息、附加数据、落盘）、取数接口 `Sources` |
| `collector/pricing_update.py` | `--update-prices`、`--auto-update-prices`、`--update-unknown`、后台核价 |
| `collector/grok_bot_import.py` | `--import-grok-bot-usage 文件 起始日` |

## 0. App 实际怎么调用

查过 `Tokei/Sources/Tokei` 的调用点：
- `--json --no-sync-snapshot`（主刷新）、`--json --no-sync-snapshot --local-only`（首屏）：读标准输出；
  `UsageFeedLoader.runScript` 把所有 `_` 开头的键删掉后解码，`_errors` 只用来写日志。
- `--update-prices`（AppDelegate、设置页）、`--update-unknown`（设置页）：设置页读标准输出的最后几行显示结果。
- 同步层（`Sync/`）用 `--write-sync --device-id 设备名 --sync-dir 目录` 生成本机快照：这两个参数盖过 config.json 里的
  同名设置（`sync.override_config`），App 读到的 Claude 额度经环境变量 `TOKEI_CLAUDE_QUOTA_JSON` 交给采集器。
  App 以 `python3 -c <启动代码> <包内 collector 目录> 参数…` 运行（`UsageFeedLoader.scriptLauncherPython`，字节码缓存在
  `~/.tokei/cache/pycache`，不写进 App 包）；Linux 设备下载发布页附件 `tokei-collector.pyz` 后 `python3 tokei-collector.pyz …`。
- **SwiftBar 文本输出（不带参数的 `main()`）：App、安装脚本、文档都不再用，不实现。**
  不带参数、也不带任何已知命令时，新采集器照原来的参数解析走（只输出采集 JSON）。

解码规则（`Model.swift` 的 `Usage.init(from:)`）：`claude、codex、gemini、grok、hermes、openclaw、opencode`
七个键必须有，缺了整份不收；其余键缺了按空处理。旧脚本某个工具扫描出错时，仍输出该工具的空形状并在 `_errors` 记一笔。

## 1. `--json` 外壳

`python3 tokei-collector.pyz --json [--local-only] [--no-sync-snapshot]`

输出一行 JSON，在新采集器原有输出的基础上做这些对齐：

1. **错误字段**：`_errors`（旧）。有错误才有这个键（与旧脚本相同，没有错误不输出空字典）。
   新采集器内部的 `errors` 键在 `--json` 输出里换成 `_errors`，不重复保留。
   工具扫描出错的键名：旧脚本用扫描函数的名字，除 Qoder IDE（输出键 `qoder`）记成 `qoder_ide` 外，
   其他和输出键相同；额度错误键本来就一致（`claude_plan`、`codex_quota`、`antigravity_quota`……）。
2. **工具出错的空形状**：出错的工具仍输出它在“空目录”下的形状（用空的临时 HOME 和缓存目录跑同一个扫描函数得到；
   再失败就给 `{"ranges": {}}`），这样 `claude…opencode` 七个必需键永远在。
3. **`_pricing`**：`{updated_at, count, official_source, official_verified_at, official_count}`，
   读 `pricing.json` 的 `_meta` 和 `pricing_official.json` 的 `_meta`，缺字段用旧脚本的默认（`""`、`0`、`None`）。
4. **`_meta`**：新采集器自己的（版本、生成时间、今天），旧脚本没有，App 会丢掉所有 `_` 键，保留。
5. **扫描锁**：新采集器没有共享扫描缓存，也就没有等锁超时，不输出 `_errors.scan_lock`。
   （旧脚本这个键只在等锁 60 秒超时时才有；新采集器各工具缓存各自原子写。）
6. **`--local-only`**：不联网，额度字段给旧脚本 local_only 的空形状。
   - Codex 额度和账户信息照旧只读本机（日志里的读数、本地订阅缓存），不联网，查询用 `ctx.local_only = True`；
   - 其余来源（Claude 计划、Grok、Qwen Work、Kimi、各供应商）不查询，按各自模块 `place(result, {})` 放空形状，
     与旧脚本逐字段一致（`claude.q5 … = null`、`antigravity = {}`、`devin.quota = {}`……）。
   没有 `--local-only` 时额度全部来源都查（旧脚本 `compute()` 的行为）。
7. **供应商密钥从标准输入传入**：旧脚本只在 `TOKEI_HOST=tauri` 的 Linux 上、且环境变量 `TOKEI_PROVIDER_KEYS_STDIN=1`
   时读标准输入（最多 64 KB 的 JSON，只认 `SUB2API_API_KEY`、`Z_AI_API_KEY`、`TOKEI_MINIMAX_API_KEY` 三个字符串），
   读到的值优先于环境变量，并且读完就把 `TOKEI_PROVIDER_KEYS_STDIN` 从环境里去掉。
   新实现 `shell.read_provider_keys(stdin, env)`：条件、上限、三个键名完全一致，返回要放进额度 `Context.env` 的覆盖项
   （复制一份环境，不改 `os.environ`）。第 3 批的 `Context` 本身通过 `ctx.env` 读密钥，没有标准输入逻辑，这里补上。
   macOS 的 App 不走这条路（密钥经环境变量传入），所以只在上面的条件下读，其他情况不碰标准输入。

`--json` 结束后：
- 没有 `--no-sync-snapshot` 且账本没有“只读”标记：写同步快照（见第 2 节）。
- 没有 `--local-only`：调度后台核价（第 3 节）。
- 输出先于快照和核价，二者失败都不影响输出和退出码（旧脚本同样）。

## 2. 同步快照

### 位置和格式（必须与旧脚本一致）

- 配置：`~/.tokei/config.json`（`TOKEI_HOME` 可改目录）的 `sync_dir`（支持 `~`，空则 `~/.tokei/sync`）和 `device_id`。
  没有配置、设备名不合法、同步目录不存在 → 不写，不报错（`--json` 路径）；`--write-sync` 退出码 1。
- 文件：`<sync_dir>/<device_id>.json`，一个 JSON 对象，`ensure_ascii=False`，不缩进。
- 设备名合法性：去空白后非空；不是 `.`、`..`；不超过 128 字符；不含 `/`、`\`、NUL、码位 < 32 的控制字符。
  已有同名文件（不分大小写）就覆盖那一个。目标必须落在同步目录的真实路径之内（符号链接不跟随：临时文件写完 `os.replace`，
  把链接本身换掉，不写到链接指向的地方）。临时文件在同目录、`mkstemp(prefix=".tokei-sync-")`、权限 0600、`fsync` 后替换。
- 内容：`_sync_safe_usage_payload(用量)` 再加 `_device`、`_ts`（整数秒）、`_range_bounds`、`_dashboard`。

### 去掉账号信息（隐私，逐条与旧脚本一致）

1. 删顶层 `quota_identity`。
2. 删顶层 `cursor`、`zed`、`sub2api`、`zai`、`antigravity`（账号级额度）。
3. `_errors` 里去掉 `antigravity_quota`、`opencode_go_quota`（可能带本机连接细节）；其他错误保留。
4. `devin`、`minimax`、`opencode` 去掉 `quota`（token 保留）。
5. `codex` 去掉 `account`。
6. `claude` 里有 `accounts`、`email`、`account`、`org` 任一键就整段去掉这四个键。
7. `kimicode` 去掉 `p5、pw、r5、rw、q_updated、p5_stale、pw_stale、plan`。
8. `_quota_anchors` 里键以 `claude@` 开头或含 `@` 的去掉；剩下为空就删掉整个 `_quota_anchors`。
9. Grok Bot 没有账号字段，额度保留（对端用最新的一份）。
10. 去除是在拷贝上做的，不改调用方的原数据（`--json` 的标准输出仍带全部字段）。

### 附加数据

- `_range_bounds`：`today / yesterday / week / last_week / month / year` 各 `{start, end}`（ISO 日期，end 为开区间），
  `all` 为 `{start: null, end: null}`。`week` 的 end 是周一 + 7 天，`month`、`year` 的 end 是下个月/下一年的 1 号。
  `yesterday.end` = 今天，`last_week.end` = 本周一。
- `_dashboard`：`{"daily": [...], "wrapped": {"all", "1d", "7d", "30d", "365d"}}`，由 `collector/dashboard.py` 的
  `sync_dashboard()` 现算（统计命令 `--daily-costs` 和 `--wrapped` 的同一份计算）。取数接口 `sync.Sources.dashboard()`，
  返回空时快照不带 `_dashboard`（对端数据页退化，设备照样计入——`sync.md` 第 3 节已规定）。
- `_ledger`（仅 `--write-sync`）：账本全文，`ledger["tools"]` 非空才附。**数据来自会话 A**：接口
  `sync.Sources.ledger() -> dict`，默认读 `~/.tokei/ledger.json`（只读，不做备份恢复，读不出来抛 `LedgerUnreadable`）；
  A 的账本模块落地后把默认实现换成它。账本读不出来时 `--write-sync` 退出码 1、不写快照（旧脚本 `readonly` 行为）；
  `--json` 路径同样不写。
- `_quota_anchors`（仅 `--write-sync`）：周期锚点，文件 `~/.tokei/quota_cycles.json` 的 `anchors` 字典；
  文件不存在或为空不附；读不出来（坏 JSON）不附。接口 `sync.Sources.anchors() -> dict | None`。
- `_pricing`：同第 1 节，`--write-sync` 也带。

`--write-sync`：完整采集（同不带 `--local-only` 的 `--json`）→ 上面的组装 → 写文件；写成功退出 0，否则 1。不打印用量 JSON。

## 3. 价格维护

文件位置和格式不变：
- `pricing.json`（OpenRouter 目录）、`pricing_overrides.json`：用户目录 `~/.tokei/` 下有就用，没有用采集器同目录的那份
  （`paths.price_file`）。`--update-prices` 写目录文件时：用户目录里已有 `pricing.json` 就写它，没有就写同目录那份；
  `--auto-update-prices` 只写用户目录那份（不改 Git 跟踪的发布基准价目表，旧脚本同样）。
- `pricing_official.json`、`pricing_update_state.json` 固定在用户目录。`pricing_update_state.json.lock` 是非阻塞排它锁。
- 全部原子写：临时文件 + 替换，权限 0600，`separators=(",", ":")`。`pricing_overrides.json` 由 `--update-unknown` 写，
  带缩进（`indent=2`，旧脚本同样）。

### `--update-prices`
1. 拿价格更新锁；拿不到打印 `价格核对已在后台进行`，退出 0。
2. 依次更新两个来源，各自失败只记进状态、保留旧价：
   - `catalog`：`https://openrouter.ai/api/v1/models`（超时 30 秒，最多读 10 MB）。只留 `in/out` 任一非零的条目，
     单价 = 每 token 美元 × 1e6 取 6 位；带上 `name`、`canonical_slug`、`owned_by`；目录里不再有的旧模型保留并标 `retired: true`。
     写 `{"_meta": {source, updated_at, count, active_count, retained_count}, "models": {...}}`。
     输出一行 `已更新 N 个在线模型 → 路径`（有保留的：`已更新 N 个在线模型，保留 M 个历史模型 → 路径`）。
   - `openai`：`https://developers.openai.com/api/docs/pricing.md`，只解析 Standard 表，重定向后主机必须仍是
     `developers.openai.com`，页面最多 2 MB，至少 3 个模型。写 `pricing_official.json`
     （`{"_meta": {source, verified_at, count}, "models": {...}}`），输出 `已核对 N 个 OpenAI 官方模型价格`。
3. 至少一个来源成功退出 0，全失败退出 1；失败信息写标准错误：`更新失败:…` / `<来源> 价格核对失败，保留已有价格: <异常类型>`。
4. 状态文件记 `last_attempt、scheduled_at、errors、<来源>_checked_at、checked_models、unknown_signature`。

联网只去这两个官方来源，**不连上游作者的任何服务器**。旧脚本里的两个地址都是官方来源（OpenRouter 公共目录、OpenAI 文档），不是上游作者的。

价格变化不再需要“通知旧扫描缓存”：新采集器每个工具的缓存按价格表指纹判断，价格一变就自动重算
（`_record_pricing_changes` 只服务旧脚本的扫描缓存，不实现）。

### `--auto-update-prices`
同上，先按“是否到期”判断：到期条件与旧脚本相同（24 小时一轮；有错误 1 小时内不重试；5 分钟内刚试过不再试；
有没见过的新模型且和上次的清单不同则提前）。不到期只把 `scheduled_at` 清零、退出 0。拿不到锁时最多再等 1 秒。

### 后台核价（`--json` 结束后）
`TOKEI_AUTO_PRICING` 为 `0/false/off` 或 `config.json` 的 `auto_pricing_enabled` 为 `false` 时不做。
未知模型 = 今天范围里 `model_id` 或 `name` 在价格表里没有精确匹配的（取小写后的哈希，不落明文）。
没到期不启动；拿到锁后再判断一次；10 分钟内已排过队（`scheduled_at`）不重复启动；
否则起一个脱离终端的子进程 `python -m collector --auto-update-prices`（打包成 `.pyz` 时用 `.pyz` 本身），
把 `scheduled_at、pending_models、pid` 写进状态。启动失败写 `errors: ["launch"]`。整个过程不等待、不抛异常。

### `--update-unknown`
扫描本机日志里出现过的模型名，精确匹配不上的：按“同家族同档位”（`max/plus/flash/lite/turbo/pro/mini`）从价格表里
挑名字排序最靠后的一个估价，写进 `pricing_overrides.json` 的 `models`（并在名字和规范名不同时写 `aliases`）；
没有可估的只写别名。输出一行 JSON：`{"status":"ok","message":"所有模型价格已匹配","count":0,"added":[]}`
或 `{"status":"ok","count":N,"added":[{model, canonical, price, method}]}`，退出 0。

模型名扫描范围：旧脚本扫 Claude、Gemini、Pi、WorkBuddy 三个目录、Qwen Code 的日志。新实现用新采集器各工具的目录定位函数扫同样五类，
**有意差异**：Gemini 只读 `*.json` / `*.jsonl` 会话里的 `model` 字段，不解析 Antigravity 的 `.db`（protobuf）；
Pi 取消息里的 `model` 字段，不做旧脚本的“实际服务模型”换算。这两处只影响“要不要为某个新模型估价”，不影响已有价格。

## 4. `--import-grok-bot-usage <账单导出.csv> <起始日 YYYY-MM-DD>`

- 需要 Grok Bot 额度开关打开且有当前账号并有授权标记，否则报错
  `Grok Bot import: An active Grok Bot authorization is required`（标准错误，退出 1）。
- 读 Dashboard 的 CSV 导出（`utf-8-sig`），必需列 `Billing Item ID、Event Time、Product、Charge Category、Principal ID、Usage、Model`，
  只认 `Product = grok-bot` 且 `Charge Category = usage` 的行；一份导出只能有一个 `Principal ID`；
  按 `Billing Item ID` 去重；本地日期在 `[起始日, 今天]` 之内；`UsageSnapshot` 是 JSON 对象，
  字段 `prompt-text-tokens → in`、`completion-text-tokens → out`、`cached-prompt-text-tokens → cr`、
  `cache-write-text-tokens → cw`；token 总数为 0 的跳过；模型名空、过长（> 200）或不可打印记成 `unknown`。
- 存到 `~/.tokei/grok_bot_exports/<账号标记>.json`，账号标记 = `sha256("grok-bot-billing-export-v1\0<账号 ID>")`；
  目录权限 0700、`.lock` 文件上加排它锁；同一天只在新值 token 数 ≥ 已存的才覆盖。
- 成功输出一行 JSON：`{"from","through","days","tokens","events"}`，退出 0。没有可用记录报
  `The export has no Grok Bot token records in this date range`。
- 导出并入逐日用量不在导入命令里，而是读出时做（`days_with_exports`，口径见 `ledger.md`）：额度输出和统计命令都认导出的账单。

## 对比与测试

- `tests/collector/test_shell_sync_pricing.py`：`--json` 外壳（同一份夹具 HOME、固定时钟，去掉 `_meta` 后逐字段等于录好的样本）、
  `--local-only` 空形状、同步快照去账号信息（含 `_quota_anchors`、`claude@`）、快照落盘规则（符号链接、大小写、非法设备名）、
  价格解析和落盘（离线夹具）、`--update-unknown`、Grok Bot 导入。
- 样本：`tests/collector/fixtures/shell/`（脱敏的配置、价格目录、OpenAI 价格页、账单导出）。
- 录好的期望值：`tests/collector/fixtures/shell_sync_pricing/`（样本当初由旧脚本录制，说明见该目录 README.md）；本组原先与旧脚本逐字段对照的用例都改成对照这些样本。
