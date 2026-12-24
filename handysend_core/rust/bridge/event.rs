//! 桥接层强类型事件与错误定义。
//!
//! `BridgeEvent` 是桥接层对外事件的唯一出口类型，通过
//! `state.event_tx`（mpsc channel）推送，Serde 可序列化为 ArkTS 可消费的 JSON。
//!
//! 事件分类：
//! - **关键事件**：`send().await` 发送并带 1 秒超时防护（PrepareUpload、SessionEnd、
//!   DeviceFound、DeviceLost、ServerStarted/Stopped、WebAccess、WebDownloadStarted、
//!   WebDownloadFileDone、WebDownloadEnded、WebUploadPrepare、WebUploadDone、
//!   WebSendSessionEnd、Error 等）
//! - **可丢弃事件**：非终值进度用 `try_send` 发送，channel 满则丢弃（UploadProgress、
//!   WebDownloadProgress、WebUploadProgress、ChecksumProgress、MtaSendProgress、
//!   MtaReceiveProgress——进度是瞬态值，用户只关心最新值）；其中可判定终值
//!   （100%，见 `BridgeEvent::is_terminal_progress`）的进度按关键事件送达

use serde::Serialize;

use crate::bridge::adapter::types::{DeviceDto, FileDto, SenderInfoDto};

/// 桥接层统一事件枚举。
///
/// Serde 使用内部 tag 序列化：`{"type":"...","payload":{...}}`，
/// ArkTS 侧按 `type` 分发即可，无需解析任意 JSON。
///
/// 注意：`rename_all = "camelCase"` 仅重命名 variant 名（tag），
/// `rename_all_fields = "camelCase"` 才将 struct variant 的字段重命名为
/// camelCase（与 ArkTS `NativeTypes.ets::parseNativeEvent` 的取值一致，
/// 由 `test_all_event_variants_payload_contract` 钉死契约）。
#[derive(Debug, Clone, Serialize)]
#[serde(
    tag = "type",
    content = "payload",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum BridgeEvent {
    // ── 服务器（关键事件，send().await）──
    /// 服务器成功启动（携带实际绑定的端口）。
    ServerStarted { port: u16 },
    /// 服务器已停止。
    ServerStopped,

    /// 远端设备通过 HTTP 注册（发现流程的 HTTP 应答）。
    Register { ip: String, info: SenderInfoDto },

    /// 发送方发起 PrepareUpload，等待用户决策。
    PrepareUpload {
        session_id: String,
        sender_ip: String,
        sender_alias: String,
        sender_fingerprint: String,
        sender_device_type: String,
        sender_device_model: String,
        cert_fingerprint: String,
        files: Vec<FileDto>,
    },

    /// 发送方在决策前取消了 PrepareUpload 请求。
    PrepareUploadAborted { session_id: String },

    /// 远端设备请求取消一个本机正在发送的会话。
    CancelReceived { ip: String, session_id: String },

    // ── 传输（UploadProgress 可丢弃 try_send，其余关键）──
    /// 发送端 prepare-upload 已获对端确认（返回接收方会话标识与文件令牌），即将开始上传。
    /// `send_key` 为 ArkTS 侧会话专属发送键（归属本会话），`session_id` 为接收方协议会话标识。
    SendPrepareAccepted {
        send_key: String,
        session_id: String,
    },

    /// 上传进度（高频瞬态事件，channel 满时丢弃）。
    /// `direction` 为 "recv"（接收）或 "send"（发送）。
    UploadProgress {
        session_id: String,
        file_id: String,
        direction: String,
        progress: f64,
        speed: f64,
    },

    /// 会话结束（携带结束原因）。
    SessionEnd {
        session_id: String,
        reason: SessionEndReason,
    },

    /// 文件开始上传（FileUpload 事件，包含文件元数据）。
    FileUpload {
        session_id: String,
        file_id: String,
        file_name: String,
        size: u64,
    },

    /// 校验和计算进度（高频瞬态事件，channel 满时丢弃）。
    /// `cancel_id` 为本次哈希的取消令牌 id；`hashed_bytes` 为该文件累计已哈希字节
    /// （分母由 ArkTS 侧按文件大小提供，事件不携带总字节）。
    ChecksumProgress {
        cancel_id: String,
        hashed_bytes: u64,
    },

    // ── 发现（关键事件）──
    /// 发现新设备（携带完整设备信息，消费者拿到事件即可使用）。
    DeviceFound { device: DeviceDto },
    /// 设备下线或超时。
    ///
    /// 注意：当前发现层未实现超时/下线检测，此变体暂无生产构造路径
    /// （仅为事件模型完整性与序列化测试保留）。
    DeviceLost { fingerprint: String },

    // ── Web（关键事件）──
    /// 网页访问（仅新建 token 时发；只用于日志/后台保活，不建任务）。
    WebAccess {
        ip: String,
        user_agent: Option<String>,
        file_count: usize,
    },
    /// 整包下载流开始（分片 Range 不建任务）。
    WebDownloadStarted {
        batch_id: String,
        ip: String,
        user_agent: Option<String>,
        files: Vec<FileDto>,
    },
    /// 单文件下载进度（zip 内逐条目）。
    WebDownloadProgress {
        batch_id: String,
        file_id: String,
        sent_bytes: u64,
        total_bytes: u64,
    },
    /// 单文件下载完成。
    WebDownloadFileDone {
        batch_id: String,
        file_id: String,
        total_bytes: u64,
    },
    /// 整包下载流结束（分片 Range 不发任务事件）。
    WebDownloadEnded {
        batch_id: String,
        outcome: String,
        error: Option<String>,
    },
    /// 上传会话结束。
    WebSendSessionEnd { session_id: String },

    /// 浏览器上传请求（待用户决策；含文件清单）。
    WebUploadPrepare {
        token: String,
        ip: String,
        user_agent: Option<String>,
        files: Vec<FileDto>,
    },
    /// 浏览器上传进度（高频瞬态事件，channel 满时丢弃）。
    WebUploadProgress {
        token: String,
        file_id: String,
        received_bytes: u64,
        total_bytes: u64,
    },
    /// 浏览器上传文件落盘完毕（携带最终路径）。
    WebUploadDone {
        token: String,
        file_id: String,
        path: String,
    },

    // ── MTA 发送端服务器（关键事件，MtaSendProgress 可丢弃）──
    /// MTA 服务器已启动（携带实际绑定端口）。
    MtaServerStarted { port: u16 },
    /// 对端已建立 MTA WebSocket 连接。
    MtaWsConnected,
    /// MTA 版本协商完成。
    MtaVersionNegotiated { version: i64 },
    /// 已发送 sendRequest 并收到对端确认。
    MtaSendRequestSent { task_id: String },
    /// 本地取消时已向对端回送取消状态（视为「已通知对端」）。
    MtaRejectSent { task_id: String },
    /// 对端开始下载 ZIP。
    MtaDownloadStarted { task_id: String },
    /// ZIP 发送进度（高频瞬态事件，channel 满时丢弃）。
    /// `sent_bytes` 为已读源字节（有效数据口径，用于进度）；`network_bytes` 为出网字节累计
    /// （网络口径，用于速率）。
    MtaSendProgress {
        sent_bytes: u64,
        total_bytes: u64,
        percent: f64,
        network_bytes: u64,
    },
    /// ZIP 接收进度（高频瞬态事件，channel 满时丢弃）。
    /// `received_bytes` 为已解压字节（有效数据口径，用于进度），`total_bytes` 为接收请求
    /// 声明的原始总大小；`network_bytes` 为网络读入字节累计（网络口径，用于速率）；
    /// `network_done` 为网络数据是否已全部读入（true 表示仍在解压/落盘）。
    MtaReceiveProgress {
        received_bytes: u64,
        total_bytes: u64,
        percent: f64,
        network_bytes: u64,
        network_done: bool,
    },
    /// MTA 接收单条目已提交到最终路径（关键事件）。
    /// 供 ArkTS 增量更新强杀恢复草稿；失败终态另经下载返回值携带已提交条目。
    MtaEntryCommitted {
        task_id: String,
        name: String,
        size: u64,
        modified_unix_ms: i64,
        saved_path: String,
    },
    /// 本次 MTA 发送完成（对端回送成功状态）。
    MtaSendCompleted { task_id: String },
    /// 本次 MTA 发送仅部分完成（对端回送成功类型 + 部分接收原因，即只收了部分文件）。
    MtaSendPartial { reason: String },
    /// 本次 MTA 发送被对端拒绝。
    MtaSendRejected { reason: String },
    /// 本次 MTA 发送失败（超时/连接中断等）。
    MtaSendFailed { reason: String },

    // ── 错误（关键事件）──
    /// 异步运行错误（上传失败、下载失败、会话意外终止、网络中断等）。
    Error { context: String, message: String },
}

impl BridgeEvent {
    /// 该事件是否属于"可丢弃"分类（channel 满时可用 `try_send` 丢弃）。
    ///
    /// 仅高频瞬态进度事件可丢弃；其余均为关键事件，必须 `send().await` 保证送达。
    /// 进度事件中的**终值**（100%）另行经 [`Self::is_terminal_progress`] 判定，按关键事件送达。
    pub fn is_droppable(&self) -> bool {
        matches!(
            self,
            BridgeEvent::UploadProgress { .. }
                | BridgeEvent::WebDownloadProgress { .. }
                | BridgeEvent::WebUploadProgress { .. }
                | BridgeEvent::ChecksumProgress { .. }
                | BridgeEvent::MtaSendProgress { .. }
                | BridgeEvent::MtaReceiveProgress { .. }
        )
    }

    /// 该进度事件是否为终值（100%）：终值是每文件完成判定的依据，不得因 channel 满被丢弃。
    pub fn is_terminal_progress(&self) -> bool {
        match self {
            BridgeEvent::UploadProgress { progress, .. } => *progress >= 1.0,
            BridgeEvent::WebDownloadProgress {
                sent_bytes,
                total_bytes,
                ..
            } => *total_bytes > 0 && *sent_bytes >= *total_bytes,
            BridgeEvent::MtaSendProgress {
                sent_bytes,
                total_bytes,
                ..
            } => *total_bytes > 0 && *sent_bytes >= *total_bytes,
            BridgeEvent::MtaReceiveProgress {
                received_bytes,
                total_bytes,
                ..
            } => *total_bytes > 0 && *received_bytes >= *total_bytes,
            _ => false,
        }
    }
}

/// 按事件分类发送桥接事件。
///
/// - 可丢弃事件（进度类）：非终值时 `try_send`，channel 满则丢弃、不阻塞；
///   终值（100%，见 [`BridgeEvent::is_terminal_progress`]）按关键事件发送
/// - 关键事件：`send().await` 发送，1 秒超时防护——无消费者或通道满时丢弃并告警，
///   不永久阻塞事件循环
pub async fn send_event(
    event_tx: &Option<tokio::sync::mpsc::Sender<BridgeEvent>>,
    event: BridgeEvent,
) {
    let Some(tx) = event_tx else {
        return;
    };
    if event.is_droppable() && !event.is_terminal_progress() {
        let _ = tx.try_send(event);
    } else {
        // 关键事件加超时防护：无消费者时避免永久阻塞事件循环
        let result = tokio::time::timeout(std::time::Duration::from_secs(1), tx.send(event)).await;
        if result.is_err() {
            log::warn!("关键事件发送超时，可能无消费者或通道满");
        }
    }
}

/// 会话结束原因。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionEndReason {
    /// 所有文件上传完成。
    Finished,
    /// 发送方或接收方取消。
    Cancelled,
    /// 接收方拒绝。
    Declined,
    /// 传输失败。
    Failed,
    /// 等待决策超时。
    Timeout,
}

/// 桥接层统一错误类型（同步操作错误通过 `Result<_, BridgeError>` 返回）。
#[derive(Debug, thiserror::Error)]
pub enum BridgeError {
    /// 桥接层未初始化（未调用 init / init_with_persisted_identity）。
    #[error("未初始化")]
    NotInitialized,

    /// 服务器已运行，重复启动。
    #[error("服务器已运行")]
    AlreadyRunning,

    /// 服务器未运行。
    #[error("服务器未运行")]
    ServerNotRunning,

    /// 会话不存在或已过期（两阶段竞态：用户未响应时对方已取消）。
    #[error("会话不存在或已过期: {0}")]
    SessionExpired(String),

    /// 参数无效。
    #[error("无效参数: {0}")]
    InvalidArgument(String),

    /// 上游 localsend 库错误。
    #[error("上游错误: {0}")]
    Upstream(#[from] anyhow::Error),

    /// IO 错误。
    #[error("IO 错误: {0}")]
    Io(#[from] std::io::Error),
}

impl BridgeError {
    /// 机器可判定的错误编码（跨语言分支用，展示文本保持不变）。
    pub fn code(&self) -> &'static str {
        match self {
            BridgeError::NotInitialized => "NotInitialized",
            BridgeError::AlreadyRunning => "AlreadyRunning",
            BridgeError::ServerNotRunning => "ServerNotRunning",
            BridgeError::SessionExpired(_) => "SessionExpired",
            BridgeError::InvalidArgument(_) => "InvalidArgument",
            BridgeError::Upstream(_) => "Upstream",
            BridgeError::Io(_) => "Io",
        }
    }
}

// ── 跨层事件 JSON 契约表（单一事实源）───────────────────────────────
//
// 每个事件的 (tag, payload 字段集合)，字段名为 camelCase，与
// serde(rename_all_fields = "camelCase") 的序列化结果一致；
// None 表示 unit variant 无 payload（internally-tagged 只产生 {"type"}）。
//
// 消费方（两处校验共用本表，任一端改动 tag/字段名而未同步对端即失败）：
// - 本文件 test_all_event_variants_payload_contract：钉死序列化输出
// - tests crate napi_guard：钉死 NativeTypes.ets::parseNativeEvent
//   各 case 分支解析的 payload 字段

/// 单个事件契约条目：(tag, payload 字段集合；None 表示 unit variant)。
pub type EventContractEntry = (&'static str, Option<&'static [&'static str]>);

/// BridgeEvent 全部变体的序列化契约（tag 与 payload 字段集合）。
pub const EVENT_PAYLOAD_CONTRACT: &[EventContractEntry] = &[
    ("serverStarted", Some(&["port"])),
    ("serverStopped", None),
    ("register", Some(&["ip", "info"])),
    (
        "prepareUpload",
        Some(&[
            "sessionId",
            "senderIp",
            "senderAlias",
            "senderFingerprint",
            "senderDeviceType",
            "senderDeviceModel",
            "certFingerprint",
            "files",
        ]),
    ),
    ("prepareUploadAborted", Some(&["sessionId"])),
    ("cancelReceived", Some(&["ip", "sessionId"])),
    ("sendPrepareAccepted", Some(&["sendKey", "sessionId"])),
    (
        "uploadProgress",
        Some(&["sessionId", "fileId", "direction", "progress", "speed"]),
    ),
    ("sessionEnd", Some(&["sessionId", "reason"])),
    (
        "fileUpload",
        Some(&["sessionId", "fileId", "fileName", "size"]),
    ),
    ("checksumProgress", Some(&["cancelId", "hashedBytes"])),
    ("deviceFound", Some(&["device"])),
    ("deviceLost", Some(&["fingerprint"])),
    ("webAccess", Some(&["ip", "userAgent", "fileCount"])),
    (
        "webDownloadStarted",
        Some(&["batchId", "ip", "userAgent", "files"]),
    ),
    (
        "webDownloadProgress",
        Some(&["batchId", "fileId", "sentBytes", "totalBytes"]),
    ),
    (
        "webDownloadFileDone",
        Some(&["batchId", "fileId", "totalBytes"]),
    ),
    ("webDownloadEnded", Some(&["batchId", "outcome", "error"])),
    ("webSendSessionEnd", Some(&["sessionId"])),
    (
        "webUploadPrepare",
        Some(&["token", "ip", "userAgent", "files"]),
    ),
    (
        "webUploadProgress",
        Some(&["token", "fileId", "receivedBytes", "totalBytes"]),
    ),
    ("webUploadDone", Some(&["token", "fileId", "path"])),
    ("mtaServerStarted", Some(&["port"])),
    ("mtaWsConnected", None),
    ("mtaVersionNegotiated", Some(&["version"])),
    ("mtaSendRequestSent", Some(&["taskId"])),
    ("mtaRejectSent", Some(&["taskId"])),
    ("mtaDownloadStarted", Some(&["taskId"])),
    (
        "mtaSendProgress",
        Some(&["sentBytes", "totalBytes", "percent", "networkBytes"]),
    ),
    (
        "mtaReceiveProgress",
        Some(&[
            "receivedBytes",
            "totalBytes",
            "percent",
            "networkBytes",
            "networkDone",
        ]),
    ),
    ("mtaSendCompleted", Some(&["taskId"])),
    ("mtaSendPartial", Some(&["reason"])),
    ("mtaSendRejected", Some(&["reason"])),
    ("mtaSendFailed", Some(&["reason"])),
    (
        "mtaEntryCommitted",
        Some(&["taskId", "name", "size", "modifiedUnixMs", "savedPath"]),
    ),
    ("error", Some(&["context", "message"])),
];

// ── 单元测试 ────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    #[test]
    fn test_upload_progress_is_droppable() {
        let e = BridgeEvent::UploadProgress {
            session_id: "s".into(),
            file_id: "f".into(),
            direction: "recv".into(),
            progress: 0.5,
            speed: 100.0,
        };
        assert!(e.is_droppable());
        // 自研 web 上传进度同样可丢弃；终值用 Done 事件保证送达。
        assert!(BridgeEvent::WebUploadProgress {
            token: "t".into(),
            file_id: "f".into(),
            received_bytes: 5,
            total_bytes: 10,
        }
        .is_droppable());
        assert!(!BridgeEvent::WebUploadDone {
            token: "t".into(),
            file_id: "f".into(),
            path: "/tmp/a".into(),
        }
        .is_droppable());
    }

    #[test]
    fn test_critical_events_are_not_droppable() {
        // 遍历所有非进度事件，验证它们均为关键事件
        let critical = vec![
            BridgeEvent::ServerStarted { port: 53317 },
            BridgeEvent::ServerStopped,
            BridgeEvent::Register {
                ip: "192.168.1.5".into(),
                info: SenderInfoDto::default(),
            },
            BridgeEvent::PrepareUpload {
                session_id: "s".into(),
                sender_ip: "192.168.1.5".into(),
                sender_alias: "Phone".into(),
                sender_fingerprint: "fp".into(),
                sender_device_type: "mobile".into(),
                sender_device_model: "HarmonyOS".into(),
                cert_fingerprint: "cert".into(),
                files: vec![],
            },
            BridgeEvent::PrepareUploadAborted {
                session_id: "s".into(),
            },
            BridgeEvent::CancelReceived {
                ip: "192.168.1.5".into(),
                session_id: "s".into(),
            },
            BridgeEvent::SendPrepareAccepted {
                send_key: "sk".into(),
                session_id: "s".into(),
            },
            BridgeEvent::SessionEnd {
                session_id: "s".into(),
                reason: SessionEndReason::Finished,
            },
            BridgeEvent::FileUpload {
                session_id: "s".into(),
                file_id: "f".into(),
                file_name: "a.txt".into(),
                size: 10,
            },
            BridgeEvent::DeviceFound {
                device: DeviceDto::default(),
            },
            BridgeEvent::DeviceLost {
                fingerprint: "fp".into(),
            },
            BridgeEvent::WebAccess {
                ip: "192.168.1.5".into(),
                user_agent: None,
                file_count: 1,
            },
            BridgeEvent::WebDownloadStarted {
                batch_id: "b".into(),
                ip: "192.168.1.5".into(),
                user_agent: None,
                files: Vec::new(),
            },
            BridgeEvent::WebDownloadFileDone {
                batch_id: "b".into(),
                file_id: "f".into(),
                total_bytes: 10,
            },
            BridgeEvent::WebDownloadEnded {
                batch_id: "b".into(),
                outcome: "succeeded".into(),
                error: None,
            },
            BridgeEvent::WebSendSessionEnd {
                session_id: "s".into(),
            },
            BridgeEvent::MtaServerStarted { port: 53317 },
            BridgeEvent::MtaWsConnected,
            BridgeEvent::MtaVersionNegotiated { version: 1 },
            BridgeEvent::MtaSendRequestSent {
                task_id: "t".into(),
            },
            BridgeEvent::MtaRejectSent {
                task_id: "t".into(),
            },
            BridgeEvent::MtaDownloadStarted {
                task_id: "t".into(),
            },
            BridgeEvent::MtaSendCompleted {
                task_id: "t".into(),
            },
            BridgeEvent::MtaSendPartial {
                reason: "partial".into(),
            },
            BridgeEvent::MtaSendRejected {
                reason: "user refuse".into(),
            },
            BridgeEvent::MtaSendFailed {
                reason: "timeout".into(),
            },
            BridgeEvent::Error {
                context: "ctx".into(),
                message: "msg".into(),
            },
        ];
        for e in critical {
            assert!(!e.is_droppable(), "{e:?} 应为关键事件");
        }
    }

    #[test]
    fn test_event_classification_lists_consistent() {
        // 序列化验证 tag 名与分类清单一致
        let samples: Vec<(BridgeEvent, &str)> = vec![
            (BridgeEvent::ServerStarted { port: 53317 }, "serverStarted"),
            (
                BridgeEvent::UploadProgress {
                    session_id: "s".into(),
                    file_id: "f".into(),
                    direction: "recv".into(),
                    progress: 0.5,
                    speed: 100.0,
                },
                "uploadProgress",
            ),
            (
                BridgeEvent::DeviceFound {
                    device: DeviceDto::default(),
                },
                "deviceFound",
            ),
            (
                BridgeEvent::SessionEnd {
                    session_id: "s".into(),
                    reason: SessionEndReason::Cancelled,
                },
                "sessionEnd",
            ),
        ];
        for (event, expected_type) in samples {
            let json = serde_json::to_value(&event).unwrap();
            assert_eq!(json["type"], expected_type);
            assert!(json["payload"].is_object(), "应包含 payload 字段");
        }
    }

    #[test]
    fn test_send_event_critical_does_not_block_without_consumer() {
        // 通道满且无消费者时，关键事件发送须在超时内返回，不得永久阻塞
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (tx, _rx) = tokio::sync::mpsc::channel::<BridgeEvent>(1);
            // 占满唯一的槽位（可丢弃事件用 try_send）
            let _ = tx.try_send(BridgeEvent::UploadProgress {
                session_id: "s".into(),
                file_id: "f".into(),
                direction: "recv".into(),
                progress: 0.5,
                speed: 0.0,
            });
            let event_tx = Some(tx);
            let start = std::time::Instant::now();
            send_event(&event_tx, BridgeEvent::ServerStopped).await;
            assert!(
                start.elapsed() < std::time::Duration::from_secs(5),
                "关键事件发送不应阻塞"
            );
        });
    }

    #[test]
    fn test_terminal_progress_classification() {
        // 非终值：可丢弃
        let interim = BridgeEvent::UploadProgress {
            session_id: "s".into(),
            file_id: "f".into(),
            direction: "recv".into(),
            progress: 0.5,
            speed: 1.0,
        };
        assert!(interim.is_droppable());
        assert!(!interim.is_terminal_progress());
        // 终值：不得丢弃（每文件完成判定的依据）
        let terminal = BridgeEvent::UploadProgress {
            session_id: "s".into(),
            file_id: "f".into(),
            direction: "recv".into(),
            progress: 1.0,
            speed: 1.0,
        };
        assert!(terminal.is_droppable());
        assert!(terminal.is_terminal_progress());
        assert!(BridgeEvent::MtaSendProgress {
            sent_bytes: 100,
            total_bytes: 100,
            percent: 100.0,
            network_bytes: 90,
        }
        .is_terminal_progress());
        assert!(BridgeEvent::MtaReceiveProgress {
            received_bytes: 100,
            total_bytes: 100,
            percent: 100.0,
            network_bytes: 90,
            network_done: true,
        }
        .is_terminal_progress());
        // 总大小未知（0）时不判定为终值，避免误判
        assert!(!BridgeEvent::MtaSendProgress {
            sent_bytes: 100,
            total_bytes: 0,
            percent: 0.0,
            network_bytes: 90,
        }
        .is_terminal_progress());
        // 关键事件既不可丢弃也非进度终值
        assert!(!BridgeEvent::ServerStarted { port: 1 }.is_terminal_progress());
    }

    #[test]
    fn test_session_end_reason_serialize_camel_case() {
        let v = serde_json::to_value(SessionEndReason::Finished).unwrap();
        assert_eq!(v, "finished");
        let v = serde_json::to_value(SessionEndReason::Cancelled).unwrap();
        assert_eq!(v, "cancelled");
    }

    #[test]
    fn test_bridge_error_messages() {
        assert_eq!(BridgeError::NotInitialized.to_string(), "未初始化");
        assert_eq!(BridgeError::AlreadyRunning.to_string(), "服务器已运行");
        assert_eq!(BridgeError::ServerNotRunning.to_string(), "服务器未运行");
        assert_eq!(
            BridgeError::SessionExpired("sess-1".into()).to_string(),
            "会话不存在或已过期: sess-1"
        );
        assert_eq!(
            BridgeError::InvalidArgument("port".into()).to_string(),
            "无效参数: port"
        );
    }

    // ── 跨层事件 JSON 契约（防止 ArkTS/Rust 契约漂移）──
    //
    // 期望值来自本文件的 EVENT_PAYLOAD_CONTRACT（单一事实源）：
    // 本测试钉死 BridgeEvent 序列化输出与契约表一致；
    // tests crate 的 napi_guard 用同一张表钉死 NativeTypes.ets
    // ::parseNativeEvent 各 case 分支解析的字段。
    // Rust 侧改动 tag / 字段名（含 serde 属性）时此处立即失败，提醒
    // 同步修改契约表与 ArkTS 解析器。

    #[test]
    fn test_all_event_variants_payload_contract() {
        // 每个变体一个样本（仅用于触发序列化，期望值查契约表）
        let samples: Vec<BridgeEvent> = vec![
            BridgeEvent::ServerStarted { port: 53317 },
            BridgeEvent::ServerStopped,
            BridgeEvent::Register {
                ip: "192.168.1.5".into(),
                info: SenderInfoDto::default(),
            },
            BridgeEvent::PrepareUpload {
                session_id: "s".into(),
                sender_ip: "192.168.1.5".into(),
                sender_alias: "Phone".into(),
                sender_fingerprint: "fp".into(),
                sender_device_type: "mobile".into(),
                sender_device_model: "M".into(),
                cert_fingerprint: "cert".into(),
                files: vec![],
            },
            BridgeEvent::PrepareUploadAborted {
                session_id: "s".into(),
            },
            BridgeEvent::CancelReceived {
                ip: "192.168.1.5".into(),
                session_id: "s".into(),
            },
            BridgeEvent::SendPrepareAccepted {
                send_key: "sk".into(),
                session_id: "s".into(),
            },
            BridgeEvent::UploadProgress {
                session_id: "s".into(),
                file_id: "f".into(),
                direction: "recv".into(),
                progress: 0.5,
                speed: 100.0,
            },
            BridgeEvent::SessionEnd {
                session_id: "s".into(),
                reason: SessionEndReason::Finished,
            },
            BridgeEvent::FileUpload {
                session_id: "s".into(),
                file_id: "f".into(),
                file_name: "a.txt".into(),
                size: 10,
            },
            BridgeEvent::ChecksumProgress {
                cancel_id: "c".into(),
                hashed_bytes: 5,
            },
            BridgeEvent::DeviceFound {
                device: DeviceDto::default(),
            },
            BridgeEvent::DeviceLost {
                fingerprint: "fp".into(),
            },
            BridgeEvent::WebAccess {
                ip: "192.168.1.5".into(),
                user_agent: Some("Mozilla".into()),
                file_count: 1,
            },
            BridgeEvent::WebDownloadStarted {
                batch_id: "b".into(),
                ip: "192.168.1.5".into(),
                user_agent: Some("Mozilla".into()),
                files: Vec::new(),
            },
            BridgeEvent::WebDownloadProgress {
                batch_id: "b".into(),
                file_id: "f".into(),
                sent_bytes: 5,
                total_bytes: 10,
            },
            BridgeEvent::WebDownloadFileDone {
                batch_id: "b".into(),
                file_id: "f".into(),
                total_bytes: 10,
            },
            BridgeEvent::WebDownloadEnded {
                batch_id: "b".into(),
                outcome: "failed".into(),
                error: Some("e".into()),
            },
            BridgeEvent::WebSendSessionEnd {
                session_id: "s".into(),
            },
            BridgeEvent::WebUploadPrepare {
                token: "t".into(),
                ip: "192.168.1.5".into(),
                user_agent: None,
                files: vec![],
            },
            BridgeEvent::WebUploadProgress {
                token: "t".into(),
                file_id: "f".into(),
                received_bytes: 5,
                total_bytes: 10,
            },
            BridgeEvent::WebUploadDone {
                token: "t".into(),
                file_id: "f".into(),
                path: "/tmp/a".into(),
            },
            BridgeEvent::MtaServerStarted { port: 53317 },
            BridgeEvent::MtaWsConnected,
            BridgeEvent::MtaVersionNegotiated { version: 1 },
            BridgeEvent::MtaSendRequestSent {
                task_id: "t".into(),
            },
            BridgeEvent::MtaRejectSent {
                task_id: "t".into(),
            },
            BridgeEvent::MtaDownloadStarted {
                task_id: "t".into(),
            },
            BridgeEvent::MtaSendProgress {
                sent_bytes: 10,
                total_bytes: 100,
                percent: 10.0,
                network_bytes: 8,
            },
            BridgeEvent::MtaReceiveProgress {
                received_bytes: 10,
                total_bytes: 100,
                percent: 10.0,
                network_bytes: 8,
                network_done: false,
            },
            BridgeEvent::MtaEntryCommitted {
                task_id: "t".into(),
                name: "a.txt".into(),
                size: 10,
                modified_unix_ms: 1_700_000_000_000,
                saved_path: "/dl/a.txt".into(),
            },
            BridgeEvent::MtaSendCompleted {
                task_id: "t".into(),
            },
            BridgeEvent::MtaSendPartial {
                reason: "partial".into(),
            },
            BridgeEvent::MtaSendRejected {
                reason: "user refuse".into(),
            },
            BridgeEvent::MtaSendFailed {
                reason: "timeout".into(),
            },
            BridgeEvent::Error {
                context: "ctx".into(),
                message: "msg".into(),
            },
        ];

        assert_eq!(
            samples.len(),
            EVENT_PAYLOAD_CONTRACT.len(),
            "样本数量与契约表条目数不一致：新增 BridgeEvent 变体需同步添加样本与契约条目"
        );

        let mut seen: BTreeSet<String> = BTreeSet::new();
        for event in samples {
            let json = serde_json::to_value(&event).unwrap();
            let tag = json["type"]
                .as_str()
                .expect("事件应有 type 字段")
                .to_string();
            let expected = EVENT_PAYLOAD_CONTRACT
                .iter()
                .find(|(t, _)| *t == tag)
                .unwrap_or_else(|| panic!("序列化 tag 不在契约表中: {tag}（需同步契约表）"))
                .1;
            match expected {
                None => {
                    assert!(
                        json.get("payload").is_none(),
                        "unit variant 不应有 payload 字段: {tag}"
                    );
                }
                Some(expected_fields) => {
                    let payload = json["payload"].as_object().expect("payload 应为对象");
                    let actual: BTreeSet<&str> = payload.keys().map(|s| s.as_str()).collect();
                    let expected: BTreeSet<&str> = expected_fields.iter().copied().collect();
                    assert_eq!(
                        actual, expected,
                        "payload 字段集合与契约表不一致: {tag}（改动字段名需同步契约表与 NativeTypes.ets parseNativeEvent）"
                    );
                }
            }
            seen.insert(tag);
        }
        // 双向完备：契约表每个条目都被样本命中
        for (tag, _) in EVENT_PAYLOAD_CONTRACT {
            assert!(seen.contains(*tag), "契约表条目没有对应样本: {tag}");
        }
    }
}
