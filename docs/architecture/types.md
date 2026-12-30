# 类型定义与跨层语义

> 隶属 `docs/ARCHITECTURE.md` §6；本文定位：reference，只记跨层语义与不变式。字段、事件名与类型清单以 `model/Types.ets`、`model/NativeTypes.ets` 及 Rust `#[napi]` 导出为准；事件载荷契约由 `napi_guard.rs` 与 `bridge/event.rs` 双端守卫。

## 应用层语义与不变式（model/Types.ets）

- **文件定位是可用性唯一依据**：`ReceiveHistoryEntry.path` 非空即对应磁盘上的真实文件（文本消息与选择器选中的 `.txt`/`.md` 等一视同仁，没有「消息无文件」语义），为空（旧数据/无磁盘文件）时展示层按「不可用」降级。`textContent` 仅用于兼容旧数据，当前写入链路不产生、读取时忽略，正文只存在于 `path` 指向的文件中。
- **原始定位不参与协议发送**：`SendFileItem.originalPath` / `TransferFileDescriptor.originalPath` 是动态照片预处理前的原始定位（图库 URI / 磁盘路径）；预处理把实际发送定位换成缓存生成文件，任务详情与历史记录则取 `originalPath`，避免缓存清理后路径失效。
- **发送内部簿记与统一会话分离**：`SendSessionState` 供发送内部簿记与原生错误归属使用；其 `unifiedSessionId` 为统一会话标识，进度与终态一律经该标识归属。
- **收藏快照与身份**：`FavoriteDevice` 的 ip/port 与设备型号/类型/版本来自收藏时的发现快照，持久化保存并随设备在线被发现同步刷新；自定义别名受保护，其余字段仅在快照有效时覆盖。
  `protocol = 'mta'` 表示互传收藏：收藏键存 `mta:<发送者 ID>`，BLE 地址仅作最近位置快照（地址会轮换，不作身份）；缺省 `protocol` 的旧记录按 LocalSend 处理。
  在线判定与自动确认配对均以发送者 ID 为准（自动确认兼容部分对端只上报短设备 ID 的前缀匹配）。
- **待处理请求的设备信息来源**：`PendingRequest` 的 `sender*` 设备信息来自 `prepareUpload` 事件，轮询回退路径为空，由 `MainTabViewModel` 回退到发现反查。
- **媒体与相册保存**：`MediaFileInfo` 为动态照片额外携带 `liveVideoPath` / `liveStillTimeMs`，供相册以 `MOVING_PHOTO` 双资源保存。
- 接收历史条目级 ViewModel 的派生判定、文本预览阈值与文件定位规则见 [session-engine.md](session-engine.md) §9 与 [session-detail-ui.md](session-detail-ui.md) §2。

## NAPI 层契约（model/NativeTypes.ets）

与 Rust `#[napi(object)]` 结构体对应，覆盖服务器配置与句柄、设备发现、传输请求与结果、安全上下文、取消令牌、动态照片检测/拆分/写入及 Web Share/MTA 事件载荷。
事件统一为 camelCase type + JSON payload，经 `NativeBridge.onBridgeEvent(type, handler)` 按类型分发；发送取消使用 `cancelReceived` 事件。
载荷字段由 `bridge/event.rs::test_all_event_variants_payload_contract` 与 `handysend_core/tests/src/integration/napi_guard.rs` 双端守卫，任一端改动即报错。
动态照片与 Web Share、MTA 的事件语义见 [native-bridge.md](native-bridge.md)「事件推送」与「Web Share 架构」。
