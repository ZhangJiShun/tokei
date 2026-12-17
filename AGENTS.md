# Tokei（知度）

个人 macOS 菜单栏 AI 用量工具（Python 采集器 `collector/` + SwiftPM `Tokei/`，最低 macOS 13，无 Xcode）。

## 命令
- 快速回归：`scripts/test-fast.sh`（Swift：`scripts/test-fast.sh --swift`）
- 全量测试：`python3 -m unittest discover -s tests`（并行版约 1 分钟：`scripts/test-fast.sh --all-parallel`）
- 编译：`swift build --package-path Tokei`（发布版 `-c release`）
- 离屏截图：`Tokei --shot out.png --mode cards|quota|dashboard|news|projects|tools|settings --scheme light|dark`
- 本地装机 / 回退：`scripts/dev-install.sh` / `scripts/dev-install.sh --rollback`
- 合并并装机（检查→编译→并行全量→快进合并→推 private→装机→确认运行）：`scripts/land.sh [--dry-run] <分支>`；别两个会话同时跑

## 红线
- 日常开发在 `glass-redesign`（备份到 `private`），`main` 不动；公开仓 `origin` 只走 `scripts/publish-public.sh`，不直接 `git push origin`。
- 验证界面用上面的离屏截图，不为验证启动完整 App。
- 已与上游 cclank/tokei 脱钩（停在 `efce938`），不再合并上游；上游有的新功能照行为自己实现，不复制上游代码。上游写的代码在逐步重写，残留只许减不许增：`python3 scripts/upstream_residue.py`（守门测试 `tests/test_upstream_independence.py`），残留减少后用 `--write-baseline` 更新基线。
- 上游动态只看不合：每周一定时任务「Tokei 上游动态周报」跑 `scripts/upstream_watch.py`（上游拉到 `~/Library/Caches/tokei-upstream-watch/`），中文报告存 `~/.tokei/upstream-watch/`（`latest.md` + `reports/`）；要跟的功能照行为自己实现。
- 运行时不连上游作者的任何服务器或仓库；更新、同步脚本、安装说明都指向自己的仓库（`Updater.updateRepo`、`SyncSetupService.publicRawBase`）。
- 界面效果图（何时要做见全局规则）放 `~/Downloads/`。
- `CLAUDE.md` 是指向 `AGENTS.md` 的软链接，只改 `AGENTS.md`。
