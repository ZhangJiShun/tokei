# Codex 用量采集规格

本页记录 Codex（CLI 与桌面版）会话日志的事实和 Tokei 的统计口径，是 `collector/tools/codex.py` 的依据；
第 6 节的价格解析是所有工具共用的（`collector/core/pricing.py`）。口径与旧脚本 `usage.30s.py` 一致。

## 1. 日志在哪

- 根目录：`$TOKEI_CODEX_DIR`（可多个，用 `:` 分隔）+ `~/.codex/sessions`，再加 `$TOKEI_CODEX_ARCHIVED_DIR` + `~/.codex/archived_sessions`。只保留存在的目录，按真实路径去重。
- 文件：名字以 `rollout-` 开头、以 `.jsonl` 或 `.jsonl.zst` 结尾。遍历方式同 Claude（跳过 `.` 开头、软链接跟随防环、每层按名排序、根内按路径排序）。每个文件换成真实路径，同一真实路径只算一次。这个顺序影响去重，必须固定。
- `.zst` 是压缩后的归档会话，内容不可变，整份解压读取。解码器按顺序找：Python 3.14 自带 `compression.zstd` → 第三方 `zstandard` 模块 → `zstd` 命令（`/opt/homebrew/bin`、`/usr/local/bin`、`/usr/bin`、`PATH`）。都没有就跳过这个文件。

## 2. 一行是什么

每行一个 JSON 对象，顶层 `timestamp`（UTC ISO）、`type`、`payload`。用到：

| 记录 | 判定 | 用途 |
|---|---|---|
| 会话头 | `type == "session_meta"`（只看前 20 行） | `payload.id`（或 `session_id`）= 会话 ID；`payload.forked_from_id` / `parent_thread_id` / `source.subagent.thread_spawn.parent_thread_id` = 父会话；`payload.history_base`（非空对象）= 分页续页标记 |
| 模型 | `type` 是 `turn_context` 或 `session_meta`，且 `payload.model` 非空（只看行的前 64 KB） | 此后的用量记到这个模型 |
| 回合开始 | `event_msg` / `payload.type == "task_started"` | 清空待配对状态；计时起点 |
| 旧式用量通知 | `event_msg` / `payload.type == "token_count"` | `payload.info.last_token_usage`（本次）和 `total_token_usage`（累计）；`payload.rate_limits` |
| 新式用量记录 | `type == "token_usage_record"` | `payload.usage`（本次）、`thread_token_usage`（累计）、`response_id`、`thread_id` |
| 计时触发 | 行首严格是 `{"timestamp":"…"(,"ordinal":N),"type":"…","payload":{"type":"…"`，且是 `response_item/function_call_output`、`response_item/custom_tool_call_output`、`event_msg/user_message` | 下一个请求从这一刻开始 |
| 首字 | 同样的行首，`payload.type == "item_completed"`，含 `"item":{"type":"Reasoning"` 或 `AgentMessage`，行尾 200 字节里的 `"started_at_ms":N` | 模型开始吐字的时刻（毫秒） |

用量四个数：`input_tokens`（含缓存）、`cached_input_tokens`、`output_tokens`、`reasoning_output_tokens`。只取行开头 1 KB 判断类型；类型不在上表的行不解析。时间戳解析不了的用量行跳过。

## 3. 单个文件的解析（状态机）

按行顺序处理，维护：当前模型、已见 `response_id`（sha256 后存）、待配对的新式记录列表、上一个旧式快照、上一个累计值、计时起点和首字。

1. **新式记录**：`usage` 不是对象 → 跳过。`response_id` 见过 → 跳过；否则登记。
   若它有累计值，且“累计四数 + 本次四数”恰好等于上一条旧式通知留下的快照 → 这是“旧式先写、新式后写”的双写，已经算过：把 `response_id` 补到上一条已记事件上（四数和累计都对得上时），清空快照，跳过。
   否则把本次四数放进待配对列表；`thread_id` 与本会话 ID 不同（分叉文件复制了父会话的记录）→ 跳过；否则按本次用量记账。
2. **旧式通知**：有累计值且与上一个累计值完全相同 → 重复快照，不记。本次四数在待配对列表里 → 是新式记录的镜像，不记，并从列表移除；若这条通知的额度是 Reserve，把之前那条新式事件改记为 Reserve。
3. 新旧两种记录的累计值都会更新“上一个累计值”。旧式通知还更新快照 = 累计四数（没有就是四个空）+ 本次四数。
4. **记账**：本次四数不全为 0 才出事件。模型 = 当前模型解析出的价格表 ID（见 6，只做精确匹配，不猜家族），没有模型记 `unknown`。这条记录的 `rate_limits` 是 Reserve（`limit_name` 去空白小写后为 `gpt-reserve`，或 `limit_id` 去空白后为 `base_model_inference`）时，模型记 `gpt-reserve`。日期按本地时区。
5. **计时**：`task_started` 和计时触发都把起点设为该时刻并清空首字；首字取起点之后最早的 `started_at_ms`。出事件时：有首字且结束晚于首字 → 生成秒数 = 结束 − 首字，首字不早于起点时首字延迟 = 首字 − 起点；否则有起点 → 生成秒数 = 结束 − 起点。出事件后起点和首字清空。

只解析到最后一个完整行（以换行结尾）为止；`.jsonl` 文件变大时从上次读到的位置接着读，前提是同一个文件（设备号+inode 不变）且上次结尾前 4 KB 的指纹不变，否则整份重读。续读时上面的状态全部接着用（包括往回修改已记事件）。

## 4. 跨文件去重

Codex 会把同一个会话写成多个文件：活跃目录和归档目录各一份、分页续页、恢复（resume）出新段、分叉（fork）时复制父会话开头。按顺序处理：

1. **段间补 ID**：同一会话 ID 的多个文件里，没有 `response_id` 的事件若“累计四数 + 本次四数”与某个有 ID 的事件相同（按文件顺序取第一个），就补上那个 ID；任一方是 Reserve，两边都改记为 Reserve。
2. **选正本**：按会话 ID 分组（没有 ID 按文件名）。组内按（事件数，最后事件时间，已解析字节数）从大到小：有 `response_id` 的文件，其 ID 集合被已选文件完全覆盖就丢掉；没有 ID 的文件，组内无 ID 文件超过一个时按 `history_base` 分页，同一页只留第一份。
3. **剔除复制的开头**（对每个正本文件）：
   - 有父会话（在正本里按会话 ID 找到，且不是自己）：从头逐条比较，两边都有 `response_id` 就比 ID，否则比“累计四数 + 本次四数”（累计必须完整），连续相同的条数要丢掉。
   - 否则若至少 2 条事件：找前两条的键与自己相同、且第一条时间更早的其他正本文件，取最长的连续相同前缀，≥ 2 条才丢。
   - 再从丢弃位置起：若连续 ≥ 5 条事件在同一秒内（按时间戳前 19 个字符），且都没有 `response_id`，视为回放转储，一并丢掉。
4. **同会话按 ID 去重**：同一会话有多个正本文件时，按路径排序依次累计，`response_id` 已出现过的事件不再计。

## 5. 汇总口径

- 每个正本文件按日期累计：in（含缓存）、cached、out、reason、成本，按模型分行（模型行的 `in` 是不含缓存的部分，`cr` 是缓存）。
- 拆分：模型名（去空白、小写）是 `gpt-reserve` 或最后一段是 `gpt-reserve`（如 `openai/gpt-reserve`）的进 Reserve，其余进主账；两边各自按天合并、各自数会话（会话 ID，没有就用路径）。
- 时间范围同 Claude。展示：命中率 = cached ÷ in × 100，输入显示不含缓存的部分。模型行先把同一模型不同写法（有无厂商前缀、大小写、`.` 与 `-`）合并，再按价格表 ID 合并，按成本从高到低，附单价；单价不是自己的（按别的模型估算）时用 `pref` 注明参照模型。

### 成本

按“计价模型”查价：Reserve 用 `openai/gpt-5.6-luna`；有价格的模型用自己；其余按 `openai/gpt-5.5` 估算。

- 价格表 `pricing_official.json` 对这个模型有长上下文档（门槛是 1 到 1000 万之间的整数，三个价都有效），且用户没有自定义这个模型的价格（或自定义的与内置相同）：输入超过门槛就整次用长上下文价。
- 否则输入超过 272,000：输入价 ×2、输出价 ×1.5、缓存读价 ×2。
- 成本 = (in − cached)×输入价 + cached×缓存读价 + out×输出价（每百万 token）。推理 token 已含在输出里，不另算。

## 6. 共用价格解析（`collector/core/pricing.py`）

价格来源，后者覆盖前者：内置默认价 → `pricing.json`（OpenRouter 目录）→ 合并后的覆盖表。覆盖表 = 内置修正 → （目录更新早于 2026-12-07 时）Antigravity 相关模型的内置价 → `pricing_official.json` 里通过校验的 OpenAI 官方价 → 用户的 `pricing_overrides.json`（与内置修正完全相同、且官方价里有的模型除外）。别名表 = 用户别名 → 内置别名 → 推理档别名。

价格文件先找 `~/.tokei/<文件名>`，没有就找采集器所在目录。

模型名 → 价格表 ID（“解析”）：
1. 空或 `<synthetic>`：无价（全 0）。
2. 别名（原样、小写、归一化后各查一次）。
3. 归一化：小写，去 `custom…:` 前缀，空白换 `-`，去 `:free`/`-free`；`muse-` 开头归 `meta/`；已带 `/` 原样；`claude` 开头去 `[1m]` 后缀和 `-8位日期`/`-latest`，末尾 `-5-5` 改 `-5.5`，加 `anthropic/`；`gpt`/`o数字`/`chatgpt` → `openai/`；`gemini` → `google/`；`grok` → `x-ai/`；`qwen`、`deepseek`、`glm`（`z-ai/`）、`mimo`（`xiaomi/`）、`minimax`、`hy3` 各有前缀；其余到目录里按裸名找唯一匹配。归一化结果在价格表里就用它。
4. 同一版本线上一个版本：按“前缀 + 主.次版本 + 档位后缀”（preview/日期后缀不算档位）在价格表里找不高于它的最近版本，先同档位、再基础款；同版本正式版优先。
5. 关键字粗分：含 `gemini` → pro / flash 两个代表；再按家族关键字（fable、opus、sonnet、haiku、gpt-5、qwen、deepseek、grok、glm、mimo、hy3）；都不中 → Opus 4.8（偏保守）。

“精确身份”（Codex 记模型名用）只做 2、3 和按目录 `canonical_slug` 反查，不做 4、5，查不到保留原名。“是否有价”只认 2、3、4、5 里落在价格表内的结果（以及 GLM-5.2 暂按 5.1）。

单价四项：输入、输出、缓存读、缓存写；`write1h` 有就用，Anthropic 模型没有时为 2×输入价。

## 7. 增量缓存

- 缓存按文件存：签名（修改时间纳秒:大小）、解析状态（含第 8 节的额度读数）、全部事件、会话头信息。签名、解析版本（`RULES_VERSION`，现为 2）不变就不重读。
- 缓存条目形状不对就丢掉这一条重新解析。响应 ID 只存 SHA-256 指纹。
- 文件消失就删掉对应条目。去重和汇总每轮用全部事件重新算，所以热缓存和冷启动结果一致。

## 8. 给额度查询的中间数据（`_quota_inputs`）

工具结果里多一个下划线开头的键 `_quota_inputs`，只给 `collector/quotas/codex.py` 用，组装输出时删掉（见 quota-codex.md）：

- `limits`：`{"codex" | "any" | "reserve": [时间, rate_limits]}`。解析每条用量记录时（与旧脚本相同：已跳过的重复 ID、
  双写、分叉复制的记录不算，只带读数没有用量的通知算），`payload.rate_limits` 是非空对象就记下：任意一条进 `any`，
  `limit_id == "codex"` 的进 `codex`，Reserve 的（判定同第 3 节第 4 条）进 `reserve`，各留时间（ISO 字符串比较）最新的。
  存在文件解析状态里，续读接着比；最后在全部文件（含非正本）里再取最新，同时间先到先得。
- `days`：`{"main" | "reserve": {日期: {in（含缓存）, out, hours}}}`，与第 5 节主账 / Reserve 逐日一致；
  `hours` 是 24 格，每个事件按本地小时累加 in + out（含缓存），按事件最终记到的模型分主账和 Reserve。

## 9. 本批不做的

- 项目路径、输出里的按小时分布、账本留给后续批次（额度见 quota-codex.md；第 8 节的小时分布只供额度用）。
- 旧脚本在热缓存下有“去重状态沿用上一轮”的捷径（`dedupe_open`），新代码每轮全量重算去重；对比在两边都冷启动下进行。

## 10. 与旧脚本的对比

方法同 `claude-code.md` 第 10 节。Codex 部分 token、成本、会话数要求零差异；唯一允许的不同是旧脚本逐日数据里空的 `credits` / `cost_cny` 有时是整数 `0`、有时是浮点 `0.0`（旧代码 `0.0 or 0` 的写法所致，值相同只是类型不同），对比工具把它单独计为“类型不同”，不算差异。

## 按项目用量与小时分布（统计类命令用）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`，没有项目路径的用量记在 `""` 下（形状与用法见 `commands.md` 第 2 节）。它以 `days` 结尾，不进账本；逐日表里的 `projects`（项目名列表）保持原样。每个会话文件一个项目（取文件开头 `session_meta` 的 `cwd`，只认绝对路径，读到后记进缓存条目的 `proj`），会话标识是文件路径；主账和 Reserve 合在一起算，token = 输入（已含缓存）+ 输出 + 推理，模型行 = 输入（不含缓存）+ 输出 + 缓存读 + 推理。`days[日期]["hours"]` 本来就有（主账、Reserve 分开）。与旧脚本的不同：旧脚本只给最近一段时间的会话补工作目录，更早的记成 ""；这里全部读出来。
