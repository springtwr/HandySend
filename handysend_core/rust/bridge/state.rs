//! 桥接层业务状态（纯数据）。
//!
//! 关键设计：
//! - 不持有 `runtime`——runtime 由 NAPI 层 NapiEnv 管理
//! - 事件经 `event_tx`（mpsc channel）输出
//! - `server_event_task` 存储服务器事件循环 task 的 JoinHandle，`stop_server` 时 abort；
//! - `initialized` 标志判断首次初始化
//!
//! `BridgeState` 本身不依赖 NAPI——可在测试中直接构造。

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

use localsend::discovery::DiscoveryHandle;
use localsend::http::server::common::save::FileUploadTarget;
use localsend::http::server::v2::PrepareUploadDecisionV2;
use localsend::http::server::ServerHandle;
use localsend::model::discovery::DeviceType;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

use crate::bridge::event::BridgeEvent;

/// 待处理的传输请求（PrepareUpload 决策等待用户响应）。
#[derive(Clone, Debug)]
pub struct PendingRequest {
    pub session_id: String,
    pub sender_alias: String,
    pub sender_fingerprint: String,
    pub sender_protocol: String,
    pub files: Vec<PendingFile>,
}

/// 待处理请求中的单个文件。
#[derive(Clone, Debug)]
pub struct PendingFile {
    pub file_id: String,
    pub file_name: String,
    pub size: u64,
    pub file_type: String,
    pub preview: Option<String>,
    pub sha256: Option<String>,
}

/// 接收文件预注册的写入目标（ArkTS 侧在 accept 前登记）。
///
/// - `fd >= 0`：ArkTS 已打开临时文件的写描述符；Rust 接收上传分块时接管该句柄，
///   写入完成后在任务内关闭。
/// - `fd = -1`：路径目标模式；Rust 在上传到达时打开 `path` 对应的临时路径
///   （`temp_path_for(path)`），不预持有句柄。
/// - `path`：目标文件最终真实路径（供写入成功后 rename 提交与 ArkTS 记账）。
#[derive(Clone, Debug)]
pub struct RecvTargetFd {
    pub fd: i32,
    pub path: String,
}

/// 待处理上传携带的文件元数据（应用侧校验哈希与设置时间戳所需）。
#[derive(Clone, Debug, Default)]
pub struct PendingFileUploadMeta {
    pub sha256: Option<String>,
    pub modified: Option<std::time::SystemTime>,
    pub accessed: Option<std::time::SystemTime>,
}

/// 待处理的文件上传目标：向上游应答目标的发送端与文件元数据。
pub struct PendingFileUpload {
    pub tx: oneshot::Sender<FileUploadTarget>,
    pub meta: PendingFileUploadMeta,
}

// ── 桥接状态 ─────────────────────────────────────────────────────────────

pub struct BridgeState {
    // ── 身份（纯数据）──
    /// 首次初始化标志（用 initialized 判断而非 runtime.is_none()）。
    pub initialized: bool,
    pub local_alias: String,
    pub device_type: DeviceType,
    pub device_model: String,
    pub fingerprint: String,
    pub cert_pem: String,
    pub key_pem: String,

    // ── 服务器 ──
    pub server_handle: Option<ServerHandle>,
    /// 启动进行中标志：入口到注册完成之间占用，堵住并发 start_server 的 TOCTOU 窗口
    pub server_starting: bool,
    pub server_stop_tx: Option<oneshot::Sender<()>>,
    /// 服务器事件循环 task 的 JoinHandle（stop 时 abort）。
    pub server_event_task: Option<JoinHandle<()>>,
    pub local_port: u16,
    pub use_https: bool,
    pub verify_checksums: bool,
    pub receive_pin: Option<String>,

    // ── 发现 ──
    pub discovery_handle: Option<Arc<DiscoveryHandle>>,
    pub discovery_stop_tx: Option<oneshot::Sender<()>>,
    pub discovery_event_task: Option<JoinHandle<()>>,

    // ── 事件输出 ──
    /// 唯一事件出口：桥接层函数通过参数注入 event_tx，
    /// 消费者（NAPI / 测试）持有 receiver 端。
    pub event_tx: Option<tokio::sync::mpsc::Sender<BridgeEvent>>,

    // ── 传输决策 ──
    /// 待决策的 PrepareUpload 会话：session_id → oneshot 发送端。
    pub pending_decisions: HashMap<String, oneshot::Sender<PrepareUploadDecisionV2>>,
    /// 进行中的传输取消令牌（发送侧与接收侧共用）。
    pub active_transfers: HashMap<String, tokio_util::sync::CancellationToken>,
    /// MTA 接收下载的取消令牌（taskId → token）。
    /// 与 LocalSend 的 active_transfers 分开存放：停止/重启 LocalSend 服务器
    /// 只应中断 LocalSend 传输，不得取消 MTA 接收。
    pub mta_receive_transfers: HashMap<String, tokio_util::sync::CancellationToken>,
    /// 以取消令牌 id 为键的取消令牌表，用于对哈希/上传操作进行细粒度取消。
    pub cancel_tokens: HashMap<String, tokio_util::sync::CancellationToken>,
    pub pending_requests: Arc<Mutex<Vec<PendingRequest>>>,
    /// 会话对端信息：(ip, port, protocol)，用于接收方取消时向发送方发 /cancel。
    pub session_peers: HashMap<String, (String, u16, localsend::model::discovery::ProtocolType)>,

    // ── 待处理文件传输（v2 接收：内容源按需提供） ──
    /// 待处理的文件上传目标：(session_id, file_id) → 应答发送端与文件元数据。
    pub pending_file_uploads: HashMap<(String, String), PendingFileUpload>,
    /// 接收文件预注册的写入目标：(session_id, file_id) → fd 与真实路径。
    /// ArkTS 在 respondTransfer 前逐文件注册；handle_file_upload 消费（取出即移除）。
    pub recv_target_fds: HashMap<(String, String), RecvTargetFd>,

    // ── 其他 ──
    pub current_send_session_id: Arc<Mutex<String>>,
    pub save_dir: String,
}

impl BridgeState {
    pub fn new() -> Self {
        Self {
            initialized: false,
            local_alias: String::from("HarmonyOS"),
            device_type: DeviceType::Mobile,
            device_model: String::from("HarmonyOS"),
            fingerprint: String::new(),
            cert_pem: String::new(),
            key_pem: String::new(),
            server_handle: None,
            server_starting: false,
            server_stop_tx: None,
            server_event_task: None,
            local_port: 53317,
            use_https: true,
            verify_checksums: true,
            receive_pin: None,
            discovery_handle: None,
            discovery_stop_tx: None,
            discovery_event_task: None,
            event_tx: None,
            pending_decisions: HashMap::new(),
            active_transfers: HashMap::new(),
            mta_receive_transfers: HashMap::new(),
            cancel_tokens: HashMap::new(),
            pending_requests: Arc::new(Mutex::new(Vec::new())),
            session_peers: HashMap::new(),
            pending_file_uploads: HashMap::new(),
            recv_target_fds: HashMap::new(),
            current_send_session_id: Arc::new(Mutex::new(String::new())),
            save_dir: String::new(),
        }
    }
}

impl Default for BridgeState {
    fn default() -> Self {
        Self::new()
    }
}

// ── 全局单例 ─────────────────────────────────────────────────────────

static BRIDGE: OnceLock<Arc<Mutex<BridgeState>>> = OnceLock::new();

/// 全局单例——NAPI 生产环境使用。
/// 返回 `&'static Arc<Mutex<BridgeState>>`，调用方可用
/// `Arc::clone(bridge())` 获得 `'static` Arc 传给 spawned task。
/// 测试不依赖此单例，直接构造自己的 `BridgeState`。
pub fn bridge() -> &'static Arc<Mutex<BridgeState>> {
    BRIDGE.get_or_init(|| Arc::new(Mutex::new(BridgeState::new())))
}
