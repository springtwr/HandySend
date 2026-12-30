# 诊断日志清单

HandySend 使用统一日志模块 `Logger.ets` 封装 hilog，按业务域（domain）细分，消息统一为 `[模块] 内容`，支持结构化上下文（LogContext）。各模块的 TAG、标签与 `getLogger()` 注册点的事实源（SSOT）为源码，可用 `rg 'getLogger\(' entry/src/main/ets` 检索。

## 日志消息格式

| 形态 | 格式 | 说明 |
|---|---|---|
| 无上下文 | `[模块] 内容` | 默认形态，模块标签位于消息最前 |
| 带上下文 | `[模块] [字段=值 …] 内容` | 传输/接收/分享链路，标签在前、上下文在后 |
| 原生来源 | `[模块] Rust: 内容` | Rust 日志经桥接后的正文前缀 |

- 模块标签为模块/子系统级稳定短标签，由 `getLogger(domain, tag, label)` 集中前置，调用点不手写 `[模块]`。
- 正文中的数据方括号（如 `[wlan0]`、文件列表）保留，不影响按 `[模块]` 无歧义过滤。
- 日志消息不得包含换行符，保证一事件一行。

## 日志过滤方式

设备端先用 `devecocli log --bundle-name <包名>` 按应用收窄（多设备再加 `--device`），再按模块、TAG 或业务域进一步过滤；不要不带过滤参数运行获取全量日志。

```bash
# 按模块标签过滤
hdc shell hilog | grep '\[发送\]'

# 按模块 TAG 过滤
hdc shell hilog -T HandySend:SendRepository

# 按业务域过滤（domain 十六进制）
hdc shell hilog -D 0x0002    # TRANSFER 域
hdc shell hilog -D 0x0006    # MTA 域（仅 MTA 全链路日志）

# 按 TAG 前缀过滤所有 HandySend 日志
hdc shell hilog | grep "HandySend:"
```

## 业务域（LogDomains）

| 域 | 值 | 用途 |
|---|---|---|
| GENERAL | 0x0000 | 应用启动、服务、桥接、事件、权限、诊断日志页等通用模块 |
| DISCOVERY | 0x0001 | 设备发现与设备身份 |
| TRANSFER | 0x0002 | 发送、接收、网页传输、会话与任务历史、相册与缩略图等传输链路 |
| NETWORK | 0x0003 | 网卡与网络设置 |
| SERVER | 0x0004 | LocalSend 服务器 |
| SETTINGS | 0x0005 | 设置、偏好、收藏、远程站点 |
| MTA | 0x0006 | `service/mta/*`、`MtaRepository` 与 MTA 全链路日志 |

> 各模块所属的域、TAG 与标签以 `getLogger()` 注册为准，不在本文逐条镜像。

## 日志级别规则（五级）

| 级别 | 目的 | 适用 |
|---|---|---|
| debug | 内部诊断细节（Release 默认抑制） | 状态细节/逐帧进度/no-op 跳过/重试细节/通知收发/鉴权结果/自动重启/历史裁剪/网卡转储/路由分支/适配器内部步骤/取消中间步骤/内部标识与协议字段 |
| info | 对外可见的关键流程节点 | 用户操作结果、会话终结、服务启停、请求接受/完成/取消/被拒、设置变更生效 |
| warn | 可恢复告警/无效操作/降级（能力未开启、资源清理失败、重复请求被忽略、注册/反注册失败、环境或权限受限） | 流程继续但需关注的分支 |
| error | 非预期失败/异常（解析/连接/IO/保存失败、启动异常、不变量被破坏） | 没有回退路径的真正故障 |
| fatal | 致命不可恢复（保留） | 几乎不用 |

### 级别判定要点

- 对端拒绝、用户取消、无可用应用、权限被拒、存储不足、对端版本不兼容等**可解释的业务结果不得记为 error**：对外可见的结果用 info，因环境/能力受限而无法继续的分支用 warn。
- 清理、反注册、停止服务失败通常记 warn：主流程已继续，失败仅影响资源回收。
- 防御性守卫命中、能力开关关闭后的空操作、重复请求忽略记 debug，不作为告警。
- info 正文只描述“发生了什么”，不得携带会话/文件/令牌等内部标识、原始协议字段、逐阶段细节与耗时；这些内容放 debug，或用 LogContext 统一承载。
- 同一事件只在一个最合适的位置记录；已在底层记录原因的失败，上层只记录结果，不重复记 error。需要同时给出用户结论与诊断细节时，按下一节的「info + debug 配对」处理，不算重复记录。

### info + debug 配对

同一事件既需要用户可读的结论，又需要排障细节时，允许在同一位置连续记录两条日志：

- **info**：只写发生了什么、结果如何；不含内部标识、协议字段、路径、耗时等细节。
- **debug**：补充定位所需的会话/文件标识、协议字段、计数、路径、耗时等；可重复事件名、对象或结果字段作为阅读上下文，但不得整句复述 info。
- 两种日志应在同一位置成对出现，通常 info 在前、debug 在后，视为同一事件的两层输出；关闭详细日志后，info 仍能独立表达事件。
- 同一事件只保留一条 info；完成、回执、子步骤等不要各记一条 info，协议阶段推进、子服务启停、回执发送等内部步骤只记 debug。
- 不得用第二条 info 补充细节；只对值得长期排查的关键节点配对，普通内部步骤只记 debug，避免 info 泛滥；debug 中的敏感字段仍须按「敏感信息」规则脱敏。

项目中的典型配对：

| 事件 | info | debug |
|------|------|-------|
| 服务器启动 | `服务器已启动` | `启动 v2 port=... protocol=...` |
| 网页下载开始 | `网页下载开始，共 N 个文件` | `网页下载批次=... ip=...` |
| 收到网页上传请求 | `收到网页上传请求` | `网页上传请求 ip=... token=<脱敏>` |
| 收到互传接收请求 | `收到接收请求：来自 X，共 N 个文件` | `接收请求 发送方=... 文件=... 总字节=... 任务=...` |
| 会话终结 | `会话终结：失败` | `会话终结 id=... 协议=... 错误码=... 文件数=...` |

参考实现：`ServerRepository.ets` 的服务器启动、`WebShareRepository.ets` 的网页下载/上传事件、`MtaReceiveService.ets` 的接收请求、`TransferSessionRegistry.ets` 的会话终结。

## 日志语言规则

- 日志正文使用简体中文；技术标识保留英文原文（字段名如 `port=`/`taskId=`、协议名如 HTTP/TLS/WS/GATT、错误码、HTTP 状态码、会话标识等）。
- 会话标识、URI、文件路径等用于关联或定位的标识完整输出，不截取前缀；截断后往往只剩公共前缀，无法区分具体会话或文件（凭据类见「敏感信息」）。
- MTA 相关 Rust 日志的 `MTA` 正文前缀与 ArkTS 归并依赖见「Rust 侧日志」。

### 标点与格式

- 中文正文使用全角标点（`，`、`：`、`；`、`。`），中文句子后的说明、原因、错误统一用 `：`。
- 英文技术片段、`key=value` 字段与纯英文标签保留半角（如 `port=`、`GATT Server`、`HTTP 403`）。
- 日志末尾不加句号；一条日志只表达一个事件，不换行。
- 诊断字段统一为 `键=值`，键与值之间不加空格；字段之间用单个空格分隔。

### 用语规则

- Web 相关统一称“网页”，用户可见的任务统一称“任务”，协议/注册表内部称“会话”，MTA 品牌名保留 `MTA`。
- 传输角色：LocalSend 语境用“发送方/接收方”，协议层对端用“对端”，面向人的提示用“对方”。
- 服务、任务、进程用“启动/停止”，开关、能力、功能用“开启/关闭”。
- 文件与用户数据用“删除”，列表/集合中的条目用“移除”，临时产物用“清理”。
- 操作未达成用“失败”；捕获回调、异步流程或系统 API 抛出的异常用“异常”；结果状态用“成功”，过程结束用“完成”。
- 不以函数名、类名或变量名作正文主语；改用功能描述，例如 `nativeStopServer` 写作“停止原生服务器”，`stateChange` 写作“蓝牙状态变化监听”。

### 敏感信息

- 会话令牌、网页访问码、Wi-Fi 口令等凭据不得明文写入日志：
  - 网页会话令牌经 `utils/LogRedaction.ets` 的 `redactSessionToken` 截断显示
  - 网页服务地址中的 `?t=` 能力令牌经 `WebShareRepository.ets` 的局部函数 `redactWebToken` 隐藏取值
  - Rust 网页服务日志中的浏览器 token 经 `bridge/web/server.rs` 的 `redact_token` 截断显示
  - MTA 群组口令经 `utils/LogRedaction.ets` 的 `maskSecret` 掩码脱敏，且整行仅在 debug 级输出

## 文件日志（双通道）

- 位置：应用沙箱 `filesDir/diagnostics/`
- 文件：
  - `events-current.log` / `events-previous.log`：info/warn/error/fatal，始终写入，绝不写 debug，单文件上限 `EVENTS_MAX_BYTES`
  - `detail-current.log` / `detail-previous.log`：始终写 info+；详细日志开启时额外写 debug，单文件上限 `DETAIL_MAX_BYTES`
- 时间：本地时区 ISO 8601，带偏移（如 `2026-11-01T03:48:47.184+08:00`），不是 UTC `Z`
- 行格式：`<本地 ISO 时间> [<级别>] [<模块标签>] <正文>`
- 写入：内存队列 + 按 `FLUSH_INTERVAL_MS` 周期批量同步写入（写入以 `flushing` 防重入，轮转在写入流程内同步调用；
  写入失败时未写入磁盘的行放回队首并按队列上限截断）；warn/error/fatal 立即 flush；退至后台、窗口销毁、正常退出主动 flush；
  写入、关闭与轮转均同步执行、串行不交错
- 轮转：current 超过上限时删除旧 previous，current 改名为 previous，新建 current 并写新会话头
- 会话标记：`# session-start ...`、`# session-end ...`；previous 保存上一次会话内容，或本会话超出容量前的片段，供 ZIP 导出携带
- 页面：固定只读 detail 当前文件尾部（`TAIL_BYTES` 范围），按偏移增量刷新；时间按本地 24 小时制显示；详细开关只决定后续是否追加 debug
- debug 预算：全局令牌桶由 `DEBUG_BUDGET_PER_SECOND` / `DEBUG_BUDGET_BURST` 限制（见 `DiagnosticLogService.ets`）；超限丢弃并写入 `# debug-suppressed` 汇总，events 不受影响
- 导出：events/detail 的 current/previous 四份文件 + `metadata.json`/`README.txt` 打包为 ZIP；同一流程也供反馈邮件「附带诊断日志」使用，ZIP 保留在 cacheDir 供邮件扩展读取
- 内存回退：`AppCore` 仅保留固定条数上限的内存回退，文件日志不可用时供诊断日志页临时显示

## 传输进度与任务列表转储的节流策略

- 传输进度日志：发送/接收两侧采用一致的判定规则，进行中按「会话」维度每 5 秒最多 1 条（`传输进度` / `接收进度`），逐文件不单独输出日志；文件完成与终态（完成/失败/取消）必发、不受节流限制；无字节进度的会话（如纯文本消息）不输出进度日志；节流状态随会话终结清理。
- 任务列表行序列转储（`TransferCenterViewModel`）：常态仅一行摘要（行数/剔除数/首尾条目标识），体积不随记录数增长；命中异常信号（条目被剔除、存在重复标识、行数相比上次减少）时输出完整序列。

## ArkTS 侧（Logger 模块）

每个模块在文件顶层创建 logger 实例：`const logger = getLogger(LogDomains.XXX, 'HandySend:模块名', '模块标签')`。

- 同一标签可对应多个协作模块（如 `[互传蓝牙]`、`[互传P2P]`）；标签标识业务子系统，不要求全局唯一。
- 标签和模块注册均以 `getLogger()` 调用为准；跨品牌兼容排障的 debug 诊断点与观测内容见 [mta/MTA_PLATFORM_VERIFICATION.md](../mta/MTA_PLATFORM_VERIFICATION.md) §9。

## MTA 子系统正文区分

MTA 各子系统（如 GATT、P2P、WS、下载、暂存区）以「子系统: 内容」形式保留在正文中，如 `[互传接收] GATT: sendResponse(写) 失败: ...`。

MTA 收发服务经 `appendLog` 写入的日志与 `logger.*` 共用同一套级别规则：协议阶段推进、密钥/频点/地址、逐阶段耗时与写回诊断等内部细节用 debug；用户可见的请求、接受、拒绝、完成、取消用 info；清理/恢复/重试失败用 warn；只有无法继续的失败用 error。

## Rust 侧日志

- Rust `log::*` 调用按同一套五级语义校正；正文自述内容，不使用 `[DBG-*]` 之类调试标签。
- 高频且默认无需采集的明细（逐连接、正常断连等）使用 `trace`：默认 `max_level=Debug` 时不进入缓冲，避免日志洪泛；ArkTS 侧解析时仍将 `trace` 归一到 `debug`。
- Rust info 只保留服务启停、接收完成等关键节点；页面访问、下载会话建立、批次/令牌明细与协议阶段参数用 debug。
- 缓冲元素格式为 `level|target|message`（`level ∈ error/warn/info/debug/trace`，`target` 为 Rust 模块路径）；ArkTS 侧按前两个 `|` 解析，`trace` 归一到 `debug`，无分隔符时缺省按 `info` 解析。
- ArkTS 消费方统一以 `Rust: ` 作为正文前缀（如 `[发现] Rust: ...`、`[桥接] Rust: ...`），经带级别轮询接口读取，保留原始级别；轮询时机为设备发现、发送结束与网页服务运行期（每 2 秒）。
- target 位于 `bridge::web` 下的 Rust 日志由 ArkTS 侧归入 `[网页传输]`，其余行仍按 `[桥接]` 输出。
- MTA 相关 Rust 日志正文必须以 `MTA` 开头，供 ArkTS 侧按正文包含 `MTA` 归并到 MTA 发送/应用日志（`drainRustLog` 的 `includes('MTA')` 过滤依赖此约定，翻译时不得去掉）。
- 第三方依赖（`rustls`/`tokio_rustls`/`reqwest`）的 debug/trace 日志按 target 前缀屏蔽（bridge/identity.rs `log_enabled`），保留 info 及以上；`log!` 宏只检查 max_level、不调用 `enabled()`，故过滤须在输出器的 `log()` 入口统一收敛。

## 结构化日志上下文（LogContext）

传输相关日志可附加结构化前缀，格式 `[模块] [sid=xxx dir=send alias=Phone] 内容`：

| 字段 | 输出键 | 说明 | 截断规则 |
|---|---|---|---|
| sessionId | `sid` | 会话 ID | 不截断 |
| fileId | `fid` | 文件 ID | 不截断 |
| direction | `dir` | 传输方向（send/recv/share） | — |
| targetAlias | `alias` | 目标设备别名 | — |
| protocol | `proto` | 协议（http/https） | — |

## Debug 开关

- **Debug 构建**：未保存用户选择时默认 DEBUG；**Release 构建**：未保存用户选择时默认 INFO，debug 级被抑制，仅 info 及以上输出。
- 内存回退、写入队列（`MAX_QUEUE_LINES` / `FLUSH_INTERVAL_MS`）与页面尾读（`TAIL_BYTES`）均有界（队列/刷新/尾读常量见 `DiagnosticLogService.ets`，内存回退上限见 `AppCore.ets`）
- 保留显式开关的原因：限制持续 debug 写入、hilog 与 Rust 日志的 I/O/性能开销，减少原始协议/设备标识等诊断内容长期写入磁盘，并避免普通用户看到诊断噪声
- 诊断日志页标题栏溢出菜单 →「日志设置」弹层，内含唯一的「记录详细日志」Toggle 与说明
- 用户选择持久化，重启后继续生效；可在启动阶段捕获详细日志
- `setDebugEnabled()` 修改内存标志、hilog 全局级别、detail 的 debug 写入和 Rust 日志级别
- 文件日志写入与页面读取解耦：页面关闭后仍持续写 events/detail；detail 始终记录 info+，debug 按开关追加
