# Tokei（知度）

个人 macOS 菜单栏 AI 用量工具（Python `usage.30s.py` + SwiftPM `Tokei/`，最低 macOS 13，无 Xcode）。

## 命令
- 快速回归：`scripts/test-fast.sh`（Swift：`scripts/test-fast.sh --swift`）
- 全量测试：`python3 -m unittest discover -s tests`
- 编译：`swift build --package-path Tokei`（发布版 `-c release`）
- 离屏截图：`Tokei --shot out.png --mode cards|quota|dashboard|news|projects|tools|settings --scheme light|dark`
- 本地装机 / 回退：`scripts/dev-install.sh` / `scripts/dev-install.sh --rollback`

## 红线
- 日常开发在 `glass-redesign`（备份到 `private`），`main` 不动；公开仓 `origin` 只走 `scripts/publish-public.sh`，不直接 `git push origin`。
- 禁止运行 `release.sh`；禁止为验证启动完整 App；不读改 `.env`，不 `git reset --hard`。
- 界面改造或 UI 调整（小文字/排版微调除外）先在 `~/Downloads/` 做基于真实面板的 HTML 效果图确认再改 Swift。
- `CLAUDE.md` 是指向 `AGENTS.md` 的软链接，只改 `AGENTS.md`。
