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
- 不运行 `release.sh`；验证界面用上面的离屏截图，不为验证启动完整 App。
- 界面效果图（何时要做见全局规则）放 `~/Downloads/`。
- `CLAUDE.md` 是指向 `AGENTS.md` 的软链接，只改 `AGENTS.md`。
