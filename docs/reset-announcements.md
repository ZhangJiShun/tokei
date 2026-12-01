# 额外重置提醒（AIHOT）

跟踪 [AIHOT](https://aihot.news/agent) 整理的「额外额度重置 / 重置卡发放」公开公告，覆盖四家：
Codex、Antigravity（面板里叫 Gemini）、Claude、Grok Bot。它独立于个人 5 小时 / 周额度，
Tokei 不根据历史间隔推算尚未公布的下一次事件。

每家一个开关，默认开启：「设置 → AI 工具 → 该工具 → 额外重置提醒」；「隐私与网络」一览里各有一行。
已保存的关闭选择会保留；在「参与的工具」里隐藏了某个工具，这家也停止查询。

## 面板里在哪（2026-12-01 效果图 v4 定稿）

- **标题栏胶囊**：标题和右上按钮之间，只说四家里眼下最要紧的一条。顺序：进行中 > 待生效（越近越先，时间未定排后）> 24 小时内刚确认（越新越先）。
  四家都没消息时不出现。材质同 `LiquidGlassSurface`，颜色只留在小圆点上；拉取失败时变灰并带橙点。
- **四家一览**：点胶囊弹出，每家一行；点一行回到总览、展开那家卡片（当天没用过、平时隐藏的卡片也临时显示）并滚到它的重置区。
- **工具行角标**：名字后面的「16h后重置」「重置进行中」「今天已重置」（确认后挂 24 小时）；发卡事件写「发卡」。
- **工具卡里的紧凑块**：有待生效 / 进行中的公告时倒计时做主角；没有时只占一行「额外重置 · 暂无预告 · 最近 …」，点开看最近一次记录。
- 卡片不会因为有重置消息就从「隐藏」被顶出来（四家一览里随时看得到）。

## 时间和状态

| 来源状态 / 时间 | 卡片显示 | 胶囊 / 角标 |
| --- | --- | --- |
| 无待生效公告 | 暂无预告 · 最近记录 | 不显示（24 小时内刚确认的除外） |
| 已宣布、无时间 | 时间待定 | 已宣布重置 / 已宣布发卡 |
| 预计时段未开始 | 本地时区起止时间、倒计时 | 16h后重置 |
| 处于预计时段 / 正在进行 | 进行中，等待确认 | 重置进行中 |
| 预计结束时间已过 | 等待确认 · 已过预计时间 | 重置进行中 |
| 来源放弃跟踪（`expired_unconfirmed`） | 不再算待生效 | 不显示 |
| 来源认为应已生效（`likely_completed`） | 最近记录里注明尚未确认 | 不显示（不冒称已重置） |
| 来源确认完成 | 已确认；确认帖时间不等于精确到账时间 | 24 小时内：今天 / 昨天已重置 |

发放重置卡不等于额度已恢复；是否到账、何时使用以及个人额度以各产品自己的显示为准。
Tokei 不会代用户兑换重置卡。AIHOT 是第三方来源（个人非商业使用免费），界面保留其页面与公开原帖链接。

## 请求和缓存

- 开关开着且工具没被隐藏时，每家约每 10 分钟 GET 一次文档化的轮询接口
  `https://aihot.news/api/v1/{codex|antigravity|claude|grok-bot}-resets/recent`（四家合计约 24 次/小时，AIHOT 上限 150 次/小时/IP）。
- 带上次的 `ETag` 发 `If-None-Match`，没变化时对方回 304，沿用上次内容；没有缓存时不会接受 304。
- 429 按 `Retry-After` 退避（至少 1 分钟、最多 1 小时）；其余失败从 1 分钟开始按 2、4、8 分钟退避，最多 10 分钟。卡片和四家一览里可以手动「重试」。
- 只允许 `https://aihot.news:443`，重定向最多 5 次且每一跳都重建成匿名 GET；临时 URLSession，无 Cookie、凭据存储、Authorization 请求头或用量上传；响应最大 1 MB；关闭开关取消进行中的请求。
- 只用响应里的 `schemaVersion: 1`、`events`、`checkedAt`、`monitor` 和 ISO 8601 时间戳，`current` / `lastLanded` 由 `events` 推出，不解析公告正文来猜时间。
- 缓存：`~/.tokei/<slug>_reset_announcements.json`（如 `grok_bot_reset_announcements.json`），独立于个人额度与 Git 同步快照。旧版接口（`api/site/codex-reset`）留下的缓存格式不兼容，读到时直接忽略，下次成功拉取后覆盖。
- 网络或解析失败保留上次记录；来源检查超过 40 分钟（采集 10 + CDN 10 + 轮询 10 分钟的余量）、本地缓存超过 30 分钟、来源报告异常或时钟明显偏移时，提示变灰并标「上次记录」。

## 验证

```bash
python3 -m unittest discover -s tests -p test_reset_announcements.py
swift build --package-path Tokei -c release --product Tokei
```

测试用本地 URLProtocol 模拟请求，覆盖四家地址与开关、事件推导、时间窗、时区、确认优先级、胶囊排序与短文字、发卡、空态、无效数据、过期缓存、304、429、断网恢复、刷新节流、禁用和取消，以及大小限制和跨域重定向，不依赖外网。

离屏预览可以按家注入公开接口格式的 JSON（可写多次，不写前缀算 codex）；不会改偏好设置、缓存或访问网络。
`TOKEI_RESET_SHOT=open` 让四家一览一开始就展开：

```bash
TOKEI_RESET_SHOT=open Tokei --shot /tmp/reset-preview.png --usage /path/to/usage-fixture.json \
  --reset-feed codex=/path/codex.json --reset-feed antigravity=/path/antigravity.json --expand codex
```
