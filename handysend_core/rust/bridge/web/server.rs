//! 自研 Web 服务路由（token 会话，取代上游 `web.rs`）。
//!
//! 与旧链路的关键差异：
//! - 会话键是浏览器 UUID token（多标签不互踢），token 绑定创建时
//!   对端 IP（换 IP 视为新客户端）；旧按 IP 单槽只留过渡。
//! - `GET /caps` 只读快照，绝不创建会话（旧进页 `POST` 即建挂起
//!   是被替代的根因）；文件表 `revision` 单调增，换表只影响新会话，
//!   被删文件为活跃会话保留到宽限结束。
//! - 终态判定权在调用方（ArkTS 适配器沿用静默/空闲窗口）：服务端做
//!   待确认超时、从未开始的 accepted 会话与长时间无活动的会话回收
//!   （页面心跳 / 字节进度会续期），并周期打扫临时文件。
//! - TLS 复用桥接层共享身份/证书（与 LocalSend 共用证书，开关独立）；
//!   `use_https` 决定连接层是否套 TLS，同时进入 caps 提示位。

use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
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
    cleanup_session_parts, part_path, remove_part_file_and_dir, UploadFile, UploadSession,
    UploadState, UploadStore,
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
/// 页面关闭后的结束宽限：刷新会在宽限内重新心跳并取消关闭。
/// 留足重新加载（含文案与快照请求）的时间，避免刷新被误判为关闭。
const LEAVE_GRACE: Duration = Duration::from_secs(15);
/// 被删文件保留宽限（供已建会话按快照下完）。
const RETAIN_GRACE: Duration = Duration::from_secs(30);
/// 待下载批次有效期：浏览器可能在确认/续传之间间隔较久；仅保存标识，不持有 fd。
const PENDING_BATCH_TTL: Duration = Duration::from_secs(5 * 60);
/// ZIP 下载批次空闲宽限：浏览器并行 Range 下载会先断开/重做探测流，
/// 单流中断后在宽限内仍无活动流才把批次收口为取消，避免中途误取消任务。
const BATCH_IDLE_GRACE: Duration = Duration::from_secs(4);
/// 内容下发读块（与旧 fd 内容源同量级）。
const READ_BUF_SIZE: usize = 512 * 1024;
/// 进度通道容量（块）。
const BODY_CHANNEL_CAPACITY: usize = 16;

/// 日志用短会话标识（保留前 8 位）：token 是浏览器访问凭据，不整串落日志。
fn redact_token(token: &str) -> String {
    let prefix: String = token.chars().take(8).collect();
    format!("{prefix}***")
}

/// 自研 web 服务配置（与上游 `WebConfig` 解耦，不再复用它）。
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
    /// 上传文件落盘完毕（终值，携带最终路径）。
    UploadDone {
        token: String,
        file_id: String,
        path: String,
    },
    /// 上传会话结束（完成回执/终结，调用方按终态收口）。
    Finished { token: String },
}

/// 文件表变化摘要（SSE 推给浏览器；不再只推 revision 数字）。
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

/// 多选下载的待下载批次（POST 登记；GET 可重复下发，TTL 过期清理；不建应用任务）。
#[derive(Clone, Debug)]
pub struct PendingZipBatch {
    pub token: String,
    pub peer_ip: String,
    pub file_ids: Vec<String>,
    pub all: bool,
    pub created_at: Instant,
    pub expires_at: Instant,
}

/// ZIP 条目在完整 ZIP 字节流中的数据区间（用于把已交付字节映射为文件进度）。
#[derive(Debug)]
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
    /// 任务已启动但无活动流：等待该代空闲宽限后收口。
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
    /// 空闲宽限或取消时唤醒等待中的空闲收口任务。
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
    /// 空闲回收代次：新流注册/流结束重新计时，定时任务据此避免误收口。
    idle_generation: u64,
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
    fn new(plan: BatchStreamPlan, event_tx: Option<mpsc::Sender<ProgressEvent>>) -> Self {
        Self {
            batch_id: plan.batch_id,
            total_len: plan.total_len,
            event_tx,
            cancel: Arc::new(AtomicBool::new(false)),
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
            }),
        }
    }

    /// 是否可被同批次新流复用（未终态且未主动取消）。
    fn can_reuse(&self) -> bool {
        let inner = lock(&self.inner);
        !inner.ended && !inner.cancelled
    }

    /// 登记一条新流：递增活动流数并使旧空闲计时失效。
    fn register_stream(&self) {
        let mut inner = lock(&self.inner);
        inner.active_streams = inner.active_streams.saturating_add(1);
        inner.idle_generation = inner.idle_generation.wrapping_add(1);
    }

    fn send_events(&self, events: Vec<ProgressEvent>) {
        if let Some(tx) = &self.event_tx {
            for event in events {
                let _ = tx.blocking_send(event);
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
        self.send_events(events);
    }

    /// 记录 ZIP 响应流已交付的字节区间（按 ZIP 全局偏移）。
    fn note_delivered(&self, offset: u64, len: u64) {
        if len == 0 {
            return;
        }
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
            let now = Instant::now();
            let events = BatchDownloadInner::collect_span_events(
                &mut inner.spans,
                Some(&changed),
                &self.batch_id,
                now,
            );
            self.send_events(events);
            self.maybe_finish_success(&mut inner);
        }
    }

    /// 覆盖完整 `[0,total_len)` 时收口为成功；剩余未报完成的条目补齐事件。
    fn maybe_finish_success(&self, inner: &mut BatchDownloadInner) {
        if inner.ended || inner.cancelled {
            return;
        }
        if self.total_len == 0 || inner.covered_bytes < self.total_len {
            return;
        }
        inner.ended = true;
        let now = Instant::now();
        let mut events =
            BatchDownloadInner::collect_span_events(&mut inner.spans, None, &self.batch_id, now);
        events.push(ProgressEvent::DownloadEnded {
            batch_id: self.batch_id.clone(),
            outcome: DownloadOutcome::Succeeded,
            error: None,
        });
        self.send_events(events);
    }

    /// 流结束收尾：返回活动表/空闲定时任务动作；事件均在持锁下按序发出。
    fn finish_stream(&self, outcome: DownloadOutcome, error: Option<String>) -> BatchStreamEnd {
        let mut inner = lock(&self.inner);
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
            let now = Instant::now();
            inner.ended = true;
            let mut events = BatchDownloadInner::collect_span_events(
                &mut inner.spans,
                None,
                &self.batch_id,
                now,
            );
            events.push(ProgressEvent::DownloadEnded {
                batch_id: self.batch_id.clone(),
                outcome: DownloadOutcome::Succeeded,
                error: None,
            });
            self.send_events(events);
            return if inner.active_streams == 0 {
                BatchStreamEnd::Remove
            } else {
                BatchStreamEnd::None
            };
        }
        if inner.cancelled {
            inner.ended = true;
            let mut events: Vec<ProgressEvent> = Vec::new();
            if inner.started {
                events.push(ProgressEvent::DownloadEnded {
                    batch_id: self.batch_id.clone(),
                    outcome: DownloadOutcome::Cancelled,
                    error: Some("下载已取消".to_string()),
                });
            }
            self.send_events(events);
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
                self.send_events(vec![ProgressEvent::DownloadEnded {
                    batch_id: self.batch_id.clone(),
                    outcome: DownloadOutcome::Failed,
                    error: Some(failure),
                }]);
                return BatchStreamEnd::Remove;
            }
            inner.idle_generation = inner.idle_generation.wrapping_add(1);
            return BatchStreamEnd::Idle(inner.idle_generation);
        }
        BatchStreamEnd::None
    }

    /// 空闲宽限到期：仍无活动流则收口为取消/失败并返回是否应移除活动表项。
    fn expire_idle(&self, generation: u64) -> bool {
        let mut inner = lock(&self.inner);
        if inner.idle_generation != generation
            || inner.ended
            || inner.active_streams != 0
            || !inner.started
        {
            return false;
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
        self.send_events(vec![ProgressEvent::DownloadEnded {
            batch_id: self.batch_id.clone(),
            outcome,
            error,
        }]);
        true
    }

    /// 应用取消：置位全部同批次流的共享取消标志并唤醒空闲收口任务。
    pub(crate) fn cancel(&self) {
        let mut inner = lock(&self.inner);
        if inner.ended || inner.cancelled {
            return;
        }
        inner.cancelled = true;
        self.cancel.store(true, Ordering::SeqCst);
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
    /// 二维码/URL 能力令牌（`None` 表示不启用能力门禁，兼容旧调用与测试）。
    pub capability: Arc<Mutex<Option<String>>>,
    /// 已授权的浏览器 Cookie token → 客户端绑定（访问码）。
    pub auth_sessions: Arc<Mutex<HashMap<String, ClientBinding>>>,
    /// 能力令牌换取的浏览器 Cookie token → 客户端绑定（IP/UA 绑定）。
    pub cap_sessions: Arc<Mutex<HashMap<String, ClientBinding>>>,
    /// 微信内置浏览器 → 系统浏览器的短期交接令牌（单次、同 IP）。
    pub handoffs: Arc<Mutex<HashMap<String, HandoffToken>>>,
    /// 当前分享文件表（换表版本号单调增）。
    pub files: Arc<Mutex<SharedFileTable>>,
    /// 文件展示顺序（与 ArkTS 暂存列表一致；仅用于浏览器列表排序，不参与内容定位）。
    pub file_order: Arc<Mutex<Vec<String>>>,
    /// 被删文件的保留区（宽限内已建会话仍可下）。
    pub retained: Arc<Mutex<HashMap<String, RetainedFile>>>,
    /// 下载会话表。
    pub sessions: Arc<Mutex<SessionStore>>,
    /// 上传会话表（每客户端独立槽，不吃 v2 全局单槽）。
    pub uploads: Arc<Mutex<UploadStore>>,
    /// 上传落盘目录（测试用临时目录；生产接线时 ArkTS 指定接收目录）。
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
    /// ZIP 下载批次协调状态（同批次并发/重试 Range 流共享，按字节覆盖统一收口）。
    pub zip_batches: Arc<Mutex<HashMap<String, Arc<BatchDownload>>>>,
    /// 上传页关闭宽限：token → 到期时刻；上传进度会移除。
    pub closing: Arc<Mutex<HashMap<String, Instant>>>,
    /// 能力快照变更广播（上传入口开关等；SSE 通知页面刷新 caps）。
    pub caps_events: Option<tokio::sync::broadcast::Sender<()>>,
    /// 服务硬停止/重启时通知已建立连接退出（旧连接不得继续用旧状态应答）。
    pub shutdown: Arc<ShutdownSignal>,
}

impl WebServiceState {
    /// 向浏览器广播会话结束（应用结束任务或服务端超时回收）。
    pub fn broadcast_session_end(&self, token: &str) {
        if let Some(tx) = &self.session_events {
            let _ = tx.send(token.to_string());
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
        let uploads = {
            let mut store = lock(&self.uploads);
            std::mem::take(&mut store.sessions)
        };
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
        let expired = lock(&self.sessions).cleanup(now);
        if !expired.is_empty() {
            log::debug!("过期下载会话已清理 count={}", expired.len());
        }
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
            let upload = { lock(&self.uploads).sessions.remove(&token) };
            if let Some(session) = upload {
                remove_tmp_files(&session);
                self.broadcast_session_end(&token);
                self.emit(ProgressEvent::Finished { token }).await;
                log::debug!(
                    "页面关闭宽限期结束，上传会话收尾 token={} ip={}",
                    redact_token(&session.token),
                    session.peer_ip
                );
            }
        }
        for (session, reason) in self.sweep_uploads(now) {
            self.broadcast_session_end(&session.token);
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
    /// 未启用能力令牌（旧调用/测试）时仍只认访问码。
    pub fn is_authorized(&self, headers: &hyper::HeaderMap, peer: SocketAddr) -> bool {
        if !self.capability_required() {
            return self.is_password_authorized(headers, peer);
        }
        self.has_capability(headers, peer) || self.is_password_authorized(headers, peer)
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

    /// 登记一条 ZIP 下载流：同批次未终态状态由所有并发/重试流共享；
    /// 已终态（或已取消）的旧批次被新尝试替换，旧流继续持有旧状态自动收尾。
    fn register_zip_stream(&self, plan: BatchStreamPlan) -> Arc<BatchDownload> {
        let batch_id = plan.batch_id.clone();
        let mut batches = lock(&self.zip_batches);
        if let Some(existing) = batches.get(&batch_id).cloned() {
            if existing.can_reuse() {
                existing.register_stream();
                return existing;
            }
        }
        let tracker = Arc::new(BatchDownload::new(plan, self.progress_tx.clone()));
        tracker.register_stream();
        batches.insert(batch_id, Arc::clone(&tracker));
        tracker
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
        // debug 级会持续刷屏（默认 max_level=Debug，trace 不进入日志缓冲）。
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
                // trace 记录（默认 max_level=Debug 不落缓冲），避免周期性刷屏。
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
    // 访问码是独立入口：裸地址（书签/手动输入）可直接提交访问码，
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

/// `POST /web/heartbeat?token=`：页面打开期间为已接受的下载会话续期，
/// 避免「页面开着但长时间没点下载」被空闲回收后链接全部失效。
/// `POST /web/leave?token=`：页面关闭信号。仅在宽限内无新心跳时结束会话；
/// 刷新页面会在宽限内重新心跳，从而取消关闭。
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
/// 带令牌时换取 HttpOnly Cookie；裸地址在设置了访问码时渲染访问码页，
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
    // 页面真正渲染时记录一次：公开路由本身不打日志，扫码设备是否到达只能靠这里确认。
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
                // 单页实例同时负责在 CLOSED 状态下显式重建，双重兜底。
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
        rx.recv().await.ok().map(|token| {
            let chunk = format!("event: session-end\ndata: {token}\n\n");
            (Ok::<_, std::io::Error>(Frame::data(Bytes::from(chunk))), rx)
        })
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
        rx.recv().await.ok().map(|()| {
            (
                Ok::<_, std::io::Error>(Frame::data(Bytes::from_static(
                    b"event: caps\ndata: refresh\n\n",
                ))),
                rx,
            )
        })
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
    /// 文件展示顺序（与 ArkTS 暂存列表一致；浏览器据此渲染列表）。
    #[serde(rename = "fileOrder")]
    file_order: Vec<String>,
}

/// `POST /web/prepare-download?token=`：
/// - token 有效（已接受、同 IP）→ 刷新文件表后直接回表（免重复确认）；
/// - 同 IP 有待确认会话 → 409 + `X-Handysend-Token`（可重试，不堆决策）；
/// - 否则建会话：设置了访问码（请求已过页面门禁，扫码或访问码均可）时直接置为
///   已接受并回表；未设置访问码时等待应用确认：接受回表 / 拒绝回 403 / 决策通道丢弃回 408。
///
/// 分享停止或无可下载文件时回 404（不建会话）。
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
    // 生产环境总有能力令牌/访问码；无门禁仅测试/旧调用，直接放行并告警，
    // 不再走应用确认（确认链路已删除）。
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

/// 当前展示顺序：按 ArkTS 下发的顺序过滤出快照内文件；旧调用缺顺序时按文件名兜底。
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

/// `GET /web/download?token=&fileId=`：
/// 校验（会话存在/已接受/同 IP/文件在快照内），定位内容源后流式下发。
/// 内容缺失（保留期外被删）回 410；其余非法回 403。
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
    // 内容源按快照定位：现表优先，保留区兜底（宽限内）。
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
    // Range：起点越界回 416，其余按分片下发（200/206）。
    let range = parse_range(
        req.headers()
            .get(hyper::header::RANGE)
            .and_then(|v| v.to_str().ok()),
        total,
    );
    let (start, end_exclusive, status) = match range {
        RangeRequest::Full => (0, total, StatusCode::OK),
        RangeRequest::Partial { start, end } => (start, end + 1, StatusCode::PARTIAL_CONTENT),
        RangeRequest::Unsatisfiable => {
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
    let progress_tx = state.progress_tx.clone();
    let file_id_owned = file_id.clone();
    let length = end_exclusive - start;
    let (body_tx, body_rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
    let body = http_body_util::StreamBody::new(futures_util::stream::unfold(
        body_rx,
        |mut rx| async move {
            rx.recv()
                .await
                .map(|chunk| (Ok::<_, std::io::Error>(Frame::data(chunk)), rx))
        },
    ));
    let (batch, cancel) = if preview {
        (None, None)
    } else {
        let batch_id = uuid::Uuid::new_v4().to_string();
        let cancel = Arc::new(AtomicBool::new(false));
        lock(&state.active_batches).insert(batch_id.clone(), Arc::clone(&cancel));
        (
            Some(BatchEmit {
                batch_id,
                ip: peer.ip().to_string(),
                user_agent: None,
                files: vec![adapter_file_dto(&meta_file)],
            }),
            Some(cancel),
        )
    };
    let serve_state = Arc::clone(&state);
    tokio::spawn(async move {
        serve_content(
            source,
            file_id_owned,
            total,
            start,
            end_exclusive,
            body_tx,
            progress_tx,
            serve_state,
            batch,
            cancel,
            !preview,
        )
        .await;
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

/// 一个下载批次的事件上下文（单文件或 zip 共用）。
#[derive(Clone, Debug)]
struct BatchEmit {
    batch_id: String,
    ip: String,
    user_agent: Option<String>,
    files: Vec<AdapterFileDto>,
}

/// 流式 ZIP 响应写入器：把 ZIP 字节块送入 HTTP 响应体通道。
struct ZipResponseWriter {
    tx: mpsc::Sender<Bytes>,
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
        self.tx
            .blocking_send(Bytes::copy_from_slice(&data[..send_len]))
            .map_err(|_| {
                self.client_gone.store(true, Ordering::Relaxed);
                std::io::Error::new(std::io::ErrorKind::BrokenPipe, "客户端已断开")
            })?;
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

/// ZIP 条目名去重：同一完整路径按 `name_2.ext` 递增，避免覆盖。
fn unique_zip_name(name: &str, used: &mut HashMap<String, usize>) -> String {
    let base = sanitize_zip_entry_name(name);
    let count = used.entry(base.clone()).or_insert(0);
    *count += 1;
    if *count == 1 {
        return base;
    }
    let (stem, ext) = base
        .rsplit_once('.')
        .map(|(stem, ext)| (stem.to_string(), format!(".{ext}")))
        .unwrap_or_else(|| (base.clone(), String::new()));
    format!("{stem}_{count}{ext}")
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
        if tx
            .blocking_send(Bytes::copy_from_slice(&buffer[..read]))
            .is_err()
        {
            return ZipWriteResult {
                outcome: DownloadOutcome::Cancelled,
                error: Some("写出 zip 失败: 客户端已断开".to_string()),
            };
        }
        offset += read as u64;
        let chunk_offset = delivered_offset;
        delivered_offset += read as u64;
        remaining -= read as u64;
        if let Some(tracker) = &tracker {
            tracker.note_delivered(chunk_offset, read as u64);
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
                let cancelled =
                    cancel.load(Ordering::Relaxed) || client_gone.load(Ordering::Relaxed);
                return ZipWriteResult {
                    outcome: if cancelled {
                        DownloadOutcome::Cancelled
                    } else {
                        DownloadOutcome::Failed
                    },
                    error: Some(format!("写出 zip 失败: {e}")),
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
    let (file_ids, total_bytes) = {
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
        let mut ids: Vec<String> = if request.all {
            let mut offered: Vec<&OfferedFile> = session.offered_files.values().collect();
            offered.sort_by(|a, b| {
                a.file
                    .file_name
                    .cmp(&b.file.file_name)
                    .then_with(|| a.file_id.cmp(&b.file_id))
            });
            offered
                .into_iter()
                .map(|item| item.file_id.clone())
                .collect()
        } else {
            request.files
        };
        if ids.is_empty() {
            log::debug!(
                "下载批次未选择文件 token={} ip={}",
                redact_token(token),
                peer_ip
            );
            return text_response(StatusCode::BAD_REQUEST, "未选择文件");
        }
        let mut unique: Vec<String> = Vec::with_capacity(ids.len());
        for id in ids.drain(..) {
            if !unique.contains(&id) {
                if !session.offered_files.contains_key(&id) {
                    log::debug!(
                        "下载批次含会话快照外文件 file={} token={}",
                        id,
                        redact_token(token)
                    );
                    return text_response(StatusCode::GONE, "分享内容已更新，请刷新");
                }
                unique.push(id);
            }
        }
        let total: u64 = unique
            .iter()
            .filter_map(|id| session.offered_files.get(id))
            .map(|item| item.file.size)
            .sum();
        (unique, total)
    };
    let batch_id = uuid::Uuid::new_v4().to_string();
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
            },
        );
    }
    let response = serde_json::json!({
        "batchId": batch_id,
        "fileCount": file_ids.len(),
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
    // 探测 GET（读取少量字节后断开），确认后才发起真正的下载。首次 GET 即消费会让
    // 第二次请求拿到 410；改为保留到 TTL 结束。注意小 ZIP 的探测请求可能一次性读完
    // 整个响应而被服务端视为成功，因此成功下发后也不能立即移除批次。
    let pending = { lock(&state.pending_batches).get(batch_id).cloned() };
    let Some(pending) = pending else {
        log::debug!("下载批次不存在或已过期 batch={} ip={}", batch_id, peer.ip());
        return download_error_response(req, StatusCode::GONE, updated_message);
    };
    if pending.peer_ip != peer.ip().to_string() {
        log::warn!("下载批次归属校验失败 batch={} ip={}", batch_id, peer.ip());
        return download_error_response(req, StatusCode::FORBIDDEN, ended_message);
    }
    let (offered, user_agent) = {
        let sessions = lock(&state.sessions);
        let Some(session) = sessions.get(&pending.token) else {
            log::debug!(
                "批次下载会话不存在或已过期 token={} batch={}",
                redact_token(&pending.token),
                batch_id
            );
            return download_error_response(req, StatusCode::FORBIDDEN, ended_message);
        };
        let offered: Vec<OfferedFile> = if pending.all {
            let mut all: Vec<OfferedFile> = session.offered_files.values().cloned().collect();
            all.sort_by(|a, b| {
                a.file
                    .file_name
                    .cmp(&b.file.file_name)
                    .then_with(|| a.file_id.cmp(&b.file_id))
            });
            all
        } else {
            let mut selected: Vec<OfferedFile> = Vec::new();
            for id in &pending.file_ids {
                let Some(item) = session.offered_files.get(id) else {
                    log::debug!("批次内文件不在会话快照 file={} batch={}", id, batch_id);
                    return download_error_response(req, StatusCode::GONE, updated_message);
                };
                selected.push(item.clone());
            }
            selected
        };
        (offered, session.user_agent.clone())
    };
    // 先只规划条目元数据与 ZIP 总长（不打开内容源）：浏览器预检只需要响应头，
    // 不应因探测而打开全部文件或创建下载任务。
    let (planned, total_len, force_zip64, batch_files, spans) = {
        if offered.is_empty() {
            log::debug!("下载批次无可下发文件 batch={}", batch_id);
            return download_error_response(req, StatusCode::GONE, updated_message);
        }
        let mut used: HashMap<String, usize> = HashMap::new();
        let mut planned: Vec<(String, String, u64, Option<u64>, bool)> = Vec::new();
        let mut batch_files: Vec<AdapterFileDto> = Vec::new();
        for item in offered.into_iter() {
            let entry_name = unique_zip_name(&item.file.file_name, &mut used);
            planned.push((
                item.file_id,
                entry_name,
                item.file.size,
                item.last_modified_ms,
                item.file.size >= zip_plan::ZIP64_THRESHOLD,
            ));
            batch_files.push(adapter_file_dto(&item.file));
        }
        let sizes: Vec<zip_plan::SizeEntry> = planned
            .iter()
            .map(|item| zip_plan::SizeEntry {
                name_len: item.1.len(),
                size: item.2,
            })
            .collect();
        let layout = match zip_plan::layout(&sizes) {
            Ok(value) => value,
            Err(e) => {
                log::error!("zip 长度计算失败 batch={batch_id}: {e}");
                return download_error_response(
                    req,
                    StatusCode::INTERNAL_SERVER_ERROR,
                    updated_message,
                );
            }
        };
        // 条目数据在完整 ZIP 流中的区间：本地头 = 固定头 30 + 文件名 + Zip64 extra(20)。
        let mut spans: Vec<BatchFileSpan> = Vec::with_capacity(planned.len());
        for (index, item) in planned.iter().enumerate() {
            let (file_id, entry_name, size, _last_modified_ms, large) = item;
            let local_header_len =
                30u64 + entry_name.len() as u64 + if *large { 20u64 } else { 0u64 };
            let data_start = layout
                .entries
                .get(index)
                .map(|entry| entry.header_start.saturating_add(local_header_len))
                .unwrap_or(0);
            spans.push(BatchFileSpan {
                file_id: file_id.clone(),
                total_bytes: *size,
                data_start,
                data_end: data_start.saturating_add(*size),
                delivered: 0,
                complete: false,
                reported_sent: 0,
                reported_done: false,
                last_report_at: None,
            });
        }
        (
            planned,
            layout.total_len,
            layout.force_zip64,
            batch_files,
            spans,
        )
    };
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
    let mut entries: Vec<ZipBatchEntry> = Vec::with_capacity(planned.len());
    for (index, (file_id, entry_name, size, last_modified_ms, large)) in
        planned.into_iter().enumerate()
    {
        let Some(source) = state.locate_source(&file_id, now) else {
            log::debug!("批次内容源已不可用 file={} batch={}", file_id, batch_id);
            return download_error_response(req, StatusCode::GONE, updated_message);
        };
        let data_start = spans.get(index).map(|span| span.data_start).unwrap_or(0);
        let data_end = spans.get(index).map(|span| span.data_end).unwrap_or(0);
        entries.push(ZipBatchEntry {
            file_id,
            entry_name,
            size,
            last_modified_ms,
            large,
            data_start,
            data_end,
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
    let tracker = state.register_zip_stream(plan);
    let cancel = Arc::clone(&tracker.cancel);
    let (body_tx, body_rx) = mpsc::channel::<Bytes>(BODY_CHANNEL_CAPACITY);
    // 响应体流超时后丢弃接收端，让阻塞写线程的 blocking_send 失败退出。
    let body = http_body_util::StreamBody::new(futures_util::stream::unfold(
        body_rx,
        |mut rx| async move {
            match tokio::time::timeout(Duration::from_secs(30), rx.recv()).await {
                Ok(Some(chunk)) => Some((Ok::<_, std::io::Error>(Frame::data(chunk)), rx)),
                Ok(None) | Err(_) => None,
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

/// 批次进入空闲宽限：仍无新流且已启动则收口取消/失败；有新流或被取消会唤醒/失效。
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

/// `POST /web/finish?token=`：上传完成回执（幂等 advisory）。
/// 下载已完成批次收口，不再使用该接口；未知 token 仍回 200（网络重试安全）。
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
/// 上传未开放或分享停止回 404。接受即全量（不再逐文件挑）。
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
        return text_response(StatusCode::NOT_FOUND, "分享已结束");
    }
    if !lock(&state.caps).upload_enabled {
        log::debug!("上传入口未开放 ip={}", peer.ip());
        return text_response(StatusCode::NOT_FOUND, "上传未开放");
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
        return text_response(StatusCode::BAD_REQUEST, "文件数量非法");
    }
    for entry in prepared.files.iter() {
        if entry.id.is_empty() || sanitize_file_name(&entry.file_name).is_empty() {
            log::debug!("上传文件名为空或非法 ip={}", peer.ip());
            return text_response(StatusCode::BAD_REQUEST, "文件名非法");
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
    // 建待确认会话：落盘路径去重命名。
    let token: String = uuid::Uuid::new_v4().to_string();
    let upload_dir = lock(&state.upload_dir).clone();
    if let Err(e) = std::fs::create_dir_all(&upload_dir) {
        log::error!("创建上传目录失败 dir={} {e:?}", upload_dir.display());
        return text_response(StatusCode::INTERNAL_SERVER_ERROR, "上传目录不可用");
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
/// 同时作为页面心跳：刷新活动时刻并取消离开宽限；会话不存在回 404，归属 IP 不符回 403。
fn upload_status_response(
    query: &HashMap<String, String>,
    state: &WebServiceState,
    peer: SocketAddr,
) -> Response<BoxBody> {
    let Some(token) = query.get("token").cloned() else {
        return text_response(StatusCode::BAD_REQUEST, "缺少 token");
    };
    // 锁内只取快照，文件列表组装与排序放在锁外
    let (state_text, declared_files, snapshot) = {
        let uploads = lock(&state.uploads);
        let Some(session) = uploads.sessions.get(&token) else {
            return text_response(StatusCode::NOT_FOUND, "会话已结束");
        };
        if session.peer_ip != peer.ip().to_string() {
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
        (state_text, session.declared_files, snapshot)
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

/// `POST /web/upload?token=&fileId=`：请求体即文件字节，流式追加落盘。
/// 超声明回 413（删临时文件并摘除该文件条目）；短包回 400；
/// 完成改名 + `UploadDone`；同文件并发回 409。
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
    // 占位：校验 + 置并发守卫（锁内短操作，IO 在锁外）。
    let (tmp_path, final_path, total, token_owned, file_id_owned) = {
        let mut uploads = lock(&state.uploads);
        let Some(session) = uploads.sessions.get_mut(token) else {
            log::debug!(
                "上传会话不存在或已过期 token={} ip={}",
                redact_token(token),
                peer.ip()
            );
            return text_response(StatusCode::FORBIDDEN, "无效 token");
        };
        if session.peer_ip != peer.ip().to_string() {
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
                "文件已上传完成，重复请求 file={} token={}",
                file_id,
                redact_token(token)
            );
            return text_response(StatusCode::CONFLICT, "文件已上传");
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
        (
            part_path(&entry.path),
            entry.path.clone(),
            entry.size,
            token.clone(),
            file_id.clone(),
        )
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
        Gone(&'static str),
        Done { received: u64 },
        Overflow,
        Short { received: u64 },
    }
    let action = {
        let mut uploads = lock(&state.uploads);
        let Some(session) = uploads.sessions.get_mut(&token_owned) else {
            remove_part_file_and_dir(&tmp_path);
            log::debug!(
                "上传收尾时会话已结束 token={} file={}",
                redact_token(&token_owned),
                file_id_owned
            );
            return text_response(StatusCode::FORBIDDEN, "无效 token");
        };
        let Some(entry) = session.files.get_mut(&file_id_owned) else {
            remove_part_file_and_dir(&tmp_path);
            log::debug!(
                "上传收尾时文件条目已移除 token={} file={}",
                redact_token(&token_owned),
                file_id_owned
            );
            return text_response(StatusCode::FORBIDDEN, "无效 fileId");
        };
        entry.uploading = false;
        session.last_activity = Instant::now();
        match outcome {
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
                    UploadFinish::Gone("落盘失败")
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
                UploadFinish::Short { received }
            }
            UploadOutcome::BodyError => {
                remove_part_file_and_dir(&tmp_path);
                UploadFinish::Gone("请求体读取失败")
            }
        }
    };
    match action {
        UploadFinish::Gone(message) => {
            let status = if message == "落盘失败" {
                StatusCode::INTERNAL_SERVER_ERROR
            } else {
                StatusCode::BAD_REQUEST
            };
            text_response(status, message)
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
        UploadFinish::Overflow => text_response(StatusCode::PAYLOAD_TOO_LARGE, "内容超出声明大小"),
        UploadFinish::Short { received } => text_response(
            StatusCode::BAD_REQUEST,
            &format!("内容长度不符，已收 {received}，声明 {total}"),
        ),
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
    /// 请求体读取失败。
    BodyError,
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
    // 目标目录下的应用保留临时区：进程被强制终止时只会留下这里的半成品，
    // 下次接受上传时由 UploadStore::set_targets 安全清理。
    if let Some(parent) = tmp_path.parent() {
        if let Err(e) = std::fs::create_dir_all(parent) {
            log::error!("创建上传临时目录失败 path={}: {e}", parent.display());
            return UploadOutcome::BodyError;
        }
    }
    let mut file = match tokio::fs::File::create(tmp_path).await {
        Ok(file) => file,
        Err(e) => {
            log::error!("创建上传临时文件失败 path={}: {e}", tmp_path.display());
            return UploadOutcome::BodyError;
        }
    };
    let mut received: u64 = 0;
    let mut throttle = ProgressThrottle::new();
    loop {
        // 应用侧结束任务会移除上传会话：立即停止写入并清理临时文件。
        if !state.upload_session_active(token) {
            log::debug!(
                "上传会话已结束，停止写入 token={} file={}",
                redact_token(token),
                file_id
            );
            return UploadOutcome::BodyError;
        }
        let chunk = match body.frame().await {
            None => break,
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
            return UploadOutcome::BodyError;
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
        return UploadOutcome::BodyError;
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
/// `start` 为绝对偏移；进度按绝对字节上报；仅当分片覆盖到文件末尾
/// （`end_exclusive == total`）且交付完整时发终值 `Done`——
/// 中途分片只给 `Progress`，由调用方续拉剩余部分。
#[allow(clippy::too_many_arguments)]
async fn serve_content(
    source: FileSource,
    file_id: String,
    total: u64,
    start: u64,
    end_exclusive: u64,
    body_tx: mpsc::Sender<Bytes>,
    progress_tx: Option<mpsc::Sender<ProgressEvent>>,
    state: Arc<WebServiceState>,
    batch: Option<BatchEmit>,
    cancel: Option<Arc<AtomicBool>>,
    emit_events: bool,
) {
    async fn emit(progress_tx: &Option<mpsc::Sender<ProgressEvent>>, event: ProgressEvent) {
        if let Some(tx) = progress_tx {
            let _ = tx.send(event).await;
        }
    }
    let mut started = false;
    let mut outcome = DownloadOutcome::Succeeded;
    let mut error: Option<String> = None;
    let mut delivered: u64 = 0;
    let expected: u64 = end_exclusive.saturating_sub(start);

    let emit_started = |batch: &BatchEmit| ProgressEvent::DownloadStarted {
        batch_id: batch.batch_id.clone(),
        ip: batch.ip.clone(),
        user_agent: batch.user_agent.clone(),
        files: batch.files.clone(),
    };
    let emit_file_done = |batch: &BatchEmit| ProgressEvent::DownloadFileDone {
        batch_id: batch.batch_id.clone(),
        file_id: file_id.clone(),
        total_bytes: total,
    };
    let emit_progress = |batch: &BatchEmit, sent: u64| ProgressEvent::DownloadProgress {
        batch_id: batch.batch_id.clone(),
        file_id: file_id.clone(),
        sent_bytes: sent,
        total_bytes: total,
    };
    let emit_ended = |batch: &BatchEmit, outcome: DownloadOutcome, error: Option<String>| {
        ProgressEvent::DownloadEnded {
            batch_id: batch.batch_id.clone(),
            outcome,
            error,
        }
    };

    // 已由 `locate_source` 复制好的内容源：fd 副本在任务结束时关闭。
    struct OwnedFd(libc::c_int);
    impl Drop for OwnedFd {
        fn drop(&mut self) {
            unsafe {
                libc::close(self.0);
            }
        }
    }

    match source {
        FileSource::Fd(fd) => {
            let dup_fd = OwnedFd(fd);
            let raw_fd: libc::c_int = dup_fd.0;
            let mut offset: libc::off_t = start as libc::off_t;
            let mut sent: u64 = start;
            let mut throttle = ProgressThrottle::new();
            loop {
                if sent >= end_exclusive
                    || cancel
                        .as_ref()
                        .is_some_and(|flag| flag.load(Ordering::Relaxed))
                {
                    break;
                }
                let want: usize = ((end_exclusive - sent).min(READ_BUF_SIZE as u64)) as usize;
                let mut buf = vec![0u8; want];
                let chunk = tokio::task::spawn_blocking(move || {
                    let n = unsafe {
                        libc::pread(
                            raw_fd,
                            buf.as_mut_ptr().cast::<libc::c_void>(),
                            want,
                            offset,
                        )
                    };
                    (n, buf, offset)
                })
                .await;
                let Ok((n, mut buf, read_offset)) = chunk else {
                    outcome = DownloadOutcome::Failed;
                    error = Some("读文件任务失败".to_string());
                    break;
                };
                if n <= 0 {
                    outcome = DownloadOutcome::Failed;
                    error = Some("源文件读取不足".to_string());
                    break;
                }
                offset = read_offset + n as libc::off_t;
                sent += n as u64;
                delivered += n as u64;
                buf.truncate(n as usize);
                if emit_events && throttle.allow(Instant::now()) {
                    if !started {
                        if let Some(batch) = &batch {
                            emit(&progress_tx, emit_started(batch)).await;
                            started = true;
                        }
                    }
                    if let Some(batch) = &batch {
                        emit(
                            &progress_tx,
                            emit_progress(batch, sent.saturating_sub(start)),
                        )
                        .await;
                    }
                }
                match tokio::time::timeout(Duration::from_secs(30), body_tx.send(Bytes::from(buf)))
                    .await
                {
                    Ok(Ok(())) => {}
                    Ok(Err(_)) | Err(_) => {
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
                {
                    use std::io::SeekFrom;
                    use tokio::io::AsyncSeekExt;
                    if file.seek(SeekFrom::Start(start)).await.is_err() {
                        outcome = DownloadOutcome::Failed;
                        error = Some("定位源文件失败".to_string());
                    } else {
                        let mut sent: u64 = start;
                        let mut throttle = ProgressThrottle::new();
                        loop {
                            use tokio::io::AsyncReadExt;
                            if sent >= end_exclusive
                                || cancel
                                    .as_ref()
                                    .is_some_and(|flag| flag.load(Ordering::Relaxed))
                            {
                                break;
                            }
                            let want: usize =
                                ((end_exclusive - sent).min(READ_BUF_SIZE as u64)) as usize;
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
                            sent += n as u64;
                            delivered += n as u64;
                            buf.truncate(n);
                            if emit_events && throttle.allow(Instant::now()) {
                                if !started {
                                    if let Some(batch) = &batch {
                                        emit(&progress_tx, emit_started(batch)).await;
                                        started = true;
                                    }
                                }
                                if let Some(batch) = &batch {
                                    emit(
                                        &progress_tx,
                                        emit_progress(batch, sent.saturating_sub(start)),
                                    )
                                    .await;
                                }
                            }
                            match tokio::time::timeout(
                                Duration::from_secs(30),
                                body_tx.send(Bytes::from(buf)),
                            )
                            .await
                            {
                                Ok(Ok(())) => {}
                                Ok(Err(_)) | Err(_) => {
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
    }

    // 0 字节文件也要产生任务并正常收口。
    if emit_events && !started {
        if let Some(batch) = &batch {
            emit(&progress_tx, emit_started(batch)).await;
        }
    }
    if delivered != expected {
        if outcome == DownloadOutcome::Succeeded {
            outcome = DownloadOutcome::Failed;
            error = Some("下发长度不符".to_string());
        }
    } else if end_exclusive != total {
        outcome = DownloadOutcome::Cancelled;
        error = Some("分片下载未完成完整文件".to_string());
    } else if emit_events {
        if let Some(batch) = &batch {
            emit(&progress_tx, emit_file_done(batch)).await;
        }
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
    if let Some(batch) = &batch {
        emit(&progress_tx, emit_ended(batch, outcome, error)).await;
        lock(&state.active_batches).remove(&batch.batch_id);
    }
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
            b'%' if i + 2 < bytes.len() => {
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
/// 任务结束后心跳窗口内的直链、分享换表后的失效链接等都以浏览器导航方式到达，
/// 纯文本响应会让用户停在无法操作的错误文本页；这里统一给出「刷新页面」入口，
/// 刷新后重新走单页建会话流程（应用侧据此重新确认）。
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
    .action {{ background: #317af7; }}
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
        let mut used: HashMap<String, usize> = HashMap::new();
        assert_eq!(unique_zip_name("Photos/a.txt", &mut used), "Photos/a.txt");
        assert_eq!(unique_zip_name("Photos/a.txt", &mut used), "Photos/a_2.txt");
        assert_eq!(unique_zip_name("Other/a.txt", &mut used), "Other/a.txt");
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
    /// 覆盖完整 ZIP 后只收口一次成功，Started/FileDone/Ended 不重复。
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

        // A 提前断开，但 B 仍在活动：不得把任务收口为取消/失败。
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

        // B 补齐剩余 ZIP 区间：只收口一次成功。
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

    /// 空闲宽限按代次判定：宽限内新流注册会保活任务，最终无流才收口取消。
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
}
