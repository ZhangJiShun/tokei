# OpenCode Go 额度

`collector/quotas/opencode_go.py`（来源名 `opencode_go`）。结果在 `opencode.quota`。

## 开关

- 必须明确打开：`opencode_go_quota_enabled` 严格为 `true`，或 `TOKEI_OPENCODE_GO_QUOTA=1`；`=0` 强制关。
- 旧脚本另有一个调用方开关 `scan_provider_quotas(opencode_go_quota=…)`：只有 App 主刷新（`--json` 且非 `--local-only`）
  传 True，SwiftBar 文本输出、同步快照、看板补扫这些路径都不查 OpenCode Go。新采集器里这件事由调用方决定
  `--quotas` 列表里带不带 `opencode_go`，模块本身不再有这个参数。

## Key 从哪来

1. OpenCode 的数据目录：`TOKEI_OPENCODE_DATA_DIR`（可多个）、`OPENCODE_DATA_DIR`，否则 `$XDG_DATA_HOME/opencode`
   （不是绝对路径时用 `~/.local/share/opencode`）。
2. 库：`OPENCODE_DB` 为 `:memory:` 时不读；给了别的值就是数据目录下（或绝对路径）的那个文件；
   否则 `opencode.db`，再否则按名字排第一的合法 `opencode-<渠道>.db`。只读打开、等 0.1 秒，不用 immutable（可能读到旧 Key）。
3. 库里有 `credential` 表时它说了算：`integration_id = 'opencode-go'` 按 active、创建时间、ID 倒序取一行，
   值 `{"type": "key", "key": …}`；没有这一行 = 没有 Key（不回头看 auth.json）；读不出 = 空字符串。
4. 没有 credential 表或没有库：数据目录里第一个 `auth.json` 的 `opencode-go`（`{"type": "api", "key": …}`）。
5. 本机都没有：环境变量 `OPENCODE_GO_API_KEY`，再 `OPENCODE_API_KEY`。

结果：Key 为空字符串 → `{"available": false, "status": "unavailable"}`；含可见 ASCII 以外字符 → `invalid_key`；
没有 Key → 走下面的本机服务，再不行 `missing_key`。

## 有 Key：官方用量接口

- `GET https://opencode.ai/inference/go/v1/usage`，`Authorization: Bearer <Key>`，响应上限 64 KiB。
- 有 `/usr/bin/curl` 或 `/bin/curl` 就用 curl（官方文档的写法；Cloudflare 可能在鉴权前拦下 urllib）：
  `-q`（不读 curlrc）、只许 https、5 秒、限大小限速、请求头经标准输入传（Key 不出现在命令行）、`--write-out "\n%{http_code}"`；
  只传代理和证书相关的环境变量。退出码非零、状态码不是三位数、响应过大 → 失败。没有 curl 用 urllib（照样解析非 2xx 的响应体）。
- 401 → `invalid_key`；403 且 `{"type": "error", "error": {"type": "EntitlementError"}}` → `no_subscription`；
  这两种结果也存缓存。200 → `usage.rolling / weekly / monthly`：`percent` 是 0–100 的整数、`resetsAt` 是带时区的 ISO 时间才收，
  窗口“5 小时”（300 分钟）、“周”（10080）、“月”（长度空）。结果 `{available, windows, source: "opencode_go", updated}`。
- 缓存指纹：`opencode_go` + Key + `usage-v2`（早期版本把所有 403 都记成没订阅，换指纹让旧记录失效）。

## 没有 Key：OpenCode 自己的本机服务

- `$XDG_STATE_HOME/opencode/service.json`（默认 `~/.local/state`）：必须是普通文件、本人所有、别人不可读写、≤ 16 KiB；
  `url` 是本机回环 http、有端口、无路径；`pid` 正整数；`id`、`version`、`password` 非空。
- 控制台账户：库里 `integration_id = 'opencode'` 且 active 的最新一行，类型 oauth/key，`metadata.orgID` 为工作区，
  `metadata.server` 若有必须是 `https://opencode.ai/console` 或 `https://console.opencode.ai`。只读这些选账户的元数据，不碰登录令牌。
- 请求带 `Authorization: Basic base64("opencode:<password>")`：先 `GET <url>/api/info`（0.5 秒），pid 和 version 对得上才
  `GET <url>/api/experimental/usage/limits`（4 秒）。只认 `data.workspace.id` 等于当前工作区的；`data.go.<rolling|weekly|monthly>`
  的 `percent` 0–100、`resetsAt` 是毫秒时间戳。
- 缓存指纹：`opencode_go` + `console` + 服务 ID + 账户 ID + 工作区 ID。不启动 OpenCode。

## 缓存与节流（两条路相同）

- 300 秒内的缓存、且所有窗口都还没到重置时刻才直接用。
- 同一凭据 300 秒内问过没拿到就不再问；问了没拿到记一次失败。
- 兜底：1 小时内的缓存（Key 路径只用 `available` 为真的）标 stale，否则 `{"available": false, "status": "unavailable"}`。
  这个来源出错不抛异常。
