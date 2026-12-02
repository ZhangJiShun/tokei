# 交接状态（LATEST）

> 两个账号的会话都按本文件交出和接手。规则以仓库根目录 `CLAUDE.md`（软链接到 `AGENTS.md`）为准。
> 本文件只记进度、决定和下一步，不记聊天记录；不得写入密钥、令牌、Cookie、个人隐私。
> 接手时：先读本文件，再核实仓库实际状态，两者不一致以实际状态为准。

## 任务名称

搭建跨账号交接机制（初版，同时记录玻璃版当前整体进度）

## 更新时间

2026-12-02 04:25 UTC

## 最后更新的账号和会话

- 账号：有 Projects 功能的账号（账号 A）
- 会话：claude.ai 项目「Tokei」里的线程「搭建跨账号交接机制」

## 状态

进行中（交接机制文件已生成，待用户确认后在 `chore/handoff-setup` 本地提交；推送和开 PR 待用户另行批准）

## 目标与边界

- 目标：两个 Claude 账号通过本仓库共享项目状态，仓库是唯一真相源。
- 边界：只同步进度、决定和下一步，不同步聊天记录；不改业务代码；`main` 不动；不自动公开、不自动发版（见 `CLAUDE.md` 第 3 节）。

## 已完成与验证

已验证（2026-12-02 用 `git log` / GitHub API 查到）：
- 主分支 `glass-redesign` 最新提交 `ccb70b8`（2026-12-01 16:27 UTC，北京时间 12-02 00:27）：修复总览工具展开时缓存命中圆环飘动和首帧裁切。
- 2026-12-01 已合并的 PR：#1、#2、#3、#4、#5（11:12 UTC）；#6 `fix/expand-smooth`、#7 `fix/news-expand`（16:24 UTC）。
- PR #8 `feat/mouse-glow`（面板鼠标跟随柔光点）已关闭，未合并。
- 交接机制：`CLAUDE.md` 末尾追加「跨账号交接约定」，新增 `docs/handoff/` 下 `LATEST.md`、`PROMPTS.md`、`PROJECT_INSTRUCTIONS.md`、`archive/.gitkeep`。

未验证：
- PR #9 `feat/floating-tabbar`（底部标签栏改悬浮胶囊）：PR 描述写明云端 Python 测试全绿，但**未在 Mac 上 `swift build`、未装机看效果**。
- 第二个账号能否读写本私有仓库（需用户在该账号接入 GitHub 后确认）。

## 关键决定

- 「当前仓库」按私有仓 `ZhangJiShun/tokei-glass` 理解（玻璃版实际开发和所有在开 PR 都在这里）；公开仓 `ZhangJiShun/tokei` 只经 `scripts/publish-public.sh` 更新。
- 交接约定直接写进 `CLAUDE.md` 本体，不依赖 `@` 导入。
- 2026-12-01 起玻璃版 PR 统一开在私有仓；公开仓的旧 PR 已关闭。

## 阻塞与待确认

- 待用户确认交接文件内容，之后才在 `chore/handoff-setup` 本地提交。
- 推送 `chore/handoff-setup` 和开 PR：待用户批准。
- PR #9：待用户在 Mac 上编译、装机确认效果后决定是否合并。

## 下一步

1. 用户确认后，在 `chore/handoff-setup` 本地提交交接文件；获批后推送并开 PR 合进 `glass-redesign`。
2. 用户把 `docs/handoff/PROJECT_INSTRUCTIONS.md` 里的文本粘贴到两个账号的项目设置。
3. 在第二个账号用 `docs/handoff/PROMPTS.md` 的「接手」提示词实测一次。
4. （推断）PR #9 悬浮标签栏在 Mac 上 `swift build` + `scripts/dev-install.sh` 验证。

## 相关分支、PR 与路径

- 主分支：`glass-redesign`（私有仓默认分支）
- 本任务分支：`chore/handoff-setup`（仅本地，未推送）
- 在开 PR：#9 `feat/floating-tabbar` → `glass-redesign`（草稿）
- 交接文件：`docs/handoff/LATEST.md`、`docs/handoff/PROMPTS.md`、`docs/handoff/PROJECT_INSTRUCTIONS.md`、`docs/handoff/archive/`

## 注意事项

- `CLAUDE.md` 是指向 `AGENTS.md` 的软链接，只改 `AGENTS.md`；`AGENTS.md` 有行数（≤130）和字节（≤12KB）上限测试。
- 本地仓库里私有仓的远程名可能是 `private`（Mac 上），云端克隆里叫 `origin`，推送前先 `git remote -v` 核对。
- 每次交出时在 `docs/handoff/archive/` 存一份带日期的副本，命名 `YYYYMMDD-HHMM.md`（UTC）。
