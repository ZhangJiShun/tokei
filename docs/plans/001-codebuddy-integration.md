# 接入 CodeBuddy Code 的本地用量

这是一份设计记录，说明 CodeBuddy Code 当初为什么这样接、哪些事明确不做。现行的读取规则以 `docs/collector-spec/workbuddy.md` 和采集器代码为准。

## 要解决的问题

CodeBuddy Code 会把每一次模型调用写在本机的 `~/.codebuddy/projects/**/*.jsonl` 里。Tokei 要把这些记录单独统计成一个工具，让用户看到：Token 数、缓存读写的拆分、会话数、各模型的用量，以及 CodeBuddy 自己的计量单位「点数（Credits）」。

读取时只取数字和模型名，不碰对话正文，也不碰任何账号凭据。统计出来的数据要和其他工具走同一条路：历史账本、日报、项目排行、多设备同步、菜单栏卡片。

## 做什么

- 新增独立的 `codebuddy` 工具，默认读 `~/.codebuddy/projects`，目录可以用环境变量改。
- 记录格式和 WorkBuddy 几乎一致，所以直接复用 WorkBuddy 的解析、按文件缓存、按日入账和项目归属。
- 每条记录里，`message.usage` 和 `providerData.rawUsage` 两处都有输入、输出、缓存读写和 `credit`，两处要对得上，同一次调用只算一次。
- 主会话和 `subagents` 子目录都读。
- 采集器的 JSON 输出、账本、日报、项目排行，以及 App 里的数据模型、同步和界面，都给 CodeBuddy 留独立字段。回顾页继续用全局统一的 Token 和估算成本口径；点数在卡片、复制摘要、日报里单独显示。
- 测试用脱敏后的合成样本；真实对话、私有模型别名、凭据、本机绝对路径一律不进仓库。

## 明确不做

- 不读 CodeBuddy 的登录信息、OAuth、浏览器本地存储、运行日志和 trace。
- 不去请求 CodeBuddy 官方的额度接口，所以不显示账户剩余点数或套餐余额。
- 不把点数折算成美元。查不到明确价格的模型，美元一栏标成「估算／未知」，绝不显示成免费。
- 不改动 WorkBuddy 和其他工具的统计口径，不顺手整理无关界面。

## 几个关键判断

1. **用 `projects` 目录下的 jsonl 当唯一数据源。** 里面有逐次调用，并带稳定的消息编号；`traces` 只有汇总，`logs` 既会重复又夹着敏感正文。
2. **怎么认「同一次调用」**：优先用 `providerData.messageId`，没有就用记录自己的 `id`，再和 `sessionId`、时间戳拼成组合键。`conversationRequestId` 会在多次调用间复用，只能当参考，不能拿来去重。
3. **输入里含缓存。** `message.usage.input_tokens` 或 `rawUsage.prompt_tokens` 是含缓存的提示总量，`cache_read_input_tokens` 或 `prompt_cache_hit_tokens` 是其中一部分。显示时把输入拆成「未命中缓存的输入」和「缓存读」。`completion_thinking_tokens` 已经算在输出里，不再另加一次推理。
4. **点数单独存。** `rawUsage.credit` 写进专门的 `credits` 字段，显示方式沿用 Qoder CLI 的点数，不和美元成本混用。
5. **自成一个工具。** CodeBuddy 有自己的名字、缓存、账本和卡片，不和 WorkBuddy 的统计混在一起。

## 实施顺序

1. 通用的按日、按模型用量，以及 App 里的 `TokenUsageRange`，加上可选的点数累加；老缓存和老的同步快照仍然能读。
2. WorkBuddy 的记录解析补上可选的点数字段和解析版本号；新增 `scan_codebuddy()`，把 CodeBuddy 目录接进总计算流程。
3. 账本对账、逐日成本、回顾、项目统计和诊断输出都补齐，保证 Token、成本、点数不重复累计。
4. App 一侧补齐：`Usage`、`TokenModelStat`、`TokenUsageRange`、`SyncManager`、卡片、设置开关、日报、回顾、分享图、项目颜色与标签。
5. 加合成数据的测试：下划线、驼峰、原始用量三种写法对得上，缓存拆分正确，点数不丢，重复的消息编号只算一次，主会话和子代理都算，未知价格不冒充美元。
6. 跑 Python 测试、Swift 同步检查和编译，再对本机的 CodeBuddy 目录做一次只读扫描，确认没有读取凭据、没有保存对话，提交的改动里也没有真实的本机数据。

## 验证清单

- Python 单元测试通过。
- `bash Tokei/Tests/run-sync-integration-checks.sh` 通过。
- `swift build --package-path Tokei` 编译通过。
- 对本机 `~/.codebuddy/projects` 做只读扫描，核对记录数、Token、缓存、点数和重复编号，再扫一次确认缓存命中。

## 当时的假设和留到以后的事

- 接入时本机的 CodeBuddy Code CLI 版本是 2.151.0。以后字段变了，靠解析里的字段回退和缓存版本号兜底。
- 当时本机样本里有些模型没有可核实的价格，算不出美元；第一版以点数作为最可靠的消费指标。
