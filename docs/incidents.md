# 返工与回滚复盘账

每次出现「装机后实机用出问题需要热修」或「执行 `scripts/dev-install.sh --rollback` 回退」时，在这里追加 3 行记录。

**补防线优先级**：能写成自动守卫测试就写测试 → 能改结构让错代码写不出来就改结构 → 都做不到再补一条短规则进 `REVIEW.md`。

---

## 记录模板

```markdown
### YYYY-MM-DD · <简短标题>（提交 <hash>）
- **出了什么错**：一句话说清现象和触发条件
- **哪一层漏了**：单测 / 守卫测试 / 离屏截图 / REVIEW.md 独立审查 / 仅真机可见
- **补了什么防线**：具体测试文件名、结构调整或 REVIEW.md 条目
```

---

## 复盘记录

（2026-12-01 启用，后续按模板追加）

### 2026-12-03 · 日报彩色比例条经近视镜片色散显错位（提交 ba4bb22）
- **出了什么错**：日报「今天共 N 条」旁的 6 色无缝比例条冷暖相邻且叠了顶部高光，像素虽对齐但戴近视眼镜看有横向色差台阶感，与 2026-12-03 方案 A 极简预期不符。
- **哪一层漏了**：离屏截图（只查到像素边界同一行）与实机佩戴眼镜直视观感存在差异。
- **补了什么防线**：改为「今天共 N 条」+ 中性 `rule` 细线及浅/深等明度分类色板，删除 `CategoryBarLayout.swift`，并用 `tests/test_category_bar.py` 守卫禁止加回彩色比例条。

### 2026-12-03 · 切页预排版后 StaggerIn 读旧快照导致面板内容空白（提交 3a202e4）
- **出了什么错**：两步切页先以 `tokeiPageActive = false` 后台搭页，下一拍切为 `true` 时 `StaggerIn` 的 `.onChange(of: pageActive) { _ in start() }` 丢弃新值、回头读捕获结构体里的旧 `false`，导致切过一次标签后整页卡片永久停在透明度 `0`。
- **哪一层漏了**：离屏截图（`RenderMode.offscreen = true` 直接跳过进场动画）与源码字面断言（`test_switch_order.py` 未跑真实窗口切页）。
- **补了什么防线**：`Motion.swift`、`LiquidGlass.swift`、`Design.swift`、`ArcToolCarousel.swift`、`ResetAnnouncementView.swift` 统一显式接收 `.onChange` 新值或合成 `Equatable` 状态键；新增 `tests/swift/SwitchVisibilityCheck.swift` 真实窗口像素显隐回归及 `tests/test_switch_order.py` 全仓 `.onChange` 旧快照静态守卫。

### 2026-12-04 · 统计页滚动卡：藏着的另一半跟着每次滚动重算
- **出了什么错**：统计页「额度 | 用量」两半叠在同一个滚动区里（藏着的一半压成 0 高度常驻），SwiftUI 每滚一下都要把整个滚动区的视图依赖图过一遍，藏着的额度曲线（每个点都有量位置和悬停区域）也跟着过；120Hz 屏上约一半的帧超过 8.3ms，体感「卡卡的、刷新率不高」。玻璃模糊、投影、圆角蒙版、皮肤背景层实测都不是原因（全关掉 GPU 少约 1.5ms/帧，掉帧不变）。
- **哪一层漏了**：仅真机可见（离屏截图没有滚动；源码断言看不出依赖图大小）。
- **补了什么防线**：两半各用自己的滚动区（`KeepAliveSwitch(fillsSpace:)`），`tests/test_switch_order.py::test_stats_halves_scroll_separately` 守着不再叠回去；加了 `Tokei --scroll-perf` 测量工具（见 `docs/runtime-side-effects.md`）。资讯页「热点 | 日报」是同一种结构，内容短、影响小，待日报那边的改动合并后再分。
