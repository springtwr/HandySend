//! MTA 接收端 Rust 主导下载。
//!
//! Rust 直接发起 HTTPS 下载（`reqwest` + 跳过服务端证书校验）、边收边流式解压
//! （复用 [`crate::bridge::mta::unzip_stream`]），把 ZIP 条目写入目标目录下的
//! 应用独占临时区后原子改名：仅取文件名防路径穿越、忽略目录条目、重名加 `(n)`、
//! 还原条目修改时间、强制条目数与解压总字节上限；失败只清理未提交临时文件，
//! 已提交条目保留。
//!
//! 网络语义等价重建：连接超时、响应码非 200 判定、下载停滞看门狗（基于数据到达
//! 时间）、取消令牌、失败清理与可读日志。ArkTS 仅负责协议交互与业务接线。

use std::fmt;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use futures_util::StreamExt;
use serde::Serialize;
use tokio_util::sync::CancellationToken;

use crate::bridge::event::{send_event, BridgeEvent};
use crate::bridge::lock;
use crate::bridge::mta::unzip_stream::{
    self, PushbackReader, ZipEntryHandler, ZipEntryInfo, ZipParseOptions,
};
use crate::bridge::state::BridgeState;
use crate::bridge::temp_workspace;
use crate::bridge::throttle::ProgressThrottle;

/// 下载响应体分块通道容量（块）；满时暂停读取响应体形成背压
const BODY_CHANNEL_CAPACITY: usize = 8;
/// 落盘写缓冲大小（1 MiB）：目标目录常位于共享存储（FUSE），大缓冲减少小写放大
const WRITE_BUFFER_SIZE: usize = 1024 * 1024;
/// 网络数据块合并阈值（256 KiB）：小块累积到阈值再整体交付解析线程，
/// 减少逐小块拷贝与线程交接；取值为写盘缓冲的约数以保持数据粒度一致
const BODY_MERGE_THRESHOLD: usize = 256 * 1024;
/// 接收诊断日志最小输出间隔（约 10 s）：逐秒速率对排障价值低，终态另有汇总
const DIAG_LOG_INTERVAL: Duration = Duration::from_secs(10);
/// 字节速率换算用的每 MiB
const BYTES_PER_MIB: f64 = 1024.0 * 1024.0;
/// 缺省连接超时
pub const DEFAULT_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);
/// 缺省下载停滞超时（基于数据到达时间）
pub const DEFAULT_STALL_TIMEOUT: Duration = Duration::from_secs(30);
/// 缺省等待响应头超时（连接建立后至收到响应头/首字节；与连接/停滞同量级）
pub const DEFAULT_HEADER_TIMEOUT: Duration = Duration::from_secs(30);

/// 落盘条目元数据（返回给 ArkTS 用于接收历史、相册与展示）。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReceivedEntry {
    /// 文件名（仅文件名，已剥离路径前缀）
    pub name: String,
    /// 解压后字节数
    pub size: u64,
    /// 条目修改时间（Unix 毫秒；不可用时为 0）
    pub modified_unix_ms: i64,
    /// 落盘后的完整路径（可能因重名带 `(n)` 后缀）
    pub saved_path: String,
}

/// 解析失败时携带已提交条目，供上层记录部分完成结果。
#[derive(Debug)]
struct PartialExtractError {
    reason: String,
    entries: Vec<ReceivedEntry>,
}

impl fmt::Display for PartialExtractError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.reason)
    }
}

impl std::error::Error for PartialExtractError {}

/// 接收下载的结果：`error` 为空表示成功；失败时 `entries` 仍保留已提交条目。
#[derive(Debug)]
pub struct ReceiveDownloadOutcome {
    pub entries: Vec<ReceivedEntry>,
    pub error: Option<String>,
}

/// 接收下载的网络超时参数。
#[derive(Debug, Clone, Copy)]
pub struct ReceiveTimeouts {
    /// 连接超时
    pub connect: Duration,
    /// 下载停滞超时（连续无新数据即失败）
    pub stall: Duration,
    /// 等待响应头超时（连接建立后至收到响应头/首字节）
    pub header: Duration,
}

impl Default for ReceiveTimeouts {
    fn default() -> Self {
        ReceiveTimeouts {
            connect: DEFAULT_CONNECT_TIMEOUT,
            stall: DEFAULT_STALL_TIMEOUT,
            header: DEFAULT_HEADER_TIMEOUT,
        }
    }
}

/// 从已就绪的 ZIP 读取器把条目写入目标目录下的应用临时区，提交后原子改名，
/// 返回落盘元数据。
///
/// 失败（含取消、超限、损坏）时只删除未提交临时文件；已完成条目保留为部分
/// 交付物，不删除最终路径。与网络层解耦，便于对解析/落盘/清理做单元测试。
/// `progress` 累计解压产出字节，`written` 累计实际写盘字节（均供接收诊断）。
pub fn extract_zip_to_dir<R: Read>(
    reader: R,
    target_dir: &Path,
    options: &ZipParseOptions,
    progress: &AtomicU64,
    written: &AtomicU64,
) -> anyhow::Result<Vec<ReceivedEntry>> {
    extract_zip_to_dir_with(reader, target_dir, options, progress, written, &mut |_| {})
}

/// 与 [`extract_zip_to_dir`] 相同，并在每个条目提交到最终路径后调用回调。
pub fn extract_zip_to_dir_with<R: Read, F: FnMut(&ReceivedEntry)>(
    reader: R,
    target_dir: &Path,
    options: &ZipParseOptions,
    progress: &AtomicU64,
    written: &AtomicU64,
    on_committed: &mut F,
) -> anyhow::Result<Vec<ReceivedEntry>> {
    fs::create_dir_all(target_dir)
        .map_err(|e| anyhow::anyhow!("创建目标目录失败 {}: {e}", target_dir.display()))?;

    let mut handler = FileEntryHandler {
        dir: target_dir.to_path_buf(),
        created: Vec::new(),
        entries: Vec::new(),
        buffer: vec![0u8; WRITE_BUFFER_SIZE],
        written,
        on_committed,
    };
    let mut pushback = PushbackReader::new(reader);
    match unzip_stream::parse_zip(&mut pushback, options, progress, &mut handler) {
        Ok(()) => {
            temp_workspace::remove_temp_dir_if_empty(target_dir, temp_workspace::TEMP_SUBDIR_MTA);
            Ok(handler.entries)
        }
        Err(error) => {
            // 只清理未提交的临时文件；已 commit 的条目保留为部分交付物。
            for path in &handler.created {
                temp_workspace::remove_temp_file(path);
            }
            temp_workspace::remove_temp_dir_if_empty(target_dir, temp_workspace::TEMP_SUBDIR_MTA);
            Err(anyhow::Error::new(PartialExtractError {
                reason: error,
                entries: handler.entries.clone(),
            }))
        }
    }
}

/// Rust 主导的接收下载：请求 `/download`、流式解压并写入 `target_dir`。
///
/// 成功返回落盘元数据；失败（响应码异常、停滞、取消、解压/写盘失败）返回
/// 可读错误，未提交临时文件已清理，已提交条目保留在 `target_dir` 并随
/// `PartialExtractError`（及 [`receive_download_result`] 的 `entries`）返回。
#[allow(clippy::too_many_arguments)]
pub async fn receive_download(
    state: &Mutex<BridgeState>,
    go_ip: &str,
    port: u16,
    task_id: &str,
    target_dir: &str,
    total_bytes: u64,
    options: ZipParseOptions,
    cancel: CancellationToken,
    timeouts: ReceiveTimeouts,
) -> anyhow::Result<Vec<ReceivedEntry>> {
    if target_dir.is_empty() {
        anyhow::bail!("目标目录不能为空");
    }
    let target = PathBuf::from(target_dir);
    fs::create_dir_all(&target)
        .map_err(|e| anyhow::anyhow!("创建目标目录失败 {target_dir}: {e}"))?;

    let event_tx = lock(state).event_tx.clone();
    let client = build_client(timeouts.connect)?;
    let url = format!("https://{go_ip}:{port}/download?taskId={task_id}");

    // 等待响应头阶段同样受取消与响应头超时约束：connect_timeout 仅覆盖建连，
    // 连接建立后对端迟迟不返回响应头/首字节时须按停滞失败处理，避免无限等待
    let response = tokio::select! {
        biased;
        _ = cancel.cancelled() => {
            anyhow::bail!("下载已取消");
        }
        outcome = tokio::time::timeout(
            timeouts.header,
            client.get(&url).header("Accept", "application/zip").send(),
        ) => {
            match outcome {
                Err(_) => anyhow::bail!(
                    "等待下载响应头超时（{}ms）",
                    timeouts.header.as_millis()
                ),
                Ok(Ok(response)) => response,
                Ok(Err(e)) => anyhow::bail!("发起 MTA 下载请求失败: {e}"),
            }
        }
    };
    if cancel.is_cancelled() {
        anyhow::bail!("下载已取消");
    }
    let status = response.status();
    if status != reqwest::StatusCode::OK {
        anyhow::bail!("下载响应码异常: {}", status.as_u16());
    }
    log::debug!("MTA 接收开始 taskId={task_id} target={target_dir} 声明总量={total_bytes}");

    let progress = Arc::new(AtomicU64::new(0));
    let progress_writer = progress.clone();
    let written = Arc::new(AtomicU64::new(0));
    let written_writer = written.clone();
    let (tx, rx) = tokio::sync::mpsc::channel::<Vec<u8>>(BODY_CHANNEL_CAPACITY);
    // 逐条目提交事件：阻塞的解析线程只做无阻塞入队，异步转发任务负责按序送达 ArkTS。
    let (entry_tx, mut entry_rx) = tokio::sync::mpsc::unbounded_channel::<ReceivedEntry>();
    let event_tx_entries = event_tx.clone();
    let task_id_entries = task_id.to_string();
    let entry_forward_task = tokio::spawn(async move {
        while let Some(entry) = entry_rx.recv().await {
            send_event(
                &event_tx_entries,
                BridgeEvent::MtaEntryCommitted {
                    task_id: task_id_entries.clone(),
                    name: entry.name,
                    size: entry.size,
                    modified_unix_ms: entry.modified_unix_ms,
                    saved_path: entry.saved_path,
                },
            )
            .await;
        }
    });
    let parse_dir = target.clone();
    let entry_tx_parse = entry_tx.clone();
    // 解析/写盘为阻塞操作，走 spawn_blocking；输入数据经通道按到达顺序喂入
    let parse_task = tokio::task::spawn_blocking(move || {
        let reader = ChannelReader::new(rx);
        let mut on_committed = move |entry: &ReceivedEntry| {
            let _ = entry_tx_parse.send(entry.clone());
        };
        extract_zip_to_dir_with(
            reader,
            &parse_dir,
            &options,
            &progress_writer,
            &written_writer,
            &mut on_committed,
        )
    });

    report_receive_progress(&event_tx, 0, total_bytes, None, 0, false).await;

    let mut stream = response.bytes_stream();
    let mut throttle = ProgressThrottle::new();
    let mut merger = ChunkMerger::new(BODY_MERGE_THRESHOLD);
    let mut diag = ReceiveDiagnostics::new(task_id);
    let mut network_bytes: u64 = 0;
    let mut failure: Option<String> = None;
    // 网络字节是否已全部读入（响应体正常结束）；true 时仍在解压/落盘
    let mut network_finished = false;

    loop {
        let chunk = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                failure = Some("下载已取消".to_string());
                break;
            }
            outcome = tokio::time::timeout(
                timeouts.stall,
                futures_util::StreamExt::next(&mut stream),
            ) => {
                match outcome {
                    Err(_) => {
                        failure = Some(format!(
                            "下载停滞超时（{}ms 内无新数据）",
                            timeouts.stall.as_millis()
                        ));
                        break;
                    }
                    Ok(None) => {
                        network_finished = true;
                        break;
                    }
                    Ok(Some(Err(e))) => {
                        failure = Some(format!("下载流错误: {e}"));
                        break;
                    }
                    Ok(Some(Ok(chunk))) => chunk,
                }
            }
        };
        network_bytes += chunk.len() as u64;
        diag.record_chunk(chunk.len());
        // 累积到阈值再整体入队：保持到达顺序，减少逐小块交接与拷贝
        if let Some(merged) = merger.push(&chunk) {
            if tx.send(merged).await.is_err() {
                // 解析任务已结束（正常收尾于中央目录或已报错）：停止读取响应体，
                // 由解析任务结果决定成败
                break;
            }
        }
        diag.maybe_log(
            network_bytes,
            progress.load(Ordering::Relaxed),
            written.load(Ordering::Relaxed),
        );
        if throttle.allow(Instant::now()) {
            let received = progress.load(Ordering::Relaxed);
            report_receive_progress(&event_tx, received, total_bytes, None, network_bytes, false)
                .await;
        }
    }

    // 网络数据已全部读入、解析任务仍在解压/落盘：上报一次终值并把网络收完标记送达
    // 展示层（阶段文案切换为「解压/保存中」，此后不再以网络速率呈现）。
    if network_finished {
        report_receive_progress(
            &event_tx,
            progress.load(Ordering::Relaxed),
            total_bytes,
            None,
            network_bytes,
            true,
        )
        .await;
    }

    // 冲刷不足阈值的残余数据后再关闭通道（EOF）：正常结束时最后一块不丢失，
    // 失败时也已交付的字节仍按原顺序交给解析端处理
    if let Some(tail) = merger.flush() {
        let _ = tx.send(tail).await;
    }
    // 关闭输入通道（EOF）让解析任务收尾；失败路径下解析任务清理未提交临时文件
    drop(tx);
    let parsed = parse_task.await;
    // 等待逐条目事件全部写入事件通道后再返回，保证终态前事件已按序提交
    drop(entry_tx);
    let _ = entry_forward_task.await;
    let parsed = parsed.map_err(|e| anyhow::anyhow!("解压任务异常: {e}"))?;

    // 接收结束汇总（debug 级；成功与失败均输出，便于定位瓶颈）
    let final_uncompressed = progress.load(Ordering::Relaxed);
    let final_written = written.load(Ordering::Relaxed);
    match &parsed {
        Ok(entries) => diag.summary(
            network_bytes,
            final_uncompressed,
            final_written,
            entries.len(),
            "成功",
        ),
        Err(_) => diag.summary(network_bytes, final_uncompressed, final_written, 0, "失败"),
    }

    match parsed {
        // 解析任务成功即代表全部条目已处理（结束于中央目录/EOCD）；
        // 此刻即使出现晚到的中断信号，落盘结果也完整，按成功返回
        Ok(entries) => {
            let received = progress.load(Ordering::Relaxed);
            report_receive_progress(
                &event_tx,
                received,
                total_bytes,
                Some(100.0),
                network_bytes,
                true,
            )
            .await;
            log::info!("MTA 接收完成，共 {} 个条目", entries.len());
            log::debug!(
                "MTA 接收完成 taskId={task_id} 条目数={} 解压字节={received} 网络字节={network_bytes}",
                entries.len()
            );
            Ok(entries)
        }
        Err(error) => {
            let reason = failure.unwrap_or_else(|| "接收解压失败".to_string());
            // 解析错误携带已提交条目；连接/响应阶段错误没有条目。
            let entries = error
                .downcast_ref::<PartialExtractError>()
                .map(|partial| partial.entries.clone())
                .unwrap_or_default();
            Err(anyhow::Error::new(PartialExtractError {
                reason: format!("{reason}（解析任务: {error:#}）"),
                entries,
            }))
        }
    }
}

/// 下载并返回“条目 + 错误”的结构化结果（NAPI 用）。
///
/// 失败时仍返回已提交条目，供 ArkTS 记录部分完成历史；连接/响应等早期失败
/// 返回空条目。
#[allow(clippy::too_many_arguments)]
pub async fn receive_download_result(
    state: &Mutex<BridgeState>,
    go_ip: &str,
    port: u16,
    task_id: &str,
    target_dir: &str,
    total_bytes: u64,
    options: ZipParseOptions,
    cancel: CancellationToken,
    timeouts: ReceiveTimeouts,
) -> ReceiveDownloadOutcome {
    match receive_download(
        state,
        go_ip,
        port,
        task_id,
        target_dir,
        total_bytes,
        options,
        cancel,
        timeouts,
    )
    .await
    {
        Ok(entries) => ReceiveDownloadOutcome {
            entries,
            error: None,
        },
        Err(error) => {
            let entries = error
                .downcast_ref::<PartialExtractError>()
                .map(|partial| partial.entries.clone())
                .unwrap_or_default();
            ReceiveDownloadOutcome {
                entries,
                error: Some(format!("{error:#}")),
            }
        }
    }
}

/// 按"已解压字节 ÷ 声明总大小"上报接收进度（可丢弃事件）。
///
/// `percent_override` 为 `Some` 时使用给定百分比（完成态无条件 100%）。
/// `network_bytes` 为网络读入字节累计（网络口径，供展示层计算速率）；
/// `network_done` 为网络数据是否已全部读入（true 表示仍在解压/落盘）。
async fn report_receive_progress(
    event_tx: &Option<tokio::sync::mpsc::Sender<BridgeEvent>>,
    received_bytes: u64,
    total_bytes: u64,
    percent_override: Option<f64>,
    network_bytes: u64,
    network_done: bool,
) {
    let percent = match percent_override {
        Some(value) => value,
        None => {
            if total_bytes > 0 {
                (received_bytes as f64 / total_bytes as f64 * 100.0).clamp(0.0, 100.0)
            } else {
                0.0
            }
        }
    };
    send_event(
        event_tx,
        BridgeEvent::MtaReceiveProgress {
            received_bytes,
            total_bytes,
            percent,
            network_bytes,
            network_done,
        },
    )
    .await;
}

/// 构造跳过服务端证书校验的下载客户端（仅用于 MTA 自签名场景）。
fn build_client(connect_timeout: Duration) -> anyhow::Result<reqwest::Client> {
    // 安装 rustls ring crypto provider（幂等）：reqwest 以 rustls-no-provider 构建
    let _ = rustls::crypto::ring::default_provider().install_default();
    reqwest::Client::builder()
        .use_rustls_tls()
        .danger_accept_invalid_certs(true)
        .connect_timeout(connect_timeout)
        .build()
        .map_err(|e| anyhow::anyhow!("构造 MTA 下载客户端失败: {e}"))
}

/// 拉取发送端提供的缩略图：`GET /thumbnail?taskId=<任务 ID>`，与下载走同一 TLS 通道
/// （自签名证书跳过校验）。响应为 `application/octet-stream`（不携带格式），故按魔数识别
/// 图片格式并以对应扩展名写入 `target_dir`，成功时返回落盘路径。
///
/// 仅用于接收确认阶段的预览：任何失败都返回错误文本，由调用方按「无预览」处理，
/// 不阻断接收主流程。
pub async fn fetch_thumbnail(
    go_ip: &str,
    port: u16,
    task_id: &str,
    target_dir: &str,
    connect_timeout: Duration,
    max_bytes: u64,
) -> anyhow::Result<String> {
    let timeouts = ReceiveTimeouts {
        connect: connect_timeout,
        ..ReceiveTimeouts::default()
    };
    fetch_thumbnail_with_timeouts(go_ip, port, task_id, target_dir, max_bytes, timeouts).await
}

/// 缩略图拉取主体：复用下载的响应头/停滞超时语义，并把响应体按块流式限长。
async fn fetch_thumbnail_with_timeouts(
    go_ip: &str,
    port: u16,
    task_id: &str,
    target_dir: &str,
    max_bytes: u64,
    timeouts: ReceiveTimeouts,
) -> anyhow::Result<String> {
    let client = build_client(timeouts.connect)?;
    let mut url = reqwest::Url::parse(&format!("https://{go_ip}:{port}/thumbnail"))
        .map_err(|e| anyhow::anyhow!("缩略图 URL 非法: {e}"))?;
    url.query_pairs_mut().append_pair("taskId", task_id);
    let response = tokio::time::timeout(timeouts.header, client.get(url).send())
        .await
        .map_err(|_| anyhow::anyhow!("等待缩略图响应头超时（{}ms）", timeouts.header.as_millis()))?
        .map_err(|e| anyhow::anyhow!("请求缩略图失败: {e}"))?;
    if !response.status().is_success() {
        anyhow::bail!("缩略图响应码异常: {}", response.status());
    }
    if let Some(len) = response.content_length() {
        if len > max_bytes {
            anyhow::bail!("缩略图超出上限: {len} 字节");
        }
    }
    let mut stream = response.bytes_stream();
    let mut bytes: Vec<u8> = Vec::new();
    loop {
        let next = tokio::time::timeout(timeouts.stall, stream.next())
            .await
            .map_err(|_| {
                anyhow::anyhow!("读取缩略图停滞超时（{}ms）", timeouts.stall.as_millis())
            })?;
        let Some(chunk) = next else {
            break;
        };
        let chunk = chunk.map_err(|e| anyhow::anyhow!("读取缩略图失败: {e}"))?;
        let next_len = (bytes.len() as u64).saturating_add(chunk.len() as u64);
        if next_len > max_bytes {
            anyhow::bail!("缩略图超出上限: {next_len} 字节");
        }
        bytes.extend_from_slice(&chunk);
    }
    let extension = sniff_image_extension(&bytes);
    // 任务标识仅允许安全字符，防止路径穿越
    if !task_id
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        anyhow::bail!("任务标识非法");
    }
    let path = format!("{target_dir}/mta_thumb_{task_id}.{extension}");
    std::fs::write(&path, &bytes).map_err(|e| anyhow::anyhow!("写入缩略图失败 {path}: {e}"))?;
    log::debug!(
        "MTA 缩略图已保存 格式={extension} 字节={} 路径={path}",
        bytes.len()
    );
    Ok(path)
}

/// 按魔数识别图片格式（对端按 `application/octet-stream` 返回，无格式提示）；
/// 识别不出时用 `bin`，由调用方按不可展示处理。
fn sniff_image_extension(bytes: &[u8]) -> &'static str {
    if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
        return "jpg";
    }
    if bytes.len() >= 8 && bytes.starts_with(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]) {
        return "png";
    }
    if bytes.len() >= 6 && bytes.starts_with(b"GIF8") {
        return "gif";
    }
    if bytes.len() >= 12 && bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP" {
        return "webp";
    }
    if bytes.len() >= 2 && bytes.starts_with(&[0x42, 0x4D]) {
        return "bmp";
    }
    "bin"
}

/// 逐条目写入目标目录下的临时区，提交后原子改名；记录未提交临时文件供失败清理。
struct FileEntryHandler<'a, F: FnMut(&ReceivedEntry)> {
    /// 目标目录
    dir: PathBuf,
    /// 本次未提交的临时文件（失败/取消时删除；已提交条目保留）
    created: Vec<PathBuf>,
    /// 已落盘条目元数据
    entries: Vec<ReceivedEntry>,
    /// 条目处理复用的写盘缓冲（大缓冲避免共享存储下的小写放大）
    buffer: Vec<u8>,
    /// 累计实际写盘字节（供接收速率诊断）
    written: &'a AtomicU64,
    /// 单条目提交成功后的回调（用于逐条目事件）
    on_committed: &'a mut F,
}

impl<F: FnMut(&ReceivedEntry)> ZipEntryHandler for FileEntryHandler<'_, F> {
    fn handle_entry(&mut self, info: &ZipEntryInfo, data: &mut dyn Read) -> Result<(), String> {
        let path = unique_target_path(&self.dir, &info.name);
        let temp_path = temp_workspace::temp_path_for(&path, temp_workspace::TEMP_SUBDIR_MTA);
        if let Some(parent) = temp_path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("创建临时目录失败 {}: {e}", parent.display()))?;
        }
        let mut file = File::create(&temp_path)
            .map_err(|e| format!("创建目标文件失败 {}: {e}", temp_path.display()))?;
        self.created.push(temp_path.clone());
        let written = copy_to_file(data, &mut file, &mut self.buffer, self.written)
            .map_err(|e| format!("写入目标文件失败 {}: {e}", temp_path.display()))?;
        use std::io::Write as _;
        file.flush()
            .map_err(|e| format!("写入目标文件失败 {}: {e}", temp_path.display()))?;
        drop(file);

        if info.modified_unix_ms > 0 {
            if let Err(e) = set_modified_time(&temp_path, info.modified_unix_ms) {
                log::warn!("MTA 还原文件修改时间失败 {}: {e}", temp_path.display());
            }
        }

        if let Err(e) = temp_workspace::commit(&temp_path, &path) {
            let _ = fs::remove_file(&temp_path);
            self.created.retain(|created| created != &temp_path);
            return Err(format!("提交目标文件失败 {}: {e}", path.display()));
        }
        self.created.retain(|created| created != &temp_path);

        let entry = ReceivedEntry {
            name: info.name.clone(),
            size: written,
            modified_unix_ms: info.modified_unix_ms,
            saved_path: path.to_string_lossy().to_string(),
        };
        (self.on_committed)(&entry);
        self.entries.push(entry);
        Ok(())
    }
}

/// 用固定大缓冲把 `data` 读到 EOF 并写入 `file`，返回写入字节数。
///
/// 相比 `io::copy` 的 8 KiB 通用缓冲，大缓冲显著减少共享存储（FUSE）下的写调用次数；
/// 正确处理短读与 EOF（`read` 返回 0 即结束），并容忍被信号中断的读。
/// 每写一段即累加 `written`，使长条目在写入过程中也能被诊断观测。
fn copy_to_file(
    data: &mut dyn Read,
    file: &mut File,
    buffer: &mut [u8],
    written: &AtomicU64,
) -> io::Result<u64> {
    use std::io::Write as _;
    let mut total: u64 = 0;
    loop {
        let n = match data.read(buffer) {
            Ok(0) => break,
            Ok(n) => n,
            Err(ref e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        file.write_all(&buffer[..n])?;
        total += n as u64;
        written.fetch_add(n as u64, Ordering::Relaxed);
    }
    Ok(total)
}

/// 在目标目录中生成不冲突的文件路径（重名加 `(n)` 后缀）。
fn unique_target_path(dir: &Path, name: &str) -> PathBuf {
    if !temp_workspace::is_name_reserved(dir, name) {
        return dir.join(name);
    }
    let (base, ext) = split_name(name);
    let mut index: u32 = 1;
    loop {
        let candidate_name = format!("{base}({index}){ext}");
        if !temp_workspace::is_name_reserved(dir, &candidate_name) {
            return dir.join(candidate_name);
        }
        index += 1;
    }
}

/// 拆分文件名的主干与扩展名；隐藏文件（`.` 开头）整体视为主干。
fn split_name(name: &str) -> (&str, &str) {
    match name.rfind('.') {
        Some(pos) if pos > 0 => (&name[..pos], &name[pos..]),
        _ => (name, ""),
    }
}

/// 按 Unix 毫秒还原文件修改时间。
fn set_modified_time(path: &Path, modified_unix_ms: i64) -> io::Result<()> {
    let millis = modified_unix_ms.max(0) as u64;
    let when = SystemTime::UNIX_EPOCH + Duration::from_millis(millis);
    let file = fs::OpenOptions::new().write(true).open(path)?;
    file.set_modified(when)
}

/// 把异步下载的数据块按到达顺序桥接给阻塞解析线程（发送端 drop 后视为 EOF）。
struct ChannelReader {
    rx: tokio::sync::mpsc::Receiver<Vec<u8>>,
    current: Vec<u8>,
    pos: usize,
}

impl ChannelReader {
    fn new(rx: tokio::sync::mpsc::Receiver<Vec<u8>>) -> Self {
        ChannelReader {
            rx,
            current: Vec::new(),
            pos: 0,
        }
    }
}

impl Read for ChannelReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            if self.pos < self.current.len() {
                let available = self.current.len() - self.pos;
                let n = std::cmp::min(available, buf.len());
                buf[..n].copy_from_slice(&self.current[self.pos..self.pos + n]);
                self.pos += n;
                return Ok(n);
            }
            match self.rx.blocking_recv() {
                Some(chunk) => {
                    self.current = chunk;
                    self.pos = 0;
                }
                None => return Ok(0),
            }
        }
    }
}

/// 网络数据块合并器：按到达顺序把小块累积到阈值后整体交付。
///
/// 网络侧逐 chunk 入队会造成大量小块拷贝与线程交接；合并后按移动语义交付，
/// 减少交接次数且内存有界（单块不超过阈值加上最后一块的大小）。
struct ChunkMerger {
    /// 合并阈值（字节）
    threshold: usize,
    /// 尚未达到阈值的累积数据
    pending: Vec<u8>,
}

impl ChunkMerger {
    fn new(threshold: usize) -> Self {
        ChunkMerger {
            threshold,
            pending: Vec::with_capacity(threshold),
        }
    }

    /// 追加一块数据；累积达到阈值时返回合并块（按移动交付），否则返回 `None`。
    fn push(&mut self, chunk: &[u8]) -> Option<Vec<u8>> {
        self.pending.extend_from_slice(chunk);
        if self.pending.len() >= self.threshold {
            Some(std::mem::replace(
                &mut self.pending,
                Vec::with_capacity(self.threshold),
            ))
        } else {
            None
        }
    }

    /// 冲刷残余数据（流结束或失败时调用）；无残余返回 `None`。
    ///
    /// 调用方须在冲刷后再关闭通道，保证字节顺序与 EOF 语义不变。
    fn flush(&mut self) -> Option<Vec<u8>> {
        if self.pending.is_empty() {
            return None;
        }
        Some(std::mem::take(&mut self.pending))
    }
}

/// 接收过程诊断：三速率（网络读入 / 解压产出 / 写盘）与 HTTP 数据块大小统计。
///
/// 仅在 [`DIAG_LOG_INTERVAL`] 节流下输出 debug 级日志；接收结束时输出一次汇总。
/// 计数仅用于日志，不参与传输决策，也不在非 debug 级产生额外输出。
struct ReceiveDiagnostics {
    /// 会话标识（输出到每条日志，供按会话过滤）
    task_id: String,
    /// 接收起始时刻
    started: Instant,
    /// 上次输出诊断的时刻
    last_log: Instant,
    /// 上次输出时的累计网络读入字节
    last_network: u64,
    /// 上次输出时的累计解压产出字节
    last_uncompressed: u64,
    /// 上次输出时的累计写盘字节
    last_written: u64,
    /// HTTP 数据块最小字节数（无块时为 `usize::MAX`）
    chunk_min: usize,
    /// HTTP 数据块最大字节数
    chunk_max: usize,
    /// HTTP 数据块数
    chunk_count: u64,
    /// HTTP 数据块字节总和（求均值）
    chunk_sum: u64,
}

impl ReceiveDiagnostics {
    fn new(task_id: &str) -> Self {
        let now = Instant::now();
        ReceiveDiagnostics {
            task_id: task_id.to_string(),
            started: now,
            last_log: now,
            last_network: 0,
            last_uncompressed: 0,
            last_written: 0,
            chunk_min: usize::MAX,
            chunk_max: 0,
            chunk_count: 0,
            chunk_sum: 0,
        }
    }

    /// 记录一个 HTTP 数据块的字节数。
    fn record_chunk(&mut self, len: usize) {
        if len == 0 {
            return;
        }
        self.chunk_min = self.chunk_min.min(len);
        self.chunk_max = self.chunk_max.max(len);
        self.chunk_count += 1;
        self.chunk_sum += len as u64;
    }

    /// 距上次输出达到节流间隔时，输出一次瞬时与累计速率（debug 级）。
    fn maybe_log(&mut self, network: u64, uncompressed: u64, written: u64) {
        let now = Instant::now();
        let elapsed = now.duration_since(self.last_log);
        if elapsed < DIAG_LOG_INTERVAL {
            return;
        }
        let secs = elapsed.as_secs_f64();
        let total_secs = now.duration_since(self.started).as_secs_f64();
        let instant = |current: u64, last: u64| -> f64 {
            if secs > 0.0 {
                (current.saturating_sub(last)) as f64 / secs / BYTES_PER_MIB
            } else {
                0.0
            }
        };
        log::debug!(
            "MTA 接收速率 taskId={} 网络读入={:.1}MiB/s 解压产出={:.1}MiB/s 写盘={:.1}MiB/s 平均={:.1}MiB/s",
            self.task_id,
            instant(network, self.last_network),
            instant(uncompressed, self.last_uncompressed),
            instant(written, self.last_written),
            if total_secs > 0.0 {
                network as f64 / total_secs / BYTES_PER_MIB
            } else {
                0.0
            }
        );
        self.last_log = now;
        self.last_network = network;
        self.last_uncompressed = uncompressed;
        self.last_written = written;
    }

    /// 接收结束时输出该次汇总（总字节、平均速率、块大小分布；debug 级）。
    fn summary(
        &self,
        network: u64,
        uncompressed: u64,
        written: u64,
        entries: usize,
        outcome: &str,
    ) {
        let secs = self.started.elapsed().as_secs_f64();
        let avg_rate = if secs > 0.0 {
            network as f64 / secs / BYTES_PER_MIB
        } else {
            0.0
        };
        let (min_chunk, avg_chunk) = if self.chunk_count > 0 {
            (
                self.chunk_min as u64,
                self.chunk_sum as f64 / self.chunk_count as f64,
            )
        } else {
            (0, 0.0)
        };
        log::debug!(
            "MTA 接收汇总({outcome}) taskId={} 耗时={:.2}s 网络读入={network}B 解压产出={uncompressed}B \
             写盘={written}B 条目数={entries} 平均速率={:.1}MiB/s HTTP块 min={min_chunk}B \
             max={}B avg={:.0}B count={}",
            self.task_id,
            secs,
            avg_rate,
            self.chunk_max,
            avg_chunk,
            self.chunk_count
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::mta::unzip_stream::ZipParseOptions;
    use std::sync::atomic::AtomicU64;

    /// 构造独立临时目录。
    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mta_receive_{tag}_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// 构造最小合法 ZIP（单条；条目恒为 Deflate 压缩，与发送端写出的格式一致）。
    fn stored_zip(name: &str, data: &[u8]) -> Vec<u8> {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let tag = format!("stored_src_{}", COUNTER.fetch_add(1, Ordering::Relaxed));
        let dir = temp_dir(&tag);
        let source = dir.join("src.bin");
        fs::write(&source, data).unwrap();
        let files = vec![crate::bridge::mta::zip_stream::MtaFileEntry {
            fd_send: -1,
            path: source.to_string_lossy().to_string(),
            entry_name: format!("1/{name}"),
            last_modified_ms: Some(1_600_000_000_000),
            size_bytes: data.len() as u64,
        }];
        let mut zip_bytes: Vec<u8> = Vec::new();
        crate::bridge::mta::zip_stream::write_zip_stream(&mut zip_bytes, &files, |_| {}).unwrap();
        let _ = fs::remove_dir_all(&dir);
        zip_bytes
    }

    /// 构造最小合法 ZIP（多条，按给定顺序；条目恒为 Deflate 压缩）。
    fn stored_zip_multi(entries: &[(&str, &[u8])]) -> Vec<u8> {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let tag = format!("stored_multi_{}", COUNTER.fetch_add(1, Ordering::Relaxed));
        let dir = temp_dir(&tag);
        let mut files = Vec::new();
        for (index, (name, data)) in entries.iter().enumerate() {
            let source = dir.join(format!("src_{index}.bin"));
            fs::write(&source, data).unwrap();
            files.push(crate::bridge::mta::zip_stream::MtaFileEntry {
                fd_send: -1,
                path: source.to_string_lossy().to_string(),
                entry_name: format!("1/{name}"),
                last_modified_ms: Some(1_600_000_000_000),
                size_bytes: data.len() as u64,
            });
        }
        let mut zip_bytes: Vec<u8> = Vec::new();
        crate::bridge::mta::zip_stream::write_zip_stream(&mut zip_bytes, &files, |_| {}).unwrap();
        let _ = fs::remove_dir_all(&dir);
        zip_bytes
    }

    fn options(max_entries: u64, max_total: u64) -> ZipParseOptions {
        // 单条目上限在通用用例中不限制（0），专门的条目上限用例自行构造选项
        ZipParseOptions::new(max_entries, max_total, 0, Arc::new(|| false))
    }

    #[test]
    fn extract_writes_metadata_and_restores_time() {
        let dir = temp_dir("extract");
        let out = dir.join("out");
        let zip_bytes = stored_zip("a.txt", b"hello mta");
        let progress = AtomicU64::new(0);
        let written = AtomicU64::new(0);

        let entries = extract_zip_to_dir(
            io::Cursor::new(&zip_bytes),
            &out,
            &options(10, 1024 * 1024),
            &progress,
            &written,
        )
        .unwrap();

        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "a.txt");
        assert_eq!(entries[0].size, 9);
        assert_eq!(entries[0].modified_unix_ms, 1_600_000_000_000);
        assert_eq!(fs::read(out.join("a.txt")).unwrap(), b"hello mta");
        assert_eq!(progress.load(Ordering::Relaxed), 9);
        assert!(
            !out.join(temp_workspace::TEMP_DIR_NAME).exists(),
            "成功结束后临时区应删除"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn extract_renames_duplicate_with_index() {
        let dir = temp_dir("dup");
        let out = dir.join("out");
        fs::create_dir_all(&out).unwrap();
        fs::write(out.join("a.txt"), b"existing").unwrap();
        let zip_bytes = stored_zip("a.txt", b"incoming");
        let progress = AtomicU64::new(0);
        let written = AtomicU64::new(0);

        let entries = extract_zip_to_dir(
            io::Cursor::new(&zip_bytes),
            &out,
            &options(10, 1024 * 1024),
            &progress,
            &written,
        )
        .unwrap();

        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "a.txt");
        assert!(entries[0].saved_path.ends_with("a(1).txt"));
        assert_eq!(fs::read(out.join("a(1).txt")).unwrap(), b"incoming");
        assert_eq!(fs::read(out.join("a.txt")).unwrap(), b"existing");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn extract_rolls_back_on_corrupt_zip() {
        let dir = temp_dir("rollback");
        let out = dir.join("out");
        // 首条完整写出后立即截断：解析出错并清理未提交临时文件
        let mut zip_bytes = stored_zip("a.txt", b"hello mta");
        // 本地头 30 字节 + 名称 "1/a.txt" 7 字节，保留部分条目数据后截断
        zip_bytes.truncate(30 + "1/a.txt".len() + 3);
        let progress = AtomicU64::new(0);
        let written = AtomicU64::new(0);

        let result = extract_zip_to_dir(
            io::Cursor::new(&zip_bytes),
            &out,
            &options(10, 1024 * 1024),
            &progress,
            &written,
        );
        assert!(result.is_err());
        assert!(!out.join("a.txt").exists(), "未提交文件应被清理");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn extract_rolls_back_on_cancel() {
        let dir = temp_dir("cancel");
        let out = dir.join("out");
        let zip_bytes = stored_zip("a.txt", b"hello mta");
        let progress = AtomicU64::new(0);
        let written = AtomicU64::new(0);
        let cancelled = Arc::new(|| true);
        let opts = ZipParseOptions::new(10, 1024 * 1024, 0, cancelled);

        let result = extract_zip_to_dir(
            io::Cursor::new(&zip_bytes),
            &out,
            &opts,
            &progress,
            &written,
        );
        assert!(result.is_err());
        assert!(!out.join("a.txt").exists(), "未提交文件应被清理");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn extract_failure_reports_committed_entries() {
        let dir = temp_dir("partial_committed");
        let out = dir.join("out");
        let big = vec![7u8; 64 * 1024];
        let zip_bytes = stored_zip_multi(&[("a.txt", b"hello"), ("big.bin", &big)]);
        let marker = b"1/big.bin";
        let marker_pos = zip_bytes
            .windows(marker.len())
            .position(|window| window == marker)
            .expect("ZIP 中应存在第二条目名称")
            + marker.len();
        // 截断在第二个条目数据中途：首条已提交，第二条解析失败
        let truncated = &zip_bytes[..(marker_pos + 10).min(zip_bytes.len())];
        let progress = AtomicU64::new(0);
        let written = AtomicU64::new(0);
        let mut committed: Vec<ReceivedEntry> = Vec::new();

        let result = extract_zip_to_dir_with(
            io::Cursor::new(truncated),
            &out,
            &options(10, 64 * 1024 * 1024),
            &progress,
            &written,
            &mut |entry: &ReceivedEntry| committed.push(entry.clone()),
        );

        assert!(result.is_err(), "截断 ZIP 应解析失败");
        assert_eq!(committed.len(), 1, "失败前应已提交首条");
        assert_eq!(committed[0].name, "a.txt");
        assert!(out.join("a.txt").exists(), "已提交条目应保留");
        let error = result.unwrap_err();
        let partial = error
            .downcast_ref::<PartialExtractError>()
            .expect("解析错误应携带已提交条目");
        assert_eq!(partial.entries.len(), 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn large_buffer_writes_across_multiple_entries() {
        let dir = temp_dir("large_multi");
        let out = dir.join("out");
        // 首条目数据跨越大缓冲边界（1 MiB + 偏移），后接多个小条目
        let big: Vec<u8> = (0..(WRITE_BUFFER_SIZE + 4096))
            .map(|i| (i % 251) as u8)
            .collect();
        let small = b"small entry".to_vec();
        let zip_bytes = stored_zip_multi(&[
            ("first.bin", big.as_slice()),
            ("second.txt", small.as_slice()),
            ("third.bin", b"tail".as_slice()),
        ]);
        let progress = AtomicU64::new(0);
        let written = AtomicU64::new(0);

        let entries = extract_zip_to_dir(
            io::Cursor::new(&zip_bytes),
            &out,
            &options(10, 64 * 1024 * 1024),
            &progress,
            &written,
        )
        .unwrap();

        // 多条目顺序与内容均正确，跨缓冲边界不损坏
        assert_eq!(entries.len(), 3);
        assert_eq!(entries[0].name, "first.bin");
        assert_eq!(entries[1].name, "second.txt");
        assert_eq!(entries[2].name, "third.bin");
        assert_eq!(fs::read(out.join("first.bin")).unwrap(), big);
        assert_eq!(fs::read(out.join("second.txt")).unwrap(), small);
        assert_eq!(fs::read(out.join("third.bin")).unwrap(), b"tail");
        assert_eq!(entries[0].size, big.len() as u64);
        // 写盘计数与实际落盘字节一致
        assert_eq!(
            written.load(Ordering::Relaxed),
            (big.len() + small.len() + 4) as u64
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn large_buffer_rolls_back_on_truncated_entry() {
        let dir = temp_dir("large_truncate");
        let out = dir.join("out");
        // 不可压缩载荷：压缩后字节数仍接近原始大小，截断点必然落在条目数据中途
        let big: Vec<u8> = {
            let mut state: u32 = 0x1234_5678;
            (0..WRITE_BUFFER_SIZE + 1024)
                .map(|_| {
                    state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                    (state >> 24) as u8
                })
                .collect()
        };
        let mut zip_bytes = stored_zip_multi(&[
            ("big.jpg", big.as_slice()),
            ("next.bin", b"next".as_slice()),
        ]);
        // 截断到首条目数据中途：解析失败应清理未提交的大文件
        zip_bytes.truncate(30 + "1/big.jpg".len() + WRITE_BUFFER_SIZE / 2);
        let progress = AtomicU64::new(0);
        let written = AtomicU64::new(0);

        let result = extract_zip_to_dir(
            io::Cursor::new(&zip_bytes),
            &out,
            &options(10, 64 * 1024 * 1024),
            &progress,
            &written,
        );
        assert!(result.is_err());
        assert!(!out.join("big.jpg").exists(), "未提交文件应被清理");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn chunk_merger_preserves_order_and_flushes_remainder() {
        let mut merger = ChunkMerger::new(16);
        let mut delivered: Vec<u8> = Vec::new();

        // 达到阈值前不交付
        assert!(merger.push(b"abc").is_none());
        assert!(merger.push(b"defgh").is_none());
        // 累积恰达阈值时交付，内容与到达顺序一致
        let merged = merger.push(b"ijklmnop").expect("达到阈值应交付");
        delivered.extend_from_slice(&merged);
        assert_eq!(delivered, b"abcdefghijklmnop");

        // 末尾不足阈值的数据经 flush 冲刷，不丢失
        assert!(merger.push(b"qr").is_none());
        let tail = merger.flush().expect("应冲刷残余");
        assert_eq!(tail, b"qr");
        // 无残余时 flush 返回 None
        assert!(merger.flush().is_none());
    }

    #[test]
    fn chunk_merger_orders_data_across_boundaries() {
        let mut merger = ChunkMerger::new(8);
        let input: Vec<u8> = (0..=255u8).collect();
        let mut output: Vec<u8> = Vec::new();
        for chunk in input.chunks(3) {
            if let Some(merged) = merger.push(chunk) {
                output.extend_from_slice(&merged);
            }
        }
        if let Some(tail) = merger.flush() {
            output.extend_from_slice(&tail);
        }
        assert_eq!(output, input, "合并后字节顺序必须与到达顺序一致");
    }

    #[test]
    fn unique_target_path_uses_index() {
        let dir = temp_dir("unique");
        fs::write(dir.join("photo.jpg"), b"x").unwrap();
        assert!(unique_target_path(&dir, "photo.jpg").ends_with("photo(1).jpg"));
        // 隐藏文件整体视为主干
        assert!(unique_target_path(&dir, ".hidden").ends_with(".hidden"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn unique_target_path_respects_other_protocol_temp() {
        let dir = temp_dir("unique_reserved");
        let temp = dir
            .join(temp_workspace::TEMP_DIR_NAME)
            .join(temp_workspace::TEMP_SUBDIR_WEB);
        fs::create_dir_all(&temp).unwrap();
        // 网页上传已在临时区预留同名文件，MTA 应选择带序号的名字
        fs::write(temp.join("photo.jpg"), b"half").unwrap();
        assert!(unique_target_path(&dir, "photo.jpg").ends_with("photo(1).jpg"));
        let _ = fs::remove_dir_all(&dir);
    }

    type TestTlsStream = tokio_rustls::server::TlsStream<tokio::net::TcpStream>;

    async fn spawn_thumbnail_tls_server<F, Fut>(handler: F) -> (u16, tokio::task::JoinHandle<()>)
    where
        F: FnOnce(TestTlsStream) -> Fut + Send + 'static,
        Fut: std::future::Future<Output = ()> + Send + 'static,
    {
        let config = crate::bridge::mta::server::build_tls_config().expect("构造测试 TLS 配置失败");
        let acceptor = tokio_rustls::TlsAcceptor::from(config);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("绑定测试端口失败");
        let port = listener.local_addr().expect("读取测试端口失败").port();
        let task = tokio::spawn(async move {
            if let Ok((stream, _)) = listener.accept().await {
                if let Ok(tls) = acceptor.accept(stream).await {
                    handler(tls).await;
                }
            }
        });
        (port, task)
    }

    async fn read_http_request(tls: &mut TestTlsStream) {
        use tokio::io::AsyncReadExt;
        let mut buf = [0u8; 1024];
        let mut received = Vec::new();
        loop {
            match tls.read(&mut buf).await {
                Ok(0) | Err(_) => return,
                Ok(n) => {
                    received.extend_from_slice(&buf[..n]);
                    if received.windows(4).any(|window| window == b"\r\n\r\n") {
                        return;
                    }
                }
            }
        }
    }

    async fn spawn_thumbnail_tls_response(payload: Vec<u8>) -> (u16, tokio::task::JoinHandle<()>) {
        spawn_thumbnail_tls_server(move |mut tls| async move {
            use tokio::io::AsyncWriteExt;
            read_http_request(&mut tls).await;
            let head = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
                payload.len()
            );
            let _ = tls.write_all(head.as_bytes()).await;
            let _ = tls.write_all(&payload).await;
            let _ = tls.flush().await;
        })
        .await
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn fetch_thumbnail_header_timeout_is_bounded() {
        let (port, task) = spawn_thumbnail_tls_server(|tls| async move {
            let _keep = tls;
            tokio::time::sleep(Duration::from_secs(3)).await;
        })
        .await;
        let dir = temp_dir("thumb_header_timeout");
        let timeouts = ReceiveTimeouts {
            connect: Duration::from_millis(500),
            header: Duration::from_millis(120),
            stall: Duration::from_millis(200),
        };
        let result = fetch_thumbnail_with_timeouts(
            "127.0.0.1",
            port,
            "task-thumb-timeout",
            dir.to_str().unwrap(),
            1024 * 1024,
            timeouts,
        )
        .await;
        let message = format!("{:#}", result.unwrap_err());
        assert!(message.contains("响应头超时"), "{message}");
        task.abort();
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn fetch_thumbnail_stream_limit_aborts_large_chunked_body() {
        let (port, task) = spawn_thumbnail_tls_server(|mut tls| async move {
            use tokio::io::AsyncWriteExt;
            read_http_request(&mut tls).await;
            let head =
                "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nTransfer-Encoding: chunked\r\n\r\n";
            if tls.write_all(head.as_bytes()).await.is_err() {
                return;
            }
            let chunk = vec![b'a'; 512];
            for _ in 0..8 {
                let frame = format!("{:x}\r\n", chunk.len());
                if tls.write_all(frame.as_bytes()).await.is_err()
                    || tls.write_all(&chunk).await.is_err()
                    || tls.write_all(b"\r\n").await.is_err()
                {
                    return;
                }
            }
            let _ = tls.write_all(b"0\r\n\r\n").await;
            let _ = tls.flush().await;
        })
        .await;
        let dir = temp_dir("thumb_limit");
        let timeouts = ReceiveTimeouts {
            connect: Duration::from_millis(500),
            header: Duration::from_millis(500),
            stall: Duration::from_millis(500),
        };
        let result = fetch_thumbnail_with_timeouts(
            "127.0.0.1",
            port,
            "task-thumb-limit",
            dir.to_str().unwrap(),
            1024,
            timeouts,
        )
        .await;
        let message = format!("{:#}", result.unwrap_err());
        assert!(message.contains("超出上限"), "{message}");
        assert!(
            fs::read_dir(&dir).unwrap().next().is_none(),
            "超限失败不应落盘缩略图"
        );
        task.abort();
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn fetch_thumbnail_stall_timeout_is_bounded() {
        let (port, task) = spawn_thumbnail_tls_server(|mut tls| async move {
            use tokio::io::AsyncWriteExt;
            read_http_request(&mut tls).await;
            let head = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nx";
            let _ = tls.write_all(head.as_bytes()).await;
            let _ = tls.flush().await;
            tokio::time::sleep(Duration::from_secs(3)).await;
        })
        .await;
        let dir = temp_dir("thumb_stall");
        let timeouts = ReceiveTimeouts {
            connect: Duration::from_millis(500),
            header: Duration::from_millis(500),
            stall: Duration::from_millis(120),
        };
        let result = fetch_thumbnail_with_timeouts(
            "127.0.0.1",
            port,
            "task-thumb-stall",
            dir.to_str().unwrap(),
            1024,
            timeouts,
        )
        .await;
        let message = format!("{:#}", result.unwrap_err());
        assert!(message.contains("停滞超时"), "{message}");
        task.abort();
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn fetch_thumbnail_saves_jpeg_and_png_by_magic() {
        let dir = temp_dir("thumb_ok");
        let cases: Vec<(Vec<u8>, &str)> = vec![
            (vec![0xFF, 0xD8, 0xFF, 0xD9], "jpg"),
            (b"\x89PNG\r\n\x1a\n\x00\x00\x00\x00".to_vec(), "png"),
        ];
        for (index, (payload, expected_ext)) in cases.into_iter().enumerate() {
            let (port, task) = spawn_thumbnail_tls_response(payload.clone()).await;
            let task_id = format!("task-thumb-{index}");
            let timeouts = ReceiveTimeouts {
                connect: Duration::from_millis(500),
                header: Duration::from_millis(500),
                stall: Duration::from_millis(500),
            };
            let path = fetch_thumbnail_with_timeouts(
                "127.0.0.1",
                port,
                &task_id,
                dir.to_str().unwrap(),
                1024 * 1024,
                timeouts,
            )
            .await
            .expect("正常缩略图应落盘成功");
            assert!(path.ends_with(&format!("mta_thumb_{task_id}.{expected_ext}")));
            assert_eq!(fs::read(&path).unwrap(), payload);
            task.abort();
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
