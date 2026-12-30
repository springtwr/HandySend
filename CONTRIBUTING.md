# 贡献指南

欢迎为 HandySend 贡献代码、文档或反馈问题！

## 从哪里开始

提交 Issue 或 PR 前，建议先阅读以下文档：

- [AGENTS.md](AGENTS.md) — 项目规范与编码准则
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — 架构与模块职责
- [docs/BUILD.md](docs/BUILD.md) — 完整构建指南（含环境变量、跨平台配置、故障排除）
- [docs/development/DEVELOPMENT_WORKFLOW.md](docs/development/DEVELOPMENT_WORKFLOW.md) — 开发流程（分支策略、submodule 工作流、上游升级）
- [docs/development/COMMIT_CONVENTION.md](docs/development/COMMIT_CONVENTION.md) — Git 提交规范（约定式提交）

## 报告问题

1. 先搜索是否已有相同 Issue，避免重复
2. 使用项目配置的 Issue 模板（GitCode / GitHub 新建 Issue 时自动出现），按模板填写完整；无合适模板时使用空白 Issue

## 贡献代码

### 环境搭建

见 [docs/BUILD.md](docs/BUILD.md)。如果只想快速验证构建，可按 README「快速开始」的最小路径操作，暂时跳过 Git Hooks 安装。

### 分支与工作流

- 默认分支：`main`
- 开发流程：从 `main` 切功能分支 → 开发 → 推送 → 提交 PR 到 `main`
- **涉及 localsend submodule 定制的改动**：需先在 fork 定制仓库的 `main` 分支提交并 push，
  主仓库 PR 仅更新 submodule gitlink。详见
  [docs/development/DEVELOPMENT_WORKFLOW.md](docs/development/DEVELOPMENT_WORKFLOW.md) §3 场景 B

### 代码规范

- **ArkTS**：遵循 [AGENTS.md](AGENTS.md)「ArkTS 规范」「注释规范」「UI 设计系统」与「ArkTS 编码规则」。
  其中编码规则包括状态管理统一 V2、禁止 `any`/`unknown` 与绕过类型检查的断言、显式继承、显式类型上下文、动态属性访问限制；UI 使用 `DesignTokens` 常量与 `$r()` 资源引用，不硬编码数值
- **Rust**（`handysend_core/` 下非 third_party 的代码）：通过 `cargo fmt --check` 与 `cargo clippy -- -D warnings`
- **提交信息**：遵循 [docs/development/COMMIT_CONVENTION.md](docs/development/COMMIT_CONVENTION.md)（约定式提交）

### PR 规则

1. **目标分支**：`main`
2. **标题格式**：遵循约定式提交（见 [docs/development/COMMIT_CONVENTION.md](docs/development/COMMIT_CONVENTION.md)），如 `feat(transfer): 新增传输进度百分比显示`
3. **范围**：一个 PR 聚焦一个主题，避免混合多种无关改动
4. **自查清单**（提交 PR 前确认）：
   - [ ] 已阅读本贡献指南
   - [ ] 本地构建通过（`hvigorw assembleHap --mode module`）
   - [ ] 通过 Lefthook 检查（检查项与触发条件见 [docs/BUILD.md](docs/BUILD.md)「安装 Git Hooks」）
   - [ ] 代码遵循上述 ArkTS/Rust 规范，注释为中文
   - [ ] 已更新相关文档（如涉及架构变更，同步更新 `docs/ARCHITECTURE.md`）
   - [ ] PR 标题遵循约定式提交格式
5. **关联 Issue**：在 PR 描述或提交尾部使用 `Closes #xx` 或 `Fixes #xx`

### 模板

Issue 与 PR 模板位于 `.gitcode/`（GitCode）与 `.github/`（GitHub）目录，对应平台新建时自动填充。

## 感谢

每一位贡献者都是 HandySend 社区的重要成员，感谢你的参与！
