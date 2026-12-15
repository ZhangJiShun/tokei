# Claude 订阅额度

`collector/quotas/claude.py`。不联网：读数来自 Claude 桌面版自己轮询 `/usage` 留下的响应。

## 读数从哪来（按顺序）

1. 环境变量 `TOKEI_CLAUDE_QUOTA_JSON`：App 用原生代码解开缓存后传进来的 JSON。只收
   `q5, q5_reset, q7, q7_reset, qf, qf_reset, q_updated, _identity` 这几个键，三个百分比全空就当没有。
2. 自己翻 Claude 桌面版的 Chromium HTTP 缓存：`$TOKEI_CLAUDE_CACHE_DIR`（可多个）+
   `~/Library/Application Support/Claude/Cache/Cache_Data`，只看名字以 `_0` 结尾、不以 `.` 开头的文件，
   软链接换成真实路径；修改时间晚于“现在 + 5 分钟”的文件当作还不存在（见过 2037 年的残留）。
   - 一个文件是 `/usage` 响应：大小在 1 字节到 16 MiB 之间，内容里有 `organizations/` 和 `/usage`，
     从第一个 zstd 帧头（`28 b5 2f fd`）起解压得到 JSON 对象。
   - 解压只用第三方 `zstandard` 模块（不调外部程序）；没装就解不开，这时只能靠第 1 条（App 会传）。
   - `local_only` 时不取读数。

`ctx.local_only` 为真时直接返回空。旧脚本里 Windows / Linux 的缓存目录和 Windows 原生桥不搬。

## 响应字段 → 读数

- `five_hour.utilization` / `resets_at` → `q5` / `q5_reset`；`seven_day.*` → `q7` / `q7_reset`。
- `limits[]` 里 `kind == "weekly_scoped"` 且 `scope.model.display_name` 不分大小写为 `fable` 的第一条：
  `percent` / `resets_at` → `qf` / `qf_reset`。
- `q_updated` = 缓存文件修改时间（秒）。三个百分比都没有的文件不算命中。

## 过期标记

读数时间缺失、早于现在 30 分钟以上、或晚于现在 5 分钟以上 → 整份过期；某个窗口已过重置时间 → 这个窗口过期。
`q5_stale / q7_stale / qf_stale` 只在对应百分比有值时才可能为真。

## 增量扫描状态 `~/.tokei/claude_quota_cache.json`（版本 3）

`{version, last_full_scan, scan_mtime_ns, scan_boundary, candidate: {path, mtime_ns, size}, snapshot}`，权限 0600。
文件坏了（读不出、不是 JSON）就本轮当空状态用但不写回，不拿空状态盖掉它；版本不对当空状态。

1. 先看“水位线”（上次见过的最新修改时间）之后的文件，以及与水位线同一时刻但签名（路径|修改时间|大小）
   不在上次边界列表里的文件，新的先看，命中即停。
2. 没命中且有上次命中的文件：它不在了 → 失效；它变了（修改时间或大小）→ 没看过就再看一次，读不出 → 失效。
3. 第一次运行把“上次全量”记为现在。没命中，且（上次命中的文件失效，或距上次全量已到间隔）→ 全量翻一遍
   （跳过已看过的），记下全量时间。间隔：还没读数时 5 分钟，有读数时 6 小时。
4. 命中就记下命中文件和读数；失效且没命中就删掉命中文件记录。水位线更新为当前最新修改时间，
   边界 = 这一时刻的全部文件签名（没有文件时水位线 −1、边界空）。状态有变才写回。

## 输出

`result["claude"]` 的 `q5, q5_reset, q7, q7_reset, qf, qf_reset, q_updated, q5_stale, q7_stale, qf_stale`
（没有读数时都是 null）；`_identity` 是 64 位十六进制时放进 `quota_identity["claude"]`。出错键 `claude_plan`。
