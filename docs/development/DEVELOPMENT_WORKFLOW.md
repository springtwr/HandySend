# HandySend 开发流程

面向新成员的完整开发流程指南：从克隆仓库到日常开发、上游升级。构建细节见 `docs/BUILD.md`，架构见 `docs/ARCHITECTURE.md`。

## 0. 先建立认知：架构与关键机制

### 0.1 双仓库结构

```
HandySend（主仓库，gitcode: springtwr/HandySend）
 └── handysend_core/third_party/localsend（submodule = LocalSend 协议核心）
      └── 定制仓库: GitCode springtwr/localsend-ohos
           └── main 分支 = HandySend 定制（基于特定 tag + HarmonyOS 适配）
```

- **submodule 机制**：主仓库只记录一个 commit hash（gitlink），`git submodule update` 按它检出。
- **双 remote**（submodule 内）：
  - `origin` = 定制仓库（ `https://gitcode.com/springtwr/localsend-ohos.git` ）——检出与推送用
  - `upstream` = localsend 官方（`https://gh-proxy.org/https://github.com/localsend/localsend.git` ，经 gh-proxy 代理）——仅用于同步上游，需要自己添加

### 0.2 Submodule 独立性

主仓库只记录 submodule 的 commit hash（gitlink），submodule 目录本身是一个独立的 Git 仓库——有自己的对象库、分支和 remote。这意味着：

- 主仓库的提交**不会**自动包含 submodule 内部的改动，必须显式 `git add handysend_core/third_party/localsend` 更新 gitlink
- ⚠️ **如果使用 git worktree**：每个 worktree 的 submodule 对象库完全独立，一个 worktree 里提交的 submodule 改动，其他 worktree 看不到，必须显式同步（见 [GIT_WORKTREE.md](GIT_WORKTREE.md)）

### 0.3 协议分层

```
浏览器 ←HTTP→ Rust core（localsend submodule，网页经 include_str! 编入 .so）
              ↑ NAPI 桥接（handysend_core/rust，主仓库自有代码）
              ↑ ArkTS 表现层（entry/：UI、ViewModel、Repository）
```

## 1. 克隆仓库

```bash
git clone <gitcode仓库URL> HandySend
cd HandySend
git submodule update --init
```

- submodule 自动按 `.gitmodules` 记录的 URL 下载并检出到 gitlink 指定 commit（**detached HEAD 是正常状态**，即"绑定指定版本"）
- 使用 `--init`（不带 `--recursive`）：不递归初始化嵌套子模块 `support/submodules/flutter`（Flutter SDK，约 176MB），编译 `.so` 不需要它
- 验证：`git submodule status` 显示无 `+` 前缀、无 `-dirty`

## 2. 环境准备与构建

详见 `docs/BUILD.md`（§1-5 工具与环境、签名；§2.1 Git Hooks；§7 增量构建）。

```bash
ohrs doctor                              # 验证环境（armv7 ✖ 可忽略，说明见 docs/BUILD.md §5）
hvigorw assembleHap --mode module      # 全量构建（HAR + HAP）
hvigorw assembleHar --mode module       # 仅 Rust 原生库
```

增量构建易错点：

1. **网页资产随 Rust 重建**：单页 `handysend_core/rust/bridge/web/assets/single.html` 在增量检查范围内（`handysend_core/rust/`），改页面后正常增量构建即可（机制见 [BUILD.md §7](../BUILD.md)）
2. **cargo test 需指定 host target**：`cargo test --target x86_64-unknown-linux-gnu`；未指定 host target 时 cargo 会按 OHOS target 编译并报 E0463（缺少 host target），测试命令见 [testing/rust-test.md](../testing/rust-test.md)

## 3. 日常开发

### 场景 A：只改主仓库代码（ArkTS / 桥接 / 文档）

直接修改 → 提交 → 推送 → 按需合并。不涉及 submodule。

### 场景 B：改 submodule（localsend 定制，核心流程）

```bash
cd handysend_core/third_party/localsend
git checkout main              # ① 切到定制分支
# ② 修改代码
git add <改动文件> && git commit -m "feat(web): ..."
# ③ push 到定制仓库（否则 gitlink 指向的提交别人/其他 worktree/CI 拉不到）
git push origin main

# ④ 回主仓库：更新 gitlink 并提交
cd <项目根目录>
git add handysend_core/third_party/localsend
git commit -m "chore: 更新 submodule 至 <说明>"
```

### 场景 C：页面/网页改动后的验证

```bash
hvigorw assembleHap --mode module && devecocli run --skip-build
# 浏览器打开应用内分享链接，验证下载/上传/PIN/文本预览等
```

页面/网页资产位于 Rust 增量检查范围内（见 [BUILD.md §7](../BUILD.md)），正常增量构建即可；仅在增量构建异常或缓存损坏时，执行 [BUILD.md §7](../BUILD.md) 的强制重编步骤。

## 4. git worktree 专项

使用 `git worktree` 多工作树开发时，worktree 与 submodule 的独立性、跨 worktree 同步（已 push / 未 push 临时回退）、新 worktree 的 submodule 初始化及本地文件补齐（`tools/setup-worktree.sh`）见 [GIT_WORKTREE.md](GIT_WORKTREE.md)。

单克隆 + 分支开发无需关注本节。

## 5. 同步上游 localsend（按版本节奏，非自动）

上游改动以「逐条挑拣 `packages/core` 提交」的方式合入定制分支，不对定制分支 rebase，也不使用 GitHub 网页的 Sync/Update：定制提交与上游提交各留各的历史，冲突只在挑拣时处理，core 改动影响桥接层接口或行为时在同一批提交里完成适配。
Flutter 应用、Dart isolates、CLI、CI 与平台打包改动不进入 HandySend 构建，通常无需挑拣。

挑拣原则、复核命令、同步步骤与同步台账见 [UPSTREAM_SYNC.md](UPSTREAM_SYNC.md)；版本号规则见 [BUILD.md](../BUILD.md) §10.1。

## 6. 故障排查索引

| 现象 | 处理 | 详见 |
|---|---|---|
| worktree submodule 独立，一个 worktree 的提交另一个看不到 | 目标 worktree 执行 `git submodule sync` + `git submodule update`（未 push 时用 [GIT_WORKTREE.md](GIT_WORKTREE.md) §3 本地路径 fetch） | [GIT_WORKTREE.md](GIT_WORKTREE.md) §2 / §3 |
| submodule 未 push 定制仓库，新 clone / CI 的 `git submodule update` 失败 | 改完 submodule **必须** `git push origin main` | §3 场景 B |
| 页面改动不生效 | 确认修改位于 Rust 增量检查范围；异常或缓存损坏时按 BUILD §7 强制重编 | [BUILD.md §7](../BUILD.md) |
| pre-commit hook 拦截 | 按提示修复；确需跳过某任务用 `LEFTHOOK_EXCLUDE=<任务名> git commit -m "..."`；`LEFTHOOK=0` 会跳过全部 hooks（含敏感信息扫描与 commit-msg 校验），`--no-verify` 同样跳过全部 hooks，不应使用 | [BUILD.md §2.1](../BUILD.md) |
| cargo test 报 E0463 | 未指定 host target，加 `--target x86_64-unknown-linux-gnu` | §2 / [testing/rust-test.md](../testing/rust-test.md) |
| push 报 "could not read Username" | HTTPS 推送认证凭据缺失：配置平台个人访问令牌（PAT）或改用 SSH；GitHub 可用 `gh auth token` 方式 | — |
| submodule status 显示原始 commit hash 而非 `(v1.18.1-2-...)` | 在 submodule 内执行 `git fetch upstream --tags` 获取 tag | [UPSTREAM_SYNC.md](UPSTREAM_SYNC.md) |
