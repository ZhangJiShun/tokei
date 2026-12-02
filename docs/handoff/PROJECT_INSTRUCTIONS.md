# claude.ai 项目说明文本

把下面框里的文字原样粘贴到两个账号的项目设置（项目说明 / Instructions）里。

```
本项目的规则以仓库 ZhangJiShun/tokei-glass 根目录的 CLAUDE.md 为准，项目说明只做提醒。
1. 开工前先读 docs/handoff/LATEST.md，再核实仓库实际状态（分支、git log、在开 PR）；两者不一致以实际状态为准，并告诉我差异。
2. 每个线程在自己的独立分支上工作，不直接推主分支 glass-redesign；交接文档通过 PR 更新。
3. 交出和接手的提示词在 docs/handoff/PROMPTS.md。
4. 任何文件、提交、交接文档里都不写密钥、令牌、Cookie、个人隐私。
5. 中文回复，结论先行，大白话。
```

---

## 需要我手动做的事

- [ ] 把上面的文字粘贴到账号 A（有 Projects）的项目设置里。
- [ ] 账号 B（没有 Projects）：没有项目设置可贴，需要时把上面文字粘在第一句话前面即可；规则本身靠仓库里的 `CLAUDE.md` 自动加载（**未验证**：账号 B 用的是哪种 Claude Code 入口，加载方式是否一致）。
- [ ] 账号 B 在 claude.ai 接入 GitHub（https://claude.ai/connect-github ）。**未验证**：账号 B 目前是否已接入。
- [ ] 确认 Claude GitHub App 已装在 `ZhangJiShun/tokei-glass` 上（GitHub → Settings → Applications → Installed GitHub Apps → Claude → Repository access）。**未验证**：本会话无法直接查看 App 安装情况；已确认的只是账号 A 的云端会话能读这个私有仓、能查 PR。
- [ ] 账号 B 接入 GitHub 时登录同一个 GitHub 用户 `ZhangJiShun`（仓库所有者，自带推送权限，不需要加协作者）。
- [ ] 两个账号的云端环境网络策略要允许访问 GitHub（**未验证**账号 B 的环境设置）。
