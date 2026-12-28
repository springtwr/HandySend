# Repository 层详解

> AppService 门面与各 Repository 的职责、依赖关系、编排函数、事件机制。
>
> 主文档 `docs/ARCHITECTURE.md` §4.2 保留概述。
>
> **会话状态边界**：Repository 只承担「协议 I/O + 原生调用 + 适配器事件来源」，
> 不持有会话状态与聚合。全部会话的唯一事实源是 `service/transfer/TransferSessionRegistry`，
> 由 `service/transfer/adapters/*` 把各协议事件翻译为注册表操作（见「统一会话引擎」一节）。

## AppService — 核心业务门面

`entry/src/main/ets/service/AppService.ets`

AppService 是业务层的门面（facade）：初始化编排、Rust 事件分发、服务器生命周期组合（服务器 + 请求轮询）。VM/View 统一从门面导入，门面通过 re-export 暴露 Repository 函数。业务逻辑按领域拆分到 `service/repository/`：

### 各 Repository 职责

| 文件 | 职责 |
|------|------|
| `AppCore.ets` | 共享运行时：appContext、事件总线（subscribe/unsubscribe/notifyChange）、日志、本地网卡枚举、服务器指纹 |
| `SettingsRepository.ets` | 全部设置（set/get + Preferences 持久化）、LocalSend/MTA 协议总开关（get/set + 持久化）、协议部分关闭提示的已展示签名；不持有服务器重启布尔，待生效状态由 `ServerRepository` 的运行快照比较得出 |
| `DeviceRepository.ets` | 设备身份（alias/type/model）、refreshDeviceInfo、getLocalDeviceInfo |
| `ServerRepository.ets` | 服务器生命周期（start/stop/restart）、serverRunning/serverError/noWifiWarning/allInterfacesDisabled、<br>启动时捕获运行配置快照（昵称/端口/HTTPS/PIN/组播/发现超时等），提供待生效原因查询与最近启动失败原因；<br>Rust save_dir 与接收临时目录、孤儿文件清理（细节见注 1）；`startLocalServer` 入口受 LocalSend 总开关守卫（关闭时空操作） |
| `DiscoveryRepository.ets` | 设备发现（事件处理/rescan/staged scan/手动连接） |
| `SendRepository.ets` | 发送链路的**协议 I/O** 与零拷贝发送、文本消息准备，会话经 `LocalSendSendAdapter` 登记统一注册表（详见注 2） |
| `ReceiveRepository.ets` | 接收链路的**协议 I/O 与事件来源**、接收目标管理、自动接收决策纯函数，经 `LocalSendReceiveAdapter` 登记注册表（详见注 3） |
| `ReceiveDirectory.ets` | 接收目录唯一来源：默认 `Download/<包名>/`（DOWNLOAD 模式）、<br>自定义目录（FOLDER Picker + 读写持久授权）、启动激活与失效回退 |
| `ReceiveTargets.ets` | 接收目标登记：相对路径解析、最终目录/临时文件、路径目标与新建目录登记表，<br>供取消/失败清理与相册保存读取；接收目录由 `ReceiveDirectory.ets` 统一提供 |
| `MtaRepository.ets` | 应用级 MTA 运行时：发现扫描、接收服务启停、收发互斥、接收命令门面、自动确认判定注入与对外身份刷新（细节见注 4）；接收/扫描/发送后恢复各入口受 MTA 总开关守卫（关闭时空操作） |
| `WebShareRepository.ets` | 分享链接、Web 上传/下载事件与会话登记；下载任务经 `WebDownloadAdapter` 建模为统一会话（见注 5）；启停与 LocalSend 解耦；按网页独立配置起服，提供地址列表与端口回退 |
| `ChecksumRepository.ets` | 发送文件校验和计算（sha256，fd-direct 流式哈希） |
| `FolderScan.ets` | 文件夹选择/分享/拖入的目录递归扫描：相对路径生成、跳过规则与跳过统计 |
| `PortalSiteRepository.ets` | 远程传输站点数据：内置站点配置读取与合并、用户站点/预设覆盖与删除记录持久化、首次风险声明状态 |
| `FavoritesService.ets` | 收藏设备持久化与订阅（经 AppCore 事件总线同构的 EventBus 实例）；收藏键按来源区分（LocalSend 指纹 / MTA `mta:<发送者 ID>`），互传收藏记录带来源快照 |
| `ReceiveHistoryService.ets` | 接收历史持久化与查询（独立存储文件 `handysend_receive_history`） |
| `PreferencesRepo.ets` | 设置域偏好读写的唯一数据访问层（基础 get/set + 类型化方法，委托设置存储 `PreferencesUtil` 实例）；各独立存储文件见注 6 |

> **注 1**：`ServerRepository` 的 save_dir `getReceiveSaveDir`（{filesDir}/HandySend/，TLS
> 身份持久化）、接收文本临时目录 `getReceiveCacheDir`（{cacheDir}/receive/）、启动孤儿
> 文件清理与冷启动接收临时目录清扫。
>
> **注 2**：`SendRepository` 为发送链路的**协议 I/O**：sendToDevice/Multi、文件 staging、
> `resolveSendProtocol` / `needsPlaintextConfirmation`（优先加密与明文确认判定，可独立测试）、
> send/recv 共享的 `activeProgress`
> （进度事件补齐字节用）+ 共享 URIs inbox；发送侧 `sendPrepareAccepted` 事件按发送键定位
> 发起中的发送会话，回填接收方会话标识并调用 `markPeerAccepted` 标记对端已确认；
> 会话创建/进度/终态经 `LocalSendSendAdapter`
> 登记到统一注册表（仓库自身的会话表只作发送内部簿记，UI/后台/聚合不读取）；每次发送的
> 逻辑会话标识唯一（时间戳 + 单调计数），并为其派生会话内唯一的文件标识，
> `beginLocalSendSession` 返回的统一标识记入会话状态，进度与终态一律按该统一标识归属
> （不做按逻辑标识的首匹配查找）；成功/失败/异常/取消各路径均保证终态落地。发送零拷贝：
> prepareSendFiles 不落沙箱副本，暂存阶段已打开的源句柄随条目下传，sendToDevice 发送前
> 优先 dup 该句柄（缺失/失效时按路径异步打开）并携带 fd（fd-direct），
> Rust 侧以 pread 从文件头读取，多个会话并发复用同一句柄也不受共享偏移影响；
> 文本消息准备：prepareSendFiles 对命中「手动文本来源」入参的条目读取文本
> 内容填入 preview（见「文本消息准备」）。发送前先用 `/info` 做一次 5 秒超时的探活：
> 旧 IP 不可达时直接按连接失败收口，避免等满 prepare-upload 的 30 秒请求超时；
> 同时校验响应指纹与发现记录一致，DHCP 复用或设备互换 IP 后不会把内容发往其他设备。
>
> **注 3**：`ReceiveRepository` 为接收链路的**协议 I/O 与事件来源**：pending requests、
> 自动确认、接收会话/进度事件、finishReceiveSession、请求轮询、预注册接收目标管理（确认接收
> 时预创建空临时文件并以 `fd = -1` 注册路径目标；Rust 以 `FileUploadTarget::Stream` 写临时区、
> 按需校验并提交；普通文件落接收目录，默认 `Download/<包名>/`，文本消息落 `filesDir/text_recv/`；
> 落盘前先做存储预留检查，不足直接拒绝）；取消/失败时只删除未完成的临时文件，
> 已完成文件保留并补记接收历史；文本消息落沙箱后文件名仅为内部实现细节，UI 不展示）、
> 自动接收决策纯函数 `computeShouldAutoAccept`（off/paired/on
> 三模式，文本消息同样按模式决策，纯文本消息自动接收时复制到剪贴板并在屏幕中央提示，可独立测试）；会话/待确认请求经 `LocalSendReceiveAdapter` 登记到
> 注册表，确认/拒绝入口由中心经适配器回调本仓库。
>
> **注 4**：对外身份刷新详见 `docs/mta/MTA_PROTOCOL.md` 附录 A（本项目实现映射）；接收阶段经
> `MtaReceiveAdapter` 翻译为统一会话操作，确认/拒绝/取消入口由中心经适配器回调本仓库。
>
> **注 5**：`WebDownloadAdapter` 以下载批次维护任务：一个批次一个任务（单文件或 zip），
> 服务端批次事件驱动进度与终态；网页访问只记日志，不建任务；取消按 `batchId` 停止响应。
>
> **注 6**：接收历史、收藏等服务因隔离性直接使用 `PreferencesUtil`，并按用途使用各自独立
> 存储文件（设置 `handysend_settings`、任务历史 `handysend_session_history`、接收历史
> `handysend_receive_history`）。

### 依赖方向

`ReceiveRepository → SendRepository`（activeProgress 归 Send，Receive 经导出的 upsert/remove 操作），Shell 层 import 全部 Repo。
`ServerRepository` 与 `ReceiveRepository` 存在相互引用（Server 启动孤儿清理需读取待消费媒体路径，Receive 会话清理需读取接收文本临时目录），均为运行期函数调用，无模块初始化期访问，无环加载问题。

### 主要编排函数

| 函数 | 说明 |
|------|------|
| `initAppService(context)` | 初始化：加载设置到模块状态、初始化设备身份、加载持久化 TLS 身份（save_dir，正常身份跨启动指纹稳定；加载时校验证书与私钥配对，不配对/损坏记录错误后重新生成并写盘）、订阅 Rust 桥接事件、注册网络监听；返回启动清扫与目录解析（可能拉起系统授权 picker）完成的 Promise |
| `startLocalServer()` / `stopLocalServer()` | 组合服务器生命周期 + 请求轮询；启动入口受 LocalSend 总开关守卫（关闭时空操作），首页按开关条件启动 |
| `onBridgeEvent(type, handler)` | 类型化订阅 Rust 桥接事件（NativeBridge 按 type 分发到各 Repository） |

### 状态管理

设置与运行时状态主要由 Repository 模块变量持有（少数纯偏好项直接读 Preferences，见下节）；**会话状态与聚合的唯一事实源为 `service/transfer/TransferSessionRegistry`**，VM 通过注册表查询 + `subscribeSessions`/`notifyChange` 刷新。
跨页面共享 URIs 通过 `setPendingSharedUris/consumePendingSharedUris` inbox 传递；接收文本消息/媒体文件信息以 `peek/consume` 队列供相册保存与文本展示消费；会话生命周期信号经注册表变更总线发布。

### 设置访问约定

设置项分三层，每层只在一个地方定义或持有：

| 层 | 来源 | 说明 |
|----|------|------|
| 默认值 | `model/SettingsDefaults.ets` | 除诊断日志页的「记录详细日志」独立持久化开关（默认值由 `DiagnosticLogService.ets` 的持久化读取与 `Logger.ets` 的 `BuildProfile.DEBUG` 回退决定）外，其余新默认值集中定义于此；初始值、回退值、恢复默认、视图层默认值判断应引用该常量 |
| 运行时当前值 | `SettingsRepository` 模块变量，或 Preferences（纯偏好项直接读） | 多数设置启动时经 `loadFromPreferences()` 读入模块变量；纯偏好项不缓存 |
| 持久化 | `PreferencesUtil`（访问层 `PreferencesRepo`） | 设置存储 `handysend_settings`；KEY 定义在 `utils/PreferencesUtil.ets` |

- **初始化时序**：`EntryAbility.onCreate` 在加载任何设置之前调用 `initAllPreferences(context)`，之后才执行 `initDeviceIdentity()` 与 `loadFromPreferences()`；任何设置 getter/setter 都不得早于该初始化。未初始化时读取按默认值处理、写入/删除被丢弃且不抛异常；
  `PreferencesUtil` 对每个存储实例的首次此类访问打一条 warn（`HandySend:PreferencesUtil`），用于定位「设置改了不生效且无报错」。
- **模式选择**：需要「进程内有效但不持久化」的状态（如 `webLastPort`、当前服务器运行配置快照）必须用 `SettingsRepository` 模块变量；纯用户偏好可让 getter 直接读 Preferences，避免多一份缓存。
- **读写路径**：VM/View 经 AppService 门面调用 `SettingsRepository`，不直接访问 `PreferencesUtil` /`PreferencesRepo`。设备身份是既有例外：`DeviceRepository` 初始化与刷新时直接经 `PreferencesRepo` 读取 `customAlias`，与 `SettingsRepository.getCustomAlias` 同键同源。

## 统一会话引擎（service/transfer/）

| 文件 | 职责 |
|------|------|
| `TransferSessionRegistry.ets` | 会话注册表（SSOT）：会话与文件的全生命周期管理、可见窗口与回收、看门狗、聚合快照、清除历史与诊断（见注 7） |
| `SessionHistoryStore.ets` | 任务历史存储：抽象接口 + `PreferencesUtil` 实现（独立存储文件；分段 JSON、FIFO 有界、按会话标识幂等归档）（见注 8） |
| `SessionDraftStore.ets` | 会话草稿持久化：按会话读写 JSON、临时文件 + rename 原子落盘、完成时刻继承与临时文件清理 |
| `OutboundDraftService.ets` | 发送方向草稿：会话创建/文件完成/终态维护出站快照，强杀恢复只补任务历史 |
| `SessionRecoveryService.ets` | 启动恢复：读取草稿、按文件系统实际状态补写任务与接收历史、清理本协议临时区 |
| `TempWorkspaceSweep.ets` | 接收临时区清扫：`.handysend-temp` 协议子目录与旧版残留清理，保留活跃会话登记的临时路径 |
| `ProtocolDisableGuard.ets` | 协议总开关关闭前的活跃传输查询、确认文案与确认回调分发（设置页与网页面板共用） |
| `LocalSendRestartGuard.ets` | LocalSend 设置待生效时的重启确认流程（确认回调内重查活跃会话） |
| `DeviceSourceRegistry.ets` | 设备来源注册表（标签/图标/排序/发现数据源/空态与条件化引导/是否收藏）；空态支持可选 `dynamicHint(bluetoothPermissionGranted, bluetoothOff)` 动态副提示（优先于静态 `hint`，状态由页面响应式镜像传入）与 `actionText(bluetoothPermissionGranted)`/`actionIcon`/`action` 主操作（如 MTA 按 `resolveMtaEmptyState` 切换权限缺失正向提示/蓝牙关闭提示并提供「开启权限」操作） |
| `TransferMethodRegistry.ets` | 传输方式注册表（指定 IP、收藏列表等，按「其它方式」分组渲染） |
| `SettingsGroupRegistry.ets` | 设置分组注册表（通用组固定 + 协议组动态） |
| `DefaultRegistrations.ets` | 协议默认注册集中点（来源/方式/设置分组；网页分享来源仅为会话条目提供来源协议标签，`deviceSource=false` 使其不成为发送页来源标签） |
| `adapters/SessionAdapter.ets` | 适配器契约（能力声明、展示描述符、确认/拒绝/取消/重试、事件翻译、资源释放）与适配器注册表；可选成员见注 9 |
| `adapters/LocalSendSendAdapter.ets` | LocalSend 发送：会话创建/进度/终态/取消/重试；接收方 `/cancel` 经 `cancelReceived` 按接收方会话标识别名中止本机发送 |
| `adapters/LocalSendReceiveAdapter.ets` | LocalSend 接收：prepareUpload → 待确认/进行中；sessionEnd/prepareUploadAborted → 终态；待确认超时终结与资源清理 |
| `adapters/MtaSendAdapter.ets` | MTA 发送：承接 `MtaSendService` 生命周期、收发互斥与取消/重试，并把阶段文案/进度/终态翻译为注册表操作 |
| `adapters/MtaReceiveAdapter.ets` | MTA 接收：REQUEST_RECEIVED → 待确认；建链/下载/落盘 → 进行中；COMPLETED/FAILED → 终态；文本消息与文件会话细节见注 10 |
| `adapters/WebDownloadAdapter.ets` | Web 下载批次：一个批次一个任务（单文件/zip），服务端批次事件驱动进度与终态，支持按 batchId 取消；匿名对端描述符兜底 |
| `adapters/StubAdapter.ets` | 最小桩协议：验证「仅注册适配器与描述符即可被中心/详情页渲染并可取消」的扩展点；仅测试期由用例显式调用 `registerStubProtocol()`，不进入生产注册流程 |

> 来源空态支持可选 `links`/`linksHint`，用于在空态中提供地址入口（如引导对方设备下载客户端）；
> 多来源全空总空态通过 `EmptyState` 的 `sections` 分区展示，顺序由 `combinedEmptyStateSectionKeys` 给出（网页传输 → LocalSend → 互传联盟），互传联盟分区复用 `dynamicHint`/`actionText` 与「开启权限」；
> 来源空态解析见 `resolveSourceEmptyStateHint` / `resolveSourceEmptyStateActionText`。

> **注 7**：`TransferSessionRegistry` 提供创建/追加文件/进度/状态/终结/取消/重试/查询、
> 终态可见窗口与有界回收（同标识重建取消挂起定时器）、同设备取代与发送侧无进展看门狗、
> 协议无关聚合快照、清除历史语义与可清除计数、历史读写入口、生命周期诊断。
>
> **注 8**：独立存储文件 `handysend_session_history`；所有终态会话统一归档，包含待确认阶段
> 被拒绝/撤回/超时终结的会话，与文件级接收历史相互独立；Preferences 实现以**内存权威列表**
> 承载读取（首次访问加载一次，写入先改内存再触发落盘），读取命中内存、不重复解析全量 JSON；
> `resetSessionHistoryCache()` 供测试与重置场景失效缓存。
>
> **注 9**：可选成员 `getGalleryMediaFiles(sessionId)` 提供该会话可保存到相册的媒体文件
> （未提供时页面回退既有接收媒体信号）。
>
> **注 10**：文本消息会话经描述符携带文本，正向动作为「接受文本（不复制）」（回接受 ack，
> 不进入下载流程，落盘完成通知回填真实路径后再按成功收尾；剪贴板写入由界面在用户选择「复制」时
> 独立完成）；文件会话经 `getGalleryMediaFiles` 提供相册媒体。

## 事件回调机制

Rust 桥接层通过 mpsc channel 以强类型 `BridgeEvent` 输出事件（camelCase type），NAPI 层经 `register_event_listener` 注册的 `ThreadsafeFunction` 推送到 ArkTS 主线程。NativeBridge 解析 JSON（`{"type":"...","payload":{...}}`）后按 type 分发给订阅者，AppService 通过 `onBridgeEvent(type, handler)` 订阅：

| 事件类型 | 说明 |
|----------|------|
| `deviceFound` | 设备发现/更新（事件推送，无轮询） |
| `register` | 设备注册反馈到 discovery store，同时合入 ArkTS 发现列表并通知界面刷新 |
| `prepareUpload` | 接收文件请求（事件推送，无轮询） |
| `sessionEnd` / `cancelReceived` | 会话结束（sessionEnd）/ 接收方取消本机发送（cancelReceived） |
| `uploadProgress` | 传输进度实时推送（direction: recv/send） |
| `prepareUploadAborted` | 发送方在确认前丢弃 prepare-upload 请求 |
| `webAccess` | 网页访问（IP/UA/文件数）；只记日志，保活任务空闲且固定 5 分钟窗口未过期时补启动任务（不延长窗口），不建任务 |
| `webDownloadStarted` | 下载批次开始（`batchId` + 文件清单），应用建一个任务 |
| `webDownloadProgress` / `webDownloadFileDone` | 批次内单文件进度/完成 |
| `webDownloadEnded` | 下载批次终态（succeeded/failed/cancelled） |
| `webSendSessionEnd` | 上传会话终结（仅上传） |
| `webUploadPrepare` | 浏览器请求上传文件（需 accept/decline，载荷含 token 与声明清单） |
| `webUploadProgress` | 浏览器上传字节进度 |
| `webUploadDone` | 浏览器上传文件落盘完毕（载荷含最终路径） |

## 进度推送机制

- Rust 侧在文件传输进度更新时（20ms 节流后），通过 `state.event_tx` 推送 `uploadProgress` 事件（高频瞬态事件，channel 满时 `try_send` 丢弃）
- ArkTS 侧在 `handleProgressUpdate()` 中处理单个进度事件（仅携带 `progress` 0.0~1.0，由会话文件映射补齐 bytesSent/totalBytes/filePath），更新 `activeProgress` 并通知 VM 刷新
- 接收进度完成时触发会话完成逻辑：文件导出、历史记录、auto-finish、清理
- 发送进度由事件驱动实时更新，会话完成由 `sendToDevice`/`sendToDeviceMulti` 的 Promise 流程处理
- 取消通知使用 `cancelReceived` 事件（本地取消另发 `/cancel` 请求到发送方）；接收方取消本机发送时，按接收方会话标识别名触发本机发送令牌

## 接收失败语义

桥接 `bridge/server.rs` 结果跟踪任务 + `ReceiveRepository`：

- 传输中断（网络断开/写入或提交失败）时，核心将该文件置 `Failed`；同一会话内全部文件均进入终态（`Finished`/`Failed`）后，才以 `SessionEnd(Finished)` 结束会话、释放槽位——传输即时终止，与官方 LocalSend 行为一致
- 正常路径 Rust 提交成功后先发 100% 进度再回结果 `Ok(())`，上游随后返回 200；会话全部文件终态时发出 `SessionEnd`，100% 先于 `SessionEnd` 入队；
  保留 3 秒延迟判定作为既有事件通道 1 秒超时（终值/关键事件仍可能丢失，见 [native-bridge.md](native-bridge.md) 事件推送）与调度边界的兜底：
  若期间会话完成导出则视为成功（不清理），否则按中断结果收口——已有文件完成时按部分失败（已完成文件保留并补记接收历史），
  否则按失败处理（显示"传输失败"、清理进度与半成品文件）

## 发送 PIN 保护流程

`SendRepository.sendToDevice`：

- 接收方开启 PIN 时，`prepare-upload` 返回 401（PIN required）
- `sendToDevice` 收到 401 后调用 `DialogService.showPinDialog` 弹出 PIN 输入弹窗，用户输入后带 `pin` query 参数重试（最多 5 次，PIN 错误时弹窗显示错误提示）
- 用户取消弹窗则按 401 错误结束发送

## 文本消息准备（preview 补设）

LocalSend 协议以条目中的 `preview` 字段承载文本消息内容：接收端只把整批恰好一个携带 `preview` 的文本条目识别为「文本消息」；混合批次按普通文本文件处理，不展示文本预览。

- `SendRepository.prepareSendFiles(uris, manualTextUris?)` 是全部 LocalSend 发送入口（单目标点击设备、指定 IP 分享、多目标内联发送、网页传输）唯一的条目构造点，preview 补设也集中于此。
- 「哪些条目属于手动文本」的筛选由 `entry/src/main/ets/model/SendTextPreparation.ets` 的纯函数 `collectManualTextUris(stagedFiles)` 唯一提供：仅收集 `isManualText === true` 的条目源定位，保持输入相对顺序，不依赖系统 API / 原生桥接 / UI 上下文（由 `entry/src/ohosTest/ets/test/model/SendTextPreparationTest.test.ets` 的纯函数用例覆盖）。
- 同模块的纯函数 `isAllManualText(stagedFiles)` 唯一提供「全部暂存条目是否均为手动文本」判定：集合非空且每个条目均为手动文本时为真，空集合为假（沿用既有约定并由上述纯函数用例锁定），存在任一未标记来源的条目（`undefined` 或显式 `false`）即为假。
  发送参数构建（`SendViewModel.buildMtaSendParams`）调用该函数，不自行构建布尔数组或内联累算。
- 调用方（`SendViewModel` 的预准备缓存路径 `prepareAndCacheItems`、网页传输路径 `shareByLink`）均调用该纯函数取得源定位列表并作为 `manualTextUris` 传入 `prepareSendFiles`；未传入该入参时不补设任何 preview（向后兼容）。
- preview 补设按整批判定：仅当选择批次恰好一条手动文本条目时保留 preview；混合批次、多个手动文本或多文件批次一律不补设（即使部分条目准备失败，也按原批次语义处理），按普通文本文件发送。用户主动选择的 `.txt` 文件不带 preview（`StagedFile.isManualText` 是区分手动文本与普通文本文件的唯一依据）。
- 文本临时文件缺失/不可读时 preview 留空，条目仍按普通文件发送，不影响发送流程完成。
- 发送路径（点击设备即发送）经 `SendViewModel.prepareAndCacheItems` 现场准备并缓存预准备结果（已含最终 preview 判定），无第二处消费入口。
- 发送结局映射的唯一实现是 `SendRepository.finishSendFailure`：仅当本次发送为「单条文本消息」时，接收端的 403（拒绝）、204（仅预览送达）与 `partialFailure` 才按已送达处理（`success: true`）。
  「单条文本消息」的判据由 `entry/src/main/ets/model/SendTextPreparation.ets` 的纯函数 `isSingleTextMessageSend(files)` 唯一提供：整批恰好一个条目、内容类型为文本、且承载非空 preview 三者同时成立才为真，空集合与其余情形为假。
  用户主动选择的 `.txt` 文件虽同为文本类型但不承载 preview，故被拒绝时按普通文件结局报告（会话状态 `declined`），不会误报完成。
  该纯函数不依赖系统 API / 原生桥接 / UI 上下文，由 `entry/src/ohosTest/ets/test/model/SendTextPreparationTest.test.ets` 的纯函数用例覆盖主要分支，发送仓库是其唯一调用方，同时用于 preview 保留判定与发送结局映射；下游会话状态映射（`sendToDeviceWithSession`）不重复该判定。

## 文本统一落盘与接收历史路径

文本内容在所有链路上都是**文件**，会话与历史上只保留路径与元数据：

- **接收（LocalSend）**：`ReceiveTargets.prepareRecvTargets` 先解析 `fileName` 的相对路径并逐段净化，再按条目是否文本消息分流目标目录——普通文件落 `ReceiveDirectory.ensureReceiveDirectory` 提供的接收目录（默认 `Download/<包名>/`，用户可在设置中自定义），文本消息落应用私有接收文本目录（`filesDir/text_recv/`，由 `ReceiveTargets.recvTextDir` 提供）；
  根目录已有同名文件/目录时整体改名（`Photos` → `Photos (1)`），目录内的文件再用 `uniquePath` 消歧（同名自动加序号、不覆盖），嵌套目录按相对路径逐级创建；单次请求上限 2000 个文件。目标注册使用路径目标模式：accept 前只创建空临时文件并注册 `fd = -1`，Rust 上传到达时打开，不预持有 N 个 fd。
  接收完成处理不读取全文、不删除文本文件，文件长期保留在接收文本目录。
- **接收（MTA）**：`MtaReceiveService.acceptTextRequest` 在回执**之前**先做存储预留检查、再把文本写入接收文本目录（同上重名规则），写入失败按既有失败语义（`failAndReset`）处理，不谎报接收成功。
- **发送**：局域网手输文本（`SendViewModel.stageTextFile`）与互传发送文本（`MtaSendService.writeSharedTextFile`）写入应用**私有持久目录** `filesDir/text_send/`，路径统一由 `SendRepository.sendTextDir` 提供；
  未发起发送的暂存文本在移出/清空暂存时仍按既有规则删除，已发起发送的文本（`StagedFile.persisted`）不被暂存清理删除。
  **清除与清理边界**：用户确认「清空任务历史」或批量删除历史条目时，`SessionHistoryStore` 以剩余任务历史、文件接收历史与发送侧 `prePreparedItems`（预准备缓存）、`sendSessions`（发送会话文件）与 `activeProgress`（在途进度）引用的发送文本路径为保留集，仅对其余发送文本副本（`sendTextDir` 内）经 `SendRepository.removeSendTextFiles` 逐个删除（best-effort）；接收文本目录 `filesDir/text_recv/` 由接收历史管理，不随任务历史删除；
  发送页暂存列表（`SendViewModel.stagedFiles`）不单独纳入保留集：已发送手输文本在预准备缓存失效后即便仍在暂存列表中也失去保护，若对应任务历史被删除/清空且无其他保留引用，底层文件会被清理；确有删除时发布变更总线通知，驱动发送暂存列表自检移除底层文件已消失的手动文本条目。
  发送文本目录**不在**冷启动清理范围内（冷启动清理只针对手动文本暂存临时目录 `{cacheDir}/send/` 与旧版本遗留的 `{filesDir}/send/`，见 `SendRepository.cleanupSendDirWithContext`），故每次启动都不会破坏已发送文本的预览；文件仅在无保留集引用且对应任务历史被删除/清空时删除。
  互传发送对端可见的条目名保持 `sharedText.txt` 不变（协议行为不变）。
- **路径贯通**：接收侧在 `acceptWithTargets` 预注册目标后经 `LocalSendReceiveAdapter.updateReceiveSessionFileTargets` 批量写入逐文件最终路径与实际相对名（含 ` (N)`；一次数组替换 + 一次变更通知），使任务详情与磁盘/接收历史一致；发送侧由发送适配器在会话创建时携带。
  归档（`SessionHistoryStore.buildHistoryEntry`）逐文件透传路径，历史态预览据此读取内容。
- **文件夹摘要**：发送侧 `FolderScan` 递归扫描并以单个聚合条目暂存，`prepareSendFiles` 按 `SourceFileMeta.wireName/sourcePath` 生成相对名与本机路径；文档 Picker/文件夹条目走 `fd = -1`，Rust 逐文件打开。接收侧 `summarizeInboundFolder` 识别相对路径会话。
  `buildHistoryEntry` 对文件夹与 >100 文件批次只写摘要（`contentKind`/`folder`/`completedCount`/`failedCount`/`failedFiles`）；`folder.roots` 按根保存名称/路径/文件数/大小/每根完成与失败数；文件夹内逐文件不写入 `files`，混合批次的独立文件仍保留。
  接收历史每个根生成一条文件夹记录（路径为该根目录），混合批次的独立文件另逐条写入；删除文件夹记录时按该根递归删除。
- **草稿完成日志**：`SessionDraftStore` 的会话头只在创建/快速保存时写一次，单文件完成 `appendSessionDraftRecord` 追加 `.log`，恢复时回放；不逐文件全量重写 JSON。
- **文件级接收历史**：`ReceiveHistoryEntry` 只写入路径与元数据；读取旧数据时剥离其遗留的 `textContent` 字段并全量回写一次；`ReceiveHistoryService.deleteEntryFile` 对文本与普通文件一致删除；
  删除/批量删除/清空（`removeEntry` / `removeEntries` / `clearAll`）在 `saveHistory()` 后立即 `flushNow()` 落盘，避免防抖落盘窗口内进程被杀导致已删除记录在冷启动后复活；
  普通追加与相册保存标记更新仍走防抖落盘；接收历史页的查看全文/复制经共用工具 `utils/FileTextUtil.readTextOfLocation` 读取文件
  （沙箱路径直读、选择器 URI 经文件描述符读取，失败返回不可用并由界面明确提示）。

## 预准备结果缓存与失效

发送页在首次发送前调用 `prepareSendFiles` 构造条目并计算校验和，结果缓存于 `SendRepository`（`setPrePreparedItems`），供连续向多台设备发送时复用。

- 点击设备即发送（无单/多目标模式差异）：发送路径以 `peekPrePreparedItems` 查看缓存但不消费，无缓存（或为空）时经 `SendViewModel.prepareAndCacheItems` 现场准备并写入缓存；写入前校验暂存指纹，`await` 期间暂存被增删/清空则跳过缓存（本次仍按点击时刻的内容发送）。
- 「发送成功后自动清空暂存」开启且本次成功时清空暂存列表并使缓存失效；其余情形暂存与缓存保留，支持连续发送。
- 暂存列表的任何内容变更都必须使缓存失效（`invalidatePrePreparedItems`）：移除条目（`removeStagedFile`）、清空列表（`clearStagedFiles`）、分享入口合并新的文件条目（`refresh`）、文件选择器结果（`stageUris`）与手动文本暂存（`stageTextFile`；
  分享文本与粘贴入口同样经此失效）、编辑文本条目（`updateStagedTextFile`；仅内容与大小变化，条目标识不变）。
- 失效时机限定为「确有新增条目」：`stageUris` 跳过已暂存条目后按实际新增数判定，`stageTextFile` 在写入暂存列表之后失效；未发生新增时不失效，以保持连续多设备发送的准备结果复用（避免重复计算校验和）。
- 仅替换条目缩略图（视频首帧，`loadVideoPreview`）不改变发送内容，不失效缓存。

## 协议协商（优先加密 + 明文确认）

纯逻辑提取为 `SendRepository.resolveSendProtocol(localHttps, remoteHttps)` 与 `needsPlaintextConfirmation(localHttps, remoteHttps)`，均可独立测试；`sendToDevice` 据此获取协议与确认要求：

1. 发送端启用 HTTPS + 接收端启用 HTTPS → 使用 HTTPS，无需确认
2. 发送端启用 HTTPS + 接收端未启用 HTTPS → 使用 HTTP，发送前需用户确认明文降级
3. 发送端禁用 HTTPS + 接收端启用 HTTPS → 升级使用 HTTPS（接收端服务器只监听 HTTPS，明文连接无法建立）
4. 双方都未启用 HTTPS → 使用 HTTP

- 点击设备时前置确认：发送页在建立会话前用同一判定（`SendContent.needsPlaintextConfirm`），命中第 2 条时不建任务，弹出风险确认（标题、要点、取消 / 仍要发送）。附近列表、手动 IP 与收藏设备三个入口一致
- 发送链路保留兜底：`sendToDevice(..., allowPlaintext)` 在未获确认时仍拒绝，错误文案复用 `protocol_mismatch_error`，防止未来新增入口绕过确认
- 重试沿用上次确认：本次运行内按设备指纹（缺失时按 IP）记录已确认的明文发送，详情页重试不重复弹窗；记录不持久化，应用重启即失效
- 确认弹窗不修改全局加密设置；设置项描述同步为「优先使用 HTTPS 加密传输」，关闭加密仍由用户在设置页自行决定

`senderProtocol`：接收端通过 `cert_fingerprint` 是否存在判断发送端协议（有证书→HTTPS，无证书→HTTP），存入 `PendingRequest.senderProtocol`，用于接收对话框验证按钮状态。

## 证书固定

`sendFiles` → `prepare_send` / `upload_file` 传递目标指纹（ArkTS 侧 `fingerprint`，Rust 侧字段 `expected_fingerprint`），Rust 层在 HTTPS 连接时验证服务端证书。
