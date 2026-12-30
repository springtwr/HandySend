# Repository 层详解

> AppService 门面与各 Repository 的职责、依赖关系、编排函数、事件机制。
>
> 主文档 `docs/ARCHITECTURE.md` §4.2 保留概述。
>
> **会话状态边界**：Repository 只承担「协议 I/O + 原生调用 + 适配器事件来源」，不持有会话状态与聚合。
> 全部会话的事实源（SSOT）是 `service/transfer/TransferSessionRegistry`，由 `service/transfer/adapters/*` 把各协议事件翻译为注册表操作（见 `session-engine.md` §1/§6）。

## AppService — 核心业务门面

`entry/src/main/ets/service/AppService.ets`

AppService 是业务层的门面（facade）：初始化编排、Rust 事件分发、服务器生命周期组合（服务器 + 请求轮询）。VM/View 统一从门面导入，门面通过 re-export 暴露 Repository 函数。业务逻辑按领域拆分到 `service/repository/`：

### 各 Repository 职责

| 文件 | 职责 |
|------|------|
| `AppCore.ets` | 共享运行时：appContext、领域变更总线（changeBus）、日志、本地网卡枚举、服务器指纹 |
| `SettingsRepository.ets` | 全部设置（set/get + Preferences 持久化）、LocalSend/MTA 协议总开关、协议部分关闭提示的已展示签名；不持有服务器重启布尔，待生效状态由 `ServerRepository` 的运行快照比较得出 |
| `DeviceRepository.ets` | 设备身份（alias/type/model）、refreshDeviceInfo、getLocalDeviceInfo |
| `ServerRepository.ets` | 服务器生命周期、运行配置快照与待生效原因、Rust save_dir 与接收临时目录、孤儿文件清理；`startLocalServer` 受 LocalSend 总开关守卫（关闭时空操作） |
| `DiscoveryRepository.ets` | 设备发现（事件处理/rescan/staged scan/手动连接） |
| `SendRepository.ets` | 发送链路的**协议 I/O** 与零拷贝发送、文本消息准备，会话经 `LocalSendSendAdapter` 登记统一注册表 |
| `ReceiveRepository.ets` | 接收链路的**协议 I/O 与事件来源**、接收目标管理、自动接收决策纯函数，经 `LocalSendReceiveAdapter` 登记注册表 |
| `ReceiveDirectory.ets` | 接收目录事实源（SSOT）：默认 `Download/<包名>/`（DOWNLOAD 模式）、自定义目录（FOLDER Picker + 读写持久授权）、启动激活与失效回退 |
| `ReceiveTargets.ets` | 接收目标登记：相对路径解析、最终目录/临时文件、路径目标与新建目录登记表，供取消/失败清理与相册保存读取 |
| `MtaRepository.ets` | 应用级 MTA 运行时：发现扫描、接收服务启停、收发互斥、接收命令门面、自动确认判定注入与对外身份刷新；各入口受 MTA 总开关守卫（关闭时空操作） |
| `WebShareRepository.ets` | 分享链接、Web 上传/下载事件与会话登记；启停与 LocalSend 解耦，按网页独立配置启动服务，提供地址列表与端口回退 |
| `ChecksumRepository.ets` | 发送文件校验和计算（sha256，fd-direct 流式哈希） |
| `FolderScan.ets` | 文件夹选择/分享/拖入的目录递归扫描：相对路径生成、跳过规则与跳过统计 |
| `PortalSiteRepository.ets` | 远程传输站点数据：内置站点配置读取与合并、用户站点/预设覆盖与删除记录持久化、首次风险声明状态 |
| `FavoritesService.ets` | 收藏设备持久化与订阅（经 AppCore 领域变更总线的 EventBus 实例）；收藏键按来源区分（LocalSend 指纹 / MTA `mta:<发送者 ID>`），互传收藏记录带来源快照 |
| `ReceiveHistoryService.ets` | 接收历史持久化与查询（独立存储文件 `handysend_receive_history`） |
| `PreferencesRepo.ets` | 设置域偏好读写的数据访问层（基础 get/set + 类型化方法，委托 `PreferencesUtil`）；三个独立存储文件见 `ARCHITECTURE.md` §9 |

职责要点：
- 发送与接收链路的 fd 直读/路径目标模式、预注册接收目标与原子提交见 [native-bridge.md](native-bridge.md)「直读/直写收发」，目录来源见 [app-paths.md](app-paths.md)。
- 文本消息的 preview 补设与结局映射由 `SendTextPreparation` 纯函数单点判定（见本文「文本消息准备」）；协议协商见本文「协议协商」。
- 会话创建/进度/终态由各协议适配器登记到统一注册表，仓库内发送簿记表仅供发送侧使用，UI/后台/聚合不读取；`sendPrepareAccepted` 按 `sendKey` 回填协议会话标识并标记对端已确认（见 [session-engine.md](session-engine.md) §1）。
- 网页访问只记日志，不建任务（保活窗口判定见 [background-transfer.md](background-transfer.md) §1.2）；下载批次由 `WebDownloadAdapter` 建模为一个统一会话，取消按 `batchId` 停止响应。

### 依赖方向

`ReceiveRepository → SendRepository`（activeProgress 归 Send，Receive 经导出的 upsert/remove 操作），应用外壳 import 全部 Repo。
`ServerRepository` 与 `ReceiveRepository` 存在相互引用（Server 启动孤儿清理需读取待消费媒体路径，Receive 会话清理需读取接收文本临时目录），均为运行期函数调用，无模块初始化期访问，无环加载问题。

### 主要编排函数

| 函数 | 说明 |
|------|------|
| `initAppService(context)` | 初始化：加载设置到模块状态、初始化设备身份、加载持久化 TLS 身份（save_dir，正常身份跨启动指纹稳定；校验证书与私钥配对，不配对/损坏时重新生成并持久化）、订阅 Rust 桥接事件、注册网络监听；返回启动清扫与目录解析（可能拉起系统授权 picker）完成的 Promise |
| `startLocalServer()` / `stopLocalServer()` | 组合服务器生命周期 + 请求轮询；启动入口受 LocalSend 总开关守卫（关闭时空操作），首页按开关条件启动 |
| `onBridgeEvent(type, handler)` | 类型化订阅 Rust 桥接事件（NativeBridge 按 type 分发到各 Repository） |

### 状态管理

设置与运行时状态主要由 Repository 模块变量持有（少数纯偏好项直接读 Preferences，见下节）；**会话状态与聚合的事实源（SSOT）为 `service/transfer/TransferSessionRegistry`**，VM 通过注册表查询 + `subscribeSessions`/`notifyChange` 刷新。
跨页面共享 URIs 通过 `setPendingSharedUris/consumePendingSharedUris` inbox 传递；接收文本消息/媒体文件信息以 `peek/consume` 队列供相册保存与文本展示消费；会话生命周期信号经注册表领域变更总线发布。

### 设置访问约定

设置项分三层，每层只在一个地方定义或持有：

| 层 | 来源 | 说明 |
|----|------|------|
| 默认值 | `model/SettingsDefaults.ets` | 除诊断日志页的「记录详细日志」独立持久化开关（默认值由 `DiagnosticLogService.ets` 的持久化读取与 `Logger.ets` 的 `BuildProfile.DEBUG` 回退决定）外，其余新默认值集中定义于此；初始值、回退值、恢复默认、表现层默认值判断应引用该常量 |
| 运行时当前值 | `SettingsRepository` 模块变量，或 Preferences（纯偏好项直接读） | 多数设置启动时经 `loadFromPreferences()` 读入模块变量；纯偏好项不缓存 |
| 持久化 | `PreferencesUtil`（访问层 `PreferencesRepo`） | 设置存储 `handysend_settings`；KEY 定义在 `utils/PreferencesUtil.ets` |

- **初始化时序**：`EntryAbility.onCreate` 在加载任何设置之前调用 `initAllPreferences(context)`，之后才执行 `initDeviceIdentity()` 与 `loadFromPreferences()`；任何设置 getter/setter 都不得早于该初始化。未初始化时读取按默认值处理、写入/删除被丢弃且不抛异常；
  `PreferencesUtil` 对每个存储实例的首次此类访问打一条 warn（`HandySend:PreferencesUtil`），用于定位「设置改了不生效且无报错」。
- **模式选择**：需要「进程内有效但不持久化」的状态（如 `webLastPort`、当前服务器运行配置快照）必须用 `SettingsRepository` 模块变量；纯用户偏好可让 getter 直接读 Preferences，避免多一份缓存。
- **读写路径**：VM/View 经 AppService 门面调用 `SettingsRepository`，不直接访问 `PreferencesUtil` /`PreferencesRepo`。设备身份是既有例外：`DeviceRepository` 初始化与刷新时直接经 `PreferencesRepo` 读取 `customAlias`，与 `SettingsRepository.getCustomAlias` 同键同源。

## 统一会话引擎（service/transfer/）

会话注册表、三类注册表与协议适配器的完整职责见 [session-engine.md](session-engine.md) §6 / §7；下表仅列文件定位：

| 文件 | 职责 |
|---|---|
| `TransferSessionRegistry.ets` | 会话注册表（事实源 SSOT）：全生命周期、可见窗口与回收、看门狗、聚合快照、历史读写与诊断 |
| `SessionHistoryStore.ets` / `SessionDraftStore.ets` | 任务历史存储（独立存储文件、分段 JSON、有界 FIFO）与强杀恢复草稿 |
| `OutboundDraftService.ets` / `SessionRecoveryService.ets` | 发送方向草稿与启动恢复 |
| `TempWorkspaceSweep.ets` | 接收临时区清扫：`.handysend-temp` 协议子目录与旧版残留 |
| `ProtocolDisableGuard.ets` / `LocalSendRestartGuard.ets` | 协议总开关关闭前与 LocalSend 设置待生效时的活跃传输确认 |
| `DeviceSourceRegistry.ets` / `TransferMethodRegistry.ets` / `SettingsGroupRegistry.ets` / `DefaultRegistrations.ets` | 设备来源、传输方式与设置分组注册表及默认注册 |
| `adapters/SessionAdapter.ets` | 适配器契约（能力声明、展示描述符、确认/拒绝/取消/重试、事件翻译、资源释放）与适配器注册表 |
| `adapters/LocalSendSendAdapter.ets` / `adapters/LocalSendReceiveAdapter.ets` | LocalSend 发送/接收事件翻译与动作分发 |
| `adapters/MtaSendAdapter.ets` / `adapters/MtaReceiveAdapter.ets` | MTA 发送/接收事件翻译与动作分发 |
| `adapters/WebDownloadAdapter.ets` / `adapters/WebUploadAdapter.ets` | Web 下载批次与 Web 上传会话的注册表映射 |
| `adapters/StubAdapter.ets` | 最小桩协议，验证扩展点；仅测试期由用例显式调用 `registerStubProtocol()`，不进入生产注册流程 |

生产适配器共六个：`LocalSendSendAdapter` / `LocalSendReceiveAdapter` / `MtaSendAdapter` /
`MtaReceiveAdapter` / `WebDownloadAdapter` / `WebUploadAdapter`（清单以 [session-engine.md](session-engine.md) §6 为准）。
来源空态与多来源合并空态的判定规则见 [session-engine.md](session-engine.md) §7.1。

## 事件回调与进度推送

Rust 桥接层通过 mpsc channel 以强类型 `BridgeEvent` 输出事件（camelCase type），NAPI 层经 `register_event_listener`
注册的 `ThreadsafeFunction` 推送到 ArkTS 主线程。NativeBridge 解析 JSON（`{"type":"...","payload":{...}}`）后按 type 分发给订阅者，
AppService 通过 `onBridgeEvent(type, handler)` 订阅；事件清单与载荷契约以 `NativeTypes.ets` 为准，关键/可丢弃分类见 [native-bridge.md](native-bridge.md)「事件推送」。

进度事件由 Rust 侧 20ms 节流推送，ArkTS 侧在 `handleProgressUpdate()` 中补齐字节与文件路径并更新 `activeProgress`；取消通知使用 `cancelReceived` 事件，本地取消另向发送方下发 `/cancel` 请求，按接收方会话标识别名命中同一取消令牌。会话变更通知与合并刷新判定规则见 [session-engine.md](session-engine.md) §1。

## 接收失败语义

桥接 `bridge/server.rs` 结果跟踪任务 + `ReceiveRepository`：

- 传输中断（网络断开/写入或提交失败）时，核心将该文件置 `Failed`；同一会话内全部文件均进入终态（`Finished`/`Failed`）后，才以 `SessionEnd(Finished)` 结束会话、释放槽位——传输即时终止，与官方 LocalSend 行为一致
- 正常路径 Rust 提交成功后先发 100% 进度再回结果 `Ok(())`，上游随后返回 200；会话全部文件终态时发出 `SessionEnd`，100% 先于 `SessionEnd` 入队；
  保留 3 秒延迟判定作为既有事件通道 1 秒超时（终值/关键事件仍可能丢失，见 [native-bridge.md](native-bridge.md) 事件推送）与调度边界的保障判定：
  若期间会话完成导出则视为成功（不清理），否则按中断结果收敛——已有文件完成时按部分失败（已完成文件保留并补记接收历史），
  否则按失败处理（显示"传输失败"、清理进度与半成品文件）

## 发送 PIN 保护流程

`SendRepository.sendToDevice`：

- 接收方开启 PIN 时，`prepare-upload` 返回 401（PIN required）
- `sendToDevice` 收到 401 后调用 `DialogService.showPinDialog` 弹出 PIN 输入弹窗，用户输入后带 `pin` query 参数重试（最多 5 次，PIN 错误时弹窗显示错误提示）
- 用户取消弹窗则按 401 错误结束发送

## 文本消息准备（preview 补设）

LocalSend 协议以条目中的 `preview` 字段承载文本消息内容：接收端只把整批恰好一个携带 `preview` 的文本条目识别为「文本消息」；混合批次按普通文本文件处理，不展示文本预览。

- `SendRepository.prepareSendFiles(uris, manualTextUris?)` 是全部 LocalSend 发送入口（单目标点击设备、指定 IP 分享、多目标内联发送、网页传输）唯一的条目构造点；「哪些条目属于手动文本」「是否全部为手动文本」以及「是否为单条文本消息发送」均由 `model/SendTextPreparation.ets` 的纯函数单点判定，不依赖系统 API / 原生桥接 / UI 上下文，由对应设备端用例覆盖。
- 仅当整批恰好一条手动文本条目时保留 `preview`；混合批次、多个手动文本或多文件批次一律不补设。用户主动选择的 `.txt` 文件不带 `preview`（`StagedFile.isManualText` 是区分手动文本与普通文本文件的唯一依据）；文本临时文件缺失/不可读时 `preview` 留空，条目仍按普通文件发送。
- 发送结局映射由 `SendRepository.finishSendFailure` 单点实现：仅当本次发送为「单条文本消息」时，接收端的 403（拒绝）、204（仅预览送达）与 `partialFailure` 才按已送达处理（`success: true`）；用户主动选择的 `.txt` 文件被拒绝时按普通文件结局报告（`declined`），下游会话状态映射不重复判定。

## 文本统一存储与接收历史路径

文本内容在所有链路上都是**文件**，会话与历史上只保留路径与元数据：

- **接收（LocalSend）**：`ReceiveTargets.prepareRecvTargets` 解析相对路径并逐段净化，按条目是否文本消息分流目录
  （普通文件落 `ReceiveDirectory.ensureReceiveDirectory` 提供的接收目录，文本消息落 `filesDir/text_recv/`）；
  根目录同名整体改名、目录内 `uniquePath` 消歧，目标注册使用 `fd = -1` 路径目标模式，accept 前不持有 N 个 fd。
  接收完成不读取全文、不删除文本文件；目录安全的完整判定见 [user-file-access.md](user-file-access.md) §2.2。
- **接收（MTA）**：`MtaReceiveService.acceptTextRequest` 在回执**之前**先做存储预留检查、再把文本写入接收文本目录；存储预检或写入失败不得产生成功终态与成功回执（成功语义契约），按 `failAndReset` 收敛（见 [mta.md](mta.md) §5）。
- **发送**：局域网手输文本与互传发送文本写入 `filesDir/text_send/`（路径统一由 `SendRepository.sendTextDir` 提供）；未发起发送的暂存文本在移出/清空暂存时删除，已发起发送的文本（`StagedFile.persisted`）不被暂存清理删除。互传发送对端可见条目名保持 `sharedText.txt` 不变（协议行为不变）。
  发送文本目录不在冷启动清理范围内，只在删除/清空任务历史时按保留集清理，保留集与暂存列表例外见 [transfer-center-ui.md](transfer-center-ui.md) §5。
- **路径贯通与文件夹摘要**：接收侧经 `LocalSendReceiveAdapter.updateReceiveSessionFileTargets` 批量写入逐文件最终路径与实际相对名，发送侧由发送适配器在会话创建时携带；归档逐文件透传路径。
  文件夹与 >100 文件批次的任务历史只写摘要（`contentKind`/`folder`/`completedCount`/`failedCount`/`failedFiles`），`folder.roots` 按根保存统计，混合批次的独立文件仍逐条保留；详见 [user-file-access.md](user-file-access.md) §2.3 与 [session-engine.md](session-engine.md) §5。
- **草稿完成日志与接收历史**：`SessionDraftStore` 的会话头只在创建/快速保存时写一次，单文件完成追加 `.log`，恢复时回放；`ReceiveHistoryEntry` 只写路径与元数据，旧数据的 `textContent` 在读取时剥离并全量回写一次。
  删除/批量删除/清空后立即 `flushNow()` 持久化，避免防抖窗口内进程被杀导致已删除记录冷启动后复活；接收历史页的读取规则见 [session-detail-ui.md](session-detail-ui.md) §2。

## 预准备缓存（prepared items cache）与失效

发送页首次发送前由 `prepareSendFiles` 构造条目并计算校验和，结果缓存于 `SendRepository`，供连续向多台设备发送时复用。

- 点击设备即发送时以 `peekPrePreparedItems` 查看但不消费；无缓存时现场准备并写入缓存，写入前校验暂存区指纹，`await` 期间暂存内容变化则跳过缓存（本次仍按点击时刻的内容发送）。
- **不变式**：预准备缓存与暂存区（staging）内容指纹绑定，暂存内容变更或「发送成功后自动清空暂存」生效即失效；仅确有新增条目时失效以保持连续多设备发送复用，仅替换缩略图不失效。

## 协议协商（优先加密 + 明文确认）

纯逻辑提取为 `SendRepository.resolveSendProtocol(localHttps, remoteHttps)` 与 `needsPlaintextConfirmation(localHttps, remoteHttps)`，均可独立测试；`sendToDevice` 据此获取协议与确认要求：

1. 发送端启用 HTTPS + 接收端启用 HTTPS → 使用 HTTPS，无需确认
2. 发送端启用 HTTPS + 接收端未启用 HTTPS → 使用 HTTP，发送前需用户确认明文降级
3. 发送端禁用 HTTPS + 接收端启用 HTTPS → 升级使用 HTTPS（接收端服务器只监听 HTTPS，明文连接无法建立）
4. 双方都未启用 HTTPS → 使用 HTTP

- 点击设备时前置确认：发送页在建立会话前用同一判定（`SendContent.needsPlaintextConfirm`），命中第 2 条时不建任务，弹出风险确认（标题、要点、取消 / 仍要发送）。附近列表、手动 IP 与收藏设备三个入口一致
- 发送链路保留保障校验：`sendToDevice(..., allowPlaintext)` 在未获确认时仍拒绝，错误文案复用 `protocol_mismatch_error`，防止未来新增入口绕过确认
- 重试沿用上次确认：本次运行内按设备指纹（缺失时按 IP）记录已确认的明文发送，详情页重试不重复弹窗；记录不持久化，应用重启即失效
- 确认弹窗不修改全局加密设置；设置项描述同步为「优先使用 HTTPS 加密传输」，关闭加密仍由用户在设置页自行决定

`senderProtocol`：接收端通过 `cert_fingerprint` 是否存在判断发送端协议（有证书→HTTPS，无证书→HTTP），存入 `PendingRequest.senderProtocol`，用于接收对话框验证按钮状态。

**发送前探活**：`sendToDevice` 先用 `/info` 做一次 5 秒超时探活，旧 IP 不可达时直接按连接失败收敛，避免等满 prepare-upload 的 30 秒请求超时；同时校验响应指纹与发现记录一致，防止 DHCP 复用或设备互换 IP 后把内容发往其他设备。

## 证书固定

`sendFiles` → `prepare_send` / `upload_file` 传递目标指纹（ArkTS 侧 `fingerprint`，Rust 侧字段 `expected_fingerprint`），Rust 层在 HTTPS 连接时验证服务端证书。
