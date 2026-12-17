# 豆包工作（Doubao Work）能采到什么

核验日期 2026-10-29，对象是 macOS 版 Doubao Work 2.34.4（Browser helper 同版本）。结论只对这个客户端和本机现有数据成立，不能推到其他版本，也不能说明服务端没有用量数据。

## 已经做了的

采集器（`collector/tools/doubaowork.py`）只读 Doubao Work 的 Chromium IndexedDB：会话类型和 Agent 标记都对得上才计数；按会话**创建日**归属，不会因为后来又有更新而重复计入。卡片显示的是已缓存的 Agent 新建会话数。

会话标识 = 账号 + 原始会话 ID 的哈希。只存哈希和时间，不存标题和正文。账本保留已采集的记录，多设备按哈希取并集。

## Token 和速度：目前拿不到

先对源文件做只读副本再分析，报告只留字段结构和汇总，原始数据不进仓库和测试夹具。

| 查了什么 | 结果 | 结论 |
| --- | --- | --- |
| 当前聊天 / 启动器 IndexedDB | 会话缓存、嵌套 extra、配置里都没有请求级输入 / 输出 Token 或生成计时 | 只能数会话 |
| background IndexedDB | 基本是功能和客户端通用配置 | 配置里的 Token 上限、动画时长不是实际消耗 |
| Local Storage（201 个逻辑键） | 词表、输入选项、设备和功能配置 | 词表里有「Token」字样不代表有用量记录 |
| 本地 Agent trajectory（6 条） | 有 role、content、tool_calls，没有 usage 和有效计时 | 不按文本长度或工具次数估 Token |
| 16 份原生 / 前端 / Agent 日志副本（共 286,352,333 字节） | 没发现请求级 Token 和生成计时字段 | 日志里的 sandbox SSE 连接事件不是模型生成事件 |
| 官方客户端单轮「消耗」明细 | 只显示套餐消耗百分比和模型名 | 百分比不换算成 Token |
| 任务「共用时」明细 | 只有任务耗时和过程 | 没确认逐次生成区间，算不出 tok/s |
| 已运行 Browser 的本机监听 | 无 remote-debugging 参数；两个端口的 `/json/version` 分别是连接重置和 404 | 没有可给后台采集器用的标准 CDP 入口（后来通过正常的 DevTools Network 面板读到了真实响应，见下） |

排查时找过的字段包括 `prompt_tokens`、`completion_tokens`、`input_tokens`、`output_tokens`、`total_tokens`、`token_usage`、`usage_metadata`、`input_token_count`、`output_token_count`、`first_packet_cost_time`、`decode_duration`、`generation_time`、`tokens_per_second`、`ttft`。字段名命中只是线索，还要核对是谁写的、单位、时间范围和调用身份。

### 要算准需要什么

- 累计用量：每次请求或消息的稳定身份、真实 Token 数和对应时间，并排除重复快照与重试。
- 纯生成速度：同一次模型调用的输出 Token 和生成耗时；只有请求总耗时就必须标「含等待」，工具执行、排队、用户交互和暂停都不能算进去。
- 上下文窗口占用只反映当前状态，不能累加成历史消耗；套餐百分比也换算不出 Token。
- 没有 Token 数时，字符数、可见回复长度、额度比例、任务总耗时都补不出精确速度，隐藏推理、工具上下文和缓存还会再拉大误差。

## 打包客户端里的协议线索

解包了 2.34.4 的 `biz.pak`（8,441 个文本资源，解压后约 428 MB）和 `doubao_office.pak`（8,034 个，约 264 MB）。下表偏移是解压后 JS 的字节偏移（从 0 起），不能直接拿去定位压缩包。

| 资源 | 位置 / 字段 | 含义 |
| --- | --- | --- |
| `static/js/async/s2-context-window-indicator.e824cebd2a.js` | 9465 `ext.context_window_usage`；10009 `system_prompt`；10266 `total_window_size` | 把 system_prompt、tools、messages、skills 相加再跟窗口容量比，埋点 used_token / total_token 描述的是上下文占用 |
| `static/js/async/21914.0115510397.js` | 53481 `ext.perf_mark`；18802 `perf_mark_samples`；18951 `query_send_timestamp` | 客户端给 SSE 打性能标记、补发送 / 接收时刻，不能据此确定模型真正的生成区间 |
| `static/js/async/s2-message-tea-trace.6c7049eac0.js` | 28451 | `receiveTimestamp − querySendTimestamp` 上报为 SSE 接收耗时，是客户端观测到的耗时 |
| `static/js/async/64850.4012811d1d.js` | 19359 | 渲染时刻减请求时刻上报 render_duration，不是生成耗时 |

消息协议里还有个可选的 checkpoint 键 `default-chat-im-protocol-store`，存储适配器由外部注入，默认可以什么都不做。在当前聊天 IndexedDB、Local Storage 和 shell KV 副本里查过 `perf_mark_samples`、`query_send_timestamp`、`perf_mark` 和这个键，没找到采集器能读的已保存样本；其他适配器或版本的行为未知。

资源里有 POST `/alice/message/list/v2` 的历史消息封装，但响应结构没有证据显示含 Token 计数，这次也没调用过这个云端接口。资源里的 `usageCount` / `cumulativeUsageCount` 是知识库和生产力的次数统计，同样不是逐次 Token。局部上下文资源另经 REA 分析（证据标识 `ev_1a7f698896f04f0420189d114b531018fff58740471ff74f867d6c4fd881d8f8`）；孤立 webpack 模块的部分引用关系没解析出来，静态分析不能代替真实请求的运行验证。

结论：仍缺真实模型请求的 usage 和计时响应，所以 Token / 速度采集没有做。

## 已核实的查询接口

下表来自客户端 API 封装的静态阅读；真实登录会话里的运行验证在后面单列，两者不能混着引用。

| 路径 | 参数 | 用途 / 限制 |
| --- | --- | --- |
| `/alice/commerce/sale/subscription/quota/summary/` | `product_line` | 会员额度窗口汇总；客户端读 used_amount、total_amount、used_percent、end_time 等，不要假设所有账号的窗口一样 |
| `/alice/commerce/sale/subscription/overview/` | `product_line` | 订阅总览；已读到 HTTP 200、code 0 的完整真实响应 |
| `/alice/commerce/sale/entitlement/usage_detail/` | 权益 `id` | 权益消耗明细；名字不能证明返回输入 / 输出 Token，计量单位待实测 |
| `/alice/commerce/usage/timeline/` | `category`、`cursor`、`page_size` | 官方「额度消耗明细」页真正用的接口；已读到真实首批响应 |
| `/alice/message/list/v2` | `conversation_id`、`start_index`、`batch_size`、`is_reverse`、`end_index` | 历史消息；没确认响应里有逐请求 Token 和生成计时 |

前三个封装在 `static/js/async/46597.a56f3638d6.js`，字节偏移约 16928、12141、13382；`AGWGetUsageTimeline` 在 `78691.db948bcf9d.js` 的 41358 附近，同文件 35417 附近也有订阅总览封装；消息接口在 `25688.71b3ac371f.js` 的 25996 附近。别的 bundle 里有重复封装，不能因此重复计用量。

### 复用现有登录会话的真实响应

在官方 Doubao Work Browser 的普通标签页打开 `https://www.doubao.com/member/quota-management?platform=desktop&is_work=1&is_setting_iframe=1&locale=zh`，沿用客户端已有的登录，用正常的 DevTools Network 面板查看页面自己发的请求。没有读取或导出 Cookie，没改远程调试设置，也没触发模型任务。

1. **订阅总览**：`/alice/commerce/sale/subscription/overview/` 返回 HTTP 200、`code: 0`。`data.window_limit_section.window_limit_groups[].window_limits[]` 里有 `window_type`、`start_time`、`end_time`、`used_percent`、`less_than_one_percent`、`item_type`。本机账号的当前时段未消耗、7 天窗口已用 20%，和官方页面一致；时间戳是毫秒，7 天窗口起止差 604,800,000。`entitlement_count` 是权益个数，不能当请求数或 Token。
2. **逐任务消耗时间线**：在官方页面点开「额度消耗明细」，实际调用 `/alice/commerce/usage/timeline/`，首批请求体 `{"category":6,"page_size":20}`，响应含 20 条 `usage` 和 1 条额度重置事件，`code: 0`、`has_more: true`；没有据此宣称读完了全部分页。
3. `usage` 的字段只有 `display_name`、`item_id`、`model_display_name`、`occurred_at_ms`、`quota_source`；`quota_source` 里只有 `display_name`、`display_text`、`quota_source_code`。计量内容是 `display_text: "0.43%"` 这种百分比文案，列标题是「占 7 天额度」。`item_id` 标识消耗记录，和会话 ID、单次模型调用的对应关系没验证过。
4. 时间线顶层字段：`categories`、`category_tabs`、`consumption_column_title`、`entries`、`has_more`、`next_cursor`、`window_end_time_ms`、`window_start_time_ms`。重置事件要和消耗记录分开处理，翻页必须用返回的 cursor，整页或重复快照不能再累加一遍。

这两个真实响应都不含输入 / 输出 Token、缓存 Token 或生成耗时；窗口百分比、任务百分比和发生时间算不出 Token 总量或 tok/s。验证范围仅限当前版本、当前账号和上述响应，其他账号、分页或服务端调用协议要各自验证。原始响应含任务标题和账号标识，不进仓库和夹具。

官方页面能查，不等于采集器能在后台直接借用其他应用的登录。已查过的扩展消息、原生请求和本机插件桥没有足够的外部调用证据；最小控制台请求验证碰到 DevTools 自带的粘贴安全警告就停了，没有绕过。Network 面板读响应不受影响。

### 可选的网站会话接入（Tokei 自己的 WebView）

为了不依赖上面那种外部认证桥，Tokei 自带一个持久的网站会话。默认关闭；用户点「连接豆包账号查看额度」才弹出官方登录页，登录状态保留在本应用的 WebView 里，关掉额度查询不会清掉登录，后台失败也不会自己弹窗。之后每 5 分钟加载一次官方额度页，只旁观页面自己发的订阅总览响应，不改请求参数，也不导入别的应用的 Cookie。

共享脚本 `doubaowork-quota.js` 只在 HTTPS 的豆包主页面里运行，从 `general` 额度组里取出验证过的两个窗口；未知分组、重复窗口、非法百分比、缺计数的都不生成读数。Mac 端通过限定来源的 WKScriptMessage 接收，远程网页拿不到通用的本机命令权限。接收端只保存版本、状态、读取时间、窗口类型、消耗百分比、起止时间和「小于 1%」标志，写到 `~/.tokei/doubaowork_quota_cache.json`。

Python 采集器只有在 `doubaowork_quota_enabled: true` 时才读这份有长度上限的缓存，挂到 `doubaowork.quota`。卡片显示当前账号的当前时段 / 7 天剩余额度和重置时间，不跟着「今日 / 昨日」等会话范围重复累计；跨设备只合并会话，不覆盖本机账号的额度。超过 30 分钟的读数标为待刷新，窗口重置后不再画旧窗口的进度条，小于 1% 保持原语义，不显示成精确的 0%。

字段投影、来源过滤、缓存校验、旧数据兼容和页面展示都有各自的验证。原有 Browser 会话里的真实接口查询已核实；更新后的 Tokei 也真的打开过自己 WebView 里的官方登录页（含豆包 / 飞书登录和用户协议确认，需要用户本人完成）。登录后的真实额度读取和重启后保留登录，仍未验证，不能用构建或合成夹具代替。Token 和速度仍然缺失。

## 其他数据源

火山方舟有公开的 [`GetUsageDetails`](https://docs.volcengine.com/docs/ark/get-usage-details-api?lang=zh)：需要 Access Key 签名，返回个人 Agent Plan 按天 / 小时聚合的 Usage 和 Unit（可以是 Tokens 或 Images），但没有逐次生成耗时；它是否覆盖豆包工作内置订阅的计费数据没证实，不能直接替代上面的客户端数据。

## 参考

- [Token Monitor #586](https://github.com/Javis603/token-monitor/issues/586)：另一个项目对额度、上下文窗口和普通聊天 Token 区别的实测，以及正常启动时标准 CDP 接入受限的说明。仅作交叉参考，本机核验结果以上表为准。
- [Token Monitor #524](https://github.com/Javis603/token-monitor/pull/524)：尝试借已有 CDP 会话读套餐额度；这类额度数据不能当请求级 Token 或生成速度的证据。
- [火山方舟 Responses API 的 usage 字段](https://docs.volcengine.com/docs/ark/list-model-responses-api?lang=en)：是 API 返回的用量结构，不能据此认定豆包工作内置 Agent 在本地也存了同样的字段。
