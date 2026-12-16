# Devin CLI 用量采集规格

`collector/tools/devin.py` 的依据。口径与旧脚本 `scan_devin` 及 `compute()` 里 Devin 的格式化、重算一致。只管 token；账号额度见 `quota-devin.md`（输出在 `devin.quota`）。

## 1. 位置

CLI 自己的会话库 `sessions.db`，候选（按顺序，按真实路径去重，只读第一个存在的）：`$TOKEI_DEVIN_CLI_DB`（可多个，系统路径分隔符）、`~/.local/share/devin/cli/sessions.db`、`~/Library/Application Support/devin/cli/sessions.db`、`$APPDATA/devin/cli/sessions.db`、`$LOCALAPPDATA/devin/cli/sessions.db`（两个变量未设时为 `~/AppData/Roaming`、`~/AppData/Local`）。与桌面端（Windsurf 改名而来）的套餐缓存无关。

## 2. 记录

只读打开，一个事务内读完（会话表与消息表同一快照）。

- `message_nodes` 必须有 `session_id`、`chat_message`、`created_at`，否则无数据。`chat_message` 是整条消息 JSON（可能是 BLOB，按 UTF-8 解码，解不了跳过）。
- 取 `metadata.metrics` 的 `input_tokens`、`output_tokens`、`cache_read_tokens`、`cache_creation_tokens`（Anthropic 口径，四桶并列，不相减；整数化，坏值、负数记 0，数字字符串可用）；四数之和为 0 跳过。
- 时刻：先取 `metadata.created_at`（秒 / 毫秒数字或数字字符串，或 ISO 字符串），认不出就用行上的 `created_at`；都没有或不为正的跳过。按本地时区归日。
- 模型：`metadata.generation_model`（去空白），没有就用 `sessions.model`（会话表有 `id`、`model` 列时）。
- 计时：`metrics.ttft_ms` 与 `total_time_ms` 都是数字时记一个速度样本：生成秒数 = (总耗时 − 首字) / 1000，首字 = ttft / 1000，输出 token 为 `output_tokens`。

## 3. 去重

同一次回复会写进两个兄弟节点（时刻与用量完全相同）。键 =（会话, 消息自带的时刻原值, 模型, 四个数），相同只算一次；消息没带时刻（用了行时间）时时刻位置换成节点 ID（`node_id`，没有该列用 `rowid`），即不合并。

## 4. 汇总

- 模型与价格：价格表认得模型的身份（精确在价格表里）就用它记账、计价；认不得但去掉档位后缀（`-minimal/-low/-medium/-high/-xhigh/-max`）后认得的，记成「基础模型-档位」（档位小写）、按基础模型计价；都认不得保留原名、成本 0；没有模型记成 `devin`。逐条成本 = 输入×入价 + 输出×出价 + 缓存读×读价 + 缓存写×写价。
- 逐日：四类 token、成本、按模型分行、速度样本、当天有用量的会话 ID（排序）。消息按 `created_at, 节点` 顺序读。
- 读取顺序：库是新版结构（`message_nodes` 有整数主键 `row_id`、`session_id` 非空且有以它打头的非部分索引，会话表有 `last_activity_at` 且读得出行）时逐会话读、按 `GROUP BY session_id` 的顺序把各会话的逐日并起来；否则整表一次读。两种读法数字相同，只影响同成本模型行的先后和成本相加顺序（与旧脚本各自的路径一致）。
- 范围：共用 `token_range`；模型行按 Devin 的查价规则附单价，名字写成「基础模型展示名 · 档位」（无档位就是基础模型展示名，认不得价格就是原名），`pref` 恒为空。随后按本次价格表重算：有价格的行成本 = 输入×入价 + (输出+推理)×出价 + 缓存读×读价 + 缓存写×写价（保留 6 位），没价格的保留原成本、单价记 0；范围成本为各行之和（6 位）。
- 缓存：整库一个条目，签名 = 主库与 `-wal` 的修改时间纳秒和大小 + 价格表指纹（缓存里有按价格算好的成本）。签名变了整库重读。

## 5. 与旧脚本的不同

- 无（输出层面）。不照搬：旧脚本按会话分区的增量缓存和 15 分钟复查（新实现签名一变整库重读，结果相同）、账本、项目、按小时分布。

## 6. 对比结果（2026-12-15）

本机没有 Devin CLI 数据。脱敏样本 `tests/collector/fixtures/devin/home`（由同目录 `make_fixture.py` 生成）：兄弟节点重复、没带时刻按节点区分、档位后缀（claude-opus-5-5-high、会话表里的 gpt-5.5-high）、无模型、认不得价格的模型、字符串数字、BLOB 消息体、坏 JSON / 非对象 / 无 metrics / 全 0 / 时间坏、第二个候选位置上不该读的库。4 天，完全相同 741，差异 0；热缓存重跑一致。另把样本的会话索引删掉（走整表一次读的路径）对比：同样完全相同 741、差异 0。坏库（不是 SQLite）两边都报错，只在单元测试里覆盖。

## 按项目的用量（project_usage_days）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`（形状与用法见 `commands.md` 第 2 节），以 `days` 结尾，不进账本。项目是会话库里的 `working_directory`（只认绝对路径，没有的不进这张表）；token 含输入、输出、缓存读写，模型行是记账用的模型名（可能带档位）；成本是估算的。`days[日期]["hours"]` 本来就有。
