//! 自研 Web 服务路由（浏览器 token 会话）。
//!
//! - 会话键是浏览器 UUID token（同 IP 多浏览器/标签页独立会话），token 绑定创建时
//!   对端 IP（换 IP 视为新客户端）。
//! - `GET /caps` 只读快照，无副作用，绝不创建会话；文件表 `revision` 单调增，换表只
//!   影响新会话，被删文件为活跃会话保留到宽限结束。
//! - 终态判定权在调用方（ArkTS 适配器沿用静默/空闲窗口）：服务端回收上传
//!   待确认超时、从未开始的 accepted 上传会话与长时间无活动的上传会话
//!   （状态查询 / 字节进度会续期），并周期打扫临时文件；下载会话只有绝对 TTL。
//! - TLS 复用桥接层共享身份/证书（与 LocalSend 共用证书，开关独立）；
//!   `use_https` 决定连接层是否套 TLS，同时进入 caps 提示位。
//! - 能力令牌与访问码均未启用时直接放行（仅用于测试等未配置门禁的场景，生产环境至少启用一种门禁）。

use std::collections::hash_map::DefaultHasher;
use std::collections::{HashMap, HashSet, VecDeque};
use std::convert::Infallible;
use std::fs::File;
use std::hash::{Hash, Hasher};
use std::io::Write;
use std::net::{IpAddr, SocketAddr};
use std::os::fd::FromRawFd;
use std::os::unix::fs::FileExt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::{Frame, Incoming};
use hyper::header::{CACHE_CONTROL, CONTENT_DISPOSITION, CONTENT_LENGTH, CONTENT_TYPE};
use hyper::service::service_fn;
use hyper::{Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use tokio::net::TcpListener;
use tokio::sync::{mpsc, Notify};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::bridge::adapter::types::FileDto as AdapterFileDto;
use crate::bridge::lock;
use crate::bridge::throttle::ProgressThrottle;
use crate::bridge::web::caps::{CapsSnapshot, ShareState};
use crate::bridge::web::i18n::web_page_i18n;
use crate::bridge::web::session::{
    FileSource, OfferedFile, RetainedFile, SessionEndReason, SessionStore, SharedFile,
    SharedFileTable, TokenSession,
};
use crate::bridge::web::upload::{
    cleanup_session_parts, part_path, remove_part_file_and_dir, UploadEndReason, UploadFile,
    UploadSession, UploadState, UploadStore,
};
use crate::bridge::web::zip_plan;

/// 响应体类型（统一装箱，便于在同一路由返回空体与流式体）。
type BoxBody = http_body_util::combinators::BoxBody<Bytes, std::io::Error>;

/// 单页 HTML（与服务同仓，改文案改 JS 只动主仓）。
const SINGLE_HTML: &str = include_str!("assets/single.html");

/// 访问码错误上限（窗口内超过后 429）。
const MAX_PIN_ATTEMPTS: u32 = 3;
/// 访问码错误计数窗口：窗口结束后重新计数，避免永久锁死。
const PIN_ATTEMPT_WINDOW: Duration = Duration::from_secs(60);
/// 浏览器通过访问码后获得的 Cookie 名（HTTP）。
const AUTH_COOKIE: &str = "handysend_web_auth";
/// 浏览器通过访问码后获得的 Cookie 名（HTTPS）。
///
/// HTTPS 下发的 Cookie 带 `Secure`，浏览器禁止非安全源用同名非 Secure Cookie
/// 覆盖它。同一地址反复切换加密开关时若沿用同名，降回 HTTP 后登录成功的
/// `Set-Cookie` 会被浏览器丢弃，页面只能反复停在访问码页，故按协议隔离名称。
const AUTH_COOKIE_HTTPS: &str = "handysend_web_auth_https";
/// 浏览器用二维码/URL 能力令牌换取的 Cookie 名（HTTP）。
const CAPABILITY_COOKIE: &str = "handysend_web_cap";
/// 浏览器用二维码/URL 能力令牌换取的 Cookie 名（HTTPS），隔离理由同 [`AUTH_COOKIE_HTTPS`]。
const CAPABILITY_COOKIE_HTTPS: &str = "handysend_web_cap_https";
/// 访问码授权有效期（服务重启或访问码变更后全部失效）。
const AUTH_TTL: Duration = Duration::from_secs(24 * 60 * 60);
/// 微信内置浏览器 → 系统浏览器的短期交接令牌有效期。
const HANDOFF_TTL: Duration = Duration::from_secs(5 * 60);
/// 每个客户端 IP 同时保留的复制链接交接令牌上限。
const MAX_COPY_HANDOFFS_PER_IP: usize = 8;
/// 每个客户端 IP 只保留最新的二维码原生交接令牌。
const MAX_NATIVE_HANDOFFS_PER_IP: usize = 1;
/// 上传页面关闭后的结束宽限：留足重新加载（含文案与快照请求）的时间，避免刷新被误判为关闭。
const LEAVE_GRACE: Duration = Duration::from_secs(15);
/// 被删文件保留宽限（供已建会话按快照下完）。
const RETAIN_GRACE: Duration = Duration::from_secs(30);
/// 待下载批次有效期：浏览器可能在确认/续传之间间隔较久；仅保存标识，不持有 fd。
const PENDING_BATCH_TTL: Duration = Duration::from_secs(5 * 60);
/// 单文件下载取消墓碑有效期：覆盖浏览器/下载管理器的自动重试，新一次点击用新的 `dl` 尝试标识放行。
pub(crate) const DOWNLOAD_CANCEL_TTL: Duration = Duration::from_secs(5 * 60);
/// 下载批次空闲宽限：全部活动流结束后持续无新流才判定为取消/失败，避免浏览器确认/重连间隙误取消任务。
const BATCH_IDLE_GRACE: Duration = Duration::from_secs(30);
/// 内容下发读块（fd/路径统一口径；单块响应体缓冲限制服务端进度领先客户端下载进度）。
const READ_BUF_SIZE: usize = 128 * 1024;
/// 文本预览单次读取上限（字节），与单页 Range 预览请求的范围对齐。
const PREVIEW_MAX_BYTES: u64 = 128 * 1024;
/// 响应体通道容量（块）：只保留 1 块背压缓冲，避免多 Range 并发时每流预刷大量字节虚增进度。
const BODY_CHANNEL_CAPACITY: usize = 1;
/// 单块送入响应体通道的最长等待（客户端不读取/停滞时退出，取消标志检查可提前打断）。
const BODY_STALL_TIMEOUT: Duration = Duration::from_secs(30);
/// 取消/背压等待的轮询间隔上限（阻塞写线程在短间隔内检查取消标志）。
const BODY_SEND_POLL_MAX: Duration = Duration::from_millis(5);

/// 日志用短会话标识（保留前 8 位）：token 是浏览器访问凭据，不整串落日志。
fn redact_token(token: &str) -> String {
    let prefix: String = token.chars().take(8).collect();
    format!("{prefix}***")
}

/// 响应体块发送失败原因：取消（应用主动终止）与通道关闭（客户端断开/长时间不读）。
enum ChunkSendError {
    Cancelled,
    Closed,
}

/// 阻塞写线程向响应体通道送块：短间隔轮询并检查取消标志，避免通道满时阻塞无法取消。
fn send_body_chunk_blocking(
    tx: &mpsc::Sender<Bytes>,
    chunk: Bytes,
    cancel: &AtomicBool,
) -> Result<(), ChunkSendError> {
    let started = Instant::now();
    let mut pending = chunk;
    let mut backoff = Duration::from_millis(1);
    loop {
        if cancel.load(Ordering::Relaxed) {
            return Err(ChunkSendError::Cancelled);
        }
        match tx.try_send(pending) {
            Ok(()) => return Ok(()),
            Err(tokio::sync::mpsc::error::TrySendError::Full(returned)) => {
                pending = returned;
                if started.elapsed() >= BODY_STALL_TIMEOUT {
                    return Err(ChunkSendError::Closed);
                }
                std::thread::sleep(backoff);
                backoff = (backoff * 2).min(BODY_SEND_POLL_MAX);
            }
            Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => {
                return Err(ChunkSendError::Closed);
            }
        }
    }
}

/// 异步内容下发向响应体通道送块：通道满时等待容量或取消标志，超时视作客户端停滞退出。
async fn send_body_chunk_async(
    tx: &mpsc::Sender<Bytes>,
    chunk: Bytes,
    cancel: Option<&Arc<AtomicBool>>,
) -> Result<(), ChunkSendError> {
    let started = Instant::now();
    loop {
        if cancel.is_some_and(|flag| flag.load(Ordering::Relaxed)) {
            return Err(ChunkSendError::Cancelled);
        }
        if started.elapsed() >= BODY_STALL_TIMEOUT {
            return Err(ChunkSendError::Closed);
        }
        match tokio::time::timeout(Duration::from_millis(20), tx.reserve()).await {
            Ok(Ok(permit)) => {
                permit.send(chunk);
                return Ok(());
            }
            Ok(Err(_)) => return Err(ChunkSendError::Closed),
            Err(_) => {}
        }
    }
}

/// 自研 web 服务配置（与上游 `WebConfig` 解耦）。
#[derive(Clone, Debug, Default)]
pub struct WebServiceConfig {
    /// 自有监听端口（与 LocalSend 服务端口独立，重启互不影响）。
    pub port: u16,
    /// 是否使用自签证书 HTTPS（跟随全局加密开关，不另起证书）。
    pub use_https: bool,
}

/// 下载批次终态。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DownloadOutcome {
    Succeeded,
    Failed,
    Cancelled,
}

impl DownloadOutcome {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Succeeded => "succeeded",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }
}

/// 进度与终结事件（生产由 ArkTS 侧接入统一注册表；测试直接断言）。
#[derive(Clone, Debug)]
pub enum ProgressEvent {
    /// 网页访问（仅新建 token 时发；只用于日志与后台保活，不建任务）。
    WebAccess {
        ip: String,
        user_agent: Option<String>,
        file_count: usize,
    },
    /// 下载任务开始（首次整包/`bytes=0-` 流启动；同批次并发 Range 分片并入该任务）。
    DownloadStarted {
        batch_id: String,
        ip: String,
        user_agent: Option<String>,
        files: Vec<AdapterFileDto>,
    },
    /// 单文件下载进度（按同批次各流已交付 ZIP 字节覆盖聚合，单调上报）。
    DownloadProgress {
        batch_id: String,
        file_id: String,
        sent_bytes: u64,
        total_bytes: u64,
    },
    /// 单文件完成（同批次各流覆盖完该条目数据区）。
    DownloadFileDone {
        batch_id: String,
        file_id: String,
        total_bytes: u64,
    },
    /// 下载任务终态（整包覆盖完成、应用取消或所有流结束后空闲宽限到期各发一次）。
    DownloadEnded {
        batch_id: String,
        outcome: DownloadOutcome,
        error: Option<String>,
    },
    /// 上传待确认（浏览器建会话，等待用户决策；NAPI 侧转确认弹窗）。
    PrepareUploadRequested {
        token: String,
        ip: String,
        user_agent: Option<String>,
        files: Vec<AdapterFileDto>,
    },
    /// 上传字节进度（节流）。
    UploadProgress {
        token: String,
        file_id: String,
        received_bytes: u64,
        total_bytes: u64,
    },
    /// 上传文件写入最终路径完毕（终值，携带最终路径）。
    UploadDone {
        token: String,
        file_id: String,
        path: String,
    },
    /// 上传会话结束（完成回执/终结，调用方按终态收尾）。
    Finished { token: String },
}

/// 文件表变化摘要（SSE 推给浏览器，含 revision 与增删改列表）。
#[derive(Clone, Debug, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileTableChange {
    pub revision: u64,
    pub added: Vec<AdapterFileDto>,
    pub removed: Vec<String>,
    pub changed: Vec<String>,
}

fn adapter_file_dto(file: &localsend::model::transfer::FileDto) -> AdapterFileDto {
    AdapterFileDto {
        id: file.id.clone(),
        file_name: file.file_name.clone(),
        size: file.size,
        file_type: file.file_type.clone(),
        preview: file.preview.clone(),
        sha256: file.sha256.clone(),
    }
}

/// 访问码错误计数条目（窗口内累计）。
#[derive(Clone, Copy, Debug)]
pub struct PinAttempt {
    /// 窗口内错误次数。
    pub count: u32,
    /// 窗口起点。
    pub first_at: Instant,
}

/// 客户端绑定（能力令牌/访问码 Cookie 共用）：IP + User-Agent 摘要 + 过期时刻。
///
/// Cookie 被复制到其他客户端时，IP 或 UA 不一致即视为无效，
/// 需要在原浏览器重新扫码/输入访问码。
#[derive(Clone, Copy, Debug)]
pub struct ClientBinding {
    /// 绑定的对端 IP。
    pub peer_ip: IpAddr,
    /// 绑定的 User-Agent 摘要。
    pub ua_hash: u64,
    /// 授权过期时刻。
    pub expires_at: Instant,
}

impl ClientBinding {
    /// 请求是否与该绑定一致（IP 与 UA 摘要都必须匹配）。
    fn matches(&self, peer_ip: IpAddr, ua_hash: u64) -> bool {
        self.peer_ip == peer_ip && self.ua_hash == ua_hash
    }
}

/// 微信内置浏览器到系统浏览器的短期交接令牌：绑定接收方 IP，仅能兑换一次。
#[derive(Clone, Copy, Debug)]
pub struct HandoffToken {
    /// 绑定创建时的对端 IP。
    pub peer_ip: IpAddr,
    /// 交接令牌过期时刻。
    pub expires_at: Instant,
    /// 是否由页面「复制浏览器链接」生成（区分于二维码原生交接）。
    pub is_copy: bool,
}

/// 连接关闭信号：硬停止或重启服务时通知所有已建立连接退出，
/// 避免浏览器复用旧 keep-alive/SSE 连接继续读到旧状态。
#[derive(Debug, Default)]
pub struct ShutdownSignal {
    closed: AtomicBool,
    notify: Notify,
}

impl ShutdownSignal {
    /// 标记关闭并唤醒所有等待中的连接任务。
    pub fn trigger(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    /// 是否已触发关闭。
    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// 等待关闭信号；信号已触发时立即返回。
    pub async fn wait(&self) {
        if self.is_closed() {
            return;
        }
        let notified = self.notify.notified();
        tokio::pin!(notified);
        // 先注册等待再复查，避免复查与触发之间的丢失唤醒。
        notified.as_mut().enable();
        if self.is_closed() {
            return;
        }
        notified.await;
    }
}

/// 冻结的单个待下载 ZIP 条目元数据（不持有 fd，仅用于重试时保持计划一致）。
#[derive(Clone, Debug)]
struct PendingZipEntry {
    file_id: String,
    entry_name: String,
    size: u64,
    last_modified_ms: Option<u64>,
    large: bool,
    data_start: u64,
    data_end: u64,
}

/// 冻结的 ZIP 批次计划：POST 登记后同一 batchId 的所有 GET 都复用同一份元数据与布局。
#[derive(Clone, Debug)]
struct PendingZipPlan {
    entries: Vec<PendingZipEntry>,
    total_len: u64,
    force_zip64: bool,
    batch_files: Vec<AdapterFileDto>,
    spans: Vec<BatchFileSpan>,
}

/// 多选下载的待下载批次（POST 登记；GET 可重复下发，TTL 过期清理；不建应用任务）。
#[derive(Clone, Debug)]
pub struct PendingZipBatch {
    pub token: String,
    pub peer_ip: String,
    pub file_ids: Vec<String>,
    pub all: bool,
    pub created_at: Instant,
    pub expires_at: Instant,
    /// 应用取消标记：共享给同批次协调状态；置位后所有后续 GET（含 Range 重试）一律拒绝。
    pub cancel: Arc<AtomicBool>,
    plan: PendingZipPlan,
}

/// ZIP 条目在完整 ZIP 字节流中的数据区间（用于把已交付字节映射为文件进度）。
#[derive(Clone, Debug)]
struct BatchFileSpan {
    /// 文件标识。
    file_id: String,
    /// 文件内容声明大小。
    total_bytes: u64,
    /// 条目文件数据在完整 ZIP 流中的半开区间起点（紧随本地文件头之后）。
    data_start: u64,
    /// ZIP 数据区间终点。
    data_end: u64,
    /// 已交付到响应体的数据字节数（按 ZIP 区间合并去重累加）。
    delivered: u64,
    /// 数据区间是否已完整交付。
    complete: bool,
    /// 最近一次上报给应用的文件已传字节。
    reported_sent: u64,
    /// 是否已上报文件完成事件。
    reported_done: bool,
    /// 该文件上次进度事件时刻（20ms 节流）。
    last_report_at: Option<Instant>,
}

/// 一条新 ZIP 响应流注册时的批次计划信息（仅首个流创建批次状态时使用）。
#[derive(Debug)]
struct BatchStreamPlan {
    batch_id: String,
    total_len: u64,
    ip: String,
    user_agent: Option<String>,
    files: Vec<AdapterFileDto>,
    spans: Vec<BatchFileSpan>,
}

/// 批次流结束后的收尾动作。
enum BatchStreamEnd {
    /// 仍有活动流或已终态但无需清表。
    None,
    /// 无活动流且批次已终态/未启动，可从活动表移除。
    Remove,
    /// 任务已启动但无活动流：等待该代空闲宽限后收尾。
    Idle(u64),
}

/// 同一 ZIP 下载批次的共享协调状态。
///
/// 浏览器（Edge/Chromium 下载管理器）常把一个大 ZIP 拆成多个并发 Range 流，
/// 并主动断开探测/被替代的流；任务不能因单个流断开就取消。本状态汇总同批次
/// 所有流的字节交付覆盖，按 ZIP 覆盖进度驱动进度/文件完成/终态，并共享取消标志。
#[derive(Debug)]
pub struct BatchDownload {
    batch_id: String,
    total_len: u64,
    event_tx: Option<mpsc::Sender<ProgressEvent>>,
    /// 同批次全部流共享的取消标志（应用取消/停止服务置位）。
    cancel: Arc<AtomicBool>,
    /// 空闲宽限或取消时唤醒等待中的空闲收尾任务。
    cancel_notify: Notify,
    inner: Mutex<BatchDownloadInner>,
}

#[derive(Debug)]
struct BatchDownloadInner {
    ip: String,
    user_agent: Option<String>,
    files: Vec<AdapterFileDto>,
    spans: Vec<BatchFileSpan>,
    /// 已交付的 ZIP 字节区间（半开，已合并、互不重叠且有序）。
    coverage: Vec<(u64, u64)>,
    /// 已交付 ZIP 字节总数（区间并集长度）。
    covered_bytes: u64,
    /// 当前活动流数量（含 Range 分片流）。
    active_streams: usize,
    /// 是否已发出 DownloadStarted（整包/bytes=0- 流才会启动任务）。
    started: bool,
    /// 批次是否已发 DownloadEnded。
    ended: bool,
    /// 应用是否主动取消该批次。
    cancelled: bool,
    /// 服务端错误导致的失败原因（非客户端断开）。
    failure: Option<String>,
    /// 最近一条流的错误信息（空闲取消终态用于诊断）。
    last_stream_error: Option<String>,
    /// 空闲回收代次：新流注册/流结束重新计时，定时任务据此避免误判终态。
    idle_generation: u64,
    /// 待按顺序发出的批次事件：发送在锁外进行，避免持锁阻塞。
    pending_events: VecDeque<ProgressEvent>,
    /// 是否已有线程在排空 `pending_events`（保证同一批次事件 FIFO 且单发送者）。
    event_flushing: bool,
}

impl BatchDownloadInner {
    /// 把新增覆盖区间应用到条目数据区间，返回发生变化的条目索引。
    fn apply_coverage_to_spans(&mut self, new_parts: &[(u64, u64)]) -> Vec<usize> {
        let mut changed: Vec<usize> = Vec::new();
        for &(new_start, new_end) in new_parts {
            if new_start >= new_end {
                continue;
            }
            let first = self.spans.partition_point(|span| {
                if span.total_bytes == 0 {
                    span.data_start < new_start
                } else {
                    span.data_end <= new_start
                }
            });
            let mut index = first;
            while index < self.spans.len() {
                let span = &mut self.spans[index];
                if span.data_start >= new_end {
                    break;
                }
                if span.total_bytes == 0 {
                    if new_start <= span.data_start && span.data_start < new_end && !span.complete {
                        span.complete = true;
                        changed.push(index);
                    }
                } else {
                    let overlap_start = new_start.max(span.data_start);
                    let overlap_end = new_end.min(span.data_end);
                    if overlap_start < overlap_end {
                        span.delivered = span
                            .delivered
                            .saturating_add(overlap_end - overlap_start)
                            .min(span.total_bytes);
                        if span.delivered >= span.total_bytes {
                            span.complete = true;
                        }
                        changed.push(index);
                    }
                }
                index += 1;
            }
        }
        changed.sort_unstable();
        changed.dedup();
        changed
    }

    /// 按当前覆盖状态生成条目进度/完成事件；`indices` 为 None 时扫描全部条目。
    fn collect_span_events(
        spans: &mut [BatchFileSpan],
        indices: Option<&[usize]>,
        batch_id: &str,
        now: Instant,
    ) -> Vec<ProgressEvent> {
        let mut events: Vec<ProgressEvent> = Vec::new();
        let all_indices: Vec<usize>;
        let iter: &[usize] = match indices {
            Some(list) => list,
            None => {
                all_indices = (0..spans.len()).collect();
                &all_indices
            }
        };
        for &index in iter {
            let Some(span) = spans.get_mut(index) else {
                continue;
            };
            if span.total_bytes > 0 && span.delivered > span.reported_sent {
                let first_or_final = span.reported_sent == 0 || span.complete;
                let interval_ready = span
                    .last_report_at
                    .map(|last| now.duration_since(last) >= ProgressThrottle::MIN_INTERVAL)
                    .unwrap_or(true);
                if first_or_final || interval_ready {
                    span.reported_sent = span.delivered;
                    span.last_report_at = Some(now);
                    events.push(ProgressEvent::DownloadProgress {
                        batch_id: batch_id.to_string(),
                        file_id: span.file_id.clone(),
                        sent_bytes: span.delivered,
                        total_bytes: span.total_bytes,
                    });
                }
            }
            if span.complete && !span.reported_done {
                if span.total_bytes > 0 && span.reported_sent < span.total_bytes {
                    span.reported_sent = span.total_bytes;
                    span.last_report_at = Some(now);
                    events.push(ProgressEvent::DownloadProgress {
                        batch_id: batch_id.to_string(),
                        file_id: span.file_id.clone(),
                        sent_bytes: span.total_bytes,
                        total_bytes: span.total_bytes,
                    });
                }
                span.reported_done = true;
                events.push(ProgressEvent::DownloadFileDone {
                    batch_id: batch_id.to_string(),
                    file_id: span.file_id.clone(),
                    total_bytes: span.total_bytes,
                });
            }
        }
        events
    }
}

impl BatchDownload {
    #[cfg(test)]
    fn new(plan: BatchStreamPlan, event_tx: Option<mpsc::Sender<ProgressEvent>>) -> Self {
        Self::new_with_cancel(plan, event_tx, Arc::new(AtomicBool::new(false)))
    }

    fn new_with_cancel(
        plan: BatchStreamPlan,
        event_tx: Option<mpsc::Sender<ProgressEvent>>,
        cancel: Arc<AtomicBool>,
    ) -> Self {
        Self {
            batch_id: plan.batch_id,
            total_len: plan.total_len,
            event_tx,
            cancel,
            cancel_notify: Notify::new(),
            inner: Mutex::new(BatchDownloadInner {
                ip: plan.ip,
                user_agent: plan.user_agent,
                files: plan.files,
                spans: plan.spans,
                coverage: Vec::new(),
                covered_bytes: 0,
                active_streams: 0,
                started: false,
                ended: false,
                cancelled: false,
                failure: None,
                last_stream_error: None,
                idle_generation: 0,
                pending_events: VecDeque::new(),
                event_flushing: false,
            }),
        }
    }

    /// 是否可被同批次新流复用（未终态且未主动取消）。
    fn can_reuse(&self) -> bool {
        let inner = lock(&self.inner);
        !inner.ended && !inner.cancelled && !self.cancel.load(Ordering::Relaxed)
    }

    /// 校验新计划与已冻结的协调状态是否完全一致。
    fn matches_plan(&self, plan: &BatchStreamPlan) -> bool {
        let inner = lock(&self.inner);
        if self.total_len != plan.total_len
            || inner.spans.len() != plan.spans.len()
            || inner.files.len() != plan.files.len()
        {
            return false;
        }
        let spans_match = inner
            .spans
            .iter()
            .zip(plan.spans.iter())
            .all(|(left, right)| {
                left.file_id == right.file_id
                    && left.total_bytes == right.total_bytes
                    && left.data_start == right.data_start
                    && left.data_end == right.data_end
            });
        let files_match = inner
            .files
            .iter()
            .zip(plan.files.iter())
            .all(|(left, right)| {
                left.id == right.id
                    && left.file_name == right.file_name
                    && left.size == right.size
                    && left.file_type == right.file_type
            });
        spans_match && files_match
    }

    /// 登记一条新流：递增活动流数并使旧空闲计时失效。
    fn register_stream(&self) {
        let mut inner = lock(&self.inner);
        inner.active_streams = inner.active_streams.saturating_add(1);
        inner.idle_generation = inner.idle_generation.wrapping_add(1);
    }

    /// FIFO 发送队列中待发事件：仅在锁内取出单个事件，阻塞发送全部在锁外完成。
    fn flush_events(&self) {
        let Some(tx) = &self.event_tx else {
            let mut inner = lock(&self.inner);
            inner.pending_events.clear();
            return;
        };
        {
            let mut inner = lock(&self.inner);
            if inner.event_flushing {
                return;
            }
            inner.event_flushing = true;
        }
        loop {
            let event = {
                let mut inner = lock(&self.inner);
                match inner.pending_events.pop_front() {
                    Some(event) => event,
                    None => {
                        inner.event_flushing = false;
                        return;
                    }
                }
            };
            if tx.blocking_send(event).is_err() {
                let mut inner = lock(&self.inner);
                inner.pending_events.clear();
                inner.event_flushing = false;
                return;
            }
        }
    }

    /// 首次整包流启动任务：只发一次 DownloadStarted，并补发已交付分片的进度。
    fn start_if_needed(&self) {
        let mut inner = lock(&self.inner);
        if inner.ended || inner.started || inner.cancelled {
            return;
        }
        inner.started = true;
        let now = Instant::now();
        let mut events: Vec<ProgressEvent> = Vec::new();
        events.push(ProgressEvent::DownloadStarted {
            batch_id: self.batch_id.clone(),
            ip: inner.ip.clone(),
            user_agent: inner.user_agent.clone(),
            files: inner.files.clone(),
        });
        events.extend(BatchDownloadInner::collect_span_events(
            &mut inner.spans,
            None,
            &self.batch_id,
            now,
        ));
        if self.total_len > 0 && inner.covered_bytes >= self.total_len {
            inner.ended = true;
            events.push(ProgressEvent::DownloadEnded {
                batch_id: self.batch_id.clone(),
                outcome: DownloadOutcome::Succeeded,
                error: None,
            });
        }
        inner.pending_events.extend(events);
        drop(inner);
        self.flush_events();
    }

    /// 记录 ZIP 响应流已交付的字节区间（按 ZIP 全局偏移）。
    fn note_delivered(&self, offset: u64, len: u64) {
        if len == 0 {
            return;
        }
        let queued = {
            let mut inner = lock(&self.inner);
            if inner.ended {
                return;
            }
            let end = offset.saturating_add(len);
            let start_clamped = offset.min(self.total_len);
            let end_clamped = end.min(self.total_len);
            if start_clamped >= end_clamped {
                return;
            }
            let mut new_covered = inner.covered_bytes;
            let new_parts = coverage_add(
                &mut inner.coverage,
                &mut new_covered,
                start_clamped,
                end_clamped,
            );
            inner.covered_bytes = new_covered;
            if new_parts.is_empty() {
                return;
            }
            let changed = inner.apply_coverage_to_spans(&new_parts);
            if inner.started && !inner.ended && !inner.cancelled {
                let pending_before = inner.pending_events.len();
                let now = Instant::now();
                let events = BatchDownloadInner::collect_span_events(
                    &mut inner.spans,
                    Some(&changed),
                    &self.batch_id,
                    now,
                );
                inner.pending_events.extend(events);
                self.maybe_finish_success(&mut inner);
                inner.pending_events.len() > pending_before
            } else {
                false
            }
        };
        if queued {
            self.flush_events();
        }
    }

    /// 覆盖完整 `[0,total_len)` 时判定为成功；剩余未报完成的条目补齐事件。
    fn maybe_finish_success(&self, inner: &mut BatchDownloadInner) {
        if inner.ended || inner.cancelled {
            return;
        }
        if self.total_len == 0 || inner.covered_bytes < self.total_len {
            return;
        }
        inner.ended = true;
        let now = Instant::now();
        let events =
            BatchDownloadInner::collect_span_events(&mut inner.spans, None, &self.batch_id, now);
        inner.pending_events.extend(events);
        inner
            .pending_events
            .push_back(ProgressEvent::DownloadEnded {
                batch_id: self.batch_id.clone(),
                outcome: DownloadOutcome::Succeeded,
                error: None,
            });
    }

    fn finish_stream_locked(
        &self,
        inner: &mut BatchDownloadInner,
        outcome: DownloadOutcome,
        error: Option<String>,
    ) -> BatchStreamEnd {
        inner.active_streams = inner.active_streams.saturating_sub(1);
        if outcome == DownloadOutcome::Failed {
            if inner.failure.is_none() {
                inner.failure = error.clone();
            }
        } else if let Some(err) = error {
            inner.last_stream_error = Some(err);
        }
        if inner.ended {
            return if inner.active_streams == 0 {
                BatchStreamEnd::Remove
            } else {
                BatchStreamEnd::None
            };
        }
        if self.total_len > 0 && inner.covered_bytes >= self.total_len && !inner.cancelled {
            // 纯分片流从未启动任务：不补发无 DownloadStarted 的进度/文件完成/终态事件。
            if !inner.started {
                return if inner.active_streams == 0 {
                    inner.ended = true;
                    BatchStreamEnd::Remove
                } else {
                    BatchStreamEnd::None
                };
            }
            let now = Instant::now();
            inner.ended = true;
            let events = BatchDownloadInner::collect_span_events(
                &mut inner.spans,
                None,
                &self.batch_id,
                now,
            );
            inner.pending_events.extend(events);
            inner
                .pending_events
                .push_back(ProgressEvent::DownloadEnded {
                    batch_id: self.batch_id.clone(),
                    outcome: DownloadOutcome::Succeeded,
                    error: None,
                });
            return if inner.active_streams == 0 {
                BatchStreamEnd::Remove
            } else {
                BatchStreamEnd::None
            };
        }
        if inner.cancelled {
            inner.ended = true;
            if inner.started {
                inner
                    .pending_events
                    .push_back(ProgressEvent::DownloadEnded {
                        batch_id: self.batch_id.clone(),
                        outcome: DownloadOutcome::Cancelled,
                        error: Some("下载已取消".to_string()),
                    });
            }
            return if inner.active_streams == 0 {
                BatchStreamEnd::Remove
            } else {
                BatchStreamEnd::None
            };
        }
        if inner.active_streams == 0 {
            if !inner.started {
                inner.ended = true;
                return BatchStreamEnd::Remove;
            }
            if let Some(failure) = inner.failure.clone() {
                inner.ended = true;
                inner
                    .pending_events
                    .push_back(ProgressEvent::DownloadEnded {
                        batch_id: self.batch_id.clone(),
                        outcome: DownloadOutcome::Failed,
                        error: Some(failure),
                    });
                return BatchStreamEnd::Remove;
            }
            inner.idle_generation = inner.idle_generation.wrapping_add(1);
            return BatchStreamEnd::Idle(inner.idle_generation);
        }
        BatchStreamEnd::None
    }

    /// 流结束收尾：返回活动表/空闲定时任务动作；事件先入队，出锁后按序发出。
    fn finish_stream(&self, outcome: DownloadOutcome, error: Option<String>) -> BatchStreamEnd {
        let action = {
            let mut inner = lock(&self.inner);
            self.finish_stream_locked(&mut inner, outcome, error)
        };
        self.flush_events();
        action
    }

    /// 空闲宽限到期：仍无活动流则判定为取消/失败并返回是否应移除活动表项。
    fn expire_idle(&self, generation: u64) -> bool {
        let (should_remove, queued) = {
            let mut inner = lock(&self.inner);
            if inner.idle_generation != generation || inner.active_streams != 0 || !inner.started {
                return false;
            }
            if inner.ended {
                // 取消/其他路径已在空闲任务等待期间判定终态：仅通知活动表清理。
                return true;
            }
            inner.ended = true;
            let (outcome, error) = if inner.cancelled {
                (DownloadOutcome::Cancelled, Some("下载已取消".to_string()))
            } else if let Some(failure) = inner.failure.clone() {
                (DownloadOutcome::Failed, Some(failure))
            } else {
                (
                    DownloadOutcome::Cancelled,
                    inner
                        .last_stream_error
                        .clone()
                        .or_else(|| Some("客户端已断开".to_string())),
                )
            };
            inner
                .pending_events
                .push_back(ProgressEvent::DownloadEnded {
                    batch_id: self.batch_id.clone(),
                    outcome,
                    error,
                });
            (true, true)
        };
        if queued {
            self.flush_events();
        }
        should_remove
    }

    /// 应用取消：无条件置位共享取消标志；未终态时立即终结并只发一次取消终态，
    /// 旧流随后结束不会再补发 Ended，避免同 batchId 新任务被旧流误取消。
    ///
    /// 取消可能从 NAPI 同步线程或异步上下文调用，故不在当前线程阻塞发送：
    /// 先尝试非阻塞写通道，通道满时由独立线程按 FIFO 后备发送。
    pub(crate) fn cancel(&self) {
        let events_to_send = {
            let mut inner = lock(&self.inner);
            self.cancel.store(true, Ordering::SeqCst);
            if inner.ended {
                Vec::new()
            } else {
                inner.cancelled = true;
                inner.ended = true;
                if inner.started {
                    inner
                        .pending_events
                        .push_back(ProgressEvent::DownloadEnded {
                            batch_id: self.batch_id.clone(),
                            outcome: DownloadOutcome::Cancelled,
                            error: Some("下载已取消".to_string()),
                        });
                }
                if inner.event_flushing {
                    Vec::new()
                } else {
                    inner
                        .pending_events
                        .drain(..)
                        .collect::<Vec<ProgressEvent>>()
                }
            }
        };
        // 先唤醒已登记的全部空闲任务（含旧代次），再由 notify_one 留下许可，
        // 覆盖当前代次空闲任务尚未首次轮询注册等待的窗口。
        self.cancel_notify.notify_waiters();
        self.cancel_notify.notify_one();
        if events_to_send.is_empty() {
            return;
        }
        let Some(tx) = &self.event_tx else {
            return;
        };
        let mut events = events_to_send.into_iter();
        while let Some(event) = events.next() {
            match tx.try_send(event) {
                Ok(()) => {}
                Err(tokio::sync::mpsc::error::TrySendError::Full(event)) => {
                    let remaining: Vec<ProgressEvent> =
                        std::iter::once(event).chain(events).collect();
                    let tx = tx.clone();
                    std::thread::spawn(move || {
                        for event in remaining {
                            let _ = tx.blocking_send(event);
                        }
                    });
                    break;
                }
                Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => break,
            }
        }
    }
}

/// 单文件下载协调状态。
///
/// 同一 token + fileId 的并发/重试 Range 流共享一个任务标识与字节覆盖，避免每个分片
/// 都新建并取消一条任务；纯分片流未收到整包/`bytes=0-` 请求时不发任务事件。
#[derive(Debug)]
pub struct SingleFileDownload {
    batch_id: String,
    map_key: SingleDownloadKey,
    total_len: u64,
    file_id: String,
    ip: String,
    user_agent: Option<String>,
    files: Vec<AdapterFileDto>,
    event_tx: Option<mpsc::Sender<ProgressEvent>>,
    cancel: Arc<AtomicBool>,
    cancel_notify: Notify,
    state: Mutex<SingleFileState>,
    /// 串行化本 tracker 的异步事件发送，保持 Started→Progress/FileDone→Ended 顺序。
    send_lock: tokio::sync::Mutex<()>,
}

#[derive(Debug)]
struct SingleFileState {
    coverage: Vec<(u64, u64)>,
    covered_bytes: u64,
    active_streams: usize,
    started: bool,
    ended: bool,
    cancelled: bool,
    failure: Option<String>,
    last_stream_error: Option<String>,
    idle_generation: u64,
    reported_sent: u64,
    reported_done: bool,
    last_report_at: Option<Instant>,
    pending_events: VecDeque<ProgressEvent>,
}

impl SingleFileDownload {
    fn new(
        batch_id: String,
        map_key: SingleDownloadKey,
        ip: String,
        file_id: String,
        file: AdapterFileDto,
        total_len: u64,
        event_tx: Option<mpsc::Sender<ProgressEvent>>,
    ) -> Self {
        Self {
            batch_id,
            map_key,
            total_len,
            file_id,
            ip,
            user_agent: None,
            files: vec![file],
            event_tx,
            cancel: Arc::new(AtomicBool::new(false)),
            cancel_notify: Notify::new(),
            state: Mutex::new(SingleFileState {
                coverage: Vec::new(),
                covered_bytes: 0,
                active_streams: 0,
                started: false,
                ended: false,
                cancelled: false,
                failure: None,
                last_stream_error: None,
                idle_generation: 0,
                reported_sent: 0,
                reported_done: false,
                last_report_at: None,
                pending_events: VecDeque::new(),
            }),
            send_lock: tokio::sync::Mutex::new(()),
        }
    }

    pub(crate) fn batch_id(&self) -> &str {
        &self.batch_id
    }

    fn map_key(&self) -> SingleDownloadKey {
        self.map_key.clone()
    }

    fn cancel_flag(&self) -> Arc<AtomicBool> {
        Arc::clone(&self.cancel)
    }

    /// 以异步方式按 FIFO 排空待发事件：锁只覆盖入队/取出，发送在锁外 await。
    async fn flush_events_async(&self) {
        let Some(tx) = &self.event_tx else {
            let mut state = lock(&self.state);
            state.pending_events.clear();
            return;
        };
        let _guard = self.send_lock.lock().await;
        loop {
            let event = {
                let mut state = lock(&self.state);
                state.pending_events.pop_front()
            };
            let Some(event) = event else {
                return;
            };
            if tx.send(event).await.is_err() {
                let mut state = lock(&self.state);
                state.pending_events.clear();
                return;
            }
        }
    }

    /// 尝试登记一条新流并复用当前任务状态；已终态/已取消时返回 false 由调用方新建 tracker。
    fn try_register_stream(&self, full_stream: bool) -> bool {
        let mut state = lock(&self.state);
        if state.ended || state.cancelled {
            return false;
        }
        state.active_streams = state.active_streams.saturating_add(1);
        state.idle_generation = state.idle_generation.wrapping_add(1);
        if full_stream && !state.started {
            state.started = true;
            let now = Instant::now();
            let total = self.total_len;
            let mut events: Vec<ProgressEvent> = vec![ProgressEvent::DownloadStarted {
                batch_id: self.batch_id.clone(),
                ip: self.ip.clone(),
                user_agent: self.user_agent.clone(),
                files: self.files.clone(),
            }];
            if total > 0 {
                let complete = state.covered_bytes >= total;
                if state.covered_bytes > state.reported_sent
                    && (state.reported_sent == 0
                        || complete
                        || state
                            .last_report_at
                            .map(|last| now.duration_since(last) >= ProgressThrottle::MIN_INTERVAL)
                            .unwrap_or(true))
                {
                    state.reported_sent = state.covered_bytes;
                    state.last_report_at = Some(now);
                    events.push(ProgressEvent::DownloadProgress {
                        batch_id: self.batch_id.clone(),
                        file_id: self.file_id.clone(),
                        sent_bytes: state.covered_bytes,
                        total_bytes: total,
                    });
                }
                if complete && !state.reported_done {
                    if state.reported_sent < total {
                        state.reported_sent = total;
                        state.last_report_at = Some(now);
                        events.push(ProgressEvent::DownloadProgress {
                            batch_id: self.batch_id.clone(),
                            file_id: self.file_id.clone(),
                            sent_bytes: total,
                            total_bytes: total,
                        });
                    }
                    state.reported_done = true;
                    events.push(ProgressEvent::DownloadFileDone {
                        batch_id: self.batch_id.clone(),
                        file_id: self.file_id.clone(),
                        total_bytes: total,
                    });
                    state.ended = true;
                    events.push(ProgressEvent::DownloadEnded {
                        batch_id: self.batch_id.clone(),
                        outcome: DownloadOutcome::Succeeded,
                        error: None,
                    });
                }
            }
            state.pending_events.extend(events);
        }
        true
    }

    /// 记录本文件响应流已交付的字节区间（按文件全局偏移）。
    async fn note_delivered(&self, offset: u64, len: u64) {
        if len == 0 {
            return;
        }
        let queued = {
            let mut state = lock(&self.state);
            if state.ended {
                return;
            }
            let end = offset.saturating_add(len);
            let start_clamped = offset.min(self.total_len);
            let end_clamped = end.min(self.total_len);
            if start_clamped >= end_clamped {
                return;
            }
            let mut new_covered = state.covered_bytes;
            let new_parts = coverage_add(
                &mut state.coverage,
                &mut new_covered,
                start_clamped,
                end_clamped,
            );
            state.covered_bytes = new_covered;
            if new_parts.is_empty() {
                return;
            }
            if state.started && !state.ended && !state.cancelled {
                let now = Instant::now();
                let total = self.total_len;
                let mut events: Vec<ProgressEvent> = Vec::new();
                let complete = total > 0 && state.covered_bytes >= total;
                if state.covered_bytes > state.reported_sent {
                    let first_or_final = state.reported_sent == 0 || complete;
                    let interval_ready = state
                        .last_report_at
                        .map(|last| now.duration_since(last) >= ProgressThrottle::MIN_INTERVAL)
                        .unwrap_or(true);
                    if first_or_final || interval_ready {
                        state.reported_sent = state.covered_bytes;
                        state.last_report_at = Some(now);
                        events.push(ProgressEvent::DownloadProgress {
                            batch_id: self.batch_id.clone(),
                            file_id: self.file_id.clone(),
                            sent_bytes: state.covered_bytes,
                            total_bytes: total,
                        });
                    }
                }
                if complete && !state.reported_done {
                    if state.reported_sent < total {
                        state.reported_sent = total;
                        state.last_report_at = Some(now);
                        events.push(ProgressEvent::DownloadProgress {
                            batch_id: self.batch_id.clone(),
                            file_id: self.file_id.clone(),
                            sent_bytes: total,
                            total_bytes: total,
                        });
                    }
                    state.reported_done = true;
                    events.push(ProgressEvent::DownloadFileDone {
                        batch_id: self.batch_id.clone(),
                        file_id: self.file_id.clone(),
                        total_bytes: total,
                    });
                    state.ended = true;
                    events.push(ProgressEvent::DownloadEnded {
                        batch_id: self.batch_id.clone(),
                        outcome: DownloadOutcome::Succeeded,
                        error: None,
                    });
                }
                if !events.is_empty() {
                    state.pending_events.extend(events);
                    true
                } else {
                    false
                }
            } else {
                false
            }
        };
        if queued {
            self.flush_events_async().await;
        }
    }

    async fn finish_stream(
        &self,
        outcome: DownloadOutcome,
        error: Option<String>,
    ) -> BatchStreamEnd {
        let (action, queued) = {
            let mut state = lock(&self.state);
            state.active_streams = state.active_streams.saturating_sub(1);
            if outcome == DownloadOutcome::Failed {
                if state.failure.is_none() {
                    state.failure = error.clone();
                }
            } else if let Some(err) = error {
                state.last_stream_error = Some(err);
            }
            if state.ended {
                let action = if state.active_streams == 0 {
                    BatchStreamEnd::Remove
                } else {
                    BatchStreamEnd::None
                };
                (action, false)
            } else if state.cancelled {
                state.ended = true;
                let queued = if state.started {
                    state
                        .pending_events
                        .push_back(ProgressEvent::DownloadEnded {
                            batch_id: self.batch_id.clone(),
                            outcome: DownloadOutcome::Cancelled,
                            error: Some("下载已取消".to_string()),
                        });
                    true
                } else {
                    false
                };
                let action = if state.active_streams == 0 {
                    BatchStreamEnd::Remove
                } else {
                    BatchStreamEnd::None
                };
                (action, queued)
            } else if self.total_len > 0 && state.covered_bytes >= self.total_len {
                if !state.started {
                    let action = if state.active_streams == 0 {
                        state.ended = true;
                        BatchStreamEnd::Remove
                    } else {
                        BatchStreamEnd::None
                    };
                    (action, false)
                } else {
                    let now = Instant::now();
                    let total = self.total_len;
                    let mut events: Vec<ProgressEvent> = Vec::new();
                    if state.reported_sent < total {
                        state.reported_sent = total;
                        state.last_report_at = Some(now);
                        events.push(ProgressEvent::DownloadProgress {
                            batch_id: self.batch_id.clone(),
                            file_id: self.file_id.clone(),
                            sent_bytes: total,
                            total_bytes: total,
                        });
                    }
                    if !state.reported_done {
                        state.reported_done = true;
                        events.push(ProgressEvent::DownloadFileDone {
                            batch_id: self.batch_id.clone(),
                            file_id: self.file_id.clone(),
                            total_bytes: total,
                        });
                    }
                    state.ended = true;
                    events.push(ProgressEvent::DownloadEnded {
                        batch_id: self.batch_id.clone(),
                        outcome: DownloadOutcome::Succeeded,
                        error: None,
                    });
                    state.pending_events.extend(events);
                    let action = if state.active_streams == 0 {
                        BatchStreamEnd::Remove
                    } else {
                        BatchStreamEnd::None
                    };
                    (action, true)
                }
            } else if self.total_len == 0 && state.started && outcome == DownloadOutcome::Succeeded
            {
                // 0 字节文件没有数据块可触发 note_delivered，在流成功结束时补完任务。
                if !state.reported_done {
                    state.reported_done = true;
                    state
                        .pending_events
                        .push_back(ProgressEvent::DownloadFileDone {
                            batch_id: self.batch_id.clone(),
                            file_id: self.file_id.clone(),
                            total_bytes: 0,
                        });
                }
                state.ended = true;
                state
                    .pending_events
                    .push_back(ProgressEvent::DownloadEnded {
                        batch_id: self.batch_id.clone(),
                        outcome: DownloadOutcome::Succeeded,
                        error: None,
                    });
                let action = if state.active_streams == 0 {
                    BatchStreamEnd::Remove
                } else {
                    BatchStreamEnd::None
                };
                (action, true)
            } else if state.active_streams == 0 {
                if !state.started {
                    state.ended = true;
                    (BatchStreamEnd::Remove, false)
                } else if let Some(failure) = state.failure.clone() {
                    state.ended = true;
                    state
                        .pending_events
                        .push_back(ProgressEvent::DownloadEnded {
                            batch_id: self.batch_id.clone(),
                            outcome: DownloadOutcome::Failed,
                            error: Some(failure),
                        });
                    (BatchStreamEnd::Remove, true)
                } else {
                    state.idle_generation = state.idle_generation.wrapping_add(1);
                    (BatchStreamEnd::Idle(state.idle_generation), false)
                }
            } else {
                (BatchStreamEnd::None, false)
            }
        };
        if queued {
            self.flush_events_async().await;
        }
        action
    }

    async fn expire_idle(&self, generation: u64) -> bool {
        let (should_remove, queued) = {
            let mut state = lock(&self.state);
            if state.idle_generation != generation || state.active_streams != 0 || !state.started {
                return false;
            }
            if state.ended {
                return true;
            }
            state.ended = true;
            let (outcome, error) = if state.cancelled {
                (DownloadOutcome::Cancelled, Some("下载已取消".to_string()))
            } else if let Some(failure) = state.failure.clone() {
                (DownloadOutcome::Failed, Some(failure))
            } else {
                (
                    DownloadOutcome::Cancelled,
                    state
                        .last_stream_error
                        .clone()
                        .or_else(|| Some("客户端已断开".to_string())),
                )
            };
            state
                .pending_events
                .push_back(ProgressEvent::DownloadEnded {
                    batch_id: self.batch_id.clone(),
                    outcome,
                    error,
                });
            (true, true)
        };
        if queued {
            self.flush_events_async().await;
        }
        should_remove
    }

    /// 应用取消：置位共享取消标志并唤醒空闲收尾任务；活动流退出时由 finish_stream 收尾。
    pub(crate) fn cancel(&self) {
        {
            let mut state = lock(&self.state);
            self.cancel.store(true, Ordering::SeqCst);
            state.cancelled = true;
        }
        // 先唤醒全部空闲任务，再由 notify_one 留许可，避免旧代次等待者消费通知
        // 导致当前代次空闲任务继续睡满宽限期、取消终态延迟。
        self.cancel_notify.notify_waiters();
        self.cancel_notify.notify_one();
    }
}

/// 半开区间并集增量合并：返回本次新增覆盖的子区间（互不重叠、有序）。
fn coverage_add(
    coverage: &mut Vec<(u64, u64)>,
    covered_bytes: &mut u64,
    start: u64,
    end: u64,
) -> Vec<(u64, u64)> {
    if start >= end {
        return Vec::new();
    }
    let mut pieces: Vec<(u64, u64)> = vec![(start, end)];
    for &(existing_start, existing_end) in coverage.iter() {
        if pieces.is_empty() {
            break;
        }
        let mut next: Vec<(u64, u64)> = Vec::new();
        for (piece_start, piece_end) in pieces {
            if existing_end <= piece_start || existing_start >= piece_end {
                next.push((piece_start, piece_end));
                continue;
            }
            if piece_start < existing_start {
                next.push((piece_start, existing_start));
            }
            if piece_end > existing_end {
                next.push((existing_end, piece_end));
            }
        }
        pieces = next;
    }
    if pieces.is_empty() {
        return Vec::new();
    }
    for &(piece_start, piece_end) in pieces.iter() {
        *covered_bytes = covered_bytes.saturating_add(piece_end - piece_start);
    }
    coverage.extend_from_slice(&pieces);
    coverage.sort_unstable();
    let mut merged: Vec<(u64, u64)> = Vec::with_capacity(coverage.len());
    for (interval_start, interval_end) in coverage.drain(..) {
        if let Some(last) = merged.last_mut() {
            if interval_start <= last.1 {
                if interval_end > last.1 {
                    last.1 = interval_end;
                }
                continue;
            }
        }
        merged.push((interval_start, interval_end));
    }
    *coverage = merged;
    pieces
}

/// 单文件下载协调表键：`(token, fileId, 尝试标识)`。
///
/// 页面每次触发单文件下载会生成新的 `dl` 尝试标识；浏览器/下载管理器重试同一 URL
/// 携带相同标识，应用取消后可按该键拒绝旧尝试，而重新点击下载使用新键正常开始。
pub type SingleDownloadKey = (String, String, String);

/// 单文件下载协调表类型：键 → tracker。
pub type SingleDownloadMap = HashMap<SingleDownloadKey, Arc<SingleFileDownload>>;

/// 服务共享状态（调用方持锁；`caps` 展示字段由生产方维护，
/// `has_download`/`file_revision` 在 `/caps` 应答时以文件表为准）。
#[derive(Clone, Debug, Default)]
pub struct WebServiceState {
    /// 能力快照展示字段（`upload_enabled`/`share_state`/`https_hint`）。
    pub caps: Arc<Mutex<CapsSnapshot>>,
    /// 本机别名（文件表响应携带，供浏览器页展示）。
    pub alias: Arc<Mutex<String>>,
    /// 当前分享标识（一分享多任务的外键）。
    pub share_id: Arc<Mutex<String>>,
    /// 本次访问码（`None`/空串表示免访问码）。
    pub expected_pin: Arc<Mutex<Option<String>>>,
    /// 二维码/URL 能力令牌（`None` 表示不启用能力门禁）。
    pub capability: Arc<Mutex<Option<String>>>,
    /// 已授权的浏览器 Cookie token → 客户端绑定（访问码）。
    pub auth_sessions: Arc<Mutex<HashMap<String, ClientBinding>>>,
    /// 能力令牌换取的浏览器 Cookie token → 客户端绑定（IP/UA 绑定）。
    pub cap_sessions: Arc<Mutex<HashMap<String, ClientBinding>>>,
    /// 微信内置浏览器 → 系统浏览器的短期交接令牌（单次、同 IP）。
    pub handoffs: Arc<Mutex<HashMap<String, HandoffToken>>>,
    /// 当前分享文件表（换表版本号单调增）。
    pub files: Arc<Mutex<SharedFileTable>>,
    /// 文件展示顺序（与 ArkTS 待发送文件列表一致；仅用于浏览器列表排序，不参与内容定位）。
    pub file_order: Arc<Mutex<Vec<String>>>,
    /// 被删文件的保留区（宽限内已建会话仍可下）。
    pub retained: Arc<Mutex<HashMap<String, RetainedFile>>>,
    /// 下载会话表。
    pub sessions: Arc<Mutex<SessionStore>>,
    /// 上传会话表（每客户端独立 token 槽）。
    pub uploads: Arc<Mutex<UploadStore>>,
    /// 上传写入目录（测试用临时目录；生产接线时 ArkTS 指定接收目录）。
    pub upload_dir: Arc<Mutex<std::path::PathBuf>>,
    /// 访问码错误计数（IP → 窗口内次数与起点）。
    pub pin_attempts: Arc<Mutex<HashMap<IpAddr, PinAttempt>>>,
    /// 进度事件出口（`None` 时不发射，纯传输）。
    pub progress_tx: Option<mpsc::Sender<ProgressEvent>>,
    /// 文件表变化广播（浏览器 SSE 订阅；`None` 时不提供推送，兼容测试）。
    pub file_events: Option<tokio::sync::broadcast::Sender<FileTableChange>>,
    /// 上传会话结束广播（浏览器 SSE 订阅；携带浏览器 token）。
    pub session_events: Option<tokio::sync::broadcast::Sender<String>>,
    /// 多选下载待下载批次（POST 登记；GET 可重复下发，TTL 过期清理）。
    pub pending_batches: Arc<Mutex<HashMap<String, PendingZipBatch>>>,
    /// 活动下载批次的取消标志（应用取消时置位）。
    pub active_batches: Arc<Mutex<HashMap<String, Arc<AtomicBool>>>>,
    /// ZIP 下载批次协调状态（同批次并发/重试 Range 流共享，按字节覆盖统一判定终态）。
    pub zip_batches: Arc<Mutex<HashMap<String, Arc<BatchDownload>>>>,
    /// 单文件下载协调状态（同 token+fileId+尝试标识的并发/重试 Range 流共享）。
    pub single_downloads: Arc<Mutex<SingleDownloadMap>>,
    /// 单文件下载取消墓碑：旧尝试标识 → 到期时刻；应用取消后拒绝其重试，避免继续下发。
    pub cancelled_single: Arc<Mutex<HashMap<SingleDownloadKey, Instant>>>,
    /// 上传页关闭宽限：token → 到期时刻；上传进度会移除。
    pub closing: Arc<Mutex<HashMap<String, Instant>>>,
    /// 能力快照变更广播（上传入口开关等；SSE 通知页面刷新 caps）。
    pub caps_events: Option<tokio::sync::broadcast::Sender<()>>,
    /// 服务硬停止/重启时通知已建立连接退出（旧连接不得继续用旧状态应答）。
    pub shutdown: Arc<ShutdownSignal>,
}

impl WebServiceState {
    /// 向浏览器广播上传会话结束与原因码（页面据此展示具体失败提示）。
    pub fn broadcast_session_end(&self, token: &str, reason: UploadEndReason) {
        if let Some(tx) = &self.session_events {
            let payload = serde_json::json!({
                "token": token,
                "reason": reason.as_str(),
            });
            let _ = tx.send(payload.to_string());
        }
    }

    /// 就地换表：版本号 +1；被删条目转入保留区（宽限后释放）；
    /// 同时计算新增/删除/变更摘要供浏览器 SSE 使用。
    pub fn update_files(&self, next: HashMap<String, SharedFile>) {
        let now = Instant::now();
        let deadline = now + RETAIN_GRACE;
        let change = {
            let mut files = lock(&self.files);
            let old = files.files.clone();
            let added: Vec<AdapterFileDto> = next
                .iter()
                .filter(|(id, _)| !old.contains_key(*id))
                .map(|(_, entry)| adapter_file_dto(&entry.file))
                .collect();
            let changed: Vec<String> = next
                .iter()
                .filter(|(id, entry)| {
                    old.get(*id).is_some_and(|previous| {
                        previous.file.file_name != entry.file.file_name
                            || previous.file.size != entry.file.size
                            || previous.file.file_type != entry.file.file_type
                    })
                })
                .map(|(id, _)| id.clone())
                .collect();
            let removed_ids: Vec<String> = old
                .keys()
                .filter(|id| !next.contains_key(*id))
                .cloned()
                .collect();
            let removed = files.replace(next);
            let change = FileTableChange {
                revision: files.revision,
                added,
                removed: removed_ids,
                changed,
            };
            (change, removed)
        };
        let mut retained = lock(&self.retained);
        retained.retain(|_, entry| entry.deadline > now);
        for file in change.1 {
            // ArkTS 在 native 调用返回后立即关闭旧句柄：保留区必须先
            // dup 一份私有 fd，否则宽限期内按旧表下载会读到已关闭/被复用的 fd。
            let Some(source) = file.source.duplicate() else {
                continue;
            };
            let file_id = file.file.id.clone();
            retained.insert(
                file_id,
                RetainedFile {
                    file: SharedFile {
                        file: file.file,
                        source,
                        last_modified_ms: file.last_modified_ms,
                    },
                    deadline,
                },
            );
        }
        if let Some(tx) = &self.file_events {
            let _ = tx.send(change.0);
        }
    }

    /// 停止分享但保留服务进程：清空文件/会话/批次并广播 stopped 状态，
    /// 供已打开的网页立即显示“分享已结束”，也允许短暂内刷新看到结束页。
    pub fn mark_stopped(&self) {
        {
            let mut caps = lock(&self.caps);
            caps.share_state = ShareState::Stopped;
            caps.has_download = false;
            caps.upload_enabled = false;
        }
        {
            let mut files = lock(&self.files);
            files.files.clear();
            files.revision = files.revision.saturating_add(1);
        }
        lock(&self.file_order).clear();
        lock(&self.sessions).sessions.clear();
        lock(&self.pending_batches).clear();
        let active_single = {
            let mut downloads = lock(&self.single_downloads);
            std::mem::take(&mut *downloads)
        };
        for (_, tracker) in active_single {
            tracker.cancel();
        }
        lock(&self.cancelled_single).clear();
        let active = {
            let mut batches = lock(&self.active_batches);
            std::mem::take(&mut *batches)
        };
        for (_, cancel) in active {
            cancel.store(true, Ordering::SeqCst);
        }
        let active_zip = {
            let mut batches = lock(&self.zip_batches);
            std::mem::take(&mut *batches)
        };
        for (_, batch) in active_zip {
            batch.cancel();
        }
        let uploads = lock(&self.uploads).end_all(UploadEndReason::ShareEnded);
        for session in uploads.values() {
            remove_tmp_files(session);
        }
        lock(&self.closing).clear();
        lock(&self.retained).clear();
        if let Some(tx) = &self.caps_events {
            let _ = tx.send(());
        }
    }

    /// 标记上传页面关闭：宽限内没有新上传活动则清理上传会话。
    pub fn mark_page_leave(&self, token: &str, peer: SocketAddr) -> bool {
        let known = {
            let uploads = lock(&self.uploads);
            uploads
                .sessions
                .get(token)
                .map(|session| session.peer_ip == peer.ip().to_string())
                .unwrap_or(false)
        };
        if known {
            lock(&self.closing).insert(token.to_string(), Instant::now() + LEAVE_GRACE);
        }
        known
    }

    /// 打扫保留区、待下载批次与过期下载会话；不发应用事件。
    pub fn sweep_retained(&self, now: Instant) {
        lock(&self.retained).retain(|_, entry| entry.deadline > now);
        lock(&self.pending_batches).retain(|_, batch| batch.expires_at > now);
        lock(&self.cancelled_single).retain(|_, deadline| *deadline > now);
        let expired = lock(&self.sessions).cleanup(now);
        if !expired.is_empty() {
            log::debug!("过期下载会话已清理 count={}", expired.len());
        }
    }

    /// 应用取消指定下载批次/任务：
    /// - ZIP 批次标记冻结计划的取消标志并立即终结协调状态，同 batchId 后续所有 GET 拒绝；
    /// - 单文件任务按 `(token, fileId, dl)` 登记取消墓碑，旧尝试后续 Range 重试拒绝，
    ///   页面重新点击使用新 `dl` 仍可开始新任务。
    pub fn cancel_download_batch(&self, batch_id: &str) -> anyhow::Result<()> {
        let pending_hit = {
            let pending = lock(&self.pending_batches);
            if let Some(entry) = pending.get(batch_id) {
                entry.cancel.store(true, Ordering::SeqCst);
                true
            } else {
                false
            }
        };
        let zip_batch = lock(&self.zip_batches).get(batch_id).cloned();
        if let Some(batch) = zip_batch {
            batch.cancel();
            log::debug!("下载批次已取消 batch={batch_id}");
            return Ok(());
        }
        if pending_hit {
            // 尚未建立协调状态（仅登记/刚取消）：取消标志已置位，下载入口会拒绝。
            log::debug!("下载批次已取消 batch={batch_id}");
            return Ok(());
        }
        let single = {
            // 与 register_single_file_stream 保持锁序：先 single_downloads 再 cancelled_single，
            // 在同一临界区内登记墓碑，避免新请求在取消瞬间替换 tracker 继续下发。
            let downloads = lock(&self.single_downloads);
            if let Some(tracker) = downloads
                .values()
                .find(|tracker| tracker.batch_id() == batch_id)
                .cloned()
            {
                let deadline = Instant::now() + DOWNLOAD_CANCEL_TTL;
                lock(&self.cancelled_single).insert(tracker.map_key(), deadline);
                Some(tracker)
            } else {
                None
            }
        };
        if let Some(tracker) = single {
            tracker.cancel();
            log::debug!("单文件下载任务已取消 batch={batch_id}");
            return Ok(());
        }
        let flag = lock(&self.active_batches)
            .get(batch_id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("下载批次不存在或已结束: {batch_id}"))?;
        flag.store(true, Ordering::Relaxed);
        log::debug!("下载批次已取消 batch={batch_id}");
        Ok(())
    }

    /// 惰性打扫上传侧：返回被终结的完整会话，调用方负责清理
    /// 临时文件并上报 `Finished`（同步函数内不做异步发射）。
    pub fn sweep_uploads(&self, now: Instant) -> Vec<(UploadSession, SessionEndReason)> {
        lock(&self.uploads).sweep(now)
    }

    /// 全量惰性打扫（各请求入口调用）：上传超时终结（清临时文件并上报
    /// `Finished`）+ 保留区过期释放 + 上传关闭宽限 + 待下载批次/浏览器交接令牌过期。
    pub(crate) async fn sweep_all(&self, now: Instant) {
        self.sweep_retained(now);
        lock(&self.handoffs).retain(|_, entry| entry.expires_at > now);
        let closed: Vec<String> = {
            let mut closing = lock(&self.closing);
            let expired: Vec<String> = closing
                .iter()
                .filter(|(_, deadline)| **deadline <= now)
                .map(|(token, _)| token.clone())
                .collect();
            for token in &expired {
                closing.remove(token);
            }
            expired
        };
        for token in closed {
            let upload = { lock(&self.uploads).end(&token, UploadEndReason::PageClosed) };
            if let Some(session) = upload {
                remove_tmp_files(&session);
                self.broadcast_session_end(&token, UploadEndReason::PageClosed);
                self.emit(ProgressEvent::Finished { token }).await;
                log::debug!(
                    "页面关闭宽限期结束，上传会话收尾 token={} ip={}",
                    redact_token(&session.token),
                    session.peer_ip
                );
            }
        }
        for (session, reason) in self.sweep_uploads(now) {
            let end_reason: UploadEndReason = reason.into();
            self.broadcast_session_end(&session.token, end_reason);
            remove_tmp_files(&session);
            self.emit(ProgressEvent::Finished {
                token: session.token.clone(),
            })
            .await;
            let reason_text: &str = match reason {
                SessionEndReason::Declined => "对方拒绝",
                SessionEndReason::PendingTimeout => "等待确认超时",
                SessionEndReason::PeerNoDownload => "对方未开始上传",
                SessionEndReason::PeerIdle => "传输空闲超时",
            };
            log::info!("上传会话超时结束：{reason_text}");
            log::debug!(
                "上传会话超时结束 token={} ip={} 原因={reason_text}",
                redact_token(&session.token),
                session.peer_ip
            );
        }
    }

    /// 当前访问码（空串按未设置处理）。
    fn password(&self) -> Option<String> {
        lock(&self.expected_pin)
            .clone()
            .filter(|pin| !pin.is_empty())
    }

    /// 是否需要访问码。
    pub fn auth_required(&self) -> bool {
        self.password().is_some()
    }

    /// 访问码锁定剩余秒数（用于 429 的 Retry-After；无锁定返回 0）。
    fn pin_retry_after(&self, ip: IpAddr) -> u64 {
        let now = Instant::now();
        let attempts = lock(&self.pin_attempts);
        attempts
            .get(&ip)
            .map(|entry| {
                PIN_ATTEMPT_WINDOW
                    .saturating_sub(now.duration_since(entry.first_at))
                    .as_secs()
                    .max(1)
            })
            .unwrap_or(0)
    }

    /// 是否需要二维码/URL 能力令牌门禁。
    pub fn capability_required(&self) -> bool {
        lock(&self.capability).is_some()
    }

    fn capability_token(&self) -> Option<String> {
        lock(&self.capability).clone()
    }

    /// Cookie 会话是否仍有效且与当前客户端（IP + UA）绑定一致。
    fn cookie_session_valid(
        &self,
        sessions: &Arc<Mutex<HashMap<String, ClientBinding>>>,
        cookie_name: &str,
        headers: &hyper::HeaderMap,
        peer: SocketAddr,
    ) -> bool {
        let Some(token) = cookie_value(headers, cookie_name) else {
            return false;
        };
        let now = Instant::now();
        let ua_hash = user_agent_hash(headers);
        let mut sessions = lock(sessions);
        sessions.retain(|_, binding| binding.expires_at > now);
        sessions
            .get(token)
            .map(|binding| binding.matches(peer.ip(), ua_hash))
            .unwrap_or(false)
    }

    /// 请求是否已通过能力令牌门禁（未启用能力令牌时恒为真）。
    pub fn has_capability(&self, headers: &hyper::HeaderMap, peer: SocketAddr) -> bool {
        if !self.capability_required() {
            return true;
        }
        let cookie_name = capability_cookie_name(is_secure(self));
        self.cookie_session_valid(&self.cap_sessions, cookie_name, headers, peer)
    }

    /// 请求是否已通过访问码门禁（未设置访问码时恒为真）。
    pub fn is_password_authorized(&self, headers: &hyper::HeaderMap, peer: SocketAddr) -> bool {
        if !self.auth_required() {
            return true;
        }
        let cookie_name = auth_cookie_name(is_secure(self));
        self.cookie_session_valid(&self.auth_sessions, cookie_name, headers, peer)
    }

    /// 请求是否通过页面门禁：能力令牌与访问码并列，任一通过即可。
    /// 两者都未启用时放行；只启用其中一种时只认该种门禁。
    pub fn is_authorized(&self, headers: &hyper::HeaderMap, peer: SocketAddr) -> bool {
        if !self.capability_required() && !self.auth_required() {
            return true;
        }
        if self.capability_required() && self.has_capability(headers, peer) {
            return true;
        }
        self.auth_required() && self.is_password_authorized(headers, peer)
    }

    /// 校验二维码/URL 能力令牌并发放绑定当前 IP/UA 的 Cookie token。
    /// 调用方须先确认 `capability_required()`；令牌错误返回 `None`。
    fn exchange_capability(
        &self,
        presented: &str,
        headers: &hyper::HeaderMap,
        peer: SocketAddr,
    ) -> Option<String> {
        let expected = self.capability_token()?;
        if !constant_time_eq(presented.as_bytes(), expected.as_bytes()) {
            return None;
        }
        Some(self.issue_capability_session(headers, peer))
    }

    /// 为当前客户端签发能力 Cookie token（IP + UA 绑定）。
    fn issue_capability_session(&self, headers: &hyper::HeaderMap, peer: SocketAddr) -> String {
        let now = Instant::now();
        let token = uuid::Uuid::new_v4().to_string();
        let mut sessions = lock(&self.cap_sessions);
        sessions.retain(|_, binding| binding.expires_at > now);
        sessions.insert(
            token.clone(),
            ClientBinding {
                peer_ip: peer.ip(),
                ua_hash: user_agent_hash(headers),
                expires_at: now + AUTH_TTL,
            },
        );
        token
    }

    /// 生成微信内置浏览器 → 系统浏览器的短期交接令牌。
    /// `is_copy` 区分页面复制链接与二维码原生交接，两类分别计数，复制令牌不会挤掉原生令牌。
    fn issue_handoff(&self, peer: SocketAddr, is_copy: bool) -> String {
        let now = Instant::now();
        let token = uuid::Uuid::new_v4().to_string();
        let peer_ip = peer.ip();
        let limit = if is_copy {
            MAX_COPY_HANDOFFS_PER_IP
        } else {
            MAX_NATIVE_HANDOFFS_PER_IP
        };
        let mut handoffs = lock(&self.handoffs);
        handoffs.retain(|_, entry| entry.expires_at > now);
        // 同一 IP、同一用途只保留最近若干枚：正常页面复用同一枚，恶意重复调用也不至于无限堆积。
        while handoffs
            .values()
            .filter(|entry| entry.peer_ip == peer_ip && entry.is_copy == is_copy)
            .count()
            >= limit
        {
            let oldest = handoffs
                .iter()
                .filter(|(_, entry)| entry.peer_ip == peer_ip && entry.is_copy == is_copy)
                .min_by_key(|(_, entry)| entry.expires_at)
                .map(|(token, _)| token.clone());
            match oldest {
                Some(token) => {
                    handoffs.remove(&token);
                }
                None => break,
            }
        }
        handoffs.insert(
            token.clone(),
            HandoffToken {
                peer_ip,
                expires_at: now + HANDOFF_TTL,
                is_copy,
            },
        );
        token
    }

    /// 兑换浏览器交接令牌：校验 IP/有效期并原子消费，成功后签发能力 Cookie token。
    /// 令牌不存在、已过期、已使用或 IP 不一致时返回 `None`；错误 IP 不消费令牌。
    fn consume_handoff(
        &self,
        presented: &str,
        headers: &hyper::HeaderMap,
        peer: SocketAddr,
    ) -> Option<String> {
        let now = Instant::now();
        let mut handoffs = lock(&self.handoffs);
        handoffs.retain(|_, entry| entry.expires_at > now);
        let entry = *handoffs.get(presented)?;
        if entry.peer_ip != peer.ip() {
            return None;
        }
        handoffs.remove(presented);
        drop(handoffs);
        Some(self.issue_capability_session(headers, peer))
    }

    /// 校验访问码并发放新的浏览器授权 token（绑定当前 IP/UA）。
    /// 窗口内连续错误达到上限回 429；成功清零。
    fn login(
        &self,
        candidate: &str,
        ip: IpAddr,
        headers: &hyper::HeaderMap,
    ) -> Result<String, StatusCode> {
        let Some(expected) = self.password() else {
            return Ok(String::new());
        };
        let now = Instant::now();
        {
            let mut attempts = lock(&self.pin_attempts);
            let entry = attempts.get(&ip).copied();
            if let Some(entry) = entry {
                if now.duration_since(entry.first_at) < PIN_ATTEMPT_WINDOW
                    && entry.count >= MAX_PIN_ATTEMPTS
                {
                    return Err(StatusCode::TOO_MANY_REQUESTS);
                }
            }
            if !constant_time_eq(candidate.as_bytes(), expected.as_bytes()) {
                let next = match entry {
                    Some(entry) if now.duration_since(entry.first_at) < PIN_ATTEMPT_WINDOW => {
                        PinAttempt {
                            count: entry.count + 1,
                            first_at: entry.first_at,
                        }
                    }
                    _ => PinAttempt {
                        count: 1,
                        first_at: now,
                    },
                };
                attempts.insert(ip, next);
                return Err(StatusCode::UNAUTHORIZED);
            }
            attempts.remove(&ip);
        }
        let token = uuid::Uuid::new_v4().to_string();
        let mut sessions = lock(&self.auth_sessions);
        sessions.retain(|_, binding| binding.expires_at > now);
        sessions.insert(
            token.clone(),
            ClientBinding {
                peer_ip: ip,
                ua_hash: user_agent_hash(headers),
                expires_at: now + AUTH_TTL,
            },
        );
        Ok(token)
    }

    /// 在当前表或保留区内定位内容源，并返回一份可独立消费的副本：
    /// fd 在持锁期间 `dup`，内容源后续被换表/回收也不影响正在进行的响应。
    fn locate_source(&self, file_id: &str, now: Instant) -> Option<FileSource> {
        if let Some(found) = lock(&self.files).files.get(file_id).cloned() {
            return found.source.duplicate();
        }
        let retained = lock(&self.retained);
        if let Some(entry) = retained.get(file_id) {
            if entry.deadline > now {
                return entry.file.source.duplicate();
            }
        }
        None
    }

    /// 判断单文件尝试是否已被应用取消且仍在墓碑有效期内。
    fn is_single_download_cancelled(&self, key: &SingleDownloadKey, now: Instant) -> bool {
        let cancelled = lock(&self.cancelled_single);
        cancelled.get(key).is_some_and(|deadline| *deadline > now)
    }

    /// 登记一条 ZIP 下载流：同批次未终态状态由所有并发/重试流共享；
    /// 已终态/已取消的旧批次状态由新尝试替换，旧流继续持有旧状态自动收尾。
    /// 返回 `None` 表示批次取消标志已置位（应用取消），入口应拒绝且不下发字节。
    fn register_zip_stream(
        &self,
        plan: BatchStreamPlan,
        cancel: Arc<AtomicBool>,
    ) -> Option<Arc<BatchDownload>> {
        let batch_id = plan.batch_id.clone();
        let mut batches = lock(&self.zip_batches);
        if cancel.load(Ordering::SeqCst) {
            return None;
        }
        if let Some(existing) = batches.get(&batch_id).cloned() {
            if existing.can_reuse() {
                if existing.matches_plan(&plan) {
                    existing.register_stream();
                    return Some(existing);
                }
                log::warn!("下载批次计划发生变化，重建协调状态 batch={batch_id}");
            }
        }
        let tracker = Arc::new(BatchDownload::new_with_cancel(
            plan,
            self.progress_tx.clone(),
            cancel,
        ));
        tracker.register_stream();
        batches.insert(batch_id, Arc::clone(&tracker));
        Some(tracker)
    }

    /// 登记单文件下载流：同 token+fileId+尝试标识未终态 tracker 复用，否则新建任务标识；
    /// 命中应用取消墓碑时返回 `None`（旧尝试的自动重试不得继续下发）。
    fn register_single_file_stream(
        &self,
        key: &SingleDownloadKey,
        full_stream: bool,
        peer_ip: &str,
        file: AdapterFileDto,
        total_len: u64,
    ) -> Option<Arc<SingleFileDownload>> {
        let now = Instant::now();
        let mut trackers = lock(&self.single_downloads);
        // 锁序与 cancel_download_batch 一致：single_downloads → cancelled_single。
        if self.is_single_download_cancelled(key, now) {
            return None;
        }
        if let Some(existing) = trackers.get(key).cloned() {
            if existing.try_register_stream(full_stream) {
                return Some(existing);
            }
        }
        let batch_id = uuid::Uuid::new_v4().to_string();
        let tracker = Arc::new(SingleFileDownload::new(
            batch_id,
            key.clone(),
            peer_ip.to_string(),
            key.1.clone(),
            file,
            total_len,
            self.progress_tx.clone(),
        ));
        tracker.try_register_stream(full_stream);
        lock(&self.active_batches).insert(tracker.batch_id.clone(), tracker.cancel_flag());
        trackers.insert(key.clone(), Arc::clone(&tracker));
        Some(tracker)
    }

    /// 刷新上传会话的活动时刻（字节进度）。
    pub fn touch_upload(&self, token: &str) {
        lock(&self.uploads).touch(token, Instant::now());
        lock(&self.closing).remove(token);
    }

    /// 上传会话是否仍存在（取消/回收后用于中止正在写入的请求体）。
    pub fn upload_session_active(&self, token: &str) -> bool {
        lock(&self.uploads).contains(token)
    }

    /// 发射进度事件（无出口时静默跳过）。
    async fn emit(&self, event: ProgressEvent) {
        if let Some(tx) = &self.progress_tx {
            let _ = tx.send(event).await;
        }
    }
}

/// 是否为移动端微信内置浏览器：UA 含 `MicroMessenger`，排除桌面微信。
fn is_wechat_mobile(headers: &hyper::HeaderMap) -> bool {
    let Some(value) = headers.get(hyper::header::USER_AGENT) else {
        return false;
    };
    let Ok(user_agent) = value.to_str() else {
        return false;
    };
    let user_agent = user_agent.to_ascii_lowercase();
    user_agent.contains("micromessenger")
        && !user_agent.contains("windowswechat")
        && !user_agent.contains("macwechat")
}

/// User-Agent 摘要（Cookie 会话的身份绑定因子；缺失按空串参与摘要）。
fn user_agent_hash(headers: &hyper::HeaderMap) -> u64 {
    let user_agent: &str = headers
        .get(hyper::header::USER_AGENT)
        .and_then(|value| value.to_str().ok())
        .unwrap_or("");
    let mut hasher = DefaultHasher::new();
    user_agent.hash(&mut hasher);
    hasher.finish()
}

/// 解析请求 Cookie 中的指定项。
fn cookie_value<'a>(headers: &'a hyper::HeaderMap, name: &str) -> Option<&'a str> {
    for value in headers.get_all(hyper::header::COOKIE) {
        let Ok(text) = value.to_str() else {
            continue;
        };
        for pair in text.split(';') {
            let Some((key, value)) = pair.trim().split_once('=') else {
                continue;
            };
            if key.trim() == name {
                return Some(value.trim());
            }
        }
    }
    None
}

/// 常量时间比较，避免访问码逐字节时序泄漏。
fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    let mut diff: usize = left.len() ^ right.len();
    let length = left.len().min(right.len());
    for index in 0..length {
        diff |= (left[index] ^ right[index]) as usize;
    }
    diff == 0
}

/// 删除上传会话未完成的临时文件，并移除已空的临时目录。
///
/// 文件完成回执、取消、超时、页面关闭、停止服务、换批等终结路径统一
/// 调用；`UploadStore::expire` 直接调用同一清理函数。
///
/// 只删应用保留临时区里的半成品：已完成条目已被改名为最终交付文件，
/// 会话终结不能删除用户已经收到的内容。目录非空说明同目录还有其他
/// 活跃上传，删除失败时保留。
pub(crate) fn remove_tmp_files(session: &UploadSession) {
    cleanup_session_parts(session);
}

/// 在已绑定的监听器上提供 HTTP/1 服务，直到任务被 abort。
pub async fn run_server(listener: TcpListener, state: Arc<WebServiceState>) {
    run_server_with_tls(listener, state, None).await;
}

/// 在已绑定的监听器上提供 HTTP/1 或 HTTPS 服务（TLS acceptor 由运行时按配置构建）。
pub async fn run_server_with_tls(
    listener: TcpListener,
    state: Arc<WebServiceState>,
    tls_acceptor: Option<tokio_rustls::TlsAcceptor>,
) {
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(pair) => pair,
            Err(e) => {
                log::debug!("接受连接失败：{e}");
                continue;
            }
        };
        // 逐连接明细只留 trace：浏览器会并行开多条连接且 SSE 会周期性重连，
        // debug 级会产生日志洪泛（默认 max_level=Debug，trace 不进入日志缓冲）。
        log::trace!("接收到连接：{peer}");
        let acceptor = tls_acceptor.clone();
        let conn_state = Arc::clone(&state);
        tokio::spawn(async move {
            if let Some(acceptor) = acceptor {
                match acceptor.accept(stream).await {
                    Ok(tls_stream) => {
                        serve_io(TokioIo::new(tls_stream), conn_state, peer).await;
                    }
                    Err(e) => {
                        log::debug!("TLS 握手失败：{e}");
                    }
                }
            } else {
                serve_io(TokioIo::new(stream), conn_state, peer).await;
            }
        });
    }
}

/// 在单个连接上跑 hyper HTTP/1（HTTP 与 TLS 共用）。
async fn serve_io<I>(io: TokioIo<I>, state: Arc<WebServiceState>, peer: SocketAddr)
where
    I: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let shutdown = Arc::clone(&state.shutdown);
    let service = service_fn(move |req: Request<Incoming>| {
        let req_state = Arc::clone(&state);
        async move { handle(req, req_state, peer).await }
    });
    let conn = hyper::server::conn::http1::Builder::new().serve_connection(io, service);
    tokio::pin!(conn);
    if shutdown.is_closed() {
        return;
    }
    tokio::select! {
        biased;
        _ = shutdown.wait() => {
            // 硬停止/重启：直接丢弃连接，关闭旧 TCP/SSE，避免浏览器复用旧状态连接。
            log::debug!("旧连接因服务停止而关闭：{peer}");
        }
        result = conn.as_mut() => {
            if let Err(e) = result {
                // 浏览器关闭页面/结束 SSE 时连接会以错误形式收尾，属正常断连：
                // trace 记录（默认 max_level=Debug 不落缓冲），避免周期性日志噪声。
                log::trace!("连接结束：{peer} {e}");
            }
        }
    }
}

/// 路由分发（`Infallible`：未知路径按 404 文本回，不抛错）。
async fn handle(
    req: Request<Incoming>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
) -> Result<Response<BoxBody>, Infallible> {
    let method = req.method().clone();
    let path = req.uri().path().to_string();
    let query = parse_query(req.uri().query().unwrap_or(""));
    // 公开路由：单页壳（含能力令牌换取）、文案与访问码登录本身。其余路由统一走
    // 页面门禁（能力令牌或访问码，任一通过），未授权时返回 401。
    match (method.as_str(), path.as_str()) {
        ("GET", "/") => return Ok(page_response(&state, &req, &query, peer, "/")),
        ("GET", "/upload") => return Ok(page_response(&state, &req, &query, peer, "/upload")),
        ("GET", "/i18n.json") => return Ok(i18n_response(&query)),
        ("POST", "/web/auth") => return Ok(login_response(req, &state, peer).await),
        _ => {}
    }
    if !state.is_authorized(req.headers(), peer) {
        // 浏览器直接打开下载链接时给可刷新的友好错误页；
        // 页面内接口仍用文本，由前端按状态码分流（未授权回访问码页）。
        if method.as_str() == "GET" && path.as_str() == "/web/download" {
            return Ok(download_error_response(
                &req,
                StatusCode::UNAUTHORIZED,
                &web_page_i18n(accept_language(&req)).access_ended_reload,
            ));
        }
        return Ok(text_response(StatusCode::UNAUTHORIZED, "需要访问码"));
    }
    match (method.as_str(), path.as_str()) {
        ("GET", "/caps") => Ok(caps_response(&state)),
        ("POST", "/web/handoff") => Ok(handoff_response(&state, peer)),
        ("GET", "/web/events") => Ok(events_response(&state)),
        // 上传地址与下载地址同页（单页按 caps 条件渲染两段）：`/upload`
        // 打开即定位上传段，浏览器扫上传码直达。
        ("POST", "/web/prepare-download") => {
            let user_agent = req
                .headers()
                .get("user-agent")
                .and_then(|v| v.to_str().ok())
                .map(str::to_string);
            let host = req
                .headers()
                .get(hyper::header::HOST)
                .and_then(|v| v.to_str().ok())
                .map(str::to_string);
            Ok(prepare_download(&query, state, peer, user_agent, host).await)
        }
        ("GET", "/web/download") => Ok(start_download(&req, &query, state, peer).await),
        ("POST", "/web/download-batch") => {
            let body = read_body_capped(req.into_body(), 64 * 1024).await;
            match body {
                Ok(bytes) => Ok(prepare_download_batch(&bytes, &query, state, peer).await),
                Err(_) => Ok(text_response(StatusCode::BAD_REQUEST, "请求体过大")),
            }
        }
        ("GET", "/web/download-batch") => Ok(download_batch(&req, &query, state, peer).await),
        ("POST", "/web/prepare-upload") => {
            let user_agent = req
                .headers()
                .get("user-agent")
                .and_then(|v| v.to_str().ok())
                .map(str::to_string);
            Ok(prepare_upload(req.into_body(), &query, state, peer, user_agent).await)
        }
        ("POST", "/web/upload") => Ok(receive_upload(req, &query, state, peer).await),
        ("GET", "/web/upload-status") => Ok(upload_status_response(&query, &state, peer)),
        ("POST", "/web/finish") => Ok(finish_session(&query, state, peer).await),
        ("POST", "/web/leave") => Ok(leave_response(&query, &state, peer)),
        _ => Ok(text_response(StatusCode::NOT_FOUND, "未知路径")),
    }
}

/// `POST /web/auth`：校验访问码并下发 HttpOnly Cookie。
/// 访问码正确后单页直接进入；错误 401、窗口内错误过多 429。
async fn login_response(
    req: Request<Incoming>,
    state: &WebServiceState,
    peer: SocketAddr,
) -> Response<BoxBody> {
    #[derive(serde::Deserialize)]
    struct LoginBody {
        #[serde(default)]
        password: String,
    }
    // 访问码是独立入口：无令牌地址（仅含 host/port，书签/手动输入）可直接提交访问码，
    // 不必先持能力 Cookie；错误次数仍按 IP 限速。
    let headers = req.headers().clone();
    let raw = match read_body_capped(req.into_body(), 16 * 1024).await {
        Ok(raw) => raw,
        Err(_) => return text_response(StatusCode::BAD_REQUEST, "请求体过大"),
    };
    let body: LoginBody = match serde_json::from_slice(&raw) {
        Ok(body) => body,
        Err(_) => return text_response(StatusCode::BAD_REQUEST, "请求体不是合法 JSON"),
    };
    match state.login(&body.password, peer.ip(), &headers) {
        Ok(token) => {
            log::debug!(
                "访问码登录成功 ip={} host={}",
                peer.ip(),
                headers
                    .get(hyper::header::HOST)
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("")
            );
            let secure = is_secure(state);
            let cookie = cookie_header(auth_cookie_name(secure), &token, secure);
            let mut response = json_response(StatusCode::OK, "{\"ok\":true}");
            if let Ok(value) = hyper::header::HeaderValue::from_str(&cookie) {
                response
                    .headers_mut()
                    .insert(hyper::header::SET_COOKIE, value);
            }
            response
        }
        Err(StatusCode::TOO_MANY_REQUESTS) => {
            let retry_after = state.pin_retry_after(peer.ip()).max(1);
            let mut response = text_response(StatusCode::TOO_MANY_REQUESTS, "尝试次数过多");
            if let Ok(value) = hyper::header::HeaderValue::from_str(&retry_after.to_string()) {
                response
                    .headers_mut()
                    .insert(hyper::header::RETRY_AFTER, value);
            }
            response
        }
        Err(_) => {
            log::warn!("访问码错误 ip={}", peer.ip());
            text_response(StatusCode::UNAUTHORIZED, "访问码错误")
        }
    }
}

/// 当前连接是否使用 HTTPS（决定 Cookie 是否带 `Secure`）。
fn is_secure(state: &WebServiceState) -> bool {
    lock(&state.caps).https_hint
}

/// 当前协议使用的访问码 Cookie 名。
fn auth_cookie_name(secure: bool) -> &'static str {
    if secure {
        AUTH_COOKIE_HTTPS
    } else {
        AUTH_COOKIE
    }
}

/// 当前协议使用的能力令牌 Cookie 名。
fn capability_cookie_name(secure: bool) -> &'static str {
    if secure {
        CAPABILITY_COOKIE_HTTPS
    } else {
        CAPABILITY_COOKIE
    }
}

/// 构造 HttpOnly Cookie 头。
fn cookie_header(name: &str, token: &str, secure: bool) -> String {
    let secure_flag: &str = if secure { "; Secure" } else { "" };
    format!(
        "{name}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age={}{secure_flag}",
        AUTH_TTL.as_secs()
    )
}

/// `POST /web/leave?token=`：上传页面关闭信号，为命中的上传会话进入关闭宽限。
/// 宽限内无上传状态查询或字节进度续期时结束上传会话；刷新后继续查询
/// `/web/upload-status` 可取消关闭。下载会话没有 leave/心跳，按绝对 TTL 过期。
fn leave_response(
    query: &HashMap<String, String>,
    state: &WebServiceState,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let Some(token) = query.get("token") else {
        return text_response(StatusCode::BAD_REQUEST, "缺少 token");
    };
    if state.mark_page_leave(token, peer) {
        log::debug!(
            "页面关闭信号 token={} ip={}",
            redact_token(token),
            peer.ip()
        );
        json_response(StatusCode::OK, "{\"ok\":true}")
    } else {
        log::debug!(
            "页面关闭信号命中未知会话 token={} ip={}",
            redact_token(token),
            peer.ip()
        );
        text_response(StatusCode::NOT_FOUND, "会话已失效")
    }
}

/// 单页/上传页：二维码能力令牌与访问码是并列入口。
/// 带令牌时换取 HttpOnly Cookie；无令牌地址在设置了访问码时渲染访问码页，
/// 未设置访问码时给出「请扫码」提示页。微信内扫码还会下发短期浏览器交接令牌，
/// 供系统浏览器打开时免访问码进入。
fn page_response(
    state: &WebServiceState,
    req: &Request<Incoming>,
    query: &HashMap<String, String>,
    peer: SocketAddr,
    path: &'static str,
) -> Response<BoxBody> {
    let wechat = is_wechat_mobile(req.headers());
    // 微信页面上的 h 参数只给系统浏览器兑换，微信自身不消费；这样「在浏览器打开」
    // 仍带着令牌。浏览器兑换成功即换发能力 Cookie 并回到干净地址；失效时回退访问码。
    if let Some(presented) = query.get("h") {
        if !wechat {
            if let Some(token) = state.consume_handoff(presented, req.headers(), peer) {
                let secure = is_secure(state);
                let cookie = cookie_header(capability_cookie_name(secure), &token, secure);
                return redirect_with_cookie(path, &cookie);
            }
            log::debug!("浏览器交接令牌无效或已使用 ip={}", peer.ip());
        }
    }
    if state.capability_required() {
        if let Some(presented) = query.get("t") {
            match state.exchange_capability(presented, req.headers(), peer) {
                Some(token) => {
                    let secure = is_secure(state);
                    let cookie = cookie_header(capability_cookie_name(secure), &token, secure);
                    if wechat {
                        // 微信 WebView 与系统浏览器不共享 Cookie：把二维码授权换成
                        // 短期交接令牌留在地址栏，供「在浏览器打开」携带兑换。
                        let handoff = state.issue_handoff(peer, false);
                        let location = format!("{path}?h={handoff}");
                        return redirect_with_cookie(&location, &cookie);
                    }
                    return redirect_with_cookie(path, &cookie);
                }
                None => {
                    log::debug!("能力令牌无效 ip={}", peer.ip());
                    let i18n = web_page_i18n(accept_language(req));
                    return friendly_error_page(
                        req,
                        StatusCode::FORBIDDEN,
                        &i18n.access_link_invalid,
                        None,
                    );
                }
            }
        }
        if !state.has_capability(req.headers(), peer) && !state.auth_required() {
            let i18n = web_page_i18n(accept_language(req));
            return friendly_error_page(
                req,
                StatusCode::FORBIDDEN,
                &i18n.access_link_required,
                None,
            );
        }
    }
    // 页面真正渲染时记录一次：公开路由本身不打日志，扫码设备是否到达只能在此处确认。
    log::debug!(
        "页面打开 ip={} host={} path={} ua={}",
        peer.ip(),
        req.headers()
            .get(hyper::header::HOST)
            .and_then(|v| v.to_str().ok())
            .unwrap_or(""),
        path,
        req.headers()
            .get("user-agent")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
    );
    html_response(state, req, peer)
}

/// 能力/交接令牌换取成功：带 Cookie 重定向。
/// 普通浏览器回到干净地址，避免长期令牌停留在地址栏；微信 WebView 回到带短期
/// 交接令牌的地址，供「在浏览器打开」携带兑换，令牌 5 分钟、单次、同 IP。
fn redirect_with_cookie(path: &str, cookie: &str) -> Response<BoxBody> {
    let mut response = full_response(StatusCode::FOUND, "text/plain; charset=utf-8", "");
    if let Ok(value) = hyper::header::HeaderValue::from_str(path) {
        response
            .headers_mut()
            .insert(hyper::header::LOCATION, value);
    }
    if let Ok(value) = hyper::header::HeaderValue::from_str(cookie) {
        response
            .headers_mut()
            .insert(hyper::header::SET_COOKIE, value);
    }
    response
}

/// 单页 HTML：按当前请求是否已通过页面门禁注入 `data-auth`。
/// 持能力 Cookie 即视为已通过（扫码免访问码）；否则设置了访问码时展示访问码页。
fn html_response(
    state: &WebServiceState,
    req: &Request<Incoming>,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let capability_passed =
        state.capability_required() && state.has_capability(req.headers(), peer);
    let locked = state.auth_required()
        && !state.is_password_authorized(req.headers(), peer)
        && !capability_passed;
    let body = SINGLE_HTML.replace("{{AUTH_STATE}}", if locked { "locked" } else { "open" });
    html_full_response(StatusCode::OK, &body)
}

/// `GET /web/events`：单页 SSE。先发当前文件表版本，随后推送换表版本号、
/// 上传入口开关变更（caps）与会话结束事件；页面据此即时刷新，不必高频轮询。
fn events_response(state: &WebServiceState) -> Response<BoxBody> {
    let Some(tx) = &state.file_events else {
        return text_response(StatusCode::NOT_IMPLEMENTED, "推送未启用");
    };
    let rx = tx.subscribe();
    let initial = FileTableChange {
        revision: lock(&state.files).revision,
        added: Vec::new(),
        removed: Vec::new(),
        changed: Vec::new(),
    };
    let interval = tokio::time::interval(Duration::from_secs(25));
    let file_stream = futures_util::stream::unfold(
        (rx, interval, Some(initial)),
        |(mut rx, mut interval, initial)| async move {
            if let Some(initial) = initial {
                // `retry` 让浏览器（尤其 Safari）在断线后按固定短间隔重连；
                // 单页实例同时负责在 CLOSED 状态下显式重建，形成双重保障。
                let chunk = format!(
                    "retry: 3000\ndata: {}\n\n",
                    serde_json::to_string(&initial).unwrap_or_else(|_| "{}".to_string())
                );
                return Some((
                    Ok::<_, std::io::Error>(Frame::data(Bytes::from(chunk))),
                    (rx, interval, None),
                ));
            }
            loop {
                tokio::select! {
                    result = rx.recv() => match result {
                        Ok(change) => {
                            let chunk = format!(
                                "data: {}\n\n",
                                serde_json::to_string(&change).unwrap_or_else(|_| "{}".to_string())
                            );
                            return Some((
                                Ok::<_, std::io::Error>(Frame::data(Bytes::from(chunk))),
                                (rx, interval, None),
                            ));
                        }
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => return None,
                    },
                    _ = interval.tick() => {
                        // 命名事件而非注释帧：页面可据此判断连接仍然存活（注释帧不触发 JS 事件）。
                        return Some((
                            Ok::<_, std::io::Error>(Frame::data(Bytes::from_static(
                                b"event: ping\ndata: {}\n\n",
                            ))),
                            (rx, interval, None),
                        ));
                    }
                }
            }
        },
    );
    let (dummy_tx, dummy_rx) = tokio::sync::broadcast::channel::<String>(1);
    drop(dummy_tx);
    let session_rx = state
        .session_events
        .as_ref()
        .map(|tx| tx.subscribe())
        .unwrap_or(dummy_rx);
    let session_stream = futures_util::stream::unfold(session_rx, |mut rx| async move {
        loop {
            match rx.recv().await {
                Ok(token) => {
                    let chunk = format!("event: session-end\ndata: {token}\n\n");
                    return Some((Ok::<_, std::io::Error>(Frame::data(Bytes::from(chunk))), rx));
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return None,
            }
        }
    });
    // 能力快照变更（上传入口开关等）：页面收到后重新拉 /caps。
    let (dummy_caps_tx, dummy_caps_rx) = tokio::sync::broadcast::channel::<()>(1);
    drop(dummy_caps_tx);
    let caps_rx = state
        .caps_events
        .as_ref()
        .map(|tx| tx.subscribe())
        .unwrap_or(dummy_caps_rx);
    let caps_stream = futures_util::stream::unfold(caps_rx, |mut rx| async move {
        loop {
            match rx.recv().await {
                Ok(()) => {
                    return Some((
                        Ok::<_, std::io::Error>(Frame::data(Bytes::from_static(
                            b"event: caps\ndata: refresh\n\n",
                        ))),
                        rx,
                    ));
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return None,
            }
        }
    });
    let body = http_body_util::StreamBody::new(futures_util::stream::select(
        futures_util::stream::select(file_stream, session_stream),
        caps_stream,
    ));
    let mut response = Response::new(body.boxed());
    let headers = response.headers_mut();
    headers.insert(
        CONTENT_TYPE,
        hyper::header::HeaderValue::from_static("text/event-stream"),
    );
    // no-cache 与 no-store 同时发送：部分 Safari 版本对 SSE 只认 no-cache。
    headers.insert(
        CACHE_CONTROL,
        hyper::header::HeaderValue::from_static("no-cache, no-store"),
    );
    headers.insert(
        hyper::header::CONNECTION,
        hyper::header::HeaderValue::from_static("keep-alive"),
    );
    response
}

/// `GET /caps`：只读快照，无副作用（不建会话、不碰决策通道）；
/// `has_download` 与 `file_revision` 以文件表实时值为准。
fn caps_response(state: &WebServiceState) -> Response<BoxBody> {
    let mut snapshot: CapsSnapshot = lock(&state.caps).clone();
    snapshot.share_id = lock(&state.share_id).clone();
    let files = lock(&state.files);
    snapshot.has_download = !files.files.is_empty();
    snapshot.file_revision = files.revision;
    let body: String = serde_json::to_string(&snapshot).unwrap_or_else(|_| "{}".to_string());
    json_response(StatusCode::OK, &body)
}

/// `POST /web/handoff`：为已授权页面生成一条短期浏览器交接令牌。
/// 微信页面可先取得链接再复制到系统浏览器，不依赖微信菜单保留 URL 参数。
fn handoff_response(state: &WebServiceState, peer: SocketAddr) -> Response<BoxBody> {
    let token = state.issue_handoff(peer, true);
    let body = serde_json::json!({ "token": token }).to_string();
    json_response(StatusCode::OK, &body)
}

/// `GET /i18n.json?lang=`：单页文案（无参回退简体中文）。
fn i18n_response(query: &HashMap<String, String>) -> Response<BoxBody> {
    let locale: &str = query.get("lang").map(String::as_str).unwrap_or("");
    let body: String =
        serde_json::to_string(&web_page_i18n(locale)).unwrap_or_else(|_| "{}".to_string());
    json_response(StatusCode::OK, &body)
}

/// 文件表响应体（token 会话建立/复用时下发）。
#[derive(serde::Serialize)]
struct FileListResponse {
    token: String,
    #[serde(rename = "shareId")]
    share_id: String,
    revision: u64,
    alias: String,
    files: HashMap<String, localsend::model::transfer::FileDto>,
    /// 文件展示顺序（与 ArkTS 待发送文件列表一致；浏览器据此渲染列表）。
    #[serde(rename = "fileOrder")]
    file_order: Vec<String>,
}

/// `POST /web/prepare-download?token=`：
/// - token 有效（同 IP）→ 刷新文件表快照后直接回表；
/// - 否则新建 token 会话并冻结当前文件表快照（不等待应用确认）。
///
/// 分享停止或无可下载文件时回 404（不建会话）；token 归属 IP 不符回 403。
async fn prepare_download(
    query: &HashMap<String, String>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
    user_agent: Option<String>,
    host: Option<String>,
) -> Response<BoxBody> {
    let now = Instant::now();
    state.sweep_all(now).await;
    // 分享停止或无可下载文件：不建会话。
    if lock(&state.caps).share_state == ShareState::Stopped {
        log::debug!("分享已结束，拒绝新建下载会话 ip={}", peer.ip());
        return text_response(StatusCode::NOT_FOUND, "分享已结束");
    }
    if lock(&state.files).files.is_empty() {
        log::debug!("无可下载文件，拒绝新建下载会话 ip={}", peer.ip());
        return text_response(StatusCode::NOT_FOUND, "分享无可下载文件");
    }
    // 无门禁时直接放行并告警；下载会话创建无需应用确认，上传待确认流程由 upload 会话处理。
    if !state.auth_required() && !state.capability_required() {
        log::warn!("未启用访问门禁，测试/旧调用直接放行");
    }
    let peer_ip: String = peer.ip().to_string();
    if let Some(token) = query.get("token") {
        let (revision, offered) = current_offered(&state);
        let mut session_error: Option<Response<BoxBody>> = None;
        {
            let order = current_order(&state, &offered);
            let mut sessions = lock(&state.sessions);
            match sessions.sessions.get_mut(token) {
                Some(session) if session.peer_ip == peer_ip => {
                    // 页面点击下载前会 prepare：刷新快照并下发当前文件表。
                    session.offered_files = offered;
                    session.offer_order = order;
                    session.file_revision = revision;
                    session.last_used = now;
                }
                Some(_) => {
                    log::warn!("下载会话归属校验失败 ip={}", peer_ip);
                    session_error = Some(text_response(StatusCode::FORBIDDEN, "无效 token"));
                }
                None => {}
            }
        }
        if let Some(error) = session_error {
            return error;
        }
        if lock(&state.sessions).contains(token) {
            return file_list_response(&state, token);
        }
    }
    // 新建 token：冻结当前文件表；不产生应用任务。
    let token: String = uuid::Uuid::new_v4().to_string();
    let (revision, offered) = current_offered(&state);
    let order = current_order(&state, &offered);
    let file_count = offered.len();
    {
        let mut sessions = lock(&state.sessions);
        sessions.insert(TokenSession {
            token: token.clone(),
            share_id: lock(&state.share_id).clone(),
            peer_ip: peer_ip.clone(),
            user_agent: user_agent.clone(),
            created_at: now,
            last_used: now,
            offered_files: offered,
            offer_order: order,
            file_revision: revision,
        });
    }
    log::debug!(
        "下载会话建立 ip={} host={} files={} ua={}",
        peer_ip,
        host.as_deref().unwrap_or(""),
        file_count,
        user_agent.as_deref().unwrap_or("")
    );
    state
        .emit(ProgressEvent::WebAccess {
            ip: peer_ip,
            user_agent,
            file_count,
        })
        .await;
    file_list_response(&state, &token)
}

/// 当前文件表 → 会话快照（版本号与文件清单一次性取出）。
fn current_offered(state: &WebServiceState) -> (u64, HashMap<String, OfferedFile>) {
    let files = lock(&state.files);
    let mut offered: HashMap<String, OfferedFile> = HashMap::new();
    for (id, entry) in files.files.iter() {
        offered.insert(
            id.clone(),
            OfferedFile {
                file_id: id.clone(),
                file_revision: files.revision,
                file: entry.file.clone(),
                last_modified_ms: entry.last_modified_ms,
            },
        );
    }
    (files.revision, offered)
}

/// 当前展示顺序：按 ArkTS 下发的顺序过滤出快照内文件；未提供顺序时按文件名回退。
fn current_order(state: &WebServiceState, offered: &HashMap<String, OfferedFile>) -> Vec<String> {
    let configured = lock(&state.file_order);
    let mut result: Vec<String> = Vec::new();
    let mut seen: HashMap<String, bool> = HashMap::new();
    for id in configured.iter() {
        if offered.contains_key(id) && !seen.contains_key(id) {
            seen.insert(id.clone(), true);
            result.push(id.clone());
        }
    }
    if result.len() < offered.len() {
        let mut rest: Vec<String> = offered
            .keys()
            .filter(|id| !seen.contains_key(*id))
            .cloned()
            .collect();
        rest.sort_by(|a, b| {
            offered[a]
                .file
                .file_name
                .cmp(&offered[b].file.file_name)
                .then_with(|| a.cmp(b))
        });
        result.extend(rest);
    }
    result
}

/// 按 token 下发表（会话缺失时回 403，页面重新 prepare 即建新会话）。
fn file_list_response(state: &WebServiceState, token: &str) -> Response<BoxBody> {
    let sessions = lock(&state.sessions);
    let Some(session) = sessions.sessions.get(token) else {
        return text_response(StatusCode::FORBIDDEN, "会话已失效");
    };
    let mut files: HashMap<String, localsend::model::transfer::FileDto> = HashMap::new();
    for (id, offered) in session.offered_files.iter() {
        files.insert(id.clone(), offered.file.clone());
    }
    let body = FileListResponse {
        token: token.to_string(),
        share_id: session.share_id.clone(),
        revision: session.file_revision,
        alias: lock(&state.alias).clone(),
        files,
        file_order: session.offer_order.clone(),
    };
    let text: String = serde_json::to_string(&body).unwrap_or_else(|_| "{}".to_string());
    json_response(StatusCode::OK, &text)
}

/// `GET /web/download?token=&fileId=`：按会话快照定位内容源并流式下发。
///
/// 校验会话存在、请求 IP 一致且文件在快照内（`preview=1` 允许读取当前文件表）。
///
/// # 响应
///
/// - 403：缺少 token、会话不存在/归属不符、目标不在快照内。
/// - 400：缺 `fileId`、文本预览缺 Range、起点非 0 或超过长度上限。
/// - 410：内容源不可用（保留区过期被删）或下载已被取消。
/// - 416：Range 起点越界。
/// - 200/206：正常整段/分片响应（空文件文本预览直接 200 空体）。
async fn start_download(
    req: &Request<Incoming>,
    query: &HashMap<String, String>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let now = Instant::now();
    state.sweep_all(now).await;
    let i18n = web_page_i18n(accept_language(req));
    let ended_message: &str = &i18n.access_ended_reload;
    let updated_message: &str = &i18n.share_updated_retry;
    let Some(token) = query.get("token") else {
        log::debug!("下载请求缺少 token ip={}", peer.ip());
        return download_error_response(req, StatusCode::FORBIDDEN, ended_message);
    };
    let Some(file_id) = query.get("fileId") else {
        log::debug!(
            "下载请求缺少 fileId token={} ip={}",
            redact_token(token),
            peer.ip()
        );
        return download_error_response(req, StatusCode::BAD_REQUEST, ended_message);
    };
    // 文本预览只是页面内联读取，不计入下载任务/进度，避免预览把任务写成失败。
    let preview: bool = query
        .get("preview")
        .map(|value| value == "1")
        .unwrap_or(false);
    // 单文件下载尝试标识：页面每次触发下载生成新 `dl`；旧尝试取消后同 URL 重试命中墓碑被拒。
    let attempt: String = query
        .get("dl")
        .map(|value| value.chars().take(64).collect())
        .unwrap_or_default();
    // 校验会话与快照归属（先释放会话锁，避免与 retained→sessions 的打扫锁序冲突）。
    let snapshot_file = {
        let mut sessions = lock(&state.sessions);
        let Some(session) = sessions.sessions.get_mut(token) else {
            log::debug!(
                "下载会话不存在或已过期 token={} ip={}",
                redact_token(token),
                peer.ip()
            );
            return download_error_response(req, StatusCode::FORBIDDEN, ended_message);
        };
        if session.peer_ip != peer.ip().to_string() {
            log::warn!(
                "下载会话归属校验失败 token={} ip={}",
                redact_token(token),
                peer.ip()
            );
            return download_error_response(req, StatusCode::FORBIDDEN, ended_message);
        }
        session.last_used = now;
        session
            .offered_files
            .get(file_id)
            .map(|offered| offered.file.clone())
    };
    let meta_file = match snapshot_file {
        Some(file) => file,
        None if preview => {
            // 文本预览是页面内联读取：允许读取建会话后新增的当前文件表条目；
            // 真实下载仍严格限制在会话快照内，避免使用旧 token 下载新文件。
            let files = lock(&state.files);
            match files.files.get(file_id) {
                Some(entry) => entry.file.clone(),
                None => {
                    log::debug!("文本预览目标不在当前文件表 file={}", file_id);
                    return download_error_response(req, StatusCode::FORBIDDEN, updated_message);
                }
            }
        }
        None => {
            log::debug!(
                "下载目标不在会话快照 file={} token={}",
                file_id,
                redact_token(token)
            );
            return download_error_response(req, StatusCode::FORBIDDEN, updated_message);
        }
    };
    let total = meta_file.size;
    let single_key: SingleDownloadKey = (token.clone(), file_id.clone(), attempt.clone());
    // 应用取消旧尝试后，浏览器/下载管理器的自动 Range 重试必须直接拒绝，避免继续下发数据。
    if !preview && state.is_single_download_cancelled(&single_key, now) {
        log::debug!(
            "单文件下载已被应用取消 file={} token={} ip={}",
            file_id,
            redact_token(token),
            peer.ip()
        );
        return download_error_response(req, StatusCode::GONE, updated_message);
    }
    // 内容源按快照定位：现表优先，保留区回退（宽限内）。
    // `locate_source` 返回独立副本（fd 已 dup），即使随后换表也不受影响。
    let source = match state.locate_source(file_id, now) {
        Some(found) => found,
        None => {
            log::debug!(
                "内容源已不可用 file={} token={}",
                file_id,
                redact_token(token)
            );
            return download_error_response(req, StatusCode::GONE, updated_message);
        }
    };
    // 空文件的文本预览直接返回空内容，不因 Range 起点越界返回 416。
    if preview && total == 0 {
        source.close();
        log::debug!(
            "文本预览为空文件 file={} token={}",
            file_id,
            redact_token(token)
        );
        return text_response(StatusCode::OK, "");
    }
    // Range：起点越界回 416，其余按分片下发（200/206）。
    let range_header = req
        .headers()
        .get(hyper::header::RANGE)
        .and_then(|v| v.to_str().ok());
    let range = parse_range(range_header, total);
    let (start, end_exclusive, status) = match range {
        RangeRequest::Full if preview => {
            source.close();
            log::debug!("文本预览缺少 Range 请求 file={}", file_id);
            return text_response(StatusCode::BAD_REQUEST, "预览请求需要 Range");
        }
        RangeRequest::Full => (0, total, StatusCode::OK),
        RangeRequest::Partial { start, end } => {
            if preview && (start != 0 || end - start + 1 > PREVIEW_MAX_BYTES) {
                source.close();
                log::debug!(
                    "文本预览范围超出限制 file={} start={} end={}",
                    file_id,
                    start,
                    end
                );
                return text_response(StatusCode::BAD_REQUEST, "预览范围超出限制");
            }
            (start, end + 1, StatusCode::PARTIAL_CONTENT)
        }
        RangeRequest::Unsatisfiable => {
            // 已定位的 fd 副本需在提前返回前关闭，避免越界 Range 请求泄漏 fd。
            source.close();
            log::debug!("分片范围超出文件大小 file={} 声明={}", file_id, total);
            let mut response = text_response(StatusCode::RANGE_NOT_SATISFIABLE, "范围超出文件大小");
            response.headers_mut().insert(
                hyper::header::CONTENT_RANGE,
                hyper::header::HeaderValue::from_str(&format!("bytes */{total}"))
                    .unwrap_or(hyper::header::HeaderValue::from_static("bytes */*")),
            );
            return response;
        }
    };
    let file_id_owned = file_id.clone();
    let length = end_exclusive - start;
    let full_stream = start == 0 && end_exclusive == total;
    let tracker = if preview {
        None
    } else {
        let Some(tracker) = state.register_single_file_stream(
            &single_key,
            full_stream,
            &peer.ip().to_string(),
            adapter_file_dto(&meta_file),
            total,
        ) else {
            // 取消与登记并发竞态：释放刚定位的源，按已取消拒绝。
            source.close();
            log::debug!(
                "单文件下载已被应用取消 file={} token={} ip={}",
                file_id,
                redact_token(token),
                peer.ip()
            );
            return download_error_response(req, StatusCode::GONE, updated_message);
        };
        tracker.flush_events_async().await;
        Some(tracker)
    };
    let (body_tx, body_rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
    let body_cancel = tracker.as_ref().map(|tracker| Arc::clone(&tracker.cancel));
    let body = http_body_util::StreamBody::new(futures_util::stream::unfold(
        (body_rx, false),
        move |(mut rx, done)| {
            let cancel = body_cancel.clone();
            async move {
                if done {
                    return None;
                }
                // 应用取消后以响应体错误立即中止连接，不再吐出排队块。
                if cancel
                    .as_ref()
                    .is_some_and(|flag| flag.load(Ordering::Relaxed))
                {
                    return Some((
                        Err::<Frame<Bytes>, std::io::Error>(std::io::Error::new(
                            std::io::ErrorKind::ConnectionAborted,
                            "下载已取消",
                        )),
                        (rx, true),
                    ));
                }
                let Some(chunk) = rx.recv().await else {
                    if cancel
                        .as_ref()
                        .is_some_and(|flag| flag.load(Ordering::Relaxed))
                    {
                        return Some((
                            Err::<Frame<Bytes>, std::io::Error>(std::io::Error::new(
                                std::io::ErrorKind::ConnectionAborted,
                                "下载已取消",
                            )),
                            (rx, true),
                        ));
                    }
                    return None;
                };
                if cancel
                    .as_ref()
                    .is_some_and(|flag| flag.load(Ordering::Relaxed))
                {
                    return Some((
                        Err::<Frame<Bytes>, std::io::Error>(std::io::Error::new(
                            std::io::ErrorKind::ConnectionAborted,
                            "下载已取消",
                        )),
                        (rx, true),
                    ));
                }
                Some((Ok(Frame::data(chunk)), (rx, done)))
            }
        },
    ));
    let serve_state = Arc::clone(&state);
    tokio::spawn(async move {
        let (outcome, error) = serve_content(
            source,
            file_id_owned,
            start,
            end_exclusive,
            body_tx,
            tracker.clone(),
        )
        .await;
        if let Some(tracker) = tracker {
            let end_action = tracker.finish_stream(outcome, error).await;
            match end_action {
                BatchStreamEnd::Remove => {
                    remove_single_download_if_same(&serve_state, &tracker);
                }
                BatchStreamEnd::Idle(generation) => {
                    schedule_single_download_idle(serve_state, tracker, generation);
                }
                BatchStreamEnd::None => {}
            }
        }
    });
    let file_name = meta_file
        .file_name
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(meta_file.file_name.as_str())
        .to_string();
    let mut response = Response::new(body.boxed());
    *response.status_mut() = status;
    let headers = response.headers_mut();
    headers.insert(
        CONTENT_TYPE,
        hyper::header::HeaderValue::from_static("application/octet-stream"),
    );
    headers.insert(
        CONTENT_DISPOSITION,
        hyper::header::HeaderValue::from_str(&format!(
            "attachment; filename=\"{}\"; filename*=UTF-8''{}",
            percent_encode_attr(&file_name),
            percent_encode_attr(&file_name)
        ))
        .unwrap_or(hyper::header::HeaderValue::from_static("attachment")),
    );
    headers.insert(CONTENT_LENGTH, hyper::header::HeaderValue::from(length));
    if status == StatusCode::PARTIAL_CONTENT {
        headers.insert(
            hyper::header::CONTENT_RANGE,
            hyper::header::HeaderValue::from_str(&format!(
                "bytes {}-{}/{}",
                start,
                end_exclusive - 1,
                total
            ))
            .unwrap_or(hyper::header::HeaderValue::from_static("bytes */*")),
        );
    }
    headers.insert(
        hyper::header::CACHE_CONTROL,
        hyper::header::HeaderValue::from_static("no-store"),
    );
    response
}

/// 流式 ZIP 响应写入器：把 ZIP 字节块送入 HTTP 响应体通道。
struct ZipResponseWriter {
    tx: mpsc::Sender<Bytes>,
    cancel: Arc<AtomicBool>,
    client_gone: Arc<AtomicBool>,
    /// 需要跳过的 ZIP 前缀字节数（Range 续传起点）。
    skip_bytes: u64,
    /// 还需写出的 ZIP 字节数（Range 长度；整包为总长）。
    limit_bytes: u64,
    /// 请求的字节范围已全部写出。
    range_done: Arc<AtomicBool>,
    /// 下一个写出字节在完整 ZIP 流中的逻辑偏移。
    logical_offset: u64,
    /// 批次协调状态：按 ZIP 逻辑偏移记录已交付字节，驱动任务进度与终态。
    tracker: Option<Arc<BatchDownload>>,
}

/// 一个待写出的 ZIP 条目：名称、声明大小、源与 Zip64 标记。
struct ZipBatchEntry {
    file_id: String,
    entry_name: String,
    size: u64,
    last_modified_ms: Option<u64>,
    large: bool,
    /// 条目数据在完整 ZIP 流中的起止偏移（半开区间；供纯数据 Range 直读）。
    data_start: u64,
    data_end: u64,
    source: FileSource,
}

/// 阻塞 ZIP 写出的结果。
struct ZipWriteResult {
    outcome: DownloadOutcome,
    error: Option<String>,
}

impl Write for ZipResponseWriter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        // 已取消/客户端断开后不再送出新块；ZipWriter 的 Drop 仍会 finalize 写中央目录，
        // 直接丢弃并返回成功，避免阻塞写线程或向 stderr 打印 finalize 失败。
        if self.cancel.load(Ordering::Relaxed) || self.client_gone.load(Ordering::Relaxed) {
            return Ok(buf.len());
        }
        let mut data = buf;
        if self.skip_bytes > 0 {
            let skip = self.skip_bytes.min(data.len() as u64) as usize;
            data = &data[skip..];
            self.skip_bytes -= skip as u64;
        }
        if data.is_empty() {
            return Ok(buf.len());
        }
        if self.limit_bytes == 0 {
            self.range_done.store(true, Ordering::Relaxed);
            return Ok(buf.len());
        }
        let send_len = self.limit_bytes.min(data.len() as u64) as usize;
        let send_offset = self.logical_offset;
        match send_body_chunk_blocking(
            &self.tx,
            Bytes::copy_from_slice(&data[..send_len]),
            &self.cancel,
        ) {
            Ok(()) => {}
            Err(ChunkSendError::Cancelled) => {
                // 不能用 Interrupted：ZipWriter 内的 write_all 会自动重试 Interrupted，形成死循环。
                return Err(std::io::Error::new(
                    std::io::ErrorKind::ConnectionAborted,
                    "下载已取消",
                ));
            }
            Err(ChunkSendError::Closed) => {
                self.client_gone.store(true, Ordering::Relaxed);
                return Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "客户端已断开",
                ));
            }
        }
        self.logical_offset = send_offset.saturating_add(send_len as u64);
        self.limit_bytes -= send_len as u64;
        if self.limit_bytes == 0 {
            self.range_done.store(true, Ordering::Relaxed);
        }
        if let Some(tracker) = &self.tracker {
            tracker.note_delivered(send_offset, send_len as u64);
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// 打开 ZIP 条目的内容源；fd 源由 File 接管关闭。
///
/// 读取统一走 `FileExt::read_at` 显式偏移：`dup` 副本与原始 fd 共享打开文件
/// 描述的偏移，不能 seek/顺序 read，否则同批次并发流（重试、分片）会互相改写
/// 偏移导致交错或提前 EOF。
fn open_zip_source(source: FileSource) -> anyhow::Result<File> {
    match source {
        // SAFETY: FileSource::Fd 持有由 locate_source 复制出的独立 fd 副本，
        // 所有权随内容源移交给 File，读完或丢弃时关闭一次。
        FileSource::Fd(fd) => Ok(unsafe { File::from_raw_fd(fd) }),
        FileSource::Path(path) => Ok(File::open(path)?),
    }
}

/// ZIP 条目名清洗：保留相对目录（`/`），逐段去掉分隔符、`.`、`..`。
/// 网页下载的文件夹靠条目名建目录；不能把整条路径压成单段。
fn sanitize_zip_entry_name(name: &str) -> String {
    let mut parts: Vec<String> = Vec::new();
    for raw in name.split(['/', '\\']) {
        let segment = raw.trim();
        if segment.is_empty() || segment == "." || segment == ".." {
            continue;
        }
        let cleaned = sanitize_file_name(segment);
        if !cleaned.is_empty() {
            parts.push(cleaned);
        }
    }
    if parts.is_empty() {
        "unnamed".to_string()
    } else {
        parts.join("/")
    }
}

/// ZIP 条目名去重：先按最后一个 `/` 拆出目录和文件名，再只对文件名部分
/// 按 `name_2.ext` 递增，直到完整条目名未被占用，避免覆盖已有条目。
fn unique_zip_name(name: &str, used: &mut HashSet<String>) -> String {
    let base = sanitize_zip_entry_name(name);
    if used.insert(base.clone()) {
        return base;
    }
    let (dir_prefix, basename) = match base.rsplit_once('/') {
        Some((dir, file)) => (format!("{dir}/"), file),
        None => (String::new(), base.as_str()),
    };
    let (stem, ext) = basename
        .rsplit_once('.')
        .map(|(stem, ext)| (stem.to_string(), format!(".{ext}")))
        .unwrap_or_else(|| (basename.to_string(), String::new()));
    let mut serial: u64 = 2;
    loop {
        let candidate = format!("{dir_prefix}{stem}_{serial}{ext}");
        if used.insert(candidate.clone()) {
            return candidate;
        }
        serial += 1;
    }
}

/// 分片写出范围：跳过 ZIP 前缀 `skip` 字节，最多写出 `limit` 字节。
#[derive(Clone, Copy, Debug)]
struct ZipByteRange {
    skip: u64,
    limit: u64,
}

/// 持有尚未处理的 ZIP 条目：提前返回时关闭剩余内容源，避免 fd 泄漏。
struct RemainingZipEntries(std::vec::IntoIter<ZipBatchEntry>);

impl Drop for RemainingZipEntries {
    fn drop(&mut self) {
        for entry in self.0.by_ref() {
            entry.source.close();
        }
    }
}

/// 纯数据 Range 快速路径：请求区间完全落在单个 Stored 条目的数据区时，
/// 直接从源文件对应偏移读出并下发，不再从 ZIP 头重放整个前缀。
///
/// ZIP 使用 Stored（未压缩）且数据描述符/中央目录不落在该区间内，
/// 因此源文件切片与完整 ZIP 流对应字节逐字节一致。
fn write_zip_data_slice(
    tx: mpsc::Sender<Bytes>,
    mut files: Vec<ZipBatchEntry>,
    index: usize,
    byte_range: ZipByteRange,
    cancel: Arc<AtomicBool>,
    tracker: Option<Arc<BatchDownload>>,
) -> ZipWriteResult {
    let entry = files.swap_remove(index);
    for other in files {
        other.source.close();
    }
    let file = match open_zip_source(entry.source) {
        Ok(value) => value,
        Err(e) => {
            return ZipWriteResult {
                outcome: DownloadOutcome::Failed,
                error: Some(format!("打开源文件失败: {e}")),
            };
        }
    };
    // 与完整 ZIP 流保持一致：源文件声明大小必须与当前实际长度一致，
    // 避免源文件在挂载后被截断/增长时快速路径与慢路径给出不同结果。
    let actual_len = match file.metadata() {
        Ok(meta) => meta.len(),
        Err(e) => {
            return ZipWriteResult {
                outcome: DownloadOutcome::Failed,
                error: Some(format!("校验源文件长度失败: {e}")),
            };
        }
    };
    if actual_len < entry.size {
        return ZipWriteResult {
            outcome: DownloadOutcome::Failed,
            error: Some(format!(
                "zip 源文件长度不足 file={} 声明={} 实际={}",
                entry.file_id, entry.size, actual_len
            )),
        };
    }
    if actual_len > entry.size {
        return ZipWriteResult {
            outcome: DownloadOutcome::Failed,
            error: Some(format!(
                "zip 源文件长度超过声明 file={} 声明={} 实际={}",
                entry.file_id, entry.size, actual_len
            )),
        };
    }
    let mut offset = byte_range.skip.saturating_sub(entry.data_start);
    let mut delivered_offset = byte_range.skip;
    let mut remaining = byte_range.limit;
    let mut buffer = vec![0u8; 64 * 1024];
    while remaining > 0 {
        if cancel.load(Ordering::Relaxed) {
            return ZipWriteResult {
                outcome: DownloadOutcome::Cancelled,
                error: Some("下载已取消".to_string()),
            };
        }
        let want = remaining.min(buffer.len() as u64) as usize;
        let read = match file.read_at(&mut buffer[..want], offset) {
            Ok(value) => value,
            Err(e) => {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Failed,
                    error: Some(format!("读取源文件失败: {e}")),
                };
            }
        };
        if read == 0 {
            return ZipWriteResult {
                outcome: DownloadOutcome::Failed,
                error: Some(format!(
                    "zip 源文件长度不足 file={} 声明={} 剩余={}",
                    entry.file_id, entry.size, remaining
                )),
            };
        }
        match send_body_chunk_blocking(&tx, Bytes::copy_from_slice(&buffer[..read]), &cancel) {
            Ok(()) => {}
            Err(ChunkSendError::Cancelled) => {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Cancelled,
                    error: Some("下载已取消".to_string()),
                };
            }
            Err(ChunkSendError::Closed) => {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Cancelled,
                    error: Some("写出 zip 失败: 客户端已断开".to_string()),
                };
            }
        }
        offset += read as u64;
        let chunk_offset = delivered_offset;
        delivered_offset += read as u64;
        remaining -= read as u64;
        if let Some(tracker) = &tracker {
            tracker.note_delivered(chunk_offset, read as u64);
        }
    }
    // 传输期间源文件继续增长时同样判失败，与慢路径末尾多读 1 字节的校验口径一致。
    let mut extra = [0u8; 1];
    match file.read_at(&mut extra, entry.size) {
        Ok(0) => {}
        Ok(_) => {
            return ZipWriteResult {
                outcome: DownloadOutcome::Failed,
                error: Some(format!(
                    "zip 源文件长度超过声明 file={} 声明={}",
                    entry.file_id, entry.size
                )),
            };
        }
        Err(e) => {
            return ZipWriteResult {
                outcome: DownloadOutcome::Failed,
                error: Some(format!("校验源文件长度失败: {e}")),
            };
        }
    }
    ZipWriteResult {
        outcome: DownloadOutcome::Succeeded,
        error: None,
    }
}

/// 阻塞写出流式 ZIP：数据边读边送响应体，不预打包、不落临时文件。
///
/// 条目名称、大小与 `large` 标记由调用方预先布局；本函数只按布局写出，
/// 并严格校验每个源文件读出的字节数等于声明大小。
fn write_zip_stream(
    tx: mpsc::Sender<Bytes>,
    files: Vec<ZipBatchEntry>,
    force_zip64: bool,
    tracker: Option<Arc<BatchDownload>>,
    cancel: Arc<AtomicBool>,
    byte_range: ZipByteRange,
) -> ZipWriteResult {
    // Range 完全落在单个条目的数据区时直接读源切片，避免从 ZIP 头重放前缀。
    if byte_range.limit > 0 {
        let range_end = byte_range.skip.saturating_add(byte_range.limit);
        if let Some(index) = files.iter().position(|entry| {
            entry.size > 0 && byte_range.skip >= entry.data_start && range_end <= entry.data_end
        }) {
            return write_zip_data_slice(tx, files, index, byte_range, cancel, tracker);
        }
    }
    let client_gone = Arc::new(AtomicBool::new(false));
    let range_done = Arc::new(AtomicBool::new(false));
    let mut zip = ZipWriter::new_stream(ZipResponseWriter {
        tx,
        cancel: Arc::clone(&cancel),
        client_gone: Arc::clone(&client_gone),
        skip_bytes: byte_range.skip,
        limit_bytes: byte_range.limit,
        range_done: Arc::clone(&range_done),
        logical_offset: byte_range.skip,
        tracker,
    });
    let mut remaining_entries = RemainingZipEntries(files.into_iter());
    if force_zip64 {
        // 恰好 4GB 边界时 zip crate 的 `>` 判断会漏掉 Zip64 EOCD；
        // 空 extensible data sector 会强制它写出完整 Zip64 尾部。
        zip.set_raw_zip64_extensible_data_sector(Box::new([]));
    }
    let mut buffer = vec![0u8; 64 * 1024];
    for mut entry in remaining_entries.0.by_ref() {
        if cancel.load(Ordering::Relaxed) || client_gone.load(Ordering::Relaxed) {
            entry.source.close();
            return ZipWriteResult {
                outcome: DownloadOutcome::Cancelled,
                error: Some("下载已取消".to_string()),
            };
        }
        let options = SimpleFileOptions::default()
            .compression_method(CompressionMethod::Stored)
            .large_file(entry.large)
            .last_modified_time(zip_plan::entry_date_time(entry.last_modified_ms));
        if let Err(e) = zip.start_file(&entry.entry_name, options) {
            entry.source.close();
            let cancelled = cancel.load(Ordering::Relaxed) || client_gone.load(Ordering::Relaxed);
            return ZipWriteResult {
                outcome: if cancelled {
                    DownloadOutcome::Cancelled
                } else {
                    DownloadOutcome::Failed
                },
                error: Some(if cancel.load(Ordering::Relaxed) {
                    "下载已取消".to_string()
                } else if client_gone.load(Ordering::Relaxed) {
                    "写出 zip 失败: 客户端已断开".to_string()
                } else {
                    format!("创建 zip 条目失败: {e}")
                }),
            };
        }
        if range_done.load(Ordering::Relaxed) {
            entry.source.close();
            return ZipWriteResult {
                outcome: DownloadOutcome::Succeeded,
                error: None,
            };
        }
        let file = match open_zip_source(std::mem::replace(
            &mut entry.source,
            FileSource::Path(String::new()),
        )) {
            Ok(value) => value,
            Err(e) => {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Failed,
                    error: Some(format!("打开源文件失败: {e}")),
                };
            }
        };
        let mut remaining = entry.size;
        let mut offset: u64 = 0;
        while remaining > 0 {
            if cancel.load(Ordering::Relaxed) || client_gone.load(Ordering::Relaxed) {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Cancelled,
                    error: Some("下载已取消".to_string()),
                };
            }
            let want = remaining.min(buffer.len() as u64) as usize;
            let read = match file.read_at(&mut buffer[..want], offset) {
                Ok(value) => value,
                Err(e) => {
                    return ZipWriteResult {
                        outcome: DownloadOutcome::Failed,
                        error: Some(format!("读取源文件失败: {e}")),
                    };
                }
            };
            if read == 0 {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Failed,
                    error: Some(format!(
                        "zip 源文件长度不足 file={} 声明={} 剩余={}",
                        entry.file_id, entry.size, remaining
                    )),
                };
            }
            if let Err(e) = zip.write_all(&buffer[..read]) {
                let cancelled = cancel.load(Ordering::Relaxed);
                let gone = client_gone.load(Ordering::Relaxed);
                return ZipWriteResult {
                    outcome: if cancelled || gone {
                        DownloadOutcome::Cancelled
                    } else {
                        DownloadOutcome::Failed
                    },
                    error: Some(if cancelled {
                        "下载已取消".to_string()
                    } else if gone {
                        "写出 zip 失败: 客户端已断开".to_string()
                    } else {
                        format!("写出 zip 失败: {e}")
                    }),
                };
            }
            if range_done.load(Ordering::Relaxed) {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Succeeded,
                    error: None,
                };
            }
            offset += read as u64;
            remaining -= read as u64;
        }
        // 声明大小之外还有内容：说明源文件在传输期间变化，无法保证
        // Content-Length 与内容一致，直接失败。
        let mut extra = [0u8; 1];
        match file.read_at(&mut extra, offset) {
            Ok(0) => {}
            Ok(_) => {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Failed,
                    error: Some(format!(
                        "zip 源文件长度超过声明 file={} 声明={}",
                        entry.file_id, entry.size
                    )),
                };
            }
            Err(e) => {
                return ZipWriteResult {
                    outcome: DownloadOutcome::Failed,
                    error: Some(format!("校验源文件长度失败: {e}")),
                };
            }
        }
    }
    if let Err(e) = zip.finish() {
        let cancelled = cancel.load(Ordering::Relaxed) || client_gone.load(Ordering::Relaxed);
        return ZipWriteResult {
            outcome: if cancelled {
                DownloadOutcome::Cancelled
            } else {
                DownloadOutcome::Failed
            },
            error: Some(format!("完成 zip 失败: {e}")),
        };
    }
    // finalize 期间取消/断开会被写入器丢弃并返回成功，收尾前需再次确认。
    let cancelled = cancel.load(Ordering::Relaxed);
    let gone = client_gone.load(Ordering::Relaxed);
    if cancelled || gone {
        return ZipWriteResult {
            outcome: DownloadOutcome::Cancelled,
            error: Some(if cancelled {
                "下载已取消".to_string()
            } else {
                "写出 zip 失败: 客户端已断开".to_string()
            }),
        };
    }
    ZipWriteResult {
        outcome: DownloadOutcome::Succeeded,
        error: None,
    }
}

/// `POST /web/download-batch?token=`：登记多选下载清单，返回 batchId（不建任务）。
#[derive(serde::Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct DownloadBatchRequest {
    #[serde(default)]
    files: Vec<String>,
    #[serde(default)]
    all: bool,
}

async fn prepare_download_batch(
    body: &[u8],
    query: &HashMap<String, String>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let now = Instant::now();
    state.sweep_all(now).await;
    let Some(token) = query.get("token") else {
        log::debug!("下载批次准备缺少 token ip={}", peer.ip());
        return text_response(StatusCode::FORBIDDEN, "无效 token");
    };
    let request: DownloadBatchRequest = match serde_json::from_slice(body) {
        Ok(value) => value,
        Err(_) => {
            log::debug!(
                "下载批次请求体格式错误 token={} ip={}",
                redact_token(token),
                peer.ip()
            );
            return text_response(StatusCode::BAD_REQUEST, "请求体格式错误");
        }
    };
    let peer_ip = peer.ip().to_string();
    let (file_ids, offered_files, total_bytes) = {
        let mut sessions = lock(&state.sessions);
        let Some(session) = sessions.sessions.get_mut(token) else {
            log::debug!(
                "下载会话不存在或已过期 token={} ip={}",
                redact_token(token),
                peer_ip
            );
            return text_response(StatusCode::FORBIDDEN, "会话已失效");
        };
        if session.peer_ip != peer_ip {
            log::warn!(
                "下载会话归属校验失败 token={} ip={}",
                redact_token(token),
                peer_ip
            );
            return text_response(StatusCode::FORBIDDEN, "无效 token");
        }
        session.last_used = now;
        let selected: Vec<OfferedFile> = if request.all {
            let mut all: Vec<OfferedFile> = session.offered_files.values().cloned().collect();
            all.sort_by(|a, b| {
                a.file
                    .file_name
                    .cmp(&b.file.file_name)
                    .then_with(|| a.file_id.cmp(&b.file_id))
            });
            all
        } else {
            let mut seen: HashSet<String> = HashSet::new();
            let mut selected: Vec<OfferedFile> = Vec::new();
            for id in request.files.iter() {
                if !seen.insert(id.clone()) {
                    continue;
                }
                let Some(item) = session.offered_files.get(id) else {
                    log::debug!(
                        "下载批次含会话快照外文件 file={} token={}",
                        id,
                        redact_token(token)
                    );
                    return text_response(StatusCode::GONE, "分享内容已更新，请刷新");
                };
                selected.push(item.clone());
            }
            selected
        };
        if selected.is_empty() {
            log::debug!(
                "下载批次未选择文件 token={} ip={}",
                redact_token(token),
                peer_ip
            );
            return text_response(StatusCode::BAD_REQUEST, "未选择文件");
        }
        let file_ids: Vec<String> = selected.iter().map(|item| item.file_id.clone()).collect();
        let total: u64 = selected.iter().map(|item| item.file.size).sum();
        (file_ids, selected, total)
    };
    // 登记时冻结条目元数据与 ZIP 布局：同一 batchId 的后续 GET/重试都使用同一计划，
    // 不受页面刷新/换表后会话快照变化影响；实际内容源仍在 GET 时按最新表/保留区定位。
    let mut used: HashSet<String> = HashSet::new();
    let mut entries: Vec<PendingZipEntry> = Vec::with_capacity(offered_files.len());
    let mut batch_files: Vec<AdapterFileDto> = Vec::with_capacity(offered_files.len());
    for item in offered_files.into_iter() {
        let entry_name = unique_zip_name(&item.file.file_name, &mut used);
        let large = item.file.size >= zip_plan::ZIP64_THRESHOLD;
        batch_files.push(adapter_file_dto(&item.file));
        entries.push(PendingZipEntry {
            file_id: item.file_id,
            entry_name,
            size: item.file.size,
            last_modified_ms: item.last_modified_ms,
            large,
            data_start: 0,
            data_end: 0,
        });
    }
    let sizes: Vec<zip_plan::SizeEntry> = entries
        .iter()
        .map(|entry| zip_plan::SizeEntry {
            name_len: entry.entry_name.len(),
            size: entry.size,
        })
        .collect();
    let layout = match zip_plan::layout(&sizes) {
        Ok(value) => value,
        Err(e) => {
            log::error!("zip 长度计算失败 token={}: {e}", redact_token(token));
            return text_response(StatusCode::INTERNAL_SERVER_ERROR, "分享内容已更新，请刷新");
        }
    };
    let mut spans: Vec<BatchFileSpan> = Vec::with_capacity(entries.len());
    for (index, entry) in entries.iter_mut().enumerate() {
        let local_header_len =
            30u64 + entry.entry_name.len() as u64 + if entry.large { 20u64 } else { 0u64 };
        let data_start = layout
            .entries
            .get(index)
            .map(|layout_entry| layout_entry.header_start.saturating_add(local_header_len))
            .unwrap_or(0);
        let data_end = data_start.saturating_add(entry.size);
        entry.data_start = data_start;
        entry.data_end = data_end;
        spans.push(BatchFileSpan {
            file_id: entry.file_id.clone(),
            total_bytes: entry.size,
            data_start,
            data_end,
            delivered: 0,
            complete: false,
            reported_sent: 0,
            reported_done: false,
            last_report_at: None,
        });
    }
    let plan = PendingZipPlan {
        entries,
        total_len: layout.total_len,
        force_zip64: layout.force_zip64,
        batch_files,
        spans,
    };
    let batch_id = uuid::Uuid::new_v4().to_string();
    let file_count = file_ids.len();
    {
        let mut batches = lock(&state.pending_batches);
        batches.insert(
            batch_id.clone(),
            PendingZipBatch {
                token: token.clone(),
                peer_ip,
                file_ids: file_ids.clone(),
                all: request.all,
                created_at: now,
                expires_at: now + PENDING_BATCH_TTL,
                cancel: Arc::new(AtomicBool::new(false)),
                plan,
            },
        );
    }
    let response = serde_json::json!({
        "batchId": batch_id,
        "fileCount": file_count,
        "totalBytes": total_bytes,
    });
    json_response(StatusCode::OK, &response.to_string())
}

/// `GET /web/download-batch?batch=`：流式下发待下载批次；批次保留到 TTL 结束，
/// 浏览器可因探测/确认/续传重复请求。
async fn download_batch(
    req: &Request<Incoming>,
    query: &HashMap<String, String>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let now = Instant::now();
    state.sweep_all(now).await;
    let i18n = web_page_i18n(accept_language(req));
    let ended_message: &str = &i18n.access_ended_reload;
    let updated_message: &str = &i18n.share_updated_retry;
    let Some(batch_id) = query.get("batch") else {
        log::debug!("批次下载缺少 batch ip={}", peer.ip());
        return download_error_response(req, StatusCode::BAD_REQUEST, ended_message);
    };
    // 批次在 TTL 内可重复取用：部分 Android 浏览器/下载管理器会在确认下载前先发一次
    // 探测 GET（读取少量字节后断开），确认后才发起真正的下载；因此批次保留到 TTL 结束，
    // 不因成功下发立即移除。注意小 ZIP 的探测请求可能一次性读完整个响应而被服务端
    // 视为成功。
    let pending = { lock(&state.pending_batches).get(batch_id).cloned() };
    let Some(pending) = pending else {
        log::debug!("下载批次不存在或已过期 batch={} ip={}", batch_id, peer.ip());
        return download_error_response(req, StatusCode::GONE, updated_message);
    };
    if pending.cancel.load(Ordering::SeqCst) {
        log::debug!("下载批次已被应用取消 batch={} ip={}", batch_id, peer.ip());
        return download_error_response(req, StatusCode::GONE, updated_message);
    }
    if pending.peer_ip != peer.ip().to_string() {
        log::warn!("下载批次归属校验失败 batch={} ip={}", batch_id, peer.ip());
        return download_error_response(req, StatusCode::FORBIDDEN, ended_message);
    }
    let user_agent = {
        let sessions = lock(&state.sessions);
        let Some(session) = sessions.get(&pending.token) else {
            log::debug!(
                "批次下载会话不存在或已过期 token={} batch={}",
                redact_token(&pending.token),
                batch_id
            );
            return download_error_response(req, StatusCode::FORBIDDEN, ended_message);
        };
        session.user_agent.clone()
    };
    let PendingZipPlan {
        entries: planned_entries,
        total_len,
        force_zip64,
        batch_files,
        spans,
    } = pending.plan;
    if planned_entries.is_empty() {
        log::debug!("下载批次无可下发文件 batch={}", batch_id);
        return download_error_response(req, StatusCode::GONE, updated_message);
    }
    let range_header = req
        .headers()
        .get(hyper::header::RANGE)
        .and_then(|value| value.to_str().ok());
    if let Some(value) = range_header {
        log::debug!(
            "下载批次 Range batch={} range={} ip={}",
            batch_id,
            value,
            peer.ip()
        );
    }
    let range = parse_range(range_header, total_len);
    // 下载预检：只请求 ZIP 开头几个字节时直接回应对应前导字节与完整长度，
    // 不创建下载任务，也不消费批次（浏览器随后才发起真正的整包下载）。
    if let RangeRequest::Partial { start, end } = range {
        if end < ZIP_MAGIC_PREFIX.len() as u64 {
            return zip_probe_response(start, end, total_len);
        }
    }
    if matches!(range, RangeRequest::Unsatisfiable) {
        return zip_range_error_response(total_len);
    }
    // 整包与 `bytes=0-` 视为一次完整下载：发任务事件；分片（浏览器探测或断点续传）
    // 只回对应字节，不建任务，但会登记进同批次的活动流并贡献已交付字节覆盖。
    // 批次无论成败都保留到 TTL 结束，浏览器可重试。
    let (status, range_start, range_end, full_stream) = match range {
        RangeRequest::Full => (StatusCode::OK, 0u64, total_len.saturating_sub(1), true),
        RangeRequest::Partial { start, end } => {
            let full = start == 0 && end + 1 == total_len;
            (StatusCode::PARTIAL_CONTENT, start, end, full)
        }
        RangeRequest::Unsatisfiable => unreachable!(),
    };
    let limit_bytes: u64 = if total_len == 0 {
        0
    } else {
        range_end.saturating_sub(range_start) + 1
    };
    let mut entries: Vec<ZipBatchEntry> = Vec::with_capacity(planned_entries.len());
    for item in planned_entries {
        let Some(source) = state.locate_source(&item.file_id, now) else {
            // 中途失败时关闭前面已 dup 的源，避免 fd 泄漏。
            for entry in entries.iter() {
                entry.source.close();
            }
            log::debug!(
                "批次内容源已不可用 file={} batch={}",
                item.file_id,
                batch_id
            );
            return download_error_response(req, StatusCode::GONE, updated_message);
        };
        entries.push(ZipBatchEntry {
            file_id: item.file_id,
            entry_name: item.entry_name,
            size: item.size,
            last_modified_ms: item.last_modified_ms,
            large: item.large,
            data_start: item.data_start,
            data_end: item.data_end,
            source,
        });
    }
    let plan = BatchStreamPlan {
        batch_id: batch_id.clone(),
        total_len,
        ip: peer.ip().to_string(),
        user_agent,
        files: batch_files,
        spans,
    };
    // 取消标志与冻结批次共享：应用取消后，既有流观察同一原子标志，后续重试由取消标记拒绝。
    let cancel = Arc::clone(&pending.cancel);
    let Some(tracker) = state.register_zip_stream(plan, Arc::clone(&cancel)) else {
        for entry in entries.iter() {
            entry.source.close();
        }
        log::debug!("下载批次已被应用取消 batch={} ip={}", batch_id, peer.ip());
        return download_error_response(req, StatusCode::GONE, updated_message);
    };
    // 登记与取消竞态：取消可能刚发生在注册检查之后且未命中旧 tracker，需在此收尾。
    if cancel.load(Ordering::SeqCst) {
        for entry in entries.iter() {
            entry.source.close();
        }
        tracker.cancel();
        let action =
            tracker.finish_stream(DownloadOutcome::Cancelled, Some("下载已取消".to_string()));
        if matches!(action, BatchStreamEnd::Remove) {
            remove_zip_batch_if_same(&state, batch_id, &tracker);
        }
        log::debug!("下载批次已被应用取消 batch={} ip={}", batch_id, peer.ip());
        return download_error_response(req, StatusCode::GONE, updated_message);
    }
    let (body_tx, body_rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
    // 响应体流超时后丢弃接收端，让阻塞写线程的发送失败退出；
    // 取消时立即结束响应体，不再向客户端吐出排队块并唤醒阻塞写线程。
    let body_cancel = Arc::clone(&cancel);
    let body = http_body_util::StreamBody::new(futures_util::stream::unfold(
        (body_rx, false),
        move |(mut rx, done)| {
            let cancel = Arc::clone(&body_cancel);
            async move {
                if done {
                    return None;
                }
                // 取消后以响应体错误中止连接，不再向客户端吐出排队块并唤醒阻塞写线程。
                if cancel.load(Ordering::Relaxed) {
                    return Some((
                        Err::<Frame<Bytes>, std::io::Error>(std::io::Error::new(
                            std::io::ErrorKind::ConnectionAborted,
                            "下载已取消",
                        )),
                        (rx, true),
                    ));
                }
                match tokio::time::timeout(BODY_STALL_TIMEOUT, rx.recv()).await {
                    Ok(Some(chunk)) => {
                        if cancel.load(Ordering::Relaxed) {
                            return Some((
                                Err::<Frame<Bytes>, std::io::Error>(std::io::Error::new(
                                    std::io::ErrorKind::ConnectionAborted,
                                    "下载已取消",
                                )),
                                (rx, true),
                            ));
                        }
                        Some((Ok(Frame::data(chunk)), (rx, done)))
                    }
                    Ok(None) => {
                        if cancel.load(Ordering::Relaxed) {
                            return Some((
                                Err::<Frame<Bytes>, std::io::Error>(std::io::Error::new(
                                    std::io::ErrorKind::ConnectionAborted,
                                    "下载已取消",
                                )),
                                (rx, true),
                            ));
                        }
                        None
                    }
                    Err(_) => None,
                }
            }
        },
    ));
    let serve_state = Arc::clone(&state);
    let batch_id_for_log = batch_id.clone();
    let tracker_for_task = Arc::clone(&tracker);
    tokio::spawn(async move {
        let tracker_for_write = Arc::clone(&tracker_for_task);
        let cancel_for_write = Arc::clone(&cancel);
        let result = tokio::task::spawn_blocking(move || {
            if full_stream {
                tracker_for_write.start_if_needed();
            }
            let write_result = write_zip_stream(
                body_tx,
                entries,
                force_zip64,
                Some(Arc::clone(&tracker_for_write)),
                cancel_for_write,
                ZipByteRange {
                    skip: range_start,
                    limit: limit_bytes,
                },
            );
            let outcome = write_result.outcome;
            let error = write_result.error.clone();
            let end_action = tracker_for_write.finish_stream(outcome, error.clone());
            (outcome, error, end_action)
        })
        .await;
        let (outcome, error, end_action) = match result {
            Ok(value) => value,
            Err(e) => {
                let fallback_error = Some(format!("zip 任务失败: {e}"));
                let tracker_for_fallback = Arc::clone(&tracker_for_task);
                let fallback_error_for_task = fallback_error.clone();
                let fallback_end = tokio::task::spawn_blocking(move || {
                    tracker_for_fallback
                        .finish_stream(DownloadOutcome::Failed, fallback_error_for_task)
                })
                .await
                .unwrap_or(BatchStreamEnd::None);
                (DownloadOutcome::Failed, fallback_error, fallback_end)
            }
        };
        match outcome {
            DownloadOutcome::Failed => log::error!(
                "zip 下发失败 batch={} error={}",
                batch_id_for_log,
                error.as_deref().unwrap_or("")
            ),
            DownloadOutcome::Cancelled => log::debug!(
                "zip 下发中断 batch={} error={}",
                batch_id_for_log,
                error.as_deref().unwrap_or("")
            ),
            DownloadOutcome::Succeeded => {}
        }
        match end_action {
            BatchStreamEnd::Remove => {
                remove_zip_batch_if_same(&serve_state, &batch_id_for_log, &tracker_for_task);
            }
            BatchStreamEnd::Idle(generation) => {
                schedule_zip_batch_idle(
                    serve_state,
                    batch_id_for_log,
                    tracker_for_task,
                    generation,
                );
            }
            BatchStreamEnd::None => {}
        }
    });
    let zip_name = zip_plan::zip_file_name();
    let mut response = Response::new(body.boxed());
    *response.status_mut() = status;
    let headers = response.headers_mut();
    headers.insert(
        CONTENT_TYPE,
        hyper::header::HeaderValue::from_static("application/zip"),
    );
    if let Ok(value) =
        hyper::header::HeaderValue::from_str(&format!("attachment; filename=\"{zip_name}\""))
    {
        headers.insert(CONTENT_DISPOSITION, value);
    }
    headers.insert(
        CONTENT_LENGTH,
        hyper::header::HeaderValue::from(limit_bytes),
    );
    headers.insert(
        hyper::header::ACCEPT_RANGES,
        hyper::header::HeaderValue::from_static("bytes"),
    );
    if status == StatusCode::PARTIAL_CONTENT {
        if let Ok(value) = hyper::header::HeaderValue::from_str(&format!(
            "bytes {range_start}-{range_end}/{total_len}"
        )) {
            headers.insert(hyper::header::CONTENT_RANGE, value);
        }
    }
    headers.insert(
        hyper::header::CACHE_CONTROL,
        hyper::header::HeaderValue::from_static("no-store"),
    );
    response
}

/// 仅当活动表仍指向当前单文件 tracker 时移除，避免旧流误删新任务映射。
fn remove_single_download_if_same(state: &WebServiceState, tracker: &Arc<SingleFileDownload>) {
    {
        let mut trackers = lock(&state.single_downloads);
        let owns_entry = trackers
            .get(&tracker.map_key)
            .is_some_and(|current| Arc::ptr_eq(current, tracker));
        if owns_entry {
            trackers.remove(&tracker.map_key);
        }
    }
    {
        let mut actives = lock(&state.active_batches);
        let owns_entry = actives
            .get(&tracker.batch_id)
            .is_some_and(|current| Arc::ptr_eq(current, &tracker.cancel));
        if owns_entry {
            actives.remove(&tracker.batch_id);
        }
    }
}

/// 单文件进入空闲宽限：仍无新流且已启动则判定取消/失败；有新流或被取消会唤醒/失效。
fn schedule_single_download_idle(
    state: Arc<WebServiceState>,
    tracker: Arc<SingleFileDownload>,
    generation: u64,
) {
    tokio::spawn(async move {
        tokio::select! {
            _ = tokio::time::sleep(BATCH_IDLE_GRACE) => {}
            _ = tracker.cancel_notify.notified() => {}
        }
        if tracker.expire_idle(generation).await {
            remove_single_download_if_same(&state, &tracker);
        }
    });
}

/// 仅当活动表仍指向当前批次状态时移除，避免旧流误删同批次新尝试。
fn remove_zip_batch_if_same(state: &WebServiceState, batch_id: &str, tracker: &Arc<BatchDownload>) {
    let mut batches = lock(&state.zip_batches);
    let owns_entry = batches
        .get(batch_id)
        .is_some_and(|current| Arc::ptr_eq(current, tracker));
    if owns_entry {
        batches.remove(batch_id);
    }
}

/// 批次进入空闲宽限：仍无新流且已启动则判定取消/失败；有新流或被取消会唤醒/失效。
fn schedule_zip_batch_idle(
    state: Arc<WebServiceState>,
    batch_id: String,
    tracker: Arc<BatchDownload>,
    generation: u64,
) {
    tokio::spawn(async move {
        tokio::select! {
            _ = tokio::time::sleep(BATCH_IDLE_GRACE) => {}
            _ = tracker.cancel_notify.notified() => {}
        }
        let tracker_for_expire = Arc::clone(&tracker);
        let state_for_cleanup = Arc::clone(&state);
        let expired =
            tokio::task::spawn_blocking(move || tracker_for_expire.expire_idle(generation))
                .await
                .unwrap_or(false);
        if expired {
            remove_zip_batch_if_same(&state_for_cleanup, &batch_id, &tracker);
        }
    });
}

/// ZIP 前导字节（首个本地文件头魔数），供浏览器下载预检的 Range 请求直接应答。
const ZIP_MAGIC_PREFIX: &[u8] = b"PK\x03\x04";

/// 下载预检响应：只返回 ZIP 开头请求范围内的字节与完整长度，不创建下载任务。
fn zip_probe_response(start: u64, end: u64, total_len: u64) -> Response<BoxBody> {
    let prefix = &ZIP_MAGIC_PREFIX[(start as usize)..=(end as usize)];
    let body = Full::new(Bytes::copy_from_slice(prefix))
        .map_err(|never| match never {})
        .boxed();
    let mut response = Response::new(body);
    *response.status_mut() = StatusCode::PARTIAL_CONTENT;
    let headers = response.headers_mut();
    headers.insert(
        CONTENT_TYPE,
        hyper::header::HeaderValue::from_static("application/zip"),
    );
    if let Ok(value) = hyper::header::HeaderValue::from_str(&format!(
        "attachment; filename=\"{}\"",
        zip_plan::zip_file_name()
    )) {
        headers.insert(CONTENT_DISPOSITION, value);
    }
    headers.insert(
        CONTENT_LENGTH,
        hyper::header::HeaderValue::from(prefix.len() as u64),
    );
    headers.insert(
        hyper::header::ACCEPT_RANGES,
        hyper::header::HeaderValue::from_static("bytes"),
    );
    if let Ok(value) =
        hyper::header::HeaderValue::from_str(&format!("bytes {start}-{end}/{total_len}"))
    {
        headers.insert(hyper::header::CONTENT_RANGE, value);
    }
    headers.insert(
        hyper::header::CACHE_CONTROL,
        hyper::header::HeaderValue::from_static("no-store"),
    );
    response
}

/// 下载批次 Range 起点越界：回 416 并给出总长（与单文件下载一致）。
fn zip_range_error_response(total_len: u64) -> Response<BoxBody> {
    let mut response = text_response(StatusCode::RANGE_NOT_SATISFIABLE, "范围超出文件大小");
    if let Ok(value) = hyper::header::HeaderValue::from_str(&format!("bytes */{total_len}")) {
        response
            .headers_mut()
            .insert(hyper::header::CONTENT_RANGE, value);
    }
    response
}

/// `POST /web/finish?token=`：上传完成回执（幂等 advisory）；未知 token 仍回 200（网络重试安全）。
async fn finish_session(
    query: &HashMap<String, String>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let Some(token) = query.get("token") else {
        log::debug!("上传完成回执缺少 token ip={}", peer.ip());
        return text_response(StatusCode::FORBIDDEN, "无效 token");
    };
    let removed_upload = {
        let mut uploads = lock(&state.uploads);
        match uploads.sessions.remove(token) {
            Some(session) if session.peer_ip == peer.ip().to_string() => {
                remove_tmp_files(&session);
                true
            }
            Some(session) => {
                // IP 不符：放回，不属该客户端。
                let keep_token = session.token.clone();
                uploads.sessions.insert(keep_token, session);
                false
            }
            None => false,
        }
    };
    if removed_upload {
        log::debug!("收到上传完成回执 token={}", redact_token(token));
        state
            .emit(ProgressEvent::Finished {
                token: token.clone(),
            })
            .await;
    }
    json_response(StatusCode::OK, "{\"ok\":true}")
}

/// 上传建会话请求体（浏览器生成文件标识）。
#[derive(serde::Deserialize)]
struct UploadPrepareBody {
    #[serde(default)]
    files: Vec<UploadPrepareFile>,
}

#[derive(serde::Deserialize)]
struct UploadPrepareFile {
    #[serde(default)]
    id: String,
    #[serde(rename = "fileName", default)]
    file_name: String,
    #[serde(default)]
    size: u64,
    #[serde(rename = "fileType", default)]
    file_type: String,
    /// 文本消息内容（仅手动输入的文本携带；接收端据此识别单条文本消息）。
    #[serde(default)]
    preview: Option<String>,
}

/// 上传建会话响应体。
#[derive(serde::Serialize)]
struct UploadListResponse {
    token: String,
    #[serde(rename = "shareId")]
    share_id: String,
    files: HashMap<String, UploadFileMeta>,
}

#[derive(serde::Serialize)]
struct UploadFileMeta {
    #[serde(rename = "fileName")]
    file_name: String,
    size: u64,
}

/// 建会话请求体上限（JSON 小包，防刷）。
const PREPARE_BODY_LIMIT: usize = 1024 * 1024;
/// 单次建会话文件数上限。
const MAX_UPLOAD_FILES: usize = 64;

/// 读请求体并设上限（超限即错，不读完）。
async fn read_body_capped(body: Incoming, limit: usize) -> Result<Vec<u8>, ()> {
    use http_body_util::BodyExt;
    let mut body = body;
    let mut buf: Vec<u8> = Vec::new();
    loop {
        match body.frame().await {
            None => return Ok(buf),
            Some(Ok(frame)) => {
                if let Some(data) = frame.data_ref() {
                    if buf.len() + data.len() > limit {
                        return Err(());
                    }
                    buf.extend_from_slice(data);
                }
            }
            Some(Err(_)) => return Err(()),
        }
    }
}

/// 文件名清洗（去分隔符，空名回退）。
fn sanitize_file_name(name: &str) -> String {
    let cleaned: String = name.replace(['/', '\\'], "-").trim().to_string();
    if cleaned.is_empty() {
        "unnamed".to_string()
    } else {
        cleaned
    }
}

/// `POST /web/prepare-upload?client=&token=`（请求体 JSON）：
/// 建会话后立即回 202（token/shareId），页面轮询 `/web/upload-status` 等待决策；
/// token 有效（同 IP）已接受回 200 文件表，待确认回 202；
/// 无 token 时按 client 且同一批文件复用本页面尚未拿到响应的会话；换批或不同 client 各自建会话；
/// 上传未开放或分享停止回 404 并携带原因码 JSON。接受即整批接收，不逐文件选择。
async fn prepare_upload(
    body: Incoming,
    query: &HashMap<String, String>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
    user_agent: Option<String>,
) -> Response<BoxBody> {
    let now = Instant::now();
    state.sweep_all(now).await;
    if lock(&state.caps).share_state == ShareState::Stopped {
        log::debug!("分享已结束，拒绝上传请求 ip={}", peer.ip());
        return upload_reason_response(StatusCode::NOT_FOUND, UploadEndReason::ShareEnded);
    }
    if !lock(&state.caps).upload_enabled {
        log::debug!("上传入口未开放 ip={}", peer.ip());
        return upload_reason_response(StatusCode::NOT_FOUND, UploadEndReason::UploadDisabled);
    }
    let client_id: String = query.get("client").cloned().unwrap_or_default();
    // 复用：token 有效、同 IP。已接受回表；待确认回 202 供页面继续轮询。
    if let Some(token) = query.get("token") {
        let uploads = lock(&state.uploads);
        if let Some(session) = uploads.sessions.get(token) {
            if session.peer_ip == peer.ip().to_string() {
                let accepted = matches!(session.state, UploadState::Accepted);
                let share_id = session.share_id.clone();
                drop(uploads);
                if accepted {
                    lock(&state.uploads).touch(token, now);
                    log::debug!(
                        "复用已接受的上传会话 token={} ip={}",
                        redact_token(token),
                        peer.ip()
                    );
                    return upload_list_response(&state, token);
                }
                return pending_upload_response(token, &share_id);
            }
            log::warn!(
                "上传会话归属校验失败 token={} ip={}",
                redact_token(token),
                peer.ip()
            );
            return text_response(StatusCode::FORBIDDEN, "无效 token");
        }
        // token 已失效：页面旧会话作废，继续按新请求建会话。
    }
    // 请求体：文件清单（同一 client 的重试需要比对是否同一批文件）。
    let raw = match read_body_capped(body, PREPARE_BODY_LIMIT).await {
        Ok(raw) => raw,
        Err(_) => {
            log::debug!("上传请求体过大 ip={}", peer.ip());
            return text_response(StatusCode::BAD_REQUEST, "请求体过大");
        }
    };
    let prepared: UploadPrepareBody = match serde_json::from_slice(&raw) {
        Ok(prepared) => prepared,
        Err(_) => {
            log::debug!("上传请求体不是合法 JSON ip={}", peer.ip());
            return text_response(StatusCode::BAD_REQUEST, "请求体不是合法 JSON");
        }
    };
    if prepared.files.is_empty() || prepared.files.len() > MAX_UPLOAD_FILES {
        log::debug!(
            "上传文件数量非法 count={} ip={}",
            prepared.files.len(),
            peer.ip()
        );
        if prepared.files.len() > MAX_UPLOAD_FILES {
            return upload_reason_response(StatusCode::BAD_REQUEST, UploadEndReason::TooManyFiles);
        }
        return text_response(StatusCode::BAD_REQUEST, "文件数量非法");
    }
    let mut seen_ids: HashSet<String> = HashSet::new();
    for entry in prepared.files.iter() {
        if entry.id.is_empty() || sanitize_file_name(&entry.file_name).is_empty() {
            log::debug!("上传文件名为空或非法 ip={}", peer.ip());
            return text_response(StatusCode::BAD_REQUEST, "文件名非法");
        }
        if !seen_ids.insert(entry.id.clone()) {
            log::debug!("上传文件标识重复 id={} ip={}", entry.id, peer.ip());
            return text_response(StatusCode::BAD_REQUEST, "文件标识重复");
        }
    }
    let batch_key: String = prepared
        .files
        .iter()
        .map(|entry| format!("{}:{}:{}", entry.id, entry.file_name, entry.size))
        .collect::<Vec<String>>()
        .join("|");
    // 同一页面（client）已有会话：
    // - 同一批文件：响应丢失后的重试，直接回对应状态；
    // - 不同批文件：页面已换新选择，结束旧会话后重建。
    if !client_id.is_empty() {
        let (reuse, removed) = {
            let mut uploads = lock(&state.uploads);
            let found = uploads
                .sessions
                .values()
                .find(|session| {
                    session.peer_ip == peer.ip().to_string() && session.client_id == client_id
                })
                .map(|session| {
                    (
                        session.token.clone(),
                        session.share_id.clone(),
                        matches!(session.state, UploadState::Accepted),
                        session.batch_key == batch_key,
                    )
                });
            match found {
                Some((token, share_id, accepted, true)) => {
                    (Some((token, share_id, accepted)), None)
                }
                Some((token, _, _, false)) => (None, uploads.sessions.remove(&token)),
                None => (None, None),
            }
        };
        if let Some(session) = removed {
            remove_tmp_files(&session);
            log::debug!(
                "同页面换批上传，结束旧会话 token={} ip={}",
                redact_token(&session.token),
                peer.ip()
            );
            state
                .emit(ProgressEvent::Finished {
                    token: session.token.clone(),
                })
                .await;
        }
        if let Some((token, share_id, accepted)) = reuse {
            if accepted {
                lock(&state.uploads).touch(&token, now);
                return upload_list_response(&state, &token);
            }
            return pending_upload_response(&token, &share_id);
        }
    }
    // 建待确认会话：最终路径去重命名。
    let token: String = uuid::Uuid::new_v4().to_string();
    let upload_dir = lock(&state.upload_dir).clone();
    if let Err(e) = std::fs::create_dir_all(&upload_dir) {
        log::error!("创建上传目录失败 dir={} {e:?}", upload_dir.display());
        return upload_reason_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            UploadEndReason::SaveFailed,
        );
    }
    let mut files: HashMap<String, UploadFile> = HashMap::new();
    for entry in prepared.files.iter() {
        let stem = sanitize_file_name(&entry.file_name);
        let mut candidate = upload_dir.join(&stem);
        let mut serial: u32 = 1;
        while candidate.exists() && serial < 1000 {
            let suffixed = format!(
                "{}_{serial}",
                stem.rsplit_once('.')
                    .map(|(head, ext)| format!("{head}.{ext}"))
                    .unwrap_or_else(|| stem.clone())
            );
            candidate = upload_dir.join(suffixed);
            serial += 1;
        }
        files.insert(
            entry.id.clone(),
            UploadFile {
                file_id: entry.id.clone(),
                file_name: stem,
                file_type: entry.file_type.clone(),
                preview: entry.preview.clone(),
                size: entry.size,
                received: 0,
                path: candidate.to_string_lossy().into_owned(),
                done: false,
                uploading: false,
            },
        );
    }
    let share_id: String = lock(&state.share_id).clone();
    {
        let mut uploads = lock(&state.uploads);
        uploads.insert_pending(UploadSession {
            token: token.clone(),
            client_id,
            batch_key,
            share_id: share_id.clone(),
            peer_ip: peer.ip().to_string(),
            user_agent: user_agent.clone(),
            created_at: now,
            last_activity: now,
            state: UploadState::Pending { decision_tx: None },
            declared_files: prepared.files.len(),
            files,
            download_started: false,
        });
    }
    // 待确认事件（NAPI 侧转确认弹窗；文件清单随事件下发）。
    let pending_files: Option<Vec<AdapterFileDto>> = {
        let uploads = lock(&state.uploads);
        uploads.sessions.get(&token).map(|session| {
            session
                .files
                .values()
                .map(|entry| AdapterFileDto {
                    id: entry.file_id.clone(),
                    file_name: entry.file_name.clone(),
                    size: entry.size,
                    file_type: entry.file_type.clone(),
                    preview: entry.preview.clone(),
                    sha256: None,
                })
                .collect()
        })
    };
    if let Some(files) = pending_files {
        state
            .emit(ProgressEvent::PrepareUploadRequested {
                token: token.clone(),
                ip: peer.ip().to_string(),
                user_agent,
                files,
            })
            .await;
    }
    log::debug!(
        "建待确认上传会话 token={} ip={}",
        redact_token(&token),
        peer.ip()
    );
    pending_upload_response(&token, &share_id)
}

/// 待确认上传会话的 202 响应：页面据此持有 token 并轮询状态。
fn pending_upload_response(token: &str, share_id: &str) -> Response<BoxBody> {
    #[derive(serde::Serialize)]
    struct PendingBody<'a> {
        token: &'a str,
        #[serde(rename = "shareId")]
        share_id: &'a str,
        state: &'static str,
    }
    let body = PendingBody {
        token,
        share_id,
        state: "pending",
    };
    let text: String = serde_json::to_string(&body).unwrap_or_else(|_| "{}".to_string());
    json_response(StatusCode::ACCEPTED, &text)
}

/// 按 token 下发表（会话缺失时回 408，调用方刷新重试即建新会话）。
fn upload_list_response(state: &WebServiceState, token: &str) -> Response<BoxBody> {
    let uploads = lock(&state.uploads);
    let Some(session) = uploads.sessions.get(token) else {
        return text_response(StatusCode::REQUEST_TIMEOUT, "等待确认超时");
    };
    let mut files: HashMap<String, UploadFileMeta> = HashMap::new();
    for (id, entry) in session.files.iter() {
        files.insert(
            id.clone(),
            UploadFileMeta {
                file_name: entry.file_name.clone(),
                size: entry.size,
            },
        );
    }
    let body = UploadListResponse {
        token: token.to_string(),
        share_id: session.share_id.clone(),
        files,
    };
    let text: String = serde_json::to_string(&body).unwrap_or_else(|_| "{}".to_string());
    json_response(StatusCode::OK, &text)
}

/// `GET /web/upload-status?token=`：只读查询上传会话，供页面等待确认/刷新后恢复。
/// 同时作为页面心跳：刷新活动时刻并取消离开宽限；会话已终结回 404（原因墓碑命中时
/// 带 `state` 与 `reason` JSON），归属 IP 不符回 403。
fn upload_status_response(
    query: &HashMap<String, String>,
    state: &WebServiceState,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let Some(token) = query.get("token").cloned() else {
        return text_response(StatusCode::BAD_REQUEST, "缺少 token");
    };
    let peer_ip: String = peer.ip().to_string();
    // 锁内只取快照，文件列表组装与排序放在锁外
    let active = {
        let uploads = lock(&state.uploads);
        match uploads.sessions.get(&token) {
            Some(session) => {
                if session.peer_ip != peer_ip {
                    log::warn!(
                        "上传状态查询归属校验失败 token={} ip={}",
                        redact_token(&token),
                        peer.ip()
                    );
                    return text_response(StatusCode::FORBIDDEN, "无效 token");
                }
                let state_text: &'static str = match session.state {
                    UploadState::Pending { .. } => "pending",
                    UploadState::Accepted => "accepted",
                };
                let snapshot: Vec<(String, String, u64, bool)> = session
                    .files
                    .values()
                    .map(|file| {
                        (
                            file.file_id.clone(),
                            file.file_name.clone(),
                            file.size,
                            file.done,
                        )
                    })
                    .collect();
                Some((state_text, session.declared_files, snapshot))
            }
            None => None,
        }
    };
    let (state_text, declared_files, snapshot) = match active {
        Some(active) => active,
        None => {
            // 会话已终结：带原因码的 404 JSON 让页面展示具体失败原因。
            if let Some(reason) = lock(&state.uploads).lookup_end(&token, &peer_ip) {
                return upload_ended_response(reason);
            }
            return text_response(StatusCode::NOT_FOUND, "会话已结束");
        }
    };
    // 页面仍在轮询即视为存活：取消离开宽限，避免刷新后的待确认会话被宽限收掉。
    state.touch_upload(&token);
    #[derive(serde::Serialize)]
    struct UploadStatusFile {
        id: String,
        #[serde(rename = "fileName")]
        file_name: String,
        size: u64,
        done: bool,
    }
    #[derive(serde::Serialize)]
    struct UploadStatusBody {
        token: String,
        state: &'static str,
        #[serde(rename = "declaredFiles")]
        declared_files: usize,
        files: Vec<UploadStatusFile>,
    }
    let mut files: Vec<UploadStatusFile> = snapshot
        .into_iter()
        .map(|(id, file_name, size, done)| UploadStatusFile {
            id,
            file_name,
            size,
            done,
        })
        .collect();
    files.sort_by_key(|file| {
        file.id
            .strip_prefix('f')
            .and_then(|rest| rest.parse::<u64>().ok())
            .unwrap_or(u64::MAX)
    });
    let body = UploadStatusBody {
        token,
        state: state_text,
        declared_files,
        files,
    };
    let text: String = serde_json::to_string(&body).unwrap_or_else(|_| "{}".to_string());
    json_response(StatusCode::OK, &text)
}

/// 带原因码的上传失败 JSON 响应（页面按原因码映射具体提示）。
fn upload_reason_response(status: StatusCode, reason: UploadEndReason) -> Response<BoxBody> {
    #[derive(serde::Serialize)]
    struct ReasonBody {
        reason: &'static str,
    }
    let text = serde_json::to_string(&ReasonBody {
        reason: reason.as_str(),
    })
    .unwrap_or_else(|_| "{}".to_string());
    json_response(status, &text)
}

/// 已终结上传会话的状态查询响应：404 + JSON 状态与原因码。
fn upload_ended_response(reason: UploadEndReason) -> Response<BoxBody> {
    #[derive(serde::Serialize)]
    struct EndedBody {
        state: &'static str,
        reason: &'static str,
    }
    let text = serde_json::to_string(&EndedBody {
        state: "ended",
        reason: reason.as_str(),
    })
    .unwrap_or_else(|_| "{}".to_string());
    json_response(StatusCode::NOT_FOUND, &text)
}

/// 上传会话已结束/不存在时的 403 响应：命中原因墓碑时带 JSON 原因码。
fn upload_gone_response(
    state: &WebServiceState,
    token: &str,
    peer_ip: &str,
    fallback_message: &str,
) -> Response<BoxBody> {
    if let Some(reason) = lock(&state.uploads).lookup_end(token, peer_ip) {
        return upload_reason_response(StatusCode::FORBIDDEN, reason);
    }
    text_response(StatusCode::FORBIDDEN, fallback_message)
}

/// `POST /web/upload?token=&fileId=`：请求体即文件字节，流式追加写入。
/// 失败响应带原因码 JSON：会话已结束/无效回 403，超声明 413（删临时文件并摘除条目），
/// 短包/请求体读取失败 400，写入失败 500；完成改名 + `UploadDone`；同文件并发回 409。
async fn receive_upload(
    req: Request<Incoming>,
    query: &HashMap<String, String>,
    state: Arc<WebServiceState>,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let now = Instant::now();
    state.sweep_all(now).await;
    let Some(token) = query.get("token") else {
        log::debug!("上传请求缺少 token ip={}", peer.ip());
        return text_response(StatusCode::FORBIDDEN, "无效 token");
    };
    let Some(file_id) = query.get("fileId") else {
        log::debug!(
            "上传请求缺少 fileId token={} ip={}",
            redact_token(token),
            peer.ip()
        );
        return text_response(StatusCode::BAD_REQUEST, "缺少 fileId");
    };
    let peer_ip: String = peer.ip().to_string();
    // 占位：校验 + 置并发守卫（锁内短操作，IO 在锁外）；会话已移除时释放锁后查原因墓碑。
    let lookup = {
        let mut uploads = lock(&state.uploads);
        match uploads.sessions.get_mut(token) {
            None => None,
            Some(session) => {
                if session.peer_ip != peer_ip {
                    log::warn!(
                        "上传会话归属校验失败 token={} ip={}",
                        redact_token(token),
                        peer.ip()
                    );
                    return text_response(StatusCode::FORBIDDEN, "无效 token");
                }
                if !matches!(session.state, UploadState::Accepted) {
                    log::debug!(
                        "上传会话尚未接受 token={} ip={}",
                        redact_token(token),
                        peer.ip()
                    );
                    return text_response(StatusCode::FORBIDDEN, "会话未接受");
                }
                let Some(entry) = session.files.get_mut(file_id) else {
                    log::debug!(
                        "上传文件不在会话清单 file={} token={}",
                        file_id,
                        redact_token(token)
                    );
                    return text_response(StatusCode::FORBIDDEN, "无效 fileId");
                };
                if entry.done {
                    log::debug!(
                        "文件已上传完成，重复请求按幂等成功返回 file={} token={}",
                        file_id,
                        redact_token(token)
                    );
                    let body = format!(
                        "{{\"ok\":true,\"received\":{},\"alreadyDone\":true}}",
                        entry.received
                    );
                    return json_response(StatusCode::OK, &body);
                }
                if entry.uploading {
                    log::debug!(
                        "文件正在上传，并发请求被拒 file={} token={}",
                        file_id,
                        redact_token(token)
                    );
                    return text_response(StatusCode::CONFLICT, "文件正在上传中");
                }
                entry.uploading = true;
                session.download_started = true;
                session.last_activity = now;
                Some((
                    part_path(&entry.path),
                    entry.path.clone(),
                    entry.size,
                    token.clone(),
                    file_id.clone(),
                ))
            }
        }
    };
    let Some((tmp_path, final_path, total, token_owned, file_id_owned)) = lookup else {
        log::debug!(
            "上传会话不存在或已过期 token={} ip={}",
            redact_token(token),
            peer.ip()
        );
        return upload_gone_response(&state, token, &peer_ip, "无效 token");
    };
    let outcome = stream_upload_body(
        req.into_body(),
        &tmp_path,
        total,
        &state,
        &token_owned,
        &file_id_owned,
    )
    .await;
    // 收尾（锁内短操作，只做记账与决策；发射与返回在锁外）。
    enum UploadFinish {
        SaveFailed,
        BodyFailed,
        Done { received: u64 },
        Overflow,
        Short,
    }
    let action = {
        let mut uploads = lock(&state.uploads);
        match uploads.sessions.get_mut(&token_owned) {
            None => None,
            Some(session) => match session.files.get_mut(&file_id_owned) {
                None => {
                    remove_part_file_and_dir(&tmp_path);
                    log::debug!(
                        "上传收尾时文件条目已移除 token={} file={}",
                        redact_token(&token_owned),
                        file_id_owned
                    );
                    return text_response(StatusCode::FORBIDDEN, "无效 fileId");
                }
                Some(entry) => {
                    entry.uploading = false;
                    session.last_activity = Instant::now();
                    Some(match outcome {
                        UploadOutcome::Complete { received } => {
                            if let Err(e) = std::fs::rename(&tmp_path, &final_path) {
                                remove_part_file_and_dir(&tmp_path);
                                session.files.remove(&file_id_owned);
                                log::error!(
                                    "上传文件落盘失败 token={} file={} path={}: {e}",
                                    redact_token(&token_owned),
                                    file_id_owned,
                                    final_path
                                );
                                UploadFinish::SaveFailed
                            } else {
                                entry.done = true;
                                entry.received = received;
                                UploadFinish::Done { received }
                            }
                        }
                        UploadOutcome::Overflow => {
                            remove_part_file_and_dir(&tmp_path);
                            session.files.remove(&file_id_owned);
                            UploadFinish::Overflow
                        }
                        UploadOutcome::Short { received } => {
                            entry.received = received;
                            remove_part_file_and_dir(&tmp_path);
                            UploadFinish::Short
                        }
                        UploadOutcome::BodyError => {
                            remove_part_file_and_dir(&tmp_path);
                            UploadFinish::BodyFailed
                        }
                        UploadOutcome::StorageError => {
                            remove_part_file_and_dir(&tmp_path);
                            UploadFinish::SaveFailed
                        }
                    })
                }
            },
        }
    };
    let Some(action) = action else {
        remove_part_file_and_dir(&tmp_path);
        log::debug!(
            "上传收尾时会话已结束 token={} file={}",
            redact_token(&token_owned),
            file_id_owned
        );
        return upload_gone_response(&state, &token_owned, &peer_ip, "无效 token");
    };
    match action {
        UploadFinish::SaveFailed => upload_reason_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            UploadEndReason::SaveFailed,
        ),
        UploadFinish::BodyFailed => {
            upload_reason_response(StatusCode::BAD_REQUEST, UploadEndReason::Interrupted)
        }
        UploadFinish::Done { received } => {
            state
                .emit(ProgressEvent::UploadDone {
                    token: token_owned,
                    file_id: file_id_owned,
                    path: final_path,
                })
                .await;
            json_response(
                StatusCode::OK,
                &format!("{{\"ok\":true,\"received\":{received}}}"),
            )
        }
        UploadFinish::Overflow => {
            upload_reason_response(StatusCode::PAYLOAD_TOO_LARGE, UploadEndReason::SizeMismatch)
        }
        UploadFinish::Short => {
            upload_reason_response(StatusCode::BAD_REQUEST, UploadEndReason::Interrupted)
        }
    }
}

/// 上传流式写入结果。
enum UploadOutcome {
    /// 交付完整（字节数 == 声明）。
    Complete { received: u64 },
    /// 超出声明（已删临时文件）。
    Overflow,
    /// 提前结束（已删临时文件）。
    Short { received: u64 },
    /// 请求体读取失败（网络中断、读超时、会话已结束）。
    BodyError,
    /// 本地写入失败（创建临时文件/写盘/flush 失败）。
    StorageError,
}

/// 请求体流式追加到临时文件（上限为声明大小；进度按绝对字节上报）。
async fn stream_upload_body(
    body: Incoming,
    tmp_path: &std::path::Path,
    total: u64,
    state: &WebServiceState,
    token: &str,
    file_id: &str,
) -> UploadOutcome {
    use http_body_util::BodyExt;
    use tokio::io::AsyncWriteExt;
    let mut body = body;
    // 目标目录下的应用保留临时区：进程被强制终止时只会留下该临时区中的半成品，
    // 下次接受上传时由 UploadStore::set_targets 安全清理。
    if let Some(parent) = tmp_path.parent() {
        if let Err(e) = std::fs::create_dir_all(parent) {
            log::error!("创建上传临时目录失败 path={}: {e}", parent.display());
            return UploadOutcome::StorageError;
        }
    }
    let mut file = match tokio::fs::File::create(tmp_path).await {
        Ok(file) => file,
        Err(e) => {
            log::error!("创建上传临时文件失败 path={}: {e}", tmp_path.display());
            return UploadOutcome::StorageError;
        }
    };
    let mut received: u64 = 0;
    let mut throttle = ProgressThrottle::new();
    let body_idle_timeout = lock(&state.uploads).timeouts.idle;
    'frames: loop {
        // 应用侧结束任务会移除上传会话：立即停止写入并清理临时文件。
        // 读请求体带空闲超时，并周期性复查会话是否仍存活，避免断网/取消后长期占住连接。
        let idle_deadline = tokio::time::Instant::now() + body_idle_timeout;
        let frame = {
            let mut frame_fut = std::pin::pin!(body.frame());
            loop {
                if !state.upload_session_active(token) {
                    log::debug!(
                        "上传会话已结束，停止写入 token={} file={}",
                        redact_token(token),
                        file_id
                    );
                    return UploadOutcome::BodyError;
                }
                tokio::select! {
                    biased;
                    _ = tokio::time::sleep_until(idle_deadline) => {
                        log::warn!(
                            "上传请求体读取超时 token={} file={} 已收={}",
                            redact_token(token),
                            file_id,
                            received
                        );
                        return UploadOutcome::BodyError;
                    }
                    _ = tokio::time::sleep(Duration::from_millis(500)) => {
                        continue;
                    }
                    result = &mut frame_fut => {
                        break result;
                    }
                }
            }
        };
        let chunk = match frame {
            None => break 'frames,
            Some(Ok(frame)) => {
                if let Some(data) = frame.data_ref() {
                    data.clone()
                } else {
                    continue;
                }
            }
            Some(Err(e)) => {
                log::warn!(
                    "上传请求体读取失败 token={} file={}: {e}",
                    redact_token(token),
                    file_id
                );
                return UploadOutcome::BodyError;
            }
        };
        if received + chunk.len() as u64 > total {
            log::warn!(
                "上传内容超出声明大小 token={} file={} 声明={} 已收={} 本块={}",
                redact_token(token),
                file_id,
                total,
                received,
                chunk.len()
            );
            return UploadOutcome::Overflow;
        }
        if let Err(e) = file.write_all(&chunk).await {
            log::error!(
                "上传写入失败 token={} file={} path={}: {e}",
                redact_token(token),
                file_id,
                tmp_path.display()
            );
            return UploadOutcome::StorageError;
        }
        received += chunk.len() as u64;
        if throttle.allow(Instant::now()) {
            state.touch_upload(token);
            state
                .emit(ProgressEvent::UploadProgress {
                    token: token.to_string(),
                    file_id: file_id.to_string(),
                    received_bytes: received,
                    total_bytes: total,
                })
                .await;
        }
    }
    // `tokio::fs::File` 的写入先落内部缓冲、由后台阻塞任务真正写盘，`write_all`
    // 返回时数据可能还没进文件；必须 flush 等这次写入完成，否则随后 `rename`
    // 会把还没写完的临时文件改名，交付文件可能为空或偏短。
    if let Err(e) = file.flush().await {
        log::error!(
            "上传写入落盘失败 token={} file={} path={}: {e}",
            redact_token(token),
            file_id,
            tmp_path.display()
        );
        return UploadOutcome::StorageError;
    }
    if received == total {
        UploadOutcome::Complete { received }
    } else {
        log::warn!(
            "上传内容不足 token={} file={} 已收={} 声明={}",
            redact_token(token),
            file_id,
            received,
            total
        );
        UploadOutcome::Short { received }
    }
}

/// 内容下发（fd 走 dup+pread 副本直读，路径走文件流式读）。
/// 每块成功送入响应体通道后同步交付字节给单文件协调状态；任务进度/终态由 tracker 统一收尾。
async fn serve_content(
    source: FileSource,
    file_id: String,
    start: u64,
    end_exclusive: u64,
    body_tx: mpsc::Sender<Bytes>,
    tracker: Option<Arc<SingleFileDownload>>,
) -> (DownloadOutcome, Option<String>) {
    // 已由 `locate_source` 复制好的内容源：fd 副本在任务结束时关闭。
    struct OwnedFd(libc::c_int);
    impl Drop for OwnedFd {
        fn drop(&mut self) {
            // SAFETY: OwnedFd 独占该 dup fd，只在 Drop 中关闭一次，无重复关闭。
            unsafe {
                libc::close(self.0);
            }
        }
    }
    let mut outcome = DownloadOutcome::Succeeded;
    let mut error: Option<String> = None;
    let mut delivered: u64 = 0;
    let expected: u64 = end_exclusive.saturating_sub(start);
    let cancel_flag = tracker.as_ref().map(|item| Arc::clone(&item.cancel));
    let is_cancelled = || {
        cancel_flag
            .as_ref()
            .is_some_and(|flag| flag.load(Ordering::Relaxed))
    };

    match source {
        FileSource::Fd(fd) => {
            let dup_fd = OwnedFd(fd);
            let raw_fd: libc::c_int = dup_fd.0;
            let mut cursor: u64 = start;
            while delivered < expected {
                if is_cancelled() {
                    outcome = DownloadOutcome::Cancelled;
                    error = Some("下载已取消".to_string());
                    break;
                }
                let want: usize = ((expected - delivered).min(READ_BUF_SIZE as u64)) as usize;
                let mut buf = vec![0u8; want];
                let offset = cursor as libc::off_t;
                let chunk = tokio::task::spawn_blocking(move || {
                    // SAFETY: raw_fd 位于本任务独占的 OwnedFd 生命周期内且调用等待完成，
                    // buf 为本任务独享的可写切片；pread 只读文件且不改变共享偏移。
                    let n = unsafe {
                        libc::pread(
                            raw_fd,
                            buf.as_mut_ptr().cast::<libc::c_void>(),
                            want,
                            offset,
                        )
                    };
                    (n, buf)
                })
                .await;
                let Ok((n, mut buf)) = chunk else {
                    outcome = DownloadOutcome::Failed;
                    error = Some("读文件任务失败".to_string());
                    break;
                };
                if n <= 0 {
                    outcome = DownloadOutcome::Failed;
                    error = Some("源文件读取不足".to_string());
                    break;
                }
                let n = n as u64;
                let chunk_offset = cursor;
                buf.truncate(n as usize);
                match send_body_chunk_async(&body_tx, Bytes::from(buf), cancel_flag.as_ref()).await
                {
                    Ok(()) => {
                        cursor = cursor.saturating_add(n);
                        delivered = delivered.saturating_add(n);
                        if let Some(tracker) = &tracker {
                            tracker.note_delivered(chunk_offset, n).await;
                        }
                    }
                    Err(ChunkSendError::Cancelled) => {
                        outcome = DownloadOutcome::Cancelled;
                        error = Some("下载已取消".to_string());
                        break;
                    }
                    Err(ChunkSendError::Closed) => {
                        outcome = DownloadOutcome::Cancelled;
                        error = Some("客户端已断开".to_string());
                        break;
                    }
                }
            }
        }
        FileSource::Path(path) => {
            let mut file_opt = tokio::fs::File::open(&path).await.ok();
            if file_opt.is_none() {
                outcome = DownloadOutcome::Failed;
                error = Some("打开源文件失败".to_string());
            }
            if let Some(mut file) = file_opt.take() {
                use std::io::SeekFrom;
                use tokio::io::{AsyncReadExt, AsyncSeekExt};
                if file.seek(SeekFrom::Start(start)).await.is_err() {
                    outcome = DownloadOutcome::Failed;
                    error = Some("定位源文件失败".to_string());
                } else {
                    let mut cursor: u64 = start;
                    while delivered < expected {
                        if is_cancelled() {
                            outcome = DownloadOutcome::Cancelled;
                            error = Some("下载已取消".to_string());
                            break;
                        }
                        let want: usize =
                            ((expected - delivered).min(READ_BUF_SIZE as u64)) as usize;
                        let mut buf = vec![0u8; want];
                        let n = match file.read(&mut buf).await {
                            Ok(n) => n,
                            Err(_) => {
                                outcome = DownloadOutcome::Failed;
                                error = Some("读取源文件失败".to_string());
                                break;
                            }
                        };
                        if n == 0 {
                            outcome = DownloadOutcome::Failed;
                            error = Some("源文件读取不足".to_string());
                            break;
                        }
                        let n = n as u64;
                        let chunk_offset = cursor;
                        buf.truncate(n as usize);
                        match send_body_chunk_async(
                            &body_tx,
                            Bytes::from(buf),
                            cancel_flag.as_ref(),
                        )
                        .await
                        {
                            Ok(()) => {
                                cursor = cursor.saturating_add(n);
                                delivered = delivered.saturating_add(n);
                                if let Some(tracker) = &tracker {
                                    tracker.note_delivered(chunk_offset, n).await;
                                }
                            }
                            Err(ChunkSendError::Cancelled) => {
                                outcome = DownloadOutcome::Cancelled;
                                error = Some("下载已取消".to_string());
                                break;
                            }
                            Err(ChunkSendError::Closed) => {
                                outcome = DownloadOutcome::Cancelled;
                                error = Some("客户端已断开".to_string());
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    if delivered != expected && outcome == DownloadOutcome::Succeeded {
        outcome = DownloadOutcome::Failed;
        error = Some("下发长度不符".to_string());
    }
    match outcome {
        DownloadOutcome::Failed => log::error!(
            "下发失败 file={} 交付={} 期望={} error={}",
            file_id,
            delivered,
            expected,
            error.as_deref().unwrap_or("")
        ),
        DownloadOutcome::Cancelled => log::debug!(
            "下发未完成 file={} 交付={} 期望={} error={}",
            file_id,
            delivered,
            expected,
            error.as_deref().unwrap_or("")
        ),
        DownloadOutcome::Succeeded => {}
    }
    (outcome, error)
}

/// 范围请求（`Range` 头解析结果）。
enum RangeRequest {
    /// 从头下发（无头或非法头）。
    Full,
    /// 从偏移下发到末尾或指定末端（含）。
    Partial { start: u64, end: u64 },
    /// 起点超出声明大小。
    Unsatisfiable,
}

/// 解析 `Range` 头：支持 `bytes=start-`/`bytes=start-end`/
/// `bytes=-suffix`；非法格式回落整包，起点越界判不可满足。
fn parse_range(header: Option<&str>, total: u64) -> RangeRequest {
    let header = match header {
        Some(header) => header.trim(),
        None => return RangeRequest::Full,
    };
    let spec = match header.strip_prefix("bytes=") {
        Some(spec) => spec.trim(),
        None => return RangeRequest::Full,
    };
    let (start_text, end_text) = match spec.split_once('-') {
        Some(pair) => pair,
        None => return RangeRequest::Full,
    };
    if start_text.is_empty() {
        // 后缀形式：最后 N 字节。
        if let Ok(suffix) = end_text.trim().parse::<u64>() {
            if suffix == 0 || total == 0 {
                return RangeRequest::Full;
            }
            let start = total.saturating_sub(suffix);
            return RangeRequest::Partial {
                start,
                end: total - 1,
            };
        }
        return RangeRequest::Full;
    }
    let Ok(start) = start_text.trim().parse::<u64>() else {
        return RangeRequest::Full;
    };
    if start >= total {
        return RangeRequest::Unsatisfiable;
    }
    if end_text.trim().is_empty() {
        return RangeRequest::Partial {
            start,
            end: total - 1,
        };
    }
    match end_text.trim().parse::<u64>() {
        Ok(end) if end >= start => RangeRequest::Partial {
            start,
            end: end.min(total - 1),
        },
        _ => RangeRequest::Full,
    }
}
/// 查询串解析（`+` 视为空格，`%XX` 解码；非法序列原样保留）。
fn parse_query(query: &str) -> HashMap<String, String> {
    let mut out: HashMap<String, String> = HashMap::new();
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (key, value) = match pair.split_once('=') {
            Some((key, value)) => (key, value),
            None => (pair, ""),
        };
        out.insert(percent_decode(key), percent_decode(value));
    }
    out
}

/// 百分号解码（`+` 为空格）。
fn percent_decode(input: &str) -> String {
    let mut out: Vec<u8> = Vec::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len()
                && bytes[i + 1].is_ascii_hexdigit()
                && bytes[i + 2].is_ascii_hexdigit() =>
            {
                let hex = &input[i + 1..i + 3];
                if let Ok(byte) = u8::from_str_radix(hex, 16) {
                    out.push(byte);
                    i += 3;
                } else {
                    out.push(b'%');
                    i += 1;
                }
            }
            byte => {
                out.push(byte);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// 文件名编码（RFC 5987 attr 字符集之外转 `%XX`，`/` 已在外层替换）。
fn percent_encode_attr(name: &str) -> String {
    const UNRESERVED: &[u8] =
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~!$&'()*+,;=:@";
    let mut out = String::with_capacity(name.len());
    for byte in name.as_bytes() {
        if UNRESERVED.contains(byte) {
            out.push(*byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

/// 请求首选语言（取 `Accept-Language` 首项，缺失回落简体中文）。
fn accept_language(req: &Request<Incoming>) -> &str {
    req.headers()
        .get(hyper::header::ACCEPT_LANGUAGE)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.split(',').next())
        .map(str::trim)
        .unwrap_or("")
}

/// 浏览器直接打开下载链接失败时的友好错误页。
///
/// 下载会话绝对 TTL 过期、下载被取消、分享换表或分享结束后的失效链接等，
/// 以浏览器导航方式到达时返回纯文本会让用户停在无法操作的错误页；
/// 统一给出「刷新页面」入口，刷新后重新走单页建会话流程。
fn download_error_response(
    req: &Request<Incoming>,
    status: StatusCode,
    message: &str,
) -> Response<BoxBody> {
    let i18n = web_page_i18n(accept_language(req));
    friendly_error_page(req, status, message, Some(("/", &i18n.refresh_page)))
}

/// 统一友好错误页（能力令牌失效、下载链接失效等）。
///
/// `action` 提供可点击出口（如刷新页面）；纯提示场景传 `None`，
/// 避免给出无法解决问题的按钮。
fn friendly_error_page(
    req: &Request<Incoming>,
    status: StatusCode,
    message: &str,
    action: Option<(&'static str, &str)>,
) -> Response<BoxBody> {
    let i18n = web_page_i18n(accept_language(req));
    let action_html: String = match action {
        Some((href, label)) => format!(r#"<a class="action" href="{href}">{label}</a>"#),
        None => String::new(),
    };
    let body: String = format!(
        r#"<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{app}</title>
<style>
  :root {{ color-scheme: light dark; }}
  body {{
    margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
    padding: 24px; box-sizing: border-box; font-family: system-ui, -apple-system, "HarmonyOS Sans", sans-serif;
    background: #f2f3f5; color: #1a1a1a;
  }}
  .card {{
    width: 100%; max-width: 360px; padding: 28px 24px; border-radius: 20px;
    background: #ffffff; text-align: center; box-shadow: 0 8px 32px rgba(0, 0, 0, 0.08);
  }}
  .brand {{ font-size: 14px; opacity: 0.55; margin-bottom: 12px; }}
  .message {{ font-size: 16px; line-height: 1.6; margin: 0 0 24px; }}
  .action {{
    display: inline-block; padding: 12px 28px; border-radius: 999px;
    background: #0a59f7; color: #ffffff; font-size: 15px; text-decoration: none;
  }}
  @media (prefers-color-scheme: dark) {{
    body {{ background: #121212; color: #f5f5f5; }}
    .card {{ background: #1e1e1e; box-shadow: none; }}
    .action {{ background: #2b6fe0; }}
  }}
</style>
</head>
<body>
<div class="card">
<div class="brand">{app}</div>
<p class="message">{message}</p>
{action}
</div>
</body>
</html>"#,
        app = i18n.app_name,
        message = message,
        action = action_html,
    );
    html_full_response(status, &body)
}

fn text_response(status: StatusCode, text: &str) -> Response<BoxBody> {
    full_response(status, "text/plain; charset=utf-8", text)
}

fn json_response(status: StatusCode, body: &str) -> Response<BoxBody> {
    full_response(status, "application/json", body)
}

fn html_full_response(status: StatusCode, body: &str) -> Response<BoxBody> {
    full_response(status, "text/html; charset=utf-8", body)
}

fn full_response(status: StatusCode, content_type: &str, body: &str) -> Response<BoxBody> {
    let body = Full::new(Bytes::from(body.to_string()))
        .map_err(|never| match never {})
        .boxed();
    let mut response = Response::new(body);
    *response.status_mut() = status;
    let headers = response.headers_mut();
    headers.insert(
        CONTENT_TYPE,
        hyper::header::HeaderValue::from_str(content_type)
            .unwrap_or(hyper::header::HeaderValue::from_static("text/plain")),
    );
    // 网页内容与接口都随分享状态实时变化，禁止浏览器缓存旧页面/旧文件表。
    headers.insert(
        hyper::header::CACHE_CONTROL,
        hyper::header::HeaderValue::from_static("no-store"),
    );
    headers.insert(
        hyper::header::X_CONTENT_TYPE_OPTIONS,
        hyper::header::HeaderValue::from_static("nosniff"),
    );
    response
}

/// 测试用：在回环地址上绑定空闲端口（调用方取 `local_addr` 得实际端口）。
pub async fn bind_loopback() -> std::io::Result<(TcpListener, SocketAddr)> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr: SocketAddr = listener.local_addr()?;
    Ok((listener, addr))
}

#[cfg(test)]
mod query_tests {
    use super::*;

    #[test]
    fn percent_decode_handles_raw_utf8_and_invalid_sequences() {
        assert_eq!(percent_decode("%中"), "%中");
        assert_eq!(percent_decode("%a中"), "%a中");
        assert_eq!(percent_decode("%😀"), "%😀");
        assert_eq!(percent_decode("%"), "%");
        assert_eq!(percent_decode("%G1"), "%G1");
        assert_eq!(percent_decode("%E4%B8%AD"), "中");
        assert_eq!(percent_decode("a+b"), "a b");
        assert_eq!(percent_decode("%FF"), "\u{FFFD}");
    }

    #[test]
    fn parse_query_splits_pairs_and_last_wins() {
        let parsed = parse_query("a=1&a=2&b=x+y&flag&empty=");
        assert_eq!(parsed.get("a").map(String::as_str), Some("2"));
        assert_eq!(parsed.get("b").map(String::as_str), Some("x y"));
        assert_eq!(parsed.get("flag").map(String::as_str), Some(""));
        assert_eq!(parsed.get("empty").map(String::as_str), Some(""));
    }
}

#[cfg(test)]
mod sse_tests {
    use super::*;

    async fn next_sse_frame(body: &mut BoxBody) -> Option<String> {
        let outcome = tokio::time::timeout(Duration::from_millis(500), body.frame()).await;
        let frame = match outcome {
            Ok(Some(Ok(frame))) => frame,
            _ => return None,
        };
        let data = frame.into_data().ok()?;
        Some(String::from_utf8_lossy(&data).into_owned())
    }

    #[tokio::test]
    async fn lagged_session_and_caps_streams_continue() {
        let (file_tx, _) = tokio::sync::broadcast::channel::<FileTableChange>(1);
        let (session_tx, _) = tokio::sync::broadcast::channel::<String>(1);
        let (caps_tx, _) = tokio::sync::broadcast::channel::<()>(1);
        let state = WebServiceState {
            file_events: Some(file_tx),
            session_events: Some(session_tx),
            caps_events: Some(caps_tx),
            ..Default::default()
        };
        let mut body: BoxBody = events_response(&state).into_body();
        // 容量 1 连续广播多次使接收端触发 Lagged；子流应跳过滞后并继续产出后续事件
        for token in ["t1", "t2", "t3"] {
            state
                .session_events
                .as_ref()
                .unwrap()
                .send(token.to_string())
                .unwrap();
        }
        for _ in 0..3 {
            state.caps_events.as_ref().unwrap().send(()).unwrap();
        }
        let mut seen_session = false;
        let mut seen_caps = false;
        for _ in 0..8 {
            let Some(text) = next_sse_frame(&mut body).await else {
                break;
            };
            if text.contains("event: session-end") && text.contains("t3") {
                seen_session = true;
            }
            if text.contains("event: caps") {
                seen_caps = true;
            }
            if seen_session && seen_caps {
                break;
            }
        }
        assert!(seen_session, "Lagged 后 session 子流应继续产出最新事件");
        assert!(seen_caps, "Lagged 后 caps 子流应继续产出事件");

        state
            .session_events
            .as_ref()
            .unwrap()
            .send("t4".to_string())
            .unwrap();
        state.caps_events.as_ref().unwrap().send(()).unwrap();
        let mut seen_t4 = false;
        let mut seen_caps_again = false;
        for _ in 0..8 {
            let Some(text) = next_sse_frame(&mut body).await else {
                break;
            };
            if text.contains("event: session-end") && text.contains("t4") {
                seen_t4 = true;
            }
            if text.contains("event: caps") {
                seen_caps_again = true;
            }
            if seen_t4 && seen_caps_again {
                break;
            }
        }
        assert!(seen_t4, "session 子流在 Lagged 后应继续响应新事件");
        assert!(seen_caps_again, "caps 子流在 Lagged 后应继续响应新事件");
    }
}

#[cfg(test)]
mod zip_name_tests {
    use super::*;

    #[test]
    fn zip_entry_keeps_nested_directories() {
        assert_eq!(
            sanitize_zip_entry_name("Photos/2024/a.jpg"),
            "Photos/2024/a.jpg"
        );
        assert_eq!(
            sanitize_zip_entry_name("Photos\\2024\\a.jpg"),
            "Photos/2024/a.jpg"
        );
    }

    #[test]
    fn zip_entry_drops_traversal_segments() {
        assert_eq!(sanitize_zip_entry_name("../secret/a.txt"), "secret/a.txt");
        assert_eq!(sanitize_zip_entry_name("./Photos/./a.jpg"), "Photos/a.jpg");
        assert_eq!(sanitize_zip_entry_name("Photos/"), "Photos");
    }

    #[test]
    fn zip_duplicate_is_unique_per_full_path() {
        let mut used: HashSet<String> = HashSet::new();
        assert_eq!(unique_zip_name("Photos/a.txt", &mut used), "Photos/a.txt");
        assert_eq!(unique_zip_name("Photos/a.txt", &mut used), "Photos/a_2.txt");
        assert_eq!(unique_zip_name("Other/a.txt", &mut used), "Other/a.txt");
        // 已存在的 `_2` 名字被占用时应继续递增，不得生成重名条目
        assert_eq!(unique_zip_name("a.txt", &mut used), "a.txt");
        assert_eq!(unique_zip_name("a_2.txt", &mut used), "a_2.txt");
        assert_eq!(unique_zip_name("a.txt", &mut used), "a_3.txt");
        assert_eq!(unique_zip_name("free", &mut used), "free");
        assert_eq!(unique_zip_name("free", &mut used), "free_2");
        assert_eq!(unique_zip_name("free", &mut used), "free_3");
        // 目录名带点时只改文件名，不改目录；无扩展名 basename 只追加后缀
        assert_eq!(
            unique_zip_name("photos.v1/README", &mut used),
            "photos.v1/README"
        );
        assert_eq!(
            unique_zip_name("photos.v1/README", &mut used),
            "photos.v1/README_2"
        );
        // 空名清洗后归入 unnamed 并去重
        assert_eq!(unique_zip_name("", &mut used), "unnamed");
        assert_eq!(unique_zip_name("", &mut used), "unnamed_2");
    }
}

#[cfg(test)]
mod zip_stream_tests {
    use super::*;
    use std::io::Read;
    use std::os::fd::AsRawFd;
    use std::thread;

    /// 并发 ZIP 流复用同一 fd 源时必须各自按显式偏移读取：
    /// 不能共享或改写打开文件描述的偏移，否则会交错读错或提前遇到 EOF。
    #[test]
    fn concurrent_zip_streams_read_fd_source_independently() {
        let dir = std::env::temp_dir().join(format!(
            "handysend-zip-fd-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let content: Vec<u8> = (0..(3 * 1024 * 1024))
            .map(|index| (index % 251) as u8)
            .collect();
        let path = dir.join("big.bin");
        std::fs::write(&path, &content).unwrap();
        let held = File::open(&path).unwrap();
        let layout = zip_plan::layout(&[zip_plan::SizeEntry {
            name_len: "big.bin".len(),
            size: content.len() as u64,
        }])
        .unwrap();

        let spawn_stream = |content_len: u64, total_len: u64| {
            let source = FileSource::Fd(held.as_raw_fd())
                .duplicate()
                .expect("复制 fd 失败");
            let data_start = 30u64 + "big.bin".len() as u64;
            let data_end = data_start + content_len;
            let entries = vec![ZipBatchEntry {
                file_id: "f".to_string(),
                entry_name: "big.bin".to_string(),
                size: content_len,
                last_modified_ms: None,
                large: false,
                data_start,
                data_end,
                source,
            }];
            let (tx, rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
            let handle = thread::spawn(move || {
                write_zip_stream(
                    tx,
                    entries,
                    false,
                    None,
                    Arc::new(AtomicBool::new(false)),
                    ZipByteRange {
                        skip: 0,
                        limit: total_len,
                    },
                )
            });
            (rx, handle)
        };

        // 第一条流先发一块后占满通道阻塞，再启动第二条流并等它发出首块，
        // 保证两条流重叠读取同一 fd 源。
        let (mut rx_a, handle_a) = spawn_stream(content.len() as u64, layout.total_len);
        let first_a = rx_a.blocking_recv();
        assert!(first_a.is_some(), "首条流应已开始写出");
        let (mut rx_b, handle_b) = spawn_stream(content.len() as u64, layout.total_len);
        let first_b = rx_b.blocking_recv();
        assert!(first_b.is_some(), "第二条流应已开始写出");

        let mut body_a = Vec::new();
        if let Some(chunk) = first_a {
            body_a.extend_from_slice(&chunk);
        }
        while let Some(chunk) = rx_a.blocking_recv() {
            body_a.extend_from_slice(&chunk);
        }
        let result_a = handle_a.join().unwrap();
        let mut body_b = Vec::new();
        if let Some(chunk) = first_b {
            body_b.extend_from_slice(&chunk);
        }
        while let Some(chunk) = rx_b.blocking_recv() {
            body_b.extend_from_slice(&chunk);
        }
        let result_b = handle_b.join().unwrap();
        drop(held);
        let _ = std::fs::remove_dir_all(&dir);

        assert_eq!(
            result_a.outcome,
            DownloadOutcome::Succeeded,
            "首条流失败: {:?}",
            result_a.error
        );
        assert_eq!(
            result_b.outcome,
            DownloadOutcome::Succeeded,
            "第二条流失败: {:?}",
            result_b.error
        );
        assert_eq!(body_a.len() as u64, layout.total_len);
        assert_eq!(body_b.len() as u64, layout.total_len);
        for body in [&body_a, &body_b] {
            let mut archive =
                zip::ZipArchive::new(std::io::Cursor::new(body.as_slice())).expect("ZIP 无法解析");
            let mut entry = archive.by_name("big.bin").expect("ZIP 缺少 big.bin");
            let mut extracted = Vec::new();
            entry
                .read_to_end(&mut extracted)
                .expect("读取 ZIP 条目失败");
            assert_eq!(extracted, content, "ZIP 条目内容与源文件不一致");
        }
    }

    #[test]
    fn zip_zero_byte_entry_and_data_slice_boundaries_match_full_zip() {
        let dir = std::env::temp_dir().join(format!(
            "handysend-zip-zero-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let zero_path = dir.join("zero.bin");
        let data_path = dir.join("data.bin");
        let content: Vec<u8> = (0..5000u32).map(|index| (index % 251) as u8).collect();
        std::fs::write(&zero_path, b"").unwrap();
        std::fs::write(&data_path, &content).unwrap();
        let layout = zip_plan::layout(&[
            zip_plan::SizeEntry {
                name_len: "zero.bin".len(),
                size: 0,
            },
            zip_plan::SizeEntry {
                name_len: "data.bin".len(),
                size: content.len() as u64,
            },
        ])
        .unwrap();
        let zero_start = layout.entries[0].header_start + 30 + "zero.bin".len() as u64;
        let data_start = layout.entries[1].header_start + 30 + "data.bin".len() as u64;
        let data_end = data_start + content.len() as u64;

        let make_entries = || {
            vec![
                ZipBatchEntry {
                    file_id: "f0".to_string(),
                    entry_name: "zero.bin".to_string(),
                    size: 0,
                    last_modified_ms: None,
                    large: false,
                    data_start: zero_start,
                    data_end: zero_start,
                    source: FileSource::Path(zero_path.to_string_lossy().into_owned()),
                },
                ZipBatchEntry {
                    file_id: "f1".to_string(),
                    entry_name: "data.bin".to_string(),
                    size: content.len() as u64,
                    last_modified_ms: None,
                    large: false,
                    data_start,
                    data_end,
                    source: FileSource::Path(data_path.to_string_lossy().into_owned()),
                },
            ]
        };

        let (tx, mut rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
        let entries = make_entries();
        let handle = thread::spawn(move || {
            write_zip_stream(
                tx,
                entries,
                false,
                None,
                Arc::new(AtomicBool::new(false)),
                ZipByteRange {
                    skip: 0,
                    limit: layout.total_len,
                },
            )
        });
        let mut full = Vec::new();
        while let Some(chunk) = rx.blocking_recv() {
            full.extend_from_slice(&chunk);
        }
        let result = handle.join().unwrap();
        assert_eq!(
            result.outcome,
            DownloadOutcome::Succeeded,
            "{:?}",
            result.error
        );
        assert_eq!(full.len() as u64, layout.total_len);
        {
            let mut archive =
                zip::ZipArchive::new(std::io::Cursor::new(full.as_slice())).expect("ZIP 无法解析");
            {
                let mut zero = archive.by_name("zero.bin").expect("缺少 zero.bin");
                let mut zero_data = Vec::new();
                zero.read_to_end(&mut zero_data).unwrap();
                assert!(zero_data.is_empty());
            }
            let mut data = archive.by_name("data.bin").expect("缺少 data.bin");
            let mut data_out = Vec::new();
            data.read_to_end(&mut data_out).unwrap();
            assert_eq!(data_out, content);
        }

        // 恰好覆盖第二个条目整个数据区（半开边界 data_start..data_end）走纯数据快速路径。
        let (tx, mut rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
        let entries = make_entries();
        let content_len = content.len() as u64;
        let handle = thread::spawn(move || {
            write_zip_stream(
                tx,
                entries,
                false,
                None,
                Arc::new(AtomicBool::new(false)),
                ZipByteRange {
                    skip: data_start,
                    limit: content_len,
                },
            )
        });
        let mut slice = Vec::new();
        while let Some(chunk) = rx.blocking_recv() {
            slice.extend_from_slice(&chunk);
        }
        let result = handle.join().unwrap();
        assert_eq!(
            result.outcome,
            DownloadOutcome::Succeeded,
            "{:?}",
            result.error
        );
        assert_eq!(slice, content);
        assert_eq!(
            slice.as_slice(),
            &full[data_start as usize..data_end as usize]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn zip64_large_flag_small_entry_writes_zip64_headers_and_descriptor() {
        let dir = std::env::temp_dir().join(format!(
            "handysend-zip64-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let content = vec![b'z'; 37];
        let path = dir.join("big.bin");
        std::fs::write(&path, &content).unwrap();
        let name = "big.bin";
        let local_header_len = 30u64 + name.len() as u64 + 20;
        let entries = vec![ZipBatchEntry {
            file_id: "f".to_string(),
            entry_name: name.to_string(),
            size: content.len() as u64,
            last_modified_ms: None,
            large: true,
            data_start: local_header_len,
            data_end: local_header_len + content.len() as u64,
            source: FileSource::Path(path.to_string_lossy().into_owned()),
        }];
        let (tx, mut rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
        let handle = thread::spawn(move || {
            write_zip_stream(
                tx,
                entries,
                false,
                None,
                Arc::new(AtomicBool::new(false)),
                ZipByteRange {
                    skip: 0,
                    limit: u64::MAX,
                },
            )
        });
        let mut body = Vec::new();
        while let Some(chunk) = rx.blocking_recv() {
            body.extend_from_slice(&chunk);
        }
        let result = handle.join().unwrap();
        assert_eq!(
            result.outcome,
            DownloadOutcome::Succeeded,
            "{:?}",
            result.error
        );
        // 本地头 Zip64 extra 20 + data descriptor 24，中央目录大小字段 extra 20。
        let expected_len = 30 + name.len() + 20 + content.len() + 24 + 46 + name.len() + 20 + 22;
        assert_eq!(body.len(), expected_len);
        let mut archive =
            zip::ZipArchive::new(std::io::Cursor::new(body.as_slice())).expect("ZIP64 无法解析");
        let mut entry = archive.by_name(name).expect("缺少 big.bin");
        let mut out = Vec::new();
        entry.read_to_end(&mut out).unwrap();
        assert_eq!(out, content);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn write_zip_stream_cancel_interrupts_blocked_body_send() {
        use std::sync::mpsc as std_mpsc;
        let dir = std::env::temp_dir().join(format!(
            "handysend-zip-cancel-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let content = vec![b'k'; 1024 * 1024];
        let path = dir.join("cancel.bin");
        std::fs::write(&path, &content).unwrap();
        let entries = vec![ZipBatchEntry {
            file_id: "f".to_string(),
            entry_name: "cancel.bin".to_string(),
            size: content.len() as u64,
            last_modified_ms: None,
            large: false,
            data_start: 0,
            data_end: content.len() as u64,
            source: FileSource::Path(path.to_string_lossy().into_owned()),
        }];
        let (tx, mut rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
        let cancel = Arc::new(AtomicBool::new(true));
        cancel.store(false, Ordering::SeqCst);
        let cancel_for_writer = Arc::clone(&cancel);
        let (result_tx, result_rx) = std_mpsc::channel();
        let handle = thread::spawn(move || {
            let result = write_zip_stream(
                tx,
                entries,
                false,
                None,
                cancel_for_writer,
                ZipByteRange {
                    skip: 0,
                    limit: u64::MAX,
                },
            );
            let _ = result_tx.send(result);
        });
        // 取走首块（本地头）后不再消费，写线程会卡在容量为 1 的响应体通道上。
        assert!(rx.blocking_recv().is_some(), "应收到首块");
        thread::sleep(Duration::from_millis(30));
        cancel.store(true, Ordering::SeqCst);
        let result = result_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("取消后阻塞写线程应及时退出，不能因 Interrupted 重试死循环");
        assert_eq!(result.outcome, DownloadOutcome::Cancelled);
        assert_eq!(result.error.as_deref(), Some("下载已取消"));
        drop(rx);
        handle.join().expect("写线程异常");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn zip_writer_discards_after_abort_without_blocking() {
        for (cancel_flag, gone_flag) in [(true, false), (false, true)] {
            let (tx, mut rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
            // 填满通道，验证中止后 ZipWriter Drop 触发的 finalize 写入不会再次阻塞发送。
            tx.try_send(Bytes::from_static(b"queued")).unwrap();
            let mut writer = ZipResponseWriter {
                tx,
                cancel: Arc::new(AtomicBool::new(cancel_flag)),
                client_gone: Arc::new(AtomicBool::new(gone_flag)),
                skip_bytes: 0,
                limit_bytes: 16,
                range_done: Arc::new(AtomicBool::new(false)),
                logical_offset: 0,
                tracker: None,
            };
            let started = Instant::now();
            assert_eq!(writer.write(b"finalize").unwrap(), 8);
            assert!(
                started.elapsed() < Duration::from_millis(100),
                "中止后写入应立即丢弃，不得等待响应体通道"
            );
            assert!(rx.try_recv().is_ok(), "不应再送入新块");
            assert!(rx.try_recv().is_err(), "通道不应新增数据");
        }
    }

    #[test]
    fn write_zip_data_slice_validates_source_length_like_slow_path() {
        let dir = std::env::temp_dir().join(format!(
            "handysend-zip-slice-len-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let content: Vec<u8> = (0..100u32).map(|index| index as u8).collect();
        let path = dir.join("a.bin");
        std::fs::write(&path, &content).unwrap();
        let make_entry = || ZipBatchEntry {
            file_id: "f".to_string(),
            entry_name: "a.bin".to_string(),
            size: 100,
            last_modified_ms: None,
            large: false,
            data_start: 10,
            data_end: 110,
            source: FileSource::Path(path.to_string_lossy().into_owned()),
        };
        let run_slice = |skip: u64, limit: u64| {
            let (tx, mut rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
            let result = write_zip_data_slice(
                tx,
                vec![make_entry()],
                0,
                ZipByteRange { skip, limit },
                Arc::new(AtomicBool::new(false)),
                None,
            );
            let mut body = Vec::new();
            while let Ok(chunk) = rx.try_recv() {
                body.extend_from_slice(&chunk);
            }
            (result, body)
        };

        let (result, body) = run_slice(20, 30);
        assert_eq!(result.outcome, DownloadOutcome::Succeeded);
        assert_eq!(body, content[10..40]);

        // 源文件被截断：声明 100 实际 50，快速路径必须判失败。
        std::fs::write(&path, &content[..50]).unwrap();
        let (result, body) = run_slice(20, 30);
        assert_eq!(result.outcome, DownloadOutcome::Failed);
        assert!(body.is_empty());
        assert!(result.error.unwrap_or_default().contains("长度不足"));

        // 源文件变长：声明 100 实际 101，与慢路径末尾 extra 校验口径一致判失败。
        let mut grown = content.clone();
        grown.push(1);
        std::fs::write(&path, &grown).unwrap();
        let (result, body) = run_slice(20, 30);
        assert_eq!(result.outcome, DownloadOutcome::Failed);
        assert!(body.is_empty());
        assert!(result.error.unwrap_or_default().contains("长度超过声明"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod batch_download_tests {
    use super::*;

    fn plan_with_files(
        batch_id: &str,
        total_len: u64,
        files: Vec<(&str, &str, u64, u64, u64)>,
    ) -> BatchStreamPlan {
        let mut batch_files: Vec<AdapterFileDto> = Vec::new();
        let mut spans: Vec<BatchFileSpan> = Vec::new();
        for (file_id, file_name, size, data_start, data_end) in files {
            batch_files.push(AdapterFileDto {
                id: file_id.to_string(),
                file_name: file_name.to_string(),
                size,
                file_type: "application/octet-stream".to_string(),
                preview: None,
                sha256: None,
            });
            spans.push(BatchFileSpan {
                file_id: file_id.to_string(),
                total_bytes: size,
                data_start,
                data_end,
                delivered: 0,
                complete: false,
                reported_sent: 0,
                reported_done: false,
                last_report_at: None,
            });
        }
        BatchStreamPlan {
            batch_id: batch_id.to_string(),
            total_len,
            ip: "127.0.0.1".to_string(),
            user_agent: None,
            files: batch_files,
            spans,
        }
    }

    fn drain_events(rx: &mut mpsc::Receiver<ProgressEvent>) -> Vec<ProgressEvent> {
        let mut events = Vec::new();
        while let Ok(event) = rx.try_recv() {
            events.push(event);
        }
        events
    }

    fn count_started(events: &[ProgressEvent]) -> usize {
        events
            .iter()
            .filter(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
            .count()
    }

    fn count_ended(events: &[ProgressEvent], outcome: DownloadOutcome) -> usize {
        events
            .iter()
            .filter(|event| {
                matches!(
                    event,
                    ProgressEvent::DownloadEnded { outcome: actual, .. } if *actual == outcome
                )
            })
            .count()
    }

    fn count_file_done(events: &[ProgressEvent], file_id: &str) -> usize {
        events
            .iter()
            .filter(|event| {
                matches!(
                    event,
                    ProgressEvent::DownloadFileDone { file_id: actual, .. } if actual == file_id
                )
            })
            .count()
    }

    /// 浏览器多 Range 流：单条流断开（客户端已断开）不影响同批次其他流；
    /// 覆盖完整 ZIP 后只判定一次成功，Started/FileDone/Ended 不重复。
    #[test]
    fn range_streams_share_batch_and_single_stream_abort_does_not_cancel() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let tracker = BatchDownload::new(
            plan_with_files(
                "batch-range",
                1000,
                vec![
                    ("f1", "a.bin", 300, 100, 400),
                    ("f2", "b.bin", 200, 450, 650),
                ],
            ),
            Some(tx),
        );
        tracker.register_stream(); // 分片流 A
        tracker.register_stream(); // 整包/Range 流 B
        tracker.start_if_needed();
        tracker.start_if_needed();
        let started = drain_events(&mut rx);
        assert_eq!(count_started(&started), 1, "同批次只能发一次 Started");
        assert_eq!(count_ended(&started, DownloadOutcome::Succeeded), 0);

        tracker.note_delivered(0, 400);
        let prefix_events = drain_events(&mut rx);
        assert_eq!(count_file_done(&prefix_events, "f1"), 1);
        assert_eq!(count_ended(&prefix_events, DownloadOutcome::Cancelled), 0);

        // A 提前断开，但 B 仍在活动：不得把任务判定为取消/失败。
        let action = tracker.finish_stream(
            DownloadOutcome::Cancelled,
            Some("写出 zip 失败: 客户端已断开".to_string()),
        );
        assert!(
            matches!(action, BatchStreamEnd::None),
            "仍有活动流时不能移除或空闲收口"
        );
        let after_abort = drain_events(&mut rx);
        assert_eq!(count_ended(&after_abort, DownloadOutcome::Cancelled), 0);
        assert_eq!(count_ended(&after_abort, DownloadOutcome::Failed), 0);

        // B 补齐剩余 ZIP 区间：只判定一次成功。
        tracker.note_delivered(400, 600);
        let completed = drain_events(&mut rx);
        assert_eq!(count_file_done(&completed, "f2"), 1);
        assert_eq!(count_ended(&completed, DownloadOutcome::Succeeded), 1);
        assert_eq!(count_ended(&completed, DownloadOutcome::Cancelled), 0);
        assert_eq!(count_ended(&completed, DownloadOutcome::Failed), 0);

        let finish = tracker.finish_stream(DownloadOutcome::Cancelled, None);
        assert!(matches!(finish, BatchStreamEnd::Remove));
        assert!(drain_events(&mut rx).is_empty(), "终态后不得重复发 Ended");
    }

    /// 应用取消：同批次全部流共享取消标志，但任务终态只发一次取消事件。
    #[test]
    fn cancel_marks_batch_terminal_once_for_all_streams() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let tracker = BatchDownload::new(
            plan_with_files("batch-cancel", 100, vec![("f1", "a.bin", 50, 10, 60)]),
            Some(tx),
        );
        tracker.register_stream();
        tracker.register_stream();
        tracker.start_if_needed();
        let _ = drain_events(&mut rx);

        tracker.cancel();
        assert!(tracker.cancel.load(Ordering::SeqCst), "共享取消标志应置位");
        let action = tracker.finish_stream(DownloadOutcome::Cancelled, None);
        assert!(matches!(action, BatchStreamEnd::None));
        let ended = drain_events(&mut rx);
        assert_eq!(count_ended(&ended, DownloadOutcome::Cancelled), 1);
        assert_eq!(count_ended(&ended, DownloadOutcome::Succeeded), 0);

        let action = tracker.finish_stream(DownloadOutcome::Cancelled, None);
        assert!(matches!(action, BatchStreamEnd::Remove));
        assert!(drain_events(&mut rx).is_empty(), "取消终态只能发一次");
    }

    /// 空闲宽限按代次判定：宽限内新流注册会保活任务，最终无流才判定取消。
    #[test]
    fn idle_generation_invalidated_by_new_stream_then_cancels() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let tracker = BatchDownload::new(
            plan_with_files("batch-idle", 100, vec![("f1", "a.bin", 50, 10, 60)]),
            Some(tx),
        );
        tracker.register_stream();
        tracker.start_if_needed();
        let _ = drain_events(&mut rx);

        let action = tracker.finish_stream(
            DownloadOutcome::Cancelled,
            Some("写出 zip 失败: 客户端已断开".to_string()),
        );
        let first_generation = match action {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("最后一个流结束后应进入空闲宽限"),
        };
        assert!(tracker.can_reuse(), "空闲宽限内应允许同批次新流复用");

        // 宽限内新 Range 流注册：旧代次定时器失效。
        tracker.register_stream();
        assert!(!tracker.expire_idle(first_generation));
        assert!(drain_events(&mut rx).is_empty());

        let action = tracker.finish_stream(
            DownloadOutcome::Cancelled,
            Some("写出 zip 失败: 客户端已断开".to_string()),
        );
        let second_generation = match action {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("新流结束应重新计时"),
        };
        assert_ne!(first_generation, second_generation);
        assert!(tracker.expire_idle(second_generation));
        let events = drain_events(&mut rx);
        assert_eq!(count_ended(&events, DownloadOutcome::Cancelled), 1);
    }

    /// 纯分片流从未启动任务时，即使覆盖完整也不能发出无 DownloadStarted 的孤儿事件。
    #[test]
    fn pure_ranges_full_coverage_without_start_emit_no_events() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let tracker = BatchDownload::new(
            plan_with_files("batch-pure", 100, vec![("f1", "a.bin", 50, 10, 60)]),
            Some(tx),
        );
        tracker.register_stream();
        tracker.register_stream();
        tracker.note_delivered(0, 100);
        assert!(drain_events(&mut rx).is_empty());
        let first = tracker.finish_stream(DownloadOutcome::Succeeded, None);
        assert!(matches!(first, BatchStreamEnd::None));
        let second = tracker.finish_stream(DownloadOutcome::Succeeded, None);
        assert!(matches!(second, BatchStreamEnd::Remove));
        assert!(
            drain_events(&mut rx).is_empty(),
            "未启动任务不得发 Progress/FileDone/Ended"
        );
    }

    /// 取消立即只发一次 Ended；旧流随后结束不再补发，新 tracker 的 Started 在其之后。
    #[test]
    fn cancel_emits_terminal_once_and_old_stream_finish_does_not_poison_new_tracker() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let plan = plan_with_files("batch-reuse", 100, vec![("f1", "a.bin", 100, 0, 100)]);
        let old = BatchDownload::new(plan, Some(tx.clone()));
        old.register_stream();
        old.register_stream();
        old.start_if_needed();
        let _ = drain_events(&mut rx);

        old.cancel();
        assert!(old.cancel.load(Ordering::SeqCst), "已取消应置位共享标志");
        let old_ended = drain_events(&mut rx);
        assert_eq!(count_ended(&old_ended, DownloadOutcome::Cancelled), 1);
        assert_eq!(count_ended(&old_ended, DownloadOutcome::Succeeded), 0);

        // 新任务（同 batchId 的新 tracker）开始。
        let new_plan = plan_with_files("batch-reuse", 100, vec![("f1", "a.bin", 100, 0, 100)]);
        let new_tracker = BatchDownload::new(new_plan, Some(tx));
        new_tracker.register_stream();
        new_tracker.start_if_needed();
        let new_started = drain_events(&mut rx);
        assert_eq!(count_started(&new_started), 1);

        // 旧流结束只收尾自己，不再向通道补发 Ended。
        let action = old.finish_stream(DownloadOutcome::Cancelled, None);
        assert!(matches!(action, BatchStreamEnd::None));
        assert!(drain_events(&mut rx).is_empty());
        let action = old.finish_stream(DownloadOutcome::Cancelled, None);
        assert!(matches!(action, BatchStreamEnd::Remove));
        assert!(drain_events(&mut rx).is_empty());

        // 新任务后续正常失败/成功收尾不受影响。
        let action =
            new_tracker.finish_stream(DownloadOutcome::Cancelled, Some("客户端已断开".to_string()));
        assert!(matches!(action, BatchStreamEnd::Idle(_)));
    }

    /// 空闲宽限期间取消：立即判定取消终态并让空闲任务可移除状态，不重复发 Ended。
    #[test]
    fn cancel_during_idle_grace_emits_once_and_expire_removes() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let tracker = BatchDownload::new(
            plan_with_files("batch-idle-cancel", 100, vec![("f1", "a.bin", 100, 0, 100)]),
            Some(tx),
        );
        tracker.register_stream();
        tracker.start_if_needed();
        let _ = drain_events(&mut rx);
        let generation = match tracker.finish_stream(
            DownloadOutcome::Cancelled,
            Some("写出 zip 失败: 客户端已断开".to_string()),
        ) {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("应进入空闲宽限"),
        };
        tracker.cancel();
        let events = drain_events(&mut rx);
        assert_eq!(count_ended(&events, DownloadOutcome::Cancelled), 1);
        assert!(tracker.expire_idle(generation), "空闲任务应移除已取消状态");
        assert!(drain_events(&mut rx).is_empty());
    }

    /// 多次空闲代次并存时，取消必须唤醒当前代次空闲任务并尽快移除已取消批次。
    #[tokio::test]
    async fn cancel_during_idle_with_stale_generation_removes_zip_batch() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let tracker = Arc::new(BatchDownload::new(
            plan_with_files("batch-idle-stale", 100, vec![("f1", "a.bin", 100, 0, 100)]),
            Some(tx),
        ));
        let state = Arc::new(WebServiceState::default());
        lock(&state.zip_batches).insert("batch-idle-stale".to_string(), Arc::clone(&tracker));
        tracker.register_stream();
        {
            // 生产路径同样在阻塞线程启动批次（事件发送使用 blocking_send）。
            let tracker_start = Arc::clone(&tracker);
            tokio::task::spawn_blocking(move || tracker_start.start_if_needed())
                .await
                .expect("启动批次任务失败");
        }
        let _ = drain_events(&mut rx);
        let first_generation = match tracker.finish_stream(
            DownloadOutcome::Cancelled,
            Some("写出 zip 失败: 客户端已断开".to_string()),
        ) {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("首个流结束后应进入空闲宽限"),
        };
        schedule_zip_batch_idle(
            Arc::clone(&state),
            "batch-idle-stale".to_string(),
            Arc::clone(&tracker),
            first_generation,
        );
        tokio::time::sleep(Duration::from_millis(20)).await;

        // 宽限内新流注册并结束，产生第二代空闲任务；第一代仍在等待。
        tracker.register_stream();
        let second_generation = match tracker.finish_stream(
            DownloadOutcome::Cancelled,
            Some("写出 zip 失败: 客户端已断开".to_string()),
        ) {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("新流结束后应重新进入空闲宽限"),
        };
        assert_ne!(first_generation, second_generation);
        schedule_zip_batch_idle(
            Arc::clone(&state),
            "batch-idle-stale".to_string(),
            Arc::clone(&tracker),
            second_generation,
        );
        tokio::time::sleep(Duration::from_millis(20)).await;

        tracker.cancel();
        let cancelled = drain_events(&mut rx);
        assert_eq!(count_ended(&cancelled, DownloadOutcome::Cancelled), 1);
        let deadline = Instant::now() + Duration::from_secs(1);
        while !lock(&state.zip_batches).is_empty() && Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            lock(&state.zip_batches).is_empty(),
            "取消后应唤醒当前代次并及时移除批次状态"
        );
    }

    /// 已成功终态后再取消：仍置共享标志以停止残余活动流，但不得重复发 Ended。
    #[test]
    fn cancel_after_success_sets_flag_without_extra_events() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(64);
        let tracker = BatchDownload::new(
            plan_with_files(
                "batch-success-cancel",
                100,
                vec![("f1", "a.bin", 100, 0, 100)],
            ),
            Some(tx),
        );
        tracker.register_stream();
        tracker.register_stream();
        tracker.start_if_needed();
        let _ = drain_events(&mut rx);
        tracker.note_delivered(0, 100);
        let success = drain_events(&mut rx);
        assert_eq!(count_ended(&success, DownloadOutcome::Succeeded), 1);
        tracker.cancel();
        assert!(
            tracker.cancel.load(Ordering::SeqCst),
            "终态后取消也必须置共享标志以停止残余流"
        );
        assert!(drain_events(&mut rx).is_empty());
        let action = tracker.finish_stream(DownloadOutcome::Cancelled, None);
        assert!(matches!(action, BatchStreamEnd::None));
        assert!(drain_events(&mut rx).is_empty());
    }

    #[test]
    fn plan_mismatch_is_detected_for_tracker_reuse() {
        let (tx, _rx) = mpsc::channel::<ProgressEvent>(8);
        let tracker = BatchDownload::new(
            plan_with_files("batch-plan", 100, vec![("f1", "a.bin", 50, 10, 60)]),
            Some(tx),
        );
        let same = plan_with_files("batch-plan", 100, vec![("f1", "a.bin", 50, 10, 60)]);
        assert!(tracker.matches_plan(&same));
        let changed_total = plan_with_files("batch-plan", 120, vec![("f1", "a.bin", 50, 10, 60)]);
        assert!(!tracker.matches_plan(&changed_total));
        let changed_span = plan_with_files("batch-plan", 100, vec![("f1", "a.bin", 50, 10, 61)]);
        assert!(!tracker.matches_plan(&changed_span));
        let changed_file = plan_with_files("batch-plan", 100, vec![("f1", "b.bin", 50, 10, 60)]);
        assert!(!tracker.matches_plan(&changed_file));
    }

    /// 背压时事件发送线程可在锁外阻塞，其他流的状态查询/注册不被锁死；事件保持 FIFO 顺序。
    #[test]
    fn blocked_event_send_does_not_hold_state_lock_and_preserves_order() {
        let (tx, mut rx) = mpsc::channel::<ProgressEvent>(1);
        let tracker = Arc::new(BatchDownload::new(
            plan_with_files(
                "batch-backpressure",
                100,
                vec![("f1", "a.bin", 100, 0, 100)],
            ),
            Some(tx),
        ));
        tracker.register_stream();
        // 先积累覆盖但不启动任务，随后 start_if_needed 一次性入队多个事件，
        // 在容量 1 的通道上触发背压阻塞。
        tracker.note_delivered(0, 100);
        let starter = {
            let tracker = Arc::clone(&tracker);
            std::thread::spawn(move || tracker.start_if_needed())
        };
        let recv_with_timeout = |rx: &mut mpsc::Receiver<ProgressEvent>| -> ProgressEvent {
            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                if let Ok(event) = rx.try_recv() {
                    return event;
                }
                assert!(Instant::now() < deadline, "等待批次事件超时");
                std::thread::sleep(Duration::from_millis(1));
            }
        };
        let first = recv_with_timeout(&mut rx);
        assert!(matches!(first, ProgressEvent::DownloadStarted { .. }));
        // 此时发送线程大概率阻塞在第二条事件上；状态锁必须仍可立即获取。
        let probe_tracker = Arc::clone(&tracker);
        let (probe_tx, probe_rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let reusable = probe_tracker.can_reuse();
            let _ = probe_tx.send(reusable);
        });
        let reusable = probe_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("背压发送不得长时间占用批次状态锁");
        assert!(!reusable, "覆盖完成已终态，状态查询应已能立即返回");
        // 排空其余事件，确认 Started→Progress→FileDone→Ended 顺序且各一次。
        let mut events = vec![first];
        for _ in 0..3 {
            events.push(recv_with_timeout(&mut rx));
        }
        starter.join().expect("start_if_needed 线程异常");
        let started_pos = events
            .iter()
            .position(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
            .unwrap();
        let progress_pos = events
            .iter()
            .position(|event| matches!(event, ProgressEvent::DownloadProgress { .. }))
            .unwrap();
        let done_pos = events
            .iter()
            .position(|event| matches!(event, ProgressEvent::DownloadFileDone { .. }))
            .unwrap();
        let ended_pos = events
            .iter()
            .position(|event| matches!(event, ProgressEvent::DownloadEnded { .. }))
            .unwrap();
        assert!(started_pos < progress_pos && progress_pos < done_pos && done_pos < ended_pos);
        assert_eq!(count_started(&events), 1);
        assert_eq!(count_file_done(&events, "f1"), 1);
        assert_eq!(count_ended(&events, DownloadOutcome::Succeeded), 1);
    }
}

#[cfg(test)]
mod single_file_download_tests {
    use super::*;

    fn file_dto(id: &str, name: &str, size: u64) -> AdapterFileDto {
        AdapterFileDto {
            id: id.to_string(),
            file_name: name.to_string(),
            size,
            file_type: "application/octet-stream".to_string(),
            preview: None,
            sha256: None,
        }
    }

    fn new_tracker(total_len: u64, tx: mpsc::Sender<ProgressEvent>) -> SingleFileDownload {
        SingleFileDownload::new(
            "single-batch".to_string(),
            ("token".to_string(), "f1".to_string(), String::new()),
            "127.0.0.1".to_string(),
            "f1".to_string(),
            file_dto("f1", "a.bin", total_len),
            total_len,
            Some(tx),
        )
    }

    fn drain_single(rx: &mut mpsc::Receiver<ProgressEvent>) -> Vec<ProgressEvent> {
        let mut events = Vec::new();
        while let Ok(event) = rx.try_recv() {
            events.push(event);
        }
        events
    }

    /// 纯分片子流未收到整包/`bytes=0-`：不启动任务、不发任何事件，结束后直接移除。
    #[tokio::test]
    async fn pure_subrange_stream_emits_no_task_events() {
        let (tx, mut rx) = mpsc::channel(64);
        let tracker = new_tracker(100, tx);
        assert!(tracker.try_register_stream(false));
        tracker.flush_events_async().await;
        tracker.note_delivered(0, 100).await;
        assert!(drain_single(&mut rx).is_empty());
        let action = tracker
            .finish_stream(DownloadOutcome::Succeeded, None)
            .await;
        assert!(matches!(action, BatchStreamEnd::Remove));
        assert!(drain_single(&mut rx).is_empty());
    }

    /// 整包流启动后并发 Range 流共同覆盖：只发一个 Started，进度单调，成功判定一次。
    #[tokio::test]
    async fn full_stream_and_ranges_share_coverage_and_order_events() {
        let (tx, mut rx) = mpsc::channel(64);
        let tracker = new_tracker(100, tx);
        assert!(tracker.try_register_stream(true));
        assert!(tracker.try_register_stream(false));
        tracker.flush_events_async().await;
        let started = drain_single(&mut rx);
        assert_eq!(started.len(), 1);
        assert!(matches!(started[0], ProgressEvent::DownloadStarted { .. }));

        tracker.note_delivered(50, 50).await;
        let tail = drain_single(&mut rx);
        assert_eq!(
            tail.iter()
                .filter(|event| matches!(event, ProgressEvent::DownloadEnded { .. }))
                .count(),
            0
        );
        tracker.note_delivered(0, 50).await;
        let completed = drain_single(&mut rx);
        let mut all = Vec::new();
        all.extend(started);
        all.extend(tail);
        all.extend(completed);
        let started_pos = all
            .iter()
            .position(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
            .unwrap();
        let done_pos = all
            .iter()
            .position(|event| matches!(event, ProgressEvent::DownloadFileDone { .. }))
            .unwrap();
        let ended_pos = all
            .iter()
            .position(|event| matches!(event, ProgressEvent::DownloadEnded { .. }))
            .unwrap();
        assert!(started_pos < done_pos && done_pos < ended_pos);
        let mut last_progress = 0u64;
        for event in &all {
            if let ProgressEvent::DownloadProgress {
                sent_bytes,
                total_bytes,
                ..
            } = event
            {
                assert!(*total_bytes == 100);
                assert!(*sent_bytes >= last_progress);
                last_progress = *sent_bytes;
            }
        }
        assert_eq!(last_progress, 100);
        assert_eq!(
            all.iter()
                .filter(|event| matches!(
                    event,
                    ProgressEvent::DownloadEnded { outcome, .. }
                        if *outcome == DownloadOutcome::Succeeded
                ))
                .count(),
            1
        );
        assert!(matches!(
            tracker
                .finish_stream(DownloadOutcome::Succeeded, None)
                .await,
            BatchStreamEnd::None
        ));
        assert!(matches!(
            tracker
                .finish_stream(DownloadOutcome::Succeeded, None)
                .await,
            BatchStreamEnd::Remove
        ));
        assert!(drain_single(&mut rx).is_empty());
    }

    /// 0 字节文件整包下载：无数据块也能正常文件完成并成功收尾。
    #[tokio::test]
    async fn zero_byte_full_stream_finishes_with_file_done_and_success() {
        let (tx, mut rx) = mpsc::channel(64);
        let tracker = new_tracker(0, tx);
        assert!(tracker.try_register_stream(true));
        tracker.flush_events_async().await;
        let _ = drain_single(&mut rx);
        let action = tracker
            .finish_stream(DownloadOutcome::Succeeded, None)
            .await;
        assert!(matches!(action, BatchStreamEnd::Remove));
        let events = drain_single(&mut rx);
        assert_eq!(events.len(), 2);
        assert!(matches!(
            events[0],
            ProgressEvent::DownloadFileDone { total_bytes: 0, .. }
        ));
        assert!(matches!(
            events[1],
            ProgressEvent::DownloadEnded {
                outcome: DownloadOutcome::Succeeded,
                ..
            }
        ));
    }

    /// 应用取消作用于同文件全部活动流；只发一次取消终态且清空闲宽限期间任务。
    #[tokio::test]
    async fn cancel_stops_all_streams_once_and_idle_cancel_expires() {
        let (tx, mut rx) = mpsc::channel(64);
        let tracker = new_tracker(100, tx.clone());
        assert!(tracker.try_register_stream(true));
        assert!(tracker.try_register_stream(false));
        tracker.flush_events_async().await;
        let _ = drain_single(&mut rx);
        tracker.cancel();
        assert!(tracker.cancel.load(Ordering::SeqCst));
        let action = tracker
            .finish_stream(DownloadOutcome::Cancelled, None)
            .await;
        assert!(matches!(action, BatchStreamEnd::None));
        let events = drain_single(&mut rx);
        assert_eq!(events.len(), 1);
        assert!(matches!(
            events[0],
            ProgressEvent::DownloadEnded {
                outcome: DownloadOutcome::Cancelled,
                ..
            }
        ));
        let action = tracker
            .finish_stream(DownloadOutcome::Cancelled, None)
            .await;
        assert!(matches!(action, BatchStreamEnd::Remove));
        assert!(drain_single(&mut rx).is_empty());

        let idle = new_tracker(100, tx);
        assert!(idle.try_register_stream(true));
        idle.flush_events_async().await;
        let _ = drain_single(&mut rx);
        let generation = match idle
            .finish_stream(DownloadOutcome::Cancelled, Some("客户端已断开".to_string()))
            .await
        {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("应进入空闲宽限"),
        };
        idle.cancel();
        assert!(idle.expire_idle(generation).await);
        let events = drain_single(&mut rx);
        assert_eq!(events.len(), 1);
        assert!(matches!(
            events[0],
            ProgressEvent::DownloadEnded {
                outcome: DownloadOutcome::Cancelled,
                ..
            }
        ));
    }

    /// 多次空闲代次并存时，取消必须唤醒当前代次空闲任务立即发出取消终态并清理映射。
    #[tokio::test]
    async fn cancel_wakes_stale_and_current_idle_tasks_and_cleans_up() {
        let (tx, mut rx) = mpsc::channel(64);
        let tracker = Arc::new(new_tracker(100, tx));
        let state = Arc::new(WebServiceState::default());
        lock(&state.single_downloads).insert(tracker.map_key(), Arc::clone(&tracker));
        lock(&state.active_batches).insert(tracker.batch_id().to_string(), tracker.cancel_flag());
        assert!(tracker.try_register_stream(true));
        tracker.flush_events_async().await;
        let _ = drain_single(&mut rx);

        let first_generation = match tracker
            .finish_stream(DownloadOutcome::Cancelled, Some("客户端已断开".to_string()))
            .await
        {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("首个流结束后应进入空闲宽限"),
        };
        schedule_single_download_idle(Arc::clone(&state), Arc::clone(&tracker), first_generation);
        tokio::time::sleep(Duration::from_millis(20)).await;

        // 宽限内新流注册并结束，产生第二代空闲任务；第一代仍在等待。
        assert!(tracker.try_register_stream(false));
        let second_generation = match tracker
            .finish_stream(DownloadOutcome::Cancelled, Some("客户端已断开".to_string()))
            .await
        {
            BatchStreamEnd::Idle(generation) => generation,
            _ => panic!("新流结束后应重新进入空闲宽限"),
        };
        assert_ne!(first_generation, second_generation);
        schedule_single_download_idle(Arc::clone(&state), Arc::clone(&tracker), second_generation);
        tokio::time::sleep(Duration::from_millis(20)).await;

        tracker.cancel();
        let event = tokio::time::timeout(Duration::from_millis(500), rx.recv())
            .await
            .expect("取消后应尽快发出取消终态")
            .expect("进度通道关闭");
        assert!(matches!(
            event,
            ProgressEvent::DownloadEnded {
                outcome: DownloadOutcome::Cancelled,
                ..
            }
        ));
        let deadline = Instant::now() + Duration::from_secs(1);
        while !lock(&state.single_downloads).is_empty() && Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            lock(&state.single_downloads).is_empty(),
            "取消后应清理单文件下载映射"
        );
        assert!(
            lock(&state.active_batches).is_empty(),
            "取消后应清理活动下载标志"
        );
    }

    /// 先到的纯 Range 已覆盖完整后，整包请求启动任务时需补齐 Started→Progress→FileDone→Ended。
    #[tokio::test]
    async fn late_full_stream_after_ranges_starts_task_with_catchup_events() {
        let (tx, mut rx) = mpsc::channel(64);
        let tracker = new_tracker(100, tx);
        assert!(tracker.try_register_stream(false));
        tracker.note_delivered(0, 100).await;
        assert!(drain_single(&mut rx).is_empty());
        assert!(tracker.try_register_stream(true));
        tracker.flush_events_async().await;
        let events = drain_single(&mut rx);
        let kinds: Vec<&str> = events
            .iter()
            .map(|event| match event {
                ProgressEvent::DownloadStarted { .. } => "started",
                ProgressEvent::DownloadProgress { .. } => "progress",
                ProgressEvent::DownloadFileDone { .. } => "done",
                ProgressEvent::DownloadEnded { .. } => "ended",
                _ => "other",
            })
            .collect();
        assert_eq!(kinds, vec!["started", "progress", "done", "ended"]);
    }
}
