# 04 fork差异与同步预览

## 开工问题清单

- F01：PanelView/main/Design及四词表改动集中，是合并高风险处；不能按文件整份取上游或本地。
- F02：MenuBarStyle已删除并拆分，若上游再修改需移植逻辑，不能恢复旧绘制样式。
- F03：工作区有本轮未提交修复；试合并必须在临时detached worktree，不能动当前分支，也不能把HEAD预览误报成工作区最终候选。
- F04：本地upstream/main不等于远端最新。联网查询须明示来源；预览不执行任何上游新增脚本/测试/构建，不提交不推送。

后续只新增预览脚本和测试，不修改合并策略或项目规则。

## 结果与差异地图

2026-10-03 `git ls-remote upstream refs/heads/main`核实远端为 `ebd197fcb2373ab3545b5ae710d8a620a446c6cd`，与本地引用一致；[该上游提交](https://github.com/cclank/tokei/commit/ebd197fcb2373ab3545b5ae710d8a620a446c6cd)已在HEAD中。新增提交0、上游新增文件0、本轮试合并冲突0。这里不承诺以后仍无冲突。

逐个文件见 [fork-file-map.md](fork-file-map.md)：文件并集226；上游原样164、本地修改28、新增33、删除1。数字是已提交fork差异，`usage.30s.py`与`SyncManager.swift`本轮修复另计，不能把本轮工作区当成该地图的HEAD。

| 高冲突处 | HEAD增/删行 | 合并规则 |
|---|---|---|
| PanelView | 643/468 | 按功能hunk移植到玻璃组件；保持380宽、标签栏入口；以后按额度/设置/工具详情拆文件，约2–3天，先纯逻辑后视图 |
| main | 461/90 | Store刷新、活动、窗口与生命周期接线交织；先抽刷新调度纯状态机，约1–2天；AppDelegate外观接线保持本地 |
| Design | 472/203 | 视觉token与控件本地；上游语义功能适配，不整文件覆盖 |
| 四份Localization | 各39–40/17–18 | 并集再删废弃词条，四份一致，跑test_localization |
| MenuBarStyle | 0/982（删除） | 额度逻辑移入MenuBarQuota，绘制移入MenuBarIdle/Dynamic；不能复活七旧样式 |
| Model、QuotaHistoryProjection/Store | 10/0、19/8、10/1 | 尽量保持小补丁；显式类型与新字段兼容，纯函数回归；不把界面偏好放数据模型 |
| usage、SyncManager | HEAD与上游原样，本轮才改 | [UPSTREAM-TOUCH]保留账本/缓存/账号/范围边界修复；按函数核对上游是否已有等价修复 |

新增独立文件承载Motion、活动检测、配速、表盘、窗口、悬停、菜单栏绘制；应继续把可复用逻辑放这些边界，避免向上游大文件堆本地样式。

## 预览脚本

入口 `sh scripts/sync-preview.sh [--dry-run] [--offline]`；实现 `sync_preview.py`。

- 默认查远端main，若对象缺失才fetch该对象，URL无目标ref且不写FETCH_HEAD；不切分支、不提交、不推送、不改当前工作文件/index语义。
- `--dry-run`只读Git和远端元数据，不fetch、不建工作树；目标对象缺失会标记，不能列出未知diff。
- `--offline`仅用本地`upstream/main`（可`--ref`指定）；临时detached worktree执行`merge --no-commit --no-ff`，输出冲突文件/文本块数、上游提交标题和文件变化。标题只是功能线索，不运行上游代码。
- 禁用hooks/fsmonitor/rerere，拒绝自定义merge driver/checkout filter；不执行测试、采集器或App。没有自动下载/安装工具。
- worktree注册会临时写Git管理元数据，结束仅移除本次生成路径，检查refs未变；不是物理意义上零磁盘写入。冲突退出1、内部错误2；SIGTERM/异常会尝试清理，SIGKILL/断电无法保证。
- 不包含未提交改动。真正同步前仍须按AGENTS检查工作区、获用户“同步上游”授权。

7项新测试：dry-run无mutation、冲突文件和块数、错误清理、参数安全、禁用hooks、错误脱敏、路径别名。冲突场景使用mock，真实工作树集成只覆盖“上游已包含”路径。首轮清理被/var别名阻断，经独立`git worktree list`发现后修正并清掉本次残留；最终真实运行清理通过、只剩原工作树，refs未变。结果见 `sync-preview.json`。没有提交或推送。

## 下次同步核查清单

1. 用户“同步上游”；工作区未提交修复先按规则确认提交，不能直接带入合并。
2. 跑预览，审上游新增功能和文件；把预览HEAD与实际待合并提交对齐。
3. 界面取本地、功能取上游，逐hunk判断；词表四份并集后清废弃入口。
4. MenuBarStyle逻辑迁移；顶栏入口改底部标签；上游数字字体改`.num`，路径/标识符例外。
5. parser版本取新版本；保留本轮写入失败保护、账号缓存边界、精确计价及既有原币/去重语义。损坏schema保护、MiMo双币问题本轮仍未修，不能误当成已完成；新Swift依赖补单独编译清单。
6. 全量测试、release build、受影响页合成数据离屏检查；真实玻璃/悬停仍人工验收。
7. 同步记录更新按规则；备份另授权，私有可见性核实；不推公开origin、不动main。
