# Git worktree 使用说明

> 仅适用于使用 `git worktree` 多工作树开发的场景；单克隆 + 分支开发无需关注。日常开发流程见 [DEVELOPMENT_WORKFLOW.md](DEVELOPMENT_WORKFLOW.md)。
>
> 新建 worktree 后补齐本地文件见 §5（`tools/setup-worktree.sh`）。

## 1. Worktree 与 Submodule 的关系

```
HandySend/.git（主仓库 git 目录：对象 + 分支 refs，所有 worktree 共享）
 ├── 主 worktree: HandySend/    ← main 分支
 └── 本地 worktree: <path>/      ← 本地开发分支（git worktree add 创建）
```

主仓库对象与分支 refs **共享**，工作树**独立**；每个 worktree 的 submodule 独立性与显式同步要求见 [DEVELOPMENT_WORKFLOW.md](DEVELOPMENT_WORKFLOW.md) §0.2。

## 2. worktree 间同步（已 push 到远程）

```bash
# 本地 worktree 侧：推送分支
git push origin <本地分支>

# 主 worktree 侧：
git merge origin/<本地分支>              # main 合入开发分支
git submodule sync                       # 修复 submodule remote（同步 .gitmodules 的 URL）
git submodule update --init  # ★submodule 按新 gitlink 从定制仓库获取并检出（不递归初始化嵌套子模块）
git push origin main
```

## 3. worktree 间同步（未 push，临时回退方案）

主仓库 refs 共享，submodule 对象库独立：

```bash
# 主 worktree 侧：
git merge <本地分支>                     # ① 合并主仓库（本地 refs 共享，无需 push）
git submodule sync                       # ② 修复 remote
# ③ 从本地 worktree 的 submodule 对象库获取新提交（关键：对象库独立，需本地路径 fetch）
git -C handysend_core/third_party/localsend fetch \
    <本地worktree绝对路径>/handysend_core/third_party/localsend main
git submodule update                     # ④ 检出新 gitlink 对应 commit
```

⚠️ 本地路径 fetch 仅为临时回退方案。**submodule 的 commit 最终必须 push 到定制仓库的 `main`**，否则新 clone / CI / 其他机器 `git submodule update` 会失败。

## 4. 在新 worktree 初始化 submodule 定制分支

```bash
# 每个 worktree 的 submodule 需单独 fetch（对象库独立）
git -C handysend_core/third_party/localsend fetch origin main
git -C handysend_core/third_party/localsend checkout -b main origin/main
# 分支 HEAD 与 gitlink 一致时 submodule status 保持干净
```

## 5. 补齐新 worktree 的本地文件

`git worktree add` 出来的工作树只有仓库内容。以下文件/目录不入库（含本机路径或签名，或只有部分人使用），需要从主工作树补齐到新工作树：

| 文件/目录 | 处理方式 | 说明 |
|---|---|---|
| `build-profile.json5` | 复制 | IDE 构建必需，含本地签名路径 |
| `.env` | 符号链接（symlink） | 本机工具链路径，符号链接保证多工作树共用一份 |
| `.opencode/` | 复制 | OpenCode 的本地 MCP 配置（自定义命令已入库，脚本按文件补齐本地配置），不用则不存在时自动跳过 |
| `codegraph.json` | 复制 | 索引排除规则，不存在时跳过 |
| `.codegraph/` | 重新建索引 | 每台机器/每个工作树独立，不能共享 |

```bash
tools/setup-worktree.sh ../HandySend-worktrees/dev       # 补齐 + 建 codegraph 索引
tools/setup-worktree.sh -s ../HandySend-worktrees/dev    # 不建索引（不用 codegraph）
tools/setup-worktree.sh -n ../HandySend-worktrees/dev    # 预演，只打印不写文件
```

- 内容一致则跳过；内容不同默认不覆盖，加 `--force` 才覆盖
- 不使用 OpenCode / codegraph 的人可以完全不执行本脚本，对仓库没有任何影响
