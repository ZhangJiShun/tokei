# 千问办公额度

`collector/quotas/qwenwork.py`，错误键 `qwenwork_quota`，结果整个放在顶层 `qwenwork`。默认关：
`TOKEI_QWENWORK_QUOTA`（`0` 关 / `1` 开），否则看 `config.json` 的 `qwenwork_quota_enabled`。

千问办公（官方桌面端）自己负责登录、令牌续期和向服务端要额度；Tokei 只调它在本机开的 MCP 适配器里只读的
`qwenwork.usage` 资源，不读它的登录文件（`auth-v2.dat`）或浏览器 Cookie，不自动启动它。

## 适配器配置

- 目录：`TOKEI_QWENWORK_HOME`，默认 `~/.qwenworkcn`；配置 `mcp-adaptor.config` = `{"url", "token"}`。
- 只信当前用户私有的普通文件：不跟随软链接、打开前后是同一文件（设备号 + inode）、大小 1 字节–16 KiB、
  属主是自己、组和其他人没有任何权限（口令能调适配器的其他工具）。
- `url` 去空白后必须是 `http://127.0.0.1:<1–65535>`，路径只能为空或 `/`，不带用户名密码、查询串、片段；
  `token` 去空白后是 64 位十六进制。
- 缓存标记 = `<设备号>:<inode>:<修改时间纳秒>:<端口>:<登录状态>`，登录状态取 `.status.json` 的元数据
  （`<设备号>:<inode>:<修改时间纳秒>:<大小>`；不存在为 `missing`，不是私有普通文件为 `untrusted`），不读它的内容。
  登录、退出、换号或适配器重启后标记就变，不沿用旧额度。

## 调用

`POST http://127.0.0.1:<端口>/`，请求体（紧凑 JSON）
`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"qw_query","arguments":{"key":"qwenwork.usage"}}}`；
请求头 `Accept: application/json, text/event-stream`、`Content-Type: application/json`、`User-Agent: Tokei`、
`x-api-key: <token>`；限时 3 秒，响应上限 1 MiB，本机地址不走代理、不跟随跳转。
只认状态码 200；`Content-Type` 含 `text/event-stream` 时取第一条非空 `data:` 行。出任何错都当没答上。

资源本体：`result.structuredContent`（或 `result.content[].text` 里第一个能解析成对象的 JSON）是信封；
信封 `ok == false` 或 `key` 不是 `qwenwork.usage` 不认；取信封的 `data`，没有 `data` 但信封自带
`available`/`segments`/`planCredits` 时信封本身就是资源。

## 资源 → 额度

- 数量：非负有限数（布尔、空当没有），上限 1e18；百分比上限 100。
- 时刻：秒或毫秒（大于 1e12 当毫秒）、数字字符串或 ISO；不在 0 到 9999 年之间的当没有。
- 名字（id、kind、unit）：只收 `[A-Za-z0-9._-]{1,64}`，否则用默认值（id 默认 `segment_<序号>`，kind 默认同 id，unit 默认空）。
- `segments[]` 前 8 个，每段 `{id, kind, total, used, remaining, percentage_used, unit, renews_at, expires_at}`：
  百分比取 `percentageUsed` 或 `percentage`，`total` 为 0 或缺时百分比置空（分母未知，不能把“已用 0%”当剩 100%）；
  `renews_at` 取 `renewsAt`/`renews_at`，`expires_at` 取 `expiresAt`/`planExpiration`/`expires_at`；
  四个数量全空的段丢掉。没有可用段时改读 `planCredits`（id `plan`、kind `plan_credits`）和
  `addOnCredits`（id `add_on`、kind `add_on_credits`），两种写法不叠加。
- `remaining` = 点数段（单位 credit/credits；没写单位时 kind 里含 credit）的余量之和；没有就用 `remaining` 或 `balance`。
- `remaining_pct` = `aggregateRemainingPercent`；`exceeded` = `isQuotaExceeded == true`；`is_team` = `isTeamPlan == true`；
  `expires_at`、`plan_expiration`；`shared` 取 `sharedResourcePackage`（不是对象时 `sharedAddOnCredits`）：
  `total` 取 `total`/`cap`/`allowance`，其余同段，全空时为空。
- 资源 `available == false`、或余量、余量百分比、段、共享包全没有 → 不可用。
- 结果另带 `available: true`、`source: "mcp"`、`updated`（查询时刻）、`stale: false`。

## 缓存 `~/.tokei/qwenwork_quota_cache.json`

`{fetched_at, config_marker, quota}`，标记对不上不用；抓取时间比现在晚 60 秒以上不用。
5 分钟内直接用。没答上时重读一次配置再问一次（适配器重启会换端口和口令）；
资源明确 `available == false`（如已退出登录）→ 删掉缓存、返回 `{}`；两次都没拿到 → 1 小时内的缓存兜底
（`source: "cache"`、`stale: true`），没有就 `{}`。只存可用的结果。
