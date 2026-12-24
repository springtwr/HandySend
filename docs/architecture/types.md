# 类型定义

> 应用层与 NAPI 层的类型定义参考。
>
> 主文档 `docs/ARCHITECTURE.md` §6 保留概述。

## 应用层 (model/Types.ets)

| 类型 | 说明 |
|------|------|
| `DiscoveredDevice` | 发现的设备（alias, ip, port, fingerprint, channels, lastSeen 等） |
| `DeviceChannel` | 设备通道（host, port, protocol） |
| `PendingRequest` | 待处理请求（sessionId, senderAlias, senderFingerprint, senderProtocol, senderIp, senderDeviceType, senderDeviceModel, files[]；来源见注 1） |
| `TransferProgress` | 传输进度（sessionId, fileId, bytesSent, totalBytes） |
| `SendFileItem` | 待发送文件（fileId, filePath, fileName, size, isLivePhoto?, originalPath?；见注 5） |
| `FavoriteDevice` | 收藏设备（id, fingerprint, ip, port, alias, customAlias, lastProtocol, protocol, mta*；快照与覆盖规则见注 2） |
| `ReceiveHistoryEntry` | 接收历史条目：**只承载路径与元数据**（fileName / fileType / path / savedToGallery / isMessage / fileSize / senderAlias / timestamp；其余语义见注 3） |
| `MediaFileInfo` | 媒体文件信息（filePath, fileName, fileType, isImage）；动态照片额外携带 liveVideoPath/liveStillTimeMs，供相册以 MOVING_PHOTO 双资源保存 |
| `GallerySaveResult` | 相册保存结果（successCount, failCount, errors） |
| `AutoConfirmMode` | 枚举：off / paired / on |
| `SendSessionStatus` | 发送会话状态枚举 |
| `SendSessionState` | 发送会话状态（sessionId, unifiedSessionId, targetIp, targetAlias, status, files[], hashedFileCount, totalFiles；用途与归属见注 4） |
| `TransferFileDescriptor` | 传输文件元数据（fileId, fileName, size, fileType, isLivePhoto?, originalPath?），构建 MTA 发送请求（`MtaSendRequest.fileDescriptors`）时使用；见注 5 |

> **注 1**：`PendingRequest` 的 `sender*` 设备信息来自 `prepareUpload` 事件，轮询兜底
> 路径为空，由 `MainTabViewModel` 回退到发现反查。
>
> **注 2**：`FavoriteDevice` 的 ip/port 与 deviceModel/deviceType/version 来自收藏时的
> 发现快照，持久化保存并随设备在线被发现同步刷新——别名受自定义保护，其余字段在
> 快照有效时才覆盖。`protocol = 'mta'` 表示互传收藏：`fingerprint` 存收藏键
> `mta:<发送者 ID>`，另存 `mtaSenderIdHex`、`mtaBleAddress`、`mtaBrandId`、`mtaBrandName`；
> 旧记录缺省 `protocol` 时按 LocalSend 处理。互传收藏的在线判定与自动确认配对均以发送者 ID
> 为准（自动确认兼容部分对端只上报短设备 ID 的前缀匹配），BLE 地址仅作最近位置快照（地址会轮换，不作身份）。
>
> **注 3**：`ReceiveHistoryEntry` 的 `textContent` 字段仅用于兼容旧数据，当前写入链路不产生该字段，
> 读取时忽略（正文只存在于 `path` 指向的文件中）。`path` 是该条目可用性的唯一依据
> ——非空即对应磁盘上的真实文件（文本消息与用户经文件选择器选中的 `.txt`/`.md` 等
> 一视同仁，没有「消息无文件」语义），为空（旧数据/无磁盘文件）时展示层按
> 「不可用」降级。
>
> **注 4**：`SendSessionState` 供发送内部簿记与原生错误归属使用；`unifiedSessionId` 为注册表
> 统一会话标识，该会话的进度与终态一律经它归属。
>
> **注 5**：`originalPath` 是发送预处理前的原始定位（图库 URI / 磁盘路径）。动态照片
> 预处理把 `filePath` / `fileUris` 换成缓存生成文件用于实际发送，会话详情与历史记录
> 则取 `originalPath`，避免缓存清理后路径失效；该字段不参与协议发送。

### 接收历史条目展示要素 (viewmodel/ReceiveHistoryItemViewModel.ets)

条目级 ViewModel 在原始条目之外补充运行期展示状态，供 `ReceiveHistoryPage` 的列表行与操作菜单使用：

| 成员 | 类型 | 语义 |
|------|------|------|
| `isTextEntry` | boolean（派生） | 文本类判定（经 `utils/MimeUtils.isTextFile` 唯一来源） |
| `canViewFullText` | boolean（派生） | 文本类且 `path` 非空且未超预览阈值：可查看全文 |
| `isPreviewOverLimit` | boolean（派生） | 文本类且 `path` 非空且超预览阈值：行内仍产截断缩略预览，查看全文时明确提示文件过大 |
| `canCopyText` | boolean（派生） | 文本类且 `path` 非空：可复制文本（显式动作，不受预览阈值限制） |
| `canOpenContainingFolder` | boolean（派生） | `path` 非空：可打开所在目录（与「消息」语义无关） |
| `previewText` | string（`@Trace`） | 列表行缩略预览片段（按需异步读取文件头部并截取至 `RECEIVE_HISTORY_PREVIEW_MAX_CHARS` 字符；读取上限见 `RECEIVE_HISTORY_PREVIEW_READ_MAX_BYTES`）；未读取 / 路径为空 / 文件缺失 / 非文本类时为空串 |

- 文本类判定经 `utils/MimeUtils.isTextFile` 唯一来源；
  全文预览与复制经 `utils/FileTextUtil.readTextOfLocation`（预览场景传入预览阈值作为读取上限），列表行缩略预览经同模块 `readTextOfLocationAsync` 异步读取文件头部（读取上限见 `RECEIVE_HISTORY_PREVIEW_READ_MAX_BYTES`，参与排版的字符上限见 `RECEIVE_HISTORY_PREVIEW_MAX_CHARS`），避免滚动中阻塞 UI 线程；
  路径为空或读取失败按「不可用 / 空内容」降级；超阈值仅全文预览不可用，行内仍展示截断片段，不抛异常、不空白无响应。
- 类型图标区与媒体缩略（图片 URI / 视频缩略图）由公共组件 `components/FileEntryThumb` 承载，条目级 ViewModel 不持有缩略状态。

## NAPI 层 (model/NativeTypes.ets)

与 Rust `#[napi(object)]` 结构体一一对应：`NativeServerConfig`, `NativeServerHandle`, `NativeServerStatus`, `NativeTargetDevice`, `NativeTransferRequest`, `NativeTransferFileInfo`, `NativeFileToSend`, `NativeSendResult`, `NativeSecurityContext`, `NativeCancellationToken` 等。
动态照片格式类型：`NativeLivePhotoInfo`、`NativeLivePhotoInspectResult`、`NativeLivePhotoSplitResult`、`NativeLivePhotoWriteResult`，对应 `bridge/livephoto` 的检测/拆分/写入能力。

discovery 相关类型：`NativeDiscoveryConfig`, `NativeDiscoveredDevice`, `NativeDeviceChannel`。

Web Share 事件类型：`NativeWebAccessEvent`（webAccess 访问日志）、`NativeWebDownloadStartedEvent`（批次开始，携带文件清单）、`NativeWebDownloadProgressEvent` / `NativeWebDownloadFileDoneEvent` / `NativeWebDownloadEndedEvent`（批次文件进度与终态）、`NativeWebSendSessionEndEvent`（webSendSessionEnd，仅上传）、`NativeWebUploadPrepareEvent`（webUploadPrepare 事件）、`NativeWebUploadProgressEvent`（webUploadProgress 事件）、`NativeWebUploadDoneEvent`（webUploadDone 事件）。

桥接层事件类型（camelCase）定义在 `NativeTypes.ets`：`serverStarted` / `serverStopped` / `register` / `prepareUpload` / `prepareUploadAborted` / `cancelReceived` / `uploadProgress`/ `sessionEnd` / `fileUpload` / `deviceFound` / `deviceLost` / `webAccess` / `webDownloadStarted`/ `webDownloadProgress` / `webDownloadFileDone` / `webDownloadEnded` / `webSendSessionEnd`/ `webUploadPrepare` / `webUploadProgress` / `webUploadDone` / `error`。
取消通知使用 `cancelReceived` 事件。

MTA 事件类型（camelCase，载荷契约见 `docs/mta/MTA_PROTOCOL.md` 附录 A）：`mtaServerStarted` / `mtaWsConnected` / `mtaVersionNegotiated` / `mtaSendRequestSent`/ `mtaRejectSent` / `mtaDownloadStarted` / `mtaSendProgress` / `mtaSendCompleted` / `mtaSendPartial` / `mtaSendRejected` / `mtaSendFailed` / `mtaReceiveProgress`。
