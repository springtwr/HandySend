# AGENTS.md

## 项目概述

HandySend（便捷快传）— 基于 LocalSend 协议的 HarmonyOS 局域网文件共享应用。
- 前端：ArkTS/ArkUI（entry 模块）
- 原生层：Rust HAR（handysend_core 模块），通过 NativeBridge 桥接
- 目标 SDK：26.0.0(API 26)，最低 6.1.0(23)

- 详细架构见 `docs/ARCHITECTURE.md`（项目结构、核心模块、API 接口变更时必须同步更新该文件）
- 环境变量设置见 `.env`（同名值优先于系统环境变量）；运行命令时若提示环境变量未定义，先核对 `.env` 与系统环境变量（优先级见 `docs/BUILD.md`）

## 编码准则

### 先思考再动手

- 不确定时先问，不要默默假设
- 多种方案时列出选项，由用户决定
- 存在更简单方案时主动提出，但不能为了简单而丢失合理性

### 简洁优先

- 只实现被要求的功能，不做推测性设计
- 不为单次使用抽象框架，但同一段代码多次重复使用时需提醒用户（由用户决定是否抽象）
- 可显著精简的实现应重写（如 200 行可缩至约 50 行）

### 精准改动

- 只改必须改的地方，不附带修改相邻代码
- 匹配项目既有风格
- 删自己改动产生的孤儿代码（未使用的 import/变量），不删改动前已存在的死代码
- 每行 diff 应能追溯到用户请求
- 改动中发现可改进的地方需要告知用户，由用户决定是否修改（包括代码、注释和文档）

### 目标驱动

- 任务转化为可验证目标：修 bug 先复现，重构先确认测试通过
- 多步骤任务先给出简短计划

### 注释规范

- 只写代码无法表达的内容：why、契约、不变量、平台限制、并发/竞态约束；不复述代码行为（what），不为一眼可知的声明加注释
- 禁止变更历史与计划（「新增/改为/原先/旧实现/修复前/不再/替代/后续再…」）；历史归 git，架构决策写入 `docs/` 的对应文档
- 禁止数值镜像（常量值、换算、体积估算等）；引用符号名，仅规则性数值（哨兵、阈值档位等）可写
- 文件头只写职责 + 关键契约 + 文档链接，约 5 行以内；其余细节写入 `docs/` 并在代码处回链
- 不写逐项清单或步骤说明；不写无信息量的标签（如「注意：」）和装饰分隔线
- Rust：公共项（非 `mod` 的 `pub` 项）须有 `///` 摘要；`unsafe` 须有 `// SAFETY:` 说明前置条件与所有权约束；非显然的错误或 panic 补 `# Errors` / `# Panics`
- ArkTS/TS：公共导出写简短 TSDoc 摘要；非显然参数或返回值补充 `@param` / `@returns`；不写半套标签（有标签须齐全）
- 测试注释写被测契约或场景与预期，不复述断言与旧实现
- 术语按 `docs/reference/GLOSSARY.md`；中文注释中不使用成句英文，API 名、协议名等专有名词除外
- 所有代码注释必须使用中文（适用于 ArkTS、Rust、构建脚本等全部项目自有代码）；英文专有名词（API 名、协议名、类型名、文件名等）可保留原文
- Apache License 文件头等许可证原文保持英文，不汉化；不修改第三方/vendored 代码（如 `handysend_core/third_party/`）中的注释
- 注释中不得带有 `FR-xxx`、`SC-xxx` 或 `USxx` 之类的任务编号
- 自查：删除注释前确认其中唯一的 why 未丢失；新增注释前确认代码变动后它不会被直接淘汰

### 禁止

- 不删除未充分理解的代码

### 测试同步

- 每次修改代码后要检查是否需要同步更新 arkts 侧或 rust 侧的测试代码，详情见 `docs/ARCHITECTURE.md` 的 `测试体系` 章节

### 文档约定

- **落位分区**：`docs/` 按主题分区：
  - `docs/ARCHITECTURE.md` 为架构总览入口，实现细节入 `docs/architecture/`；`docs/BUILD.md` 为构建入口
  - `docs/design/` 设计规范；`docs/development/` 开发流程与发布；`docs/reference/` 参考资料与术语
  - `docs/research/` 调研结论；`docs/testing/` 测试指南；`docs/mta/` MTA 协议文档
- 需要长期保存、供后续查阅的知识文档放在 `docs/`；临时文档放在 `temp/docs/`（`temp/` 不入版本控制）
- 临时文档包括一次性调研、排查记录、草稿、评审意见，以及某次任务的实施方案、任务清单、验收清单、实现状态等
- 单篇文档只承担一种类型（操作指南、参考、解释或规范），不混排
- 验收与任务清单不写入 `docs/`
- **单一事实源（SSOT，Single Source of Truth）**：同一事实只在一处定义，其他文档只链接引用，禁止复述；重复即缺陷
- **禁止镜像代码/资源/配置**：不抄常量值、颜色值、三语文案、字段/函数/事件/类型清单、workflow/config 清单、目录树
- 文档只写规则、契约、易错点与为什么，并注明「以 X 为准」；能从代码直接读出的内容不写：具体尺寸与间距、纯视觉排布、常量值
- 引用常量时写符号名（如 `RECEIVE_HISTORY_PREVIEW_MAX_CHARS`），值以代码为准
- 数值只在它本身就是规则时保留（哨兵值、条件化间距、档位阈值等），仅作常量镜像时删掉
- 判据：代码变动后需要人工同步才不失效的内容即镜像
- **禁止变更日志式内容**：文档描述当前状态，不写修订记录、历史尝试、待复验或路线图
- 需要记录决策时按「背景 - 决策 - 后果」写清为什么
- 文档记「为什么 / 判定规则 / 易错点 / 契约」：
  - 为什么：设计取舍与易错点结论
  - 判定规则：跨页跨层一致的规则、SSOT 归属
  - 易错点：系统或框架的隐性行为与限制
  - 契约：接口、字段、状态机、跨模块约定
- **引用**：用符号名、组件名或章节名定位，禁止 `file:line` 行号锚点
- 移动文件或修改标题须同步更新链接
- 本地链接目标必须存在且锚点可解析
- **排版**：正文一段一行，能一行写完就不按列宽手工折行
- 单段超过约 150 个全角字符时按要点拆分，列表续行缩进两个空格
- 单条 bullet 只表达一条规则，避免多层括号嵌套
- 禁止在词中或句子中途截断（表格、代码块、命令行、链接与树形图不受此限）
- **术语**：按 `docs/reference/GLOSSARY.md` 用词，同一概念单一称法
- 缩略语首次在文档出现时展开
- **同步触发**：架构、契约或公共行为变化时更新对应文档
- 字段、常量、清单以代码为准，不在文档维护
- **改写自查**：改写或删除段落后检查：
  - ① 有无代码/资源/配置镜像
  - ② 有无与别处重复
  - ③ 链接与锚点是否有效
  - ④ 是否有超长段或超长句
  - ⑤ 术语是否一致
  - ⑥ 唯一知识（契约/易错点/平台限制/why）是否保留

### 架构文档分层

- `docs/ARCHITECTURE.md` 只写项目全貌，实现细节写入 `docs/architecture/<主题>.md`，主文档对应章节只保留概述 + `详见` 链接
- 新增内容若使某节超长或属实现细节，改写或新建子文档而非堆进主文档；子文档头部用引用块回链主文档对应章节
- 同一契约或结论只在一篇子文档定义，其他文档链接引用（SSOT）

### Git 提交

- 提交前阅读 `docs/development/COMMIT_CONVENTION.md`，遵循约定式提交规范
- 提交前检查文档是否需要同步更新（如架构变更更新 `docs/ARCHITECTURE.md`，构建变更更新 `docs/BUILD.md`）

## ArkTS 规范

- 组件内 `@Builder` 方法按值传递基本类型参数时，其内部 UI 不随参数变化刷新；随状态变化的展示值须经子组件
  `@Param` 绑定，或封装为按引用的单一对象参数
- 文件定位同时支持两种形式：应用沙箱/公共目录的绝对路径，与文件选择器返回的 `file://` URI。`file://` 可经 `@ohos.file.fs` 直接 open/read，不要一律换算成本机路径后再访问
- 文件属性类接口（如 `fs.stat`）的参数是应用沙箱路径；选择器来源 URI 的换算路径本应用通常无直接访问权，此类校验须按输入形式优先路由、失败回退另一种方式，不要只按一种形式静默判定
- API 能力判断用 `deviceInfo.apiAvailable(...)`：API 26 以下传整数版本号，API 26 及以上传字符串版本号（如 `'26.0.0'`），并先用 `sdkApiVersion` 前置短路。
- 禁止对非 `Record` 对象使用动态属性访问（如 `obj[key]`，key 为变量）；`Record<K, V>` 上的按键访问允许。

## 项目约定

### UI 设计系统

- UI 相关技术约定（DesignTokens、资源引用、热区等）见 `docs/ARCHITECTURE.md`

## 构建与验证

- 非必要不直接调用 hvigorw/hdc/ohpm 等底层工具（本条仅约束智能体，人类按 `docs/BUILD.md` 执行；仪器测试除外，见下条）
- ArkTS 侧单元测试统一为设备端测试（Instrument Test，流程见 `docs/testing/instrument-test-guide.md`）：
  Linux 上连接真机/模拟器后运行 `hvigorw onDeviceTest -p module=entry -p coverage=false`；
  控制台不打印用例输出，结果见 `entry/.test/default/intermediates/ohosTest/coverage_data/`；
  无可用设备时以 `devecocli check arkts` 静态检查 + 构建验证，Rust 侧用 `cargo test`
- `hvigorw onDeviceTest` 的覆盖率报错（`getjsCoverageData failed`、`getInitCoverageData failed`）是 hvigor
  `@ohos/coverage` 插件缺陷，与 Linux/DevEco Studio 平台支持无关，不要从系统环境方向排查；
  加 `-p coverage=false` 关闭覆盖率采集与报告生成即可跑完全量用例；覆盖率报告可能缺失或为空。已知原因：
  - `spawnSync` 未放宽 Node 默认 1 MiB `maxBuffer`，`aa test` 的覆盖率 JSON 超限时 stdout 被截断
  - `init_coverage.json` 跨增量构建只追加不重置（实测累积到 162 MB）；
    主模块与 ohosTest 并发编译时，插件对整文件加/去外层花括号存在竞态条件（race condition），可能写入括号错位 `}`
- `devecocli check arkts` 有以下已知误判，可忽略，以 `devecocli build` 结果为准：
  - `Cannot find module 'entry/BuildProfile'`：该模块由 hvigor 构建阶段生成，静态检查时尚未产出
  - `@Entry` 根节点为 `HdsNavigation` 等 `@kit.UIDesignKit` 组件时报非容器：
    规则未识别该组件库
  - `Unknown resource name 'app_name'`：应用名定义在 `AppScope/resources`，规则只检查模块资源
- 详细构建指南见 `docs/BUILD.md`

## 输出要求

完成任务时简洁说明：做了什么、如何验证、是否有未完成项或风险。
- 给出变更文件清单

<!-- HMOS-DEV-RULES:BEGIN -->
## HarmonyOS 开发规则（devecocli）

本机已安装 `devecocli`（`devecocli --help` 查看全部命令，`devecocli --version` 查版本）。以下能力与规则仅在开发 HarmonyOS/OpenHarmony 项目时使用。

### 核心命令

- **静态检查**：`devecocli check arkts [files...] [--fix]` —— ArkTS 严格模式检查，一轮编辑后、`devecocli build` 之前跑一次，`--fix` 可自动修复高置信度错误。另有 `check lint`（DevEco Code Linter）和 `check compat`（SDK 版本间 API 兼容扫描）
- **构建**：`devecocli build`（产物截断时全文保存至 `Full output saved to:` 所示路径）；`devecocli build clean` 清理构建产物
- **部署运行**：`devecocli run`（构建+安装+启动；唯一设备自动选择，已构建过可用 `--skip-build`）
- **设备**：`devecocli device list` / `devecocli emulator list|start|stop`
- **调试取证**：`devecocli log`（hilog，默认 `--tail 2000`，加 `--follow` 实时跟随）
  过滤项：`--device <名称/序列号>`、`--bundle-name <包名>`、`--keyword <关键词>`、`--level D|I|W|E|F`、
  `--from/--to <相对时间，如 5m>`；崩溃日志：`devecocli log --crash --bundle-name <包名>`
- **UI 自动化**：`devecocli ui layout|screenshot|click|text|swipe|dircfling ...`（ArkUI 布局树、截图、点击、输入、滑动）
- **脚手架**：`devecocli create --app-name <name>`（已存在返回 PROJECT_EXISTS，exit 2，需用户确认后再用 `--merge`）
- **官方文档**：`devecocli docs search <关键词>` / `devecocli docs read <documentId>` / `devecocli docs catalog`
  （`search` 加 `--catalog <name>` 限定范围，可选值：`harmonyos-guides` 开发指南、`harmonyos-references` API参考、
  `best-practices` 最佳实践、`harmonyos-faqs` FAQ、`harmonyos-releases` 版本说明、`harmonyos-roadmap` 变更预告）

### Skill 路由

先判断场景，再按下表加载对应 skill，不要凭记忆写或猜：

| 场景 | 加载 |
|---|---|
| ArkTS/ArkUI 开发、组件选型、ArkTS 报错定位 | `hmos-arkui-develop-skill`（语法约束 + 组件规范；报错先查其 `references/common-mistakes/` 与 `quick-rules/`） |
| devecocli 命令用法（构建、部署、日志、设备、ui） | `deveco-cli` |
| 运行时崩溃/白屏/build 成功但运行失败（从症状出发，联动 devecocli 拉日志） | `hmos-runtime-fix-skill` |
| 已拿到 JS Crash 日志，按 Reason/Error/Stacktrace 定位根因 | `hmos-jscrash-analysis`（release 混淆堆栈用 SourceMap 反解） |
| 运行 ArkTS 侧设备端 Instrument Test | `hmos-instrument-test` |

### 工作规则

1. ArkTS/ArkUI/OpenHarmony 的问题（语法、API、装饰器、生命周期、构建报错）**先用 `devecocli docs search` 查证，再回答或写代码**，不要凭记忆。
2. 鸿蒙工程识别标志：`build-profile.json5` / `oh-package.json5` / `AppScope/app.json5`。
3. 写 `.ets` 文件前按「Skill 路由」加载对应 skill。
4. 构建闭环：编辑 → `devecocli check arkts`（pre-filter，不替代 build）→ `devecocli build` → `devecocli run --skip-build`。**`build` 成功才算完成**，未成功不得宣布完成，也不得先 `run` 再补 build。
5. `check arkts` 报错时先查「Skill 路由」里 ArkTS skill 的常见错误与速查表定位根因，不要凭猜测改；改完重新 check 再 build。
6. 设备选择：先 `devecocli device list`；优先级为真机 > 已连接的模拟器 > `devecocli emulator start` 新起的模拟器；多设备可用时用 `question` 工具让用户选，不自己挑。
7. 真机因未配置签名而安装失败时不要盲目重试，提示用户在 DevEco Studio 完成签名配置。
8. **取日志必须先收窄范围，禁止不带过滤参数运行 `devecocli log` 获取全量日志**：设备日志刷新很快，系统日志会在几秒内把应用日志冲掉。
   默认带 `--bundle-name <包名>`（取自 `AppScope/app.json5` 的 `bundleName`），多设备时再加 `--device <名称/序列号>`；
   仍太杂时用 `--keyword <关键词>`、`--level` 或 `--from/--to` 继续收窄；确需放宽时说明原因与影响范围。
   崩溃日志同理用 `devecocli log --crash --bundle-name <包名>`，不要不带过滤参数运行 `--crash`。
9. UI 验证（`devecocli ui`）**只在用户明确要求时执行**——"加个页面""改样式""修 bug"都不是触发词；单个验证目标最多尝试 3 次，不通过就停下汇报症状与根因假设，由用户决定；未做 UI 验证不算遗留问题。

### ArkTS 编码规则

1. 按 ArkTS 而非通用 TypeScript 写代码。
2. 状态管理统一使用 V2：`@ComponentV2` 组件 + `@Local` / `@Param` / `@Event` / `@Provider` / `@Consumer` 等 V2 装饰器，
   不写 V1 的 `@State` / `@Link` / `@Prop` / `@ObjectLink`；V1 与 V2 装饰器不可混用。
3. 禁止 `any`、`unknown`（用户明确允许除外）。
4. 禁止 `as` 类型断言（`as any`、`as unknown as T`、`{...} as T`）。
5. 禁止结构化类型，改用显式继承或接口实现。
6. 禁止动态属性访问（如 `obj[key]`，key 为变量）。
7. 对象字面量必须有显式类型上下文（赋给带类型的变量，或作为带类型的参数传入）。

### 构建失败诊断

1. 仅关注 `ERROR` 级别日志定位问题，`WARN` 除非相关否则忽略。
2. 按类别定位：
   - **类型错误**：ArkTS 严格类型检查失败 → 补显式类型或去掉不安全断言
   - **导入错误**：模块缺失或路径写错 → 查 `oh-package.json5` 依赖
   - **资源错误**：`resources/` 下资源缺失或命名错误
   - **权限错误**：`module.json5` 未声明权限
   - **SDK 版本错误**：API level 不匹配 → 查 `build-profile.json5` 的 `compileSdkVersion`
3. 修完重新执行 `devecocli build`（增量构建）。
4. 增量构建意外失败时，`devecocli build clean` 或删除 `.hvigor`、`build` 目录后做一次干净构建。
5. 报 `DEVECO_HOME` 缺失时说明如何设置，然后继续其余安全的工作。
<!-- HMOS-DEV-RULES:END -->
