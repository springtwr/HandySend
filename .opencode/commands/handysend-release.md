---
description: 按 docs/BUILD.md §10.4 发布 HandySend 新版本（检查、测试、release 构建、归档、提交、打 tag、经许可后写入新版本特性；不自动推送）
agent: build
---

发布 HandySend 新版本：$ARGUMENTS

先解析版本号：若上面的版本号为空，询问用户要发布的版本号（如 `2.4.0`），不要猜测；若带 `v` 前缀（如 `v2.4.0`），去掉前缀后使用。版本号必须符合 `X.Y.Z`。

按 `docs/BUILD.md` §10.4「发布版本流程」执行发布构建、归档、提交与打 tag（推送与 Release 附件由用户执行，本命令不自动推送、不自动创建 Release），并遵守 `AGENTS.md` 的构建与测试约定。分三个阶段，阶段之间等待用户确认。

## 阶段 1：只读检查

1. 检查工作区与分支：
   - `git status --short --branch`
   - 确认当前在 `main`，且 `dev` 已合并；有未提交改动、未合并分支或未推送提交时先报告。
2. 读取 `AppScope/app.json5`，记录当前 `versionName` / `versionCode`。
3. 用 `git tag --sort=-creatordate | head` 找到上一版 tag（如 `v2.3.0`），并确认目标版本 tag 尚不存在。
4. 汇总 `v<上一版>..HEAD` 的提交，按发布文案的格式整理：
   - 标题与副标题均为可选项：仅当本版本有重要更新、且用户确认需要时才添加；
     标题用 `【重要更新】<主题>` 或 `【<主题>】<一句话卖点>`，副标题用一句简短口号；
   - 普通版本直接从「新增 / 优化 / 修复」三段开始，不写标题和副标题；
   - 正文分「新增 / 优化 / 修复」三段，每段 1~5 条；
   - 每条用用户视角、结果导向的短句，只写用户能感知的变化，不写实现细节、参数、回退逻辑和边界条件；
   - 界面名称与资源文件中的实际文案一致（如「文件保存目录」「任务详情」「校验和」）；
   - 中文用「鸿蒙」称呼 HarmonyOS 版本；
   - 内部重构、测试、文档、日志级别调整不写入；
   - 修复项可合并概括为「修复若干使用中发现的小问题」；
   - 每条都要能在提交中找到对应改动。
5. 检查文档同步：`docs/ARCHITECTURE.md` 及各子文档是否覆盖本版本改动；缺失时先补文档（单独提交），不要混入 release 提交。
6. 给出建议的 `versionCode`：`YYYYMMDD` + 当日序号（如 `202611071`；同一天已发过版本则用 `2`、`3`）。

把检查结果、特性汇总和建议版本号给用户，等待确认后再进入阶段 2。

## 阶段 2：本地发版准备

用户确认后执行：

1. 修改 `AppScope/app.json5`：`versionName` 改为目标版本，`versionCode` 改为阶段 1 确定的编号。
2. 静态检查：
   - ArkTS：`devecocli check arkts`。已知误报见 `AGENTS.md`，只修真实错误。
   - Rust 格式与 Clippy（与 CI `rust-lint` 一致，在 `handysend_core` 目录运行）：
     - `cargo fmt -- --check`
     - `cargo fmt --manifest-path tests/Cargo.toml -- --check`
     - `cargo clippy --target x86_64-unknown-linux-gnu --no-default-features -- -D warnings`
     - `cargo clippy --manifest-path tests/Cargo.toml --target x86_64-unknown-linux-gnu -- -D warnings`
3. 测试：
   - Rust 单元测试：在 `handysend_core` 目录运行
     `cargo test --target x86_64-unknown-linux-gnu --no-default-features --lib`。
   - Rust 集成测试：在 `handysend_core/tests` 目录运行
     `cargo test --target x86_64-unknown-linux-gnu`。
   - Rust 上游 crate 测试（建议一并执行）：在 `handysend_core/third_party/localsend` 目录运行
     `cargo test --target x86_64-unknown-linux-gnu -p localsend --features crypto,discovery,http,multicast`。
   - ArkTS 设备端测试（固定使用模拟器，不使用真机）：
     - `devecocli emulator list` 查看模拟器实例。有运行中的模拟器时直接使用；
       没有运行中的实例时，`devecocli emulator start <name>` 启动一个，
       等 `devecocli device list` 出现该设备后继续。无 GUI 的 Linux 主机加 `--no-window`。
     - 没有可用模拟器实例时报告并停止，不使用真机替代。
     - 只有模拟器一台设备时，运行
       `hvigorw onDeviceTest -p module=entry -p coverage=false`，
       结果见 `entry/.test/default/intermediates/ohosTest/coverage_data/coverage.log`
       的最后一条 `OHOS_REPORT_RESULT`。
     - 同时连接真机或其他设备时，`onDeviceTest` 会因多设备失败，改用方式二并显式指定模拟器序列号：
       1. `hvigorw --mode module -p module=entry@ohosTest -p product=default -p buildMode=debug assembleHap`
       2. `hdc -t <模拟器序列号> install -r entry/build/default/outputs/default/entry-default-signed.hap`
       3. `hdc -t <模拟器序列号> install -r entry/build/default/outputs/ohosTest/entry-ohosTest-signed.hap`
       4. `hdc -t <模拟器序列号> shell aa test -b com.springtwr.handysend -m entry_test -s unittest /ets/testrunner/OpenHarmonyTestRunner -s timeout 15000 -s coverage false`
4. release 构建：`devecocli build --build-mode release`。构建失败时按 `AGENTS.md`「构建失败诊断」定位，不要跳过。
5. 归档产物到 `temp/handysend-release/<版本>/`：
   - `entry-default-signed.hap`
   - `entry-default-unsigned.hap`
   - `mapping/sourceMaps.map`
   - `pack.info`
6. 提交：`release: 发布 <版本>`。只提交 `AppScope/app.json5`；发版前的文档改动应已单独提交。
7. 打轻量 tag：`git tag v<版本>`。

## 阶段 3：交付与写入应用市场

本地准备完成后，向用户报告版本号、release 提交、tag 名称、本地归档目录和测试/构建结果。
本地归档已由 agent 完成；推送到远程仓库、上传 Release 附件与应用市场送审由用户自行处理。

生成三语「新版本特性」文案：按阶段 1 的格式与语言风格分别生成简中/繁中/英文，三语结构与条目一一对应。
每种语言的完整文案（含标题/副标题与各段，保留换行与条目编号，不含代码块围栏）不超过 1000 字符（AGC `newFeatures` 上限）。
三语文案按以下格式输出：

- 顺序为「简体中文」「繁體中文」「English」，每种语言用 `## <语言名>` 标题分隔；
- 每种语言的全部内容（含标题/副标题与「新增 / 优化 / 修复」各段）放在独立的 text 围栏代码块中
  （三个反引号 + `text`），块内为纯文本，不使用加粗、斜体、引用等 Markdown 标记，
  确保可一键复制后直接粘贴到应用市场；
- 段落标题按该语言的实际用语书写：简体「新增 / 优化 / 修复」，繁体「新增 / 最佳化 / 修正」，
  英文「New / Improvements / Fixes」，无内容的段落省略；
- 条目用 `1. ` 编号，与阶段 1 确定的条目顺序一致，三语逐条对应；
- 代码块外只写语言标题，不重复正文内容。

展示三语文案后，向用户明确说明写入范围并询问许可：

- 写入范围：AGC 应用当前草稿版本的「新版本特性」，按 `tools/agc-publish/config.json` 的 `upload.languages`
  映射写入全部 AGC 语言（当前为 zh-CN ← 简体中文，zh-HK / zh-TW ← 繁體中文，en-GB / en-US ← English）；
- 仅写入语言描述信息，不自动提交审核，线上版本不受影响；需审核通过后才生效；
- 必须得到用户明确许可后才能调用写入接口；用户未许可时只交付文案供手动粘贴，不得发起写入。

得到许可后执行：

1. 将三语文案写入 `temp/handysend-release/<版本>/release-notes.json`：顶层为 JSON 对象，键为本地语言代码
   `zh_Hans`、`zh_Hant`、`en`，值为对应语言的完整纯文本文案（保留换行与编号，不含代码块围栏和首尾空行）。
2. 在 `tools/agc-publish/` 目录运行 `npm run release-notes -- <release-notes.json 的绝对路径>`。
3. 根据命令输出向用户报告各 AGC 语言写入与回读校验结果；命令失败时如实报告错误与已写入的语言，不宣称成功。
   写入成功后提示用户：仅写入 AGC 当前草稿版本，仍需在开发者中心确认并提交审核。

## 约束

- 不自动推送、不自动创建 Release、不自动上架；阶段 3 仅在用户明确许可后写入开发者中心当前草稿版本的「新版本特性」，不自动提交审核。
- 写入开发者中心的唯一方式是 `npm run release-notes -- <文案 JSON 路径>`，不要手动拼接其他 AGC 接口（尤其不要用 `app-info` 写 `newFeatures`）。
- 构建或测试失败时停止并报告，不宣布完成。
- 不修改与发版无关的代码。
