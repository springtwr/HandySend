//! 服务器生命周期 + 传输决策（设备对设备 v2；网页走独立 `web` 服务）。
//!
//! 核心函数接收 `Arc<Mutex<BridgeState>>` 参数，事件通过
//! `state.event_tx`（mpsc::Sender<BridgeEvent>）输出。
//! runtime 由调用方提供（NAPI 层 NapiEnv 或测试的 tokio runtime），本模块不创建。
//!
//! 事件循环：spawn 后 JoinHandle 存入 `state.server_event_task`，
//! `stop_server` 时 abort，确保快速 stop→start 无 task 泄漏。

use crate::bridge::config;
use crate::bridge::lock;
use std::os::fd::FromRawFd;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use tokio::io::AsyncWriteExt;
use tokio::sync::{mpsc, oneshot};

use localsend::http::server::common::save::FileUploadTarget;
use localsend::http::server::internal::{InternalConfig, InternalEvent};
use localsend::http::server::v2::ServerEventV2;
use localsend::http::server::{self, ServerConfigV2, TlsConfig};
use localsend::http::state::ClientInfo;
use localsend::model::discovery::PROTOCOL_VERSION_V2;

use crate::bridge::adapter::server::adapt_server_event;
use crate::bridge::engine::apply_actions;
use crate::bridge::event::{send_event, BridgeError, BridgeEvent};
use crate::bridge::identity;
use crate::bridge::state::{BridgeState, PendingFileUpload, PendingFileUploadMeta, PendingRequest};
use crate::bridge::throttle::ProgressThrottle;

/// 从 BridgeState 克隆 event_tx（注入 spawned task）。
pub(crate) fn clone_event_tx(state: &Mutex<BridgeState>) -> Option<mpsc::Sender<BridgeEvent>> {
    lock(state).event_tx.clone()
}

// ── 服务器生命周期 ────────────────────────────────────────────────────

/// 启动服务器。
///
/// - 重复调用返回 `BridgeError::AlreadyRunning`
/// - 返回实际绑定端口
/// - 注入 event_tx，spawn 事件循环并存储 JoinHandle
pub async fn start_server(
    state: Arc<Mutex<BridgeState>>,
    port: u16,
    use_https: bool,
    verify_checksums: bool,
    pin: Option<String>,
    external_show_token: Option<String>,
) -> Result<u16, BridgeError> {
    {
        let mut s = lock(&state);
        // handle 空窗期（入口到注册完成）用 starting 标志互斥，
        // 防止并发 start_server 双启动（检查与写回之间存在 TOCTOU 窗口）
        if s.server_handle.is_some() || s.server_starting {
            // 守卫命中说明存在并发注册（调用方时序问题），warn 级便于暴露
            log::warn!("启动服务器：已在运行（守卫命中）");
            return Err(BridgeError::AlreadyRunning);
        }
        s.server_starting = true;
    }

    let event_tx = clone_event_tx(&state);
    let (event_tx_server, mut event_rx) = mpsc::channel::<ServerEventV2>(64);
    let (stop_tx, stop_rx) = oneshot::channel::<()>();

    // 为 InternalConfig 展示令牌（重试间保持稳定）
    let show_token = external_show_token.unwrap_or_else(|| uuid::Uuid::new_v4().to_string());

    let (alias, device_type, device_model, fingerprint, cert_pem, key_pem) = {
        let s = lock(&state);
        (
            s.local_alias.clone(),
            s.device_type.clone(),
            s.device_model.clone(),
            s.fingerprint.clone(),
            s.cert_pem.clone(),
            s.key_pem.clone(),
        )
    };

    // 尝试启动服务器，若端口仍被占用则重试一次。
    let mut current_stop_tx = stop_tx;
    let mut current_stop_rx = stop_rx;
    let mut handle: Option<server::ServerHandle> = None;
    let mut internal_event_rx_option: Option<mpsc::Receiver<InternalEvent>> = None;

    for attempt in 0..2 {
        let cfg = ServerConfigV2 {
            pin: pin.clone(),
            verify_checksums,
            event_tx: event_tx_server.clone(),
        };

        let (internal_event_tx, internal_event_rx) = mpsc::channel::<InternalEvent>(16);
        let internal_config = InternalConfig {
            show_token: show_token.clone(),
            event_tx: internal_event_tx,
        };

        let tls = if use_https {
            Some(TlsConfig {
                cert: cert_pem.clone(),
                private_key: key_pem.clone(),
            })
        } else {
            None
        };
        let info = ClientInfo {
            alias: alias.clone(),
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: Some(device_model.clone()),
            device_type: Some(device_type.clone()),
            token: fingerprint.clone(),
        };

        match server::start_with_port(
            port,
            tls,
            info,
            Some(internal_config),
            Some(cfg),
            None,
            current_stop_rx,
        )
        .await
        {
            Ok(h) => {
                handle = Some(h);
                // 仅保存成功 attempt 的 rx：失败 attempt 的 tx 已随
                // start_with_port 报错被 drop，对应 rx 只会立即结束
                internal_event_rx_option = Some(internal_event_rx);
                break;
            }
            Err(e) => {
                let err_msg = format!("{e:#}");
                if attempt == 0
                    && (err_msg.contains("in use")
                        || err_msg.contains("Address already")
                        || err_msg.contains("EADDRINUSE"))
                {
                    log::warn!(
                        "端口 {} 仍被占用（err: {}），等待 500ms 后重试……",
                        port,
                        err_msg
                    );
                    tokio::time::sleep(Duration::from_millis(500)).await;
                    let (retry_tx, retry_rx) = oneshot::channel::<()>();
                    current_stop_tx = retry_tx;
                    current_stop_rx = retry_rx;
                } else {
                    // 非 in-use 失败直接返回错误，无重试无降级，按操作失败记录
                    log::error!(
                        "启动服务器：第 {} 次尝试在端口 {} 上失败：{}",
                        attempt,
                        port,
                        err_msg
                    );
                    lock(&state).server_starting = false;
                    return Err(BridgeError::Upstream(anyhow::anyhow!("{e:#}")));
                }
            }
        }
    }

    let handle = match handle {
        Some(h) => h,
        None => {
            lock(&state).server_starting = false;
            return Err(BridgeError::Upstream(anyhow::anyhow!(
                "Server failed to start after retry"
            )));
        }
    };

    let local_port = handle
        .local_addresses()
        .first()
        .map(|a| a.port())
        .unwrap_or(port);

    // 服务器事件循环：收 ServerEventV2 → 适配 → apply 状态变更 → 发送桥接事件
    let state_for_spawn = state.clone();
    let event_loop = {
        let event_tx = event_tx.clone();
        tokio::spawn(async move {
            while let Some(event) = event_rx.recv().await {
                let (bridge_event, actions) = adapt_server_event(event);
                {
                    let mut s = lock(&state_for_spawn);
                    apply_actions(&mut s, actions);
                }

                // 会话终态（结束/中止/对方取消）后关闭该会话未消费的预注册 fd，
                // 避免已注册但从未开始上传的文件描述符泄漏
                if let Some(ev) = &bridge_event {
                    let terminal_sid: Option<String> = match ev {
                        BridgeEvent::SessionEnd { session_id, .. }
                        | BridgeEvent::PrepareUploadAborted { session_id }
                        | BridgeEvent::CancelReceived { session_id, .. } => {
                            Some(session_id.clone())
                        }
                        _ => None,
                    };
                    if let Some(sid) = terminal_sid {
                        close_unconsumed_recv_fds(&state_for_spawn, &sid);
                    }
                }

                // FileUpload：取回待处理目标与元数据，改用 Stream 由自有任务写盘/校验/提交
                if let Some(BridgeEvent::FileUpload {
                    session_id,
                    file_id,
                    size,
                    ..
                }) = &bridge_event
                {
                    handle_file_upload(
                        &state_for_spawn,
                        session_id,
                        file_id,
                        *size,
                        &event_tx,
                        verify_checksums,
                    )
                    .await;
                }

                if let Some(ev) = bridge_event {
                    send_event(&event_tx, ev).await;
                }
            }
            log::debug!("服务事件循环任务已结束");
        })
    };

    // InternalEvent 监听（show 端点）
    if let Some(mut internal_event_rx) = internal_event_rx_option {
        tokio::spawn(async move {
            while let Some(event) = internal_event_rx.recv().await {
                match event {
                    InternalEvent::Show { args } => {
                        log::debug!("收到展示请求，参数：{:?}", args);
                    }
                }
            }
        });
    }

    {
        let mut s = lock(&state);
        s.server_handle = Some(handle);
        s.server_starting = false;
        s.server_stop_tx = Some(current_stop_tx);
        s.server_event_task = Some(event_loop);
        s.local_port = local_port;
        s.use_https = use_https;
        s.verify_checksums = verify_checksums;
        s.receive_pin = pin.clone();
        // 注册成功打点：排查端口占用/意外注册类问题的关键线索
        log::info!("服务已注册");
        log::debug!("服务已注册端口 {}", local_port);
    }

    // 推送 ServerStarted 事件（关键事件）
    send_event(&event_tx, BridgeEvent::ServerStarted { port: local_port }).await;

    Ok(local_port)
}

/// 在上传到达时打开 ArkTS 预创建的临时文件。
///
/// 临时文件由 ArkTS 在 accept 前创建并关闭；这里用 `O_NOFOLLOW` 复用同一个路径
/// 取得写句柄，随后由流式写任务写入、校验并提交到最终路径。
fn open_recv_temp_path(path: &std::path::Path) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
}

/// 处理 FileUpload：取回待处理目标与元数据，应答 `FileUploadTarget::Stream`，
/// 由自有任务接收分块写入临时文件，校验与提交成功后才上报 100% 并向 HTTP 层回 Ok。
///
/// 目标选择（无沙箱路径回退）：
/// - ArkTS 注册了具体 fd（`fd >= 0`）→ 接管句柄写入临时文件；
/// - ArkTS 注册 `fd = -1`（路径目标模式）→ 本函数在上传到达时用 `O_NOFOLLOW`
///   打开预创建的临时路径；
/// - 未注册（异常时序/目标准备失败被拒绝的会话残留）→ 丢弃待处理目标使上传失败。
async fn handle_file_upload(
    state: &Mutex<BridgeState>,
    session_id: &str,
    file_id: &str,
    size: u64,
    event_tx: &Option<mpsc::Sender<BridgeEvent>>,
    verify_checksums: bool,
) {
    let pending = {
        let mut s = lock(state);
        s.pending_file_uploads
            .remove(&(session_id.to_string(), file_id.to_string()))
    };
    let Some(PendingFileUpload {
        tx: target_tx,
        meta,
    }) = pending
    else {
        log::warn!(
            "文件上传：会话无待处理目标 session={} file={}",
            session_id,
            file_id
        );
        return;
    };

    let Some(recv_fd) = ({
        let mut s = lock(state);
        s.recv_target_fds
            .remove(&(session_id.to_string(), file_id.to_string()))
    }) else {
        log::warn!(
            "文件上传：会话无已注册目标 session={} file={}，上传失败",
            session_id,
            file_id
        );
        // 丢弃 target_tx 使上游 target_rx 失败并回 500
        return;
    };

    let final_path = std::path::PathBuf::from(&recv_fd.path);
    let temp_path = crate::bridge::temp_workspace::temp_path_for(
        &final_path,
        crate::bridge::temp_workspace::TEMP_SUBDIR_LOCAL_SEND,
    );
    let file = if recv_fd.fd >= 0 {
        log::debug!(
            "接收：fd 直接保存 session={} file={} path={} temp={}",
            session_id,
            file_id,
            recv_fd.path,
            temp_path.display()
        );
        // SAFETY: 注册时句柄所有权已移交 Rust，取出后由 File 接管并在写任务结束时关闭
        unsafe { std::fs::File::from_raw_fd(recv_fd.fd) }
    } else {
        match open_recv_temp_path(&temp_path) {
            Ok(file) => {
                log::debug!(
                    "接收：路径目标在上传时打开 session={} file={} path={} temp={}",
                    session_id,
                    file_id,
                    recv_fd.path,
                    temp_path.display()
                );
                file
            }
            Err(e) => {
                log::error!(
                    "接收：打开预创建临时文件失败 session={} file={} temp={}: {e}",
                    session_id,
                    file_id,
                    temp_path.display()
                );
                // 丢弃 target_tx 使上游 target_rx 失败并回 500
                return;
            }
        }
    };

    let (binary_tx, binary_rx) = mpsc::channel::<bytes::Bytes>(16);
    let (result_tx, result_rx) = oneshot::channel::<Result<(), String>>();
    let target = FileUploadTarget::Stream {
        binary_tx,
        result_rx,
    };
    if target_tx.send(target).is_err() {
        // 上游已放弃：句柄随 file drop 关闭，不落盘、不发 100%
        log::warn!(
            "文件上传：上游已放弃目标，丢弃接收 session={} file={}",
            session_id,
            file_id
        );
        return;
    }

    let event_tx = event_tx.clone();
    let sid = session_id.to_string();
    let fid = file_id.to_string();
    tokio::spawn(async move {
        let outcome = write_and_verify_received_file(
            file,
            binary_rx,
            size,
            &meta,
            verify_checksums,
            &event_tx,
            &sid,
            &fid,
        )
        .await;
        match outcome {
            WriteOutcome::ReadyToCommit => {
                // 上游已放弃（body 流错误/请求被丢弃/取消）时不再提交，也不发 100%
                if result_tx.is_closed() {
                    log::warn!("接收：上游已放弃，跳过提交 session={} file={}", sid, fid);
                    return;
                }
                match crate::bridge::temp_workspace::commit(&temp_path, &final_path) {
                    Ok(()) => {
                        if let Some(dir) = final_path.parent() {
                            crate::bridge::temp_workspace::remove_temp_dir_if_empty(
                                dir,
                                crate::bridge::temp_workspace::TEMP_SUBDIR_LOCAL_SEND,
                            );
                        }
                        send_event(
                            &event_tx,
                            BridgeEvent::UploadProgress {
                                session_id: sid.clone(),
                                file_id: fid.clone(),
                                direction: "recv".to_string(),
                                progress: 1.0,
                                speed: 0.0,
                            },
                        )
                        .await;
                        let _ = result_tx.send(Ok(()));
                        log::debug!(
                            "接收：临时文件已提交 session={} file={} final={}",
                            sid,
                            fid,
                            final_path.display()
                        );
                    }
                    Err(e) => {
                        log::error!(
                            "接收：提交临时文件失败 session={} file={} temp={} final={}: {e}",
                            sid,
                            fid,
                            temp_path.display(),
                            final_path.display()
                        );
                        let _ = result_tx.send(Err(format!("提交文件失败: {e}")));
                    }
                }
            }
            WriteOutcome::HashMismatch => {
                // 校验和不匹配：不提交、不发 100%，向上游回 Ok 让其按自身哈希判定
                // 422(HashMismatch) 并保留 Pending 重试语义
                let _ = result_tx.send(Ok(()));
            }
            WriteOutcome::Failed(msg) => {
                log::error!(
                    "接收：文件保存失败 session={} file={} error={}",
                    sid,
                    fid,
                    msg
                );
                let _ = result_tx.send(Err(msg));
            }
        }
    });
}

/// 流式写盘结果。
enum WriteOutcome {
    /// 字节数一致，写入、flush、截断与校验完成，可提交到最终路径
    ReadyToCommit,
    /// 校验和不匹配（仅开启校验且带 sha256 时出现）
    HashMismatch,
    /// 写入/长度/flush 失败，向上游回 Err 使 HTTP 返回 500
    Failed(String),
}

/// 接收上传分块写入临时文件，执行 flush、截断与时间戳设置，并按需校验 SHA-256。
///
/// 写盘顺序与上游 `write_file_from_receiver` 对齐（合并写缓冲 → flush → 截断 →
/// 时间戳 best-effort）；成功路径在返回前关闭文件句柄，供调用方 rename 提交。
#[allow(clippy::too_many_arguments)]
async fn write_and_verify_received_file(
    file: std::fs::File,
    mut binary_rx: mpsc::Receiver<bytes::Bytes>,
    total: u64,
    meta: &PendingFileUploadMeta,
    verify_checksums: bool,
    event_tx: &Option<mpsc::Sender<BridgeEvent>>,
    sid: &str,
    fid: &str,
) -> WriteOutcome {
    let mut writer =
        tokio::io::BufWriter::with_capacity(512 * 1024, tokio::fs::File::from_std(file));
    let need_hash = verify_checksums && meta.sha256.is_some();
    let mut hasher = need_hash.then(Sha256::new);
    let mut written = 0u64;
    let mut throttle = ProgressThrottle::new();

    while let Some(chunk) = binary_rx.recv().await {
        written = written.saturating_add(chunk.len() as u64);
        if written > total {
            return WriteOutcome::Failed(format!(
                "Expected {total} bytes, received at least {written}"
            ));
        }
        if let Err(e) = writer.write_all(&chunk).await {
            return WriteOutcome::Failed(format!("Failed to write file: {e}"));
        }
        if let Some(hasher) = hasher.as_mut() {
            hasher.update(&chunk);
        }
        if throttle.allow(std::time::Instant::now()) {
            let reported = if total > 0 { written.min(total - 1) } else { 0 };
            let progress = if total > 0 {
                reported as f64 / total as f64
            } else {
                0.0
            };
            send_event(
                event_tx,
                BridgeEvent::UploadProgress {
                    session_id: sid.to_string(),
                    file_id: fid.to_string(),
                    direction: "recv".to_string(),
                    progress,
                    speed: 0.0,
                },
            )
            .await;
        }
    }

    if written != total {
        return WriteOutcome::Failed(format!("Expected {total} bytes, received {written}"));
    }
    if let Err(e) = writer.flush().await {
        return WriteOutcome::Failed(format!("Failed to flush file: {e}"));
    }
    let tokio_file = writer.into_inner();
    if let Err(e) = tokio_file.set_len(written).await {
        log::warn!("接收：截断临时文件失败（忽略）: {e}");
    }
    // 无时间戳时也先转为 std File，确保 rename 提交前句柄已关闭
    if meta.modified.is_some() || meta.accessed.is_some() {
        let mut times = std::fs::FileTimes::new();
        if let Some(modified) = meta.modified {
            times = times.set_modified(modified);
        }
        if let Some(accessed) = meta.accessed {
            times = times.set_accessed(accessed);
        }
        let std_file = tokio_file.into_std().await;
        let result = tokio::task::spawn_blocking(move || std_file.set_times(times)).await;
        match result {
            Ok(Err(e)) => log::warn!("接收：设置文件时间戳失败（忽略）: {e}"),
            Err(e) => log::warn!("接收：设置文件时间戳任务异常: {e}"),
            Ok(Ok(())) => {}
        }
    } else {
        drop(tokio_file.into_std().await);
    }
    if let Some(hasher) = hasher {
        let actual = hex::encode(hasher.finalize());
        if let Some(expected) = meta.sha256.as_deref() {
            if !actual.eq_ignore_ascii_case(expected) {
                log::warn!("接收：校验和不匹配 expected={} actual={}", expected, actual);
                return WriteOutcome::HashMismatch;
            }
        }
    }
    WriteOutcome::ReadyToCommit
}

/// 停止服务器（幂等，abort 事件循环 task）。
///
/// - 未启动时调用幂等返回 Ok
/// - 清理所有中间状态
pub fn stop_server(state: &Mutex<BridgeState>) {
    let mut s = lock(state);
    if let Some(stop_tx) = s.server_stop_tx.take() {
        let _ = stop_tx.send(());
    }
    if let Some(task) = s.server_event_task.take() {
        task.abort();
    }
    s.server_handle.take();
    // 仅取消 LocalSend 侧传输（发送键/会话标识）。MTA 接收下载登记在
    // mta_receive_transfers，停止 LocalSend 服务器不得联动中断。
    for (_key, cancel) in s.active_transfers.drain() {
        cancel.cancel();
    }
    // 哈希任务同样取消，避免停止后进度继续上报
    for (_key, token) in s.cancel_tokens.drain() {
        token.cancel();
    }
    lock(&s.pending_requests).clear();
    s.pending_decisions.clear();
    s.pending_file_uploads.clear();
    // 服务器停止：关闭所有尚未消费的接收目标 fd（fd = -1 的路径目标无句柄可关）
    for (_key, recv_fd) in s.recv_target_fds.drain() {
        if recv_fd.fd >= 0 {
            let _ = unsafe { std::fs::File::from_raw_fd(recv_fd.fd) };
        }
    }
    s.session_peers.clear();
}

// ── 传输决策（两阶段交互）────────────────────────────────────────────

/// 接受传输——取出 pending decision 并发送 Accept 决策。
///
/// 会话已被清理（用户未响应时对方取消）时返回 `BridgeError::SessionExpired`。
pub fn accept_transfer(
    state: &Mutex<BridgeState>,
    session_id: &str,
    file_ids: &[String],
) -> Result<(), BridgeError> {
    let mut s = lock(state);
    if let Some(sender) = s.pending_decisions.remove(session_id) {
        let file_set: std::collections::HashSet<String> = file_ids.iter().cloned().collect();
        let decision = localsend::http::server::v2::PrepareUploadDecisionV2::Accept(file_set);
        let _ = sender.send(decision);
        lock(&s.pending_requests).retain(|r| r.session_id != session_id);
        Ok(())
    } else {
        Err(BridgeError::SessionExpired(session_id.to_string()))
    }
}

/// 拒绝传输——取出 pending decision 并发送 Decline 决策。
///
/// 会话已被清理时返回 `BridgeError::SessionExpired`。
pub fn decline_transfer(state: &Mutex<BridgeState>, session_id: &str) -> Result<(), BridgeError> {
    let mut s = lock(state);
    if let Some(sender) = s.pending_decisions.remove(session_id) {
        let decision = localsend::http::server::v2::PrepareUploadDecisionV2::Decline;
        let _ = sender.send(decision);
        lock(&s.pending_requests).retain(|r| r.session_id != session_id);
        Ok(())
    } else {
        Err(BridgeError::SessionExpired(session_id.to_string()))
    }
}

/// 将待处理的文件上传标记为失败（丢弃发送端导致 500 响应）。
pub fn fail_file_upload(
    state: &Mutex<BridgeState>,
    session_id: &str,
    file_id: &str,
) -> Result<(), BridgeError> {
    let mut s = lock(state);

    if s.pending_file_uploads
        .remove(&(session_id.to_string(), file_id.to_string()))
        .is_some()
    {
        return Ok(());
    }

    // 无待处理项时仅报错，不做任何副作用：
    // 会话级取消由 cancel_local_session 负责（取消令牌 + 清理 + /cancel），
    // 单文件失败请求不应暗中取消整个会话的进行中传输。
    Err(BridgeError::SessionExpired(format!(
        "无待处理的文件上传 session={}, file={}",
        session_id, file_id
    )))
}

/// 预注册接收文件的落盘目标（ArkTS 侧在 accept 前逐文件调用）。
///
/// - `fd >= 0`：ArkTS 已打开临时文件并移交写句柄，上传到达后接管写入；
/// - `fd = -1`：路径目标模式，ArkTS 只预创建空临时文件并关闭，Rust 在上传到达时
///   用 `O_NOFOLLOW` 打开 `temp_path_for(path)`；
/// - 上传分块经 `FileUploadTarget::Stream` 由自有任务写入临时文件，校验通过并
///   rename 提交成功后才上报 100% 并向 HTTP 层回 Ok。
///
/// fd 所有权在注册时移交 Rust（路径目标模式没有句柄）；若该文件最终未上传，
/// 由会话终态清理关闭（仅 fd 模式）。
pub fn register_recv_file_fd(
    state: &Mutex<BridgeState>,
    session_id: &str,
    file_id: &str,
    fd: i32,
    path: &str,
) -> Result<(), BridgeError> {
    if fd < -1 {
        return Err(BridgeError::InvalidArgument("接收句柄无效".to_string()));
    }
    let mut s = lock(state);
    // 覆盖注册前关闭旧句柄，避免泄漏（路径目标模式无句柄）
    if let Some(old) = s
        .recv_target_fds
        .remove(&(session_id.to_string(), file_id.to_string()))
    {
        if old.fd >= 0 {
            let _ = unsafe { std::fs::File::from_raw_fd(old.fd) };
        }
    }
    s.recv_target_fds.insert(
        (session_id.to_string(), file_id.to_string()),
        crate::bridge::state::RecvTargetFd {
            fd,
            path: path.to_string(),
        },
    );
    Ok(())
}

/// 关闭某个会话名下尚未被消费的预注册 fd（会话终态清理用）。
///
/// 已消费（handle_file_upload 取出并写入）的 fd 由写入完成路径关闭，
/// 此处只处理遗留项，避免 fd 泄漏。
pub fn close_unconsumed_recv_fds(state: &Mutex<BridgeState>, session_id: &str) {
    let keys: Vec<(String, String)> = {
        let s = lock(state);
        s.recv_target_fds
            .keys()
            .filter(|(sid, _)| sid == session_id)
            .cloned()
            .collect()
    };
    for key in keys {
        let entry = lock(state).recv_target_fds.remove(&key);
        if let Some(recv_fd) = entry {
            // 路径目标模式（fd = -1）没有句柄；fd >= 0 时包装进 File 立即释放即完成关闭
            if recv_fd.fd >= 0 {
                let _ = unsafe { std::fs::File::from_raw_fd(recv_fd.fd) };
            }
        }
    }
}

/// 丢弃某个会话已注册但尚未开始上传的接收目标（respond 失败/回滚时由 ArkTS 调用）。
///
/// 与 [`close_unconsumed_recv_fds`] 等价，提供独立 NAPI 入口供回滚路径使用。
pub fn discard_recv_file_fds(state: &Mutex<BridgeState>, session_id: &str) {
    close_unconsumed_recv_fds(state, session_id);
}

// ── 服务器状态与查询 ────────────────────────────────────────────────────

/// 获取服务器状态 JSON（{"running", "activeSession", "fingerprint"}）。
pub fn get_server_status(state: &BridgeState) -> String {
    let running = state.server_handle.is_some();
    let fingerprint = state.fingerprint.clone();
    let active_session = {
        let reqs = lock(&state.pending_requests);
        reqs.first().map(|r| r.session_id.clone())
    };

    json!({
        "running": running,
        "activeSession": active_session,
        "fingerprint": fingerprint,
    })
    .to_string()
}

/// 获取当前发送会话 ID。
pub fn get_current_send_session_id(state: &BridgeState) -> String {
    let sid = lock(&state.current_send_session_id);
    sid.clone()
}

/// 轮询待处理请求。
pub fn poll_pending_requests(state: &BridgeState) -> Vec<PendingRequest> {
    let reqs = lock(&state.pending_requests);
    reqs.clone()
}

/// 取消本地会话——触发取消令牌、清理中间状态、向发送方发 /cancel（尽力而为）。
/// 后台投递与 /cancel 请求均 spawn 到全局 runtime，不临时建线程与 runtime。
pub fn cancel_local_session(
    runtime: &tokio::runtime::Runtime,
    state: &Mutex<BridgeState>,
    session_id: &str,
) {
    let event_tx;
    let peer_info = {
        let s = lock(state);
        if let Some(cancel) = s.active_transfers.get(session_id) {
            cancel.cancel();
        }
        drop(s);

        let mut s = lock(state);
        s.active_transfers.remove(session_id);
        lock(&s.pending_requests).retain(|r| r.session_id != session_id);
        s.pending_decisions.remove(session_id);

        // 清理待处理文件上传目标——使未开始的上传返回 500
        let keys_to_remove: Vec<(String, String)> = s
            .pending_file_uploads
            .keys()
            .filter(|(sid, _)| sid == session_id)
            .cloned()
            .collect();
        for k in keys_to_remove {
            s.pending_file_uploads.remove(&k);
        }

        let peer = s.session_peers.remove(session_id);
        let cert_pem = s.cert_pem.clone();
        let key_pem = s.key_pem.clone();
        event_tx = s.event_tx.clone();

        peer.map(|(ip, port, protocol)| (ip, port, protocol, cert_pem, key_pem))
    };

    // 关键事件（会话终态）尽力投递：channel 满时转后台阻塞发送，
    // 不能像进度事件那样静默丢弃，否则 UI 永远收不到取消终态
    if let Some(event_tx) = event_tx {
        let sid = session_id.to_string();
        let ev = BridgeEvent::SessionEnd {
            session_id: sid.clone(),
            reason: crate::bridge::event::SessionEndReason::Cancelled,
        };
        if event_tx.try_send(ev).is_err() {
            runtime.spawn(async move {
                let _ = event_tx
                    .send(BridgeEvent::SessionEnd {
                        session_id: sid,
                        reason: crate::bridge::event::SessionEndReason::Cancelled,
                    })
                    .await;
            });
        }
    }

    // 取消会话：关闭该会话已注册但未消费的接收目标 fd
    close_unconsumed_recv_fds(state, session_id);

    // 向发送方发送 /cancel 请求（尽力而为）
    if let Some((peer_ip, peer_port, peer_protocol, cert_pem, key_pem)) = peer_info {
        let sid = session_id.to_string();
        runtime.spawn(async move {
            let client = match localsend::http::client::LsHttpClient::new(
                &key_pem,
                &cert_pem,
                localsend::http::client::LsHttpClientVersion::V2,
                None,
                Some(std::time::Duration::from_secs(5)),
            ) {
                Ok(c) => c,
                Err(_) => return,
            };
            let _ = client
                .cancel(peer_protocol, &peer_ip, peer_port, &sid)
                .await;
            log::debug!(
                "本地会话取消：已向发送方 {}:{} 发送 /cancel，session={}",
                peer_ip,
                peer_port,
                sid
            );
        });
    }
}

// ── 高级 API ──────────────────────────────────────────────────────────

/// 从 JSON 配置创建服务器（含身份初始化）。
pub async fn create_server(
    state: Arc<Mutex<BridgeState>>,
    config_json: &str,
) -> Result<String, BridgeError> {
    let config: Value = serde_json::from_str(config_json)
        .map_err(|e| BridgeError::InvalidArgument(format!("配置 JSON 解析失败: {e}")))?;

    let alias = config::str_field(&config, "alias", "HarmonyOS")?;
    let device_type_str = config::str_field(&config, "deviceType", "mobile")?;
    let device_model = config::str_field(&config, "deviceModel", "HarmonyOS")?;
    let port = config::u16_field(&config, "port", 53317)?;
    let use_https = config::bool_field(&config, "useHttps", true)?;
    let pin = config::opt_str_field(&config, "pin")?;
    let verify_checksums = config::bool_field(&config, "verifyChecksums", true)?;
    let save_dir = config::str_field(&config, "saveDir", "")?;
    let show_token = config::opt_str_field(&config, "showToken")?;

    log::debug!(
        "创建服务器：alias={} use_https={} port={} save_dir={}",
        alias,
        use_https,
        port,
        save_dir
    );

    identity::init_with_persisted_identity(
        &state,
        alias.clone(),
        identity::parse_device_type(&device_type_str),
        &save_dir,
    )?;

    {
        let mut s = lock(&state);
        if !device_model.is_empty() {
            s.device_model = device_model;
        }
        // 先设置 save_dir/verify_checksums 再启动服务器：
        // save_dir 供身份持久化等使用（接收落盘路径由 ArkTS 逐文件预注册），
        // verify_checksums 同步记录到状态。
        // 空 saveDir 保持为空（不得补成 "/"，否则身份持久化会写到根目录）；
        // 非空时统一补尾斜杠
        if !save_dir.is_empty() && !save_dir.ends_with('/') {
            s.save_dir = save_dir + "/";
        } else {
            s.save_dir = save_dir;
        }
        s.verify_checksums = verify_checksums;
    }

    start_server(
        state.clone(),
        port,
        use_https,
        verify_checksums,
        pin,
        show_token,
    )
    .await?;

    let (fingerprint, actual_port) = {
        let s = lock(&state);
        (s.fingerprint.clone(), s.local_port)
    };

    Ok(json!({
        "fingerprint": fingerprint,
        "port": actual_port,
    })
    .to_string())
}

// ── 单元测试 ────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::state::{PendingFile, PendingFileUpload, PendingFileUploadMeta};
    use bytes::Bytes;
    use std::path::{Path, PathBuf};
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    fn new_state_with_event_tx() -> (Arc<Mutex<BridgeState>>, mpsc::Receiver<BridgeEvent>) {
        let (event_tx, event_rx) = mpsc::channel::<BridgeEvent>(64);
        let state = Arc::new(Mutex::new(BridgeState::new()));
        lock(&state).event_tx = Some(event_tx);
        (state, event_rx)
    }

    fn test_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "handysend-server-test-{tag}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// 预注册路径目标（fd = -1）并按 ArkTS 约定创建空临时文件。
    fn register_path_target(
        state: &Mutex<BridgeState>,
        session_id: &str,
        file_id: &str,
        final_path: &Path,
    ) -> PathBuf {
        let temp_path = crate::bridge::temp_workspace::temp_path_for(
            final_path,
            crate::bridge::temp_workspace::TEMP_SUBDIR_LOCAL_SEND,
        );
        std::fs::create_dir_all(temp_path.parent().unwrap()).unwrap();
        std::fs::File::create(&temp_path).unwrap();
        register_recv_file_fd(state, session_id, file_id, -1, final_path.to_str().unwrap())
            .unwrap();
        temp_path
    }

    fn insert_pending_upload(
        state: &Mutex<BridgeState>,
        session_id: &str,
        file_id: &str,
        meta: PendingFileUploadMeta,
    ) -> oneshot::Receiver<FileUploadTarget> {
        let (target_tx, target_rx) = oneshot::channel();
        lock(state).pending_file_uploads.insert(
            (session_id.to_string(), file_id.to_string()),
            PendingFileUpload {
                tx: target_tx,
                meta,
            },
        );
        target_rx
    }

    async fn start_stream_upload(
        state: &Mutex<BridgeState>,
        session_id: &str,
        file_id: &str,
        size: u64,
        meta: PendingFileUploadMeta,
        verify_checksums: bool,
    ) -> (mpsc::Sender<Bytes>, oneshot::Receiver<Result<(), String>>) {
        let target_rx = insert_pending_upload(state, session_id, file_id, meta);
        let event_tx = lock(state).event_tx.clone();
        handle_file_upload(
            state,
            session_id,
            file_id,
            size,
            &event_tx,
            verify_checksums,
        )
        .await;
        match target_rx.await.expect("应收到 FileUploadTarget") {
            FileUploadTarget::Stream {
                binary_tx,
                result_rx,
            } => (binary_tx, result_rx),
            _ => panic!("应返回 Stream 目标"),
        }
    }

    fn drain_progress(events: &mut mpsc::Receiver<BridgeEvent>) -> Vec<f64> {
        let mut progresses = Vec::new();
        while let Ok(event) = events.try_recv() {
            if let BridgeEvent::UploadProgress {
                direction,
                progress,
                ..
            } = event
            {
                if direction == "recv" {
                    progresses.push(progress);
                }
            }
        }
        progresses
    }

    fn time_diff(a: SystemTime, b: SystemTime) -> Duration {
        match a.duration_since(b) {
            Ok(diff) => diff,
            Err(e) => e.duration(),
        }
    }

    #[test]
    fn test_start_server_twice_returns_already_running() {
        // 真实启动验证（port 0 → OS 分配，零外部网络依赖），
        // 覆盖 start_server 重复启动 → AlreadyRunning 的幂等语义。
        let state = Arc::new(Mutex::new(BridgeState::new()));
        identity::init_with_persisted_identity(
            &state,
            "HandySend-Test".to_string(),
            localsend::model::discovery::DeviceType::Mobile,
            "",
        )
        .unwrap();

        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let port = start_server(state.clone(), 0, false, true, None, None)
                .await
                .expect("首次启动失败");
            assert!(port > 0);

            // 重复启动 → AlreadyRunning
            let err = start_server(state.clone(), 0, false, true, None, None)
                .await
                .expect_err("重复启动应返回 AlreadyRunning");
            assert!(matches!(err, BridgeError::AlreadyRunning));

            // stop 后重新启动成功（快速 stop→start 无残留）
            stop_server(&state);
            let port2 = start_server(state.clone(), 0, false, true, None, None)
                .await
                .expect("stop 后重新启动失败");
            assert!(port2 > 0);

            stop_server(&state);
        });
    }

    #[test]
    fn test_stop_server_idempotent() {
        let state = Mutex::new(BridgeState::new());
        // 未启动时调用 stop_server 应幂等返回 Ok（不 panic）
        stop_server(&state);
        stop_server(&state);
    }

    #[test]
    fn test_stop_server_clears_state() {
        let mut bs = BridgeState::new();
        let cancel = tokio_util::sync::CancellationToken::new();
        bs.active_transfers
            .insert("transfer-1".to_string(), cancel.clone());
        let mta_cancel = tokio_util::sync::CancellationToken::new();
        bs.mta_receive_transfers
            .insert("mta-task-1".to_string(), mta_cancel.clone());
        let state = Mutex::new(bs);

        stop_server(&state);

        let s = state.lock().unwrap();
        assert!(s.server_handle.is_none());
        assert!(s.server_stop_tx.is_none());
        assert!(s.server_event_task.is_none());
        assert!(s.active_transfers.is_empty());
        assert!(s.pending_decisions.is_empty());
        assert!(cancel.is_cancelled(), "活跃传输的取消令牌应被触发");
        assert!(
            !mta_cancel.is_cancelled(),
            "停止 LocalSend 服务器不应取消 MTA 接收下载"
        );
        assert_eq!(s.mta_receive_transfers.len(), 1);
    }

    #[test]
    fn test_accept_transfer_no_pending_decision_returns_session_expired() {
        let state = Mutex::new(BridgeState::new());
        let result = accept_transfer(&state, "nonexistent", &[]);
        assert!(matches!(result, Err(BridgeError::SessionExpired(_))));
    }

    #[test]
    fn test_decline_transfer_no_pending_decision_returns_session_expired() {
        let state = Mutex::new(BridgeState::new());
        let result = decline_transfer(&state, "nonexistent");
        assert!(matches!(result, Err(BridgeError::SessionExpired(_))));
    }

    #[test]
    fn test_accept_transfer_with_pending_decision() {
        let state = Mutex::new(BridgeState::new());
        let (tx, mut rx) = oneshot::channel();
        {
            let mut s = state.lock().unwrap();
            s.pending_decisions.insert("session-1".to_string(), tx);
        }

        let result = accept_transfer(&state, "session-1", &["file-a".to_string()]);
        assert!(result.is_ok());

        let decision = rx.try_recv().unwrap();
        match decision {
            localsend::http::server::v2::PrepareUploadDecisionV2::Accept(ids) => {
                assert!(ids.contains("file-a"));
            }
            localsend::http::server::v2::PrepareUploadDecisionV2::Decline => panic!("期望 Accept"),
        }
    }

    #[test]
    fn test_decline_transfer_with_pending_decision() {
        let state = Mutex::new(BridgeState::new());
        let (tx, mut rx) = oneshot::channel();
        {
            let mut s = state.lock().unwrap();
            s.pending_decisions.insert("session-2".to_string(), tx);
        }

        let result = decline_transfer(&state, "session-2");
        assert!(result.is_ok());

        let decision = rx.try_recv().unwrap();
        assert!(matches!(
            decision,
            localsend::http::server::v2::PrepareUploadDecisionV2::Decline
        ));
    }

    #[test]
    fn test_accept_transfer_removes_pending_request() {
        let state = Mutex::new(BridgeState::new());
        let (tx, _rx) = oneshot::channel();
        {
            let mut s = state.lock().unwrap();
            s.pending_decisions.insert("s".to_string(), tx);
            s.pending_requests.lock().unwrap().push(PendingRequest {
                session_id: "s".to_string(),
                sender_alias: "A".to_string(),
                sender_fingerprint: "fp".to_string(),
                sender_protocol: "https".to_string(),
                files: vec![PendingFile {
                    file_id: "f1".to_string(),
                    file_name: "a.txt".to_string(),
                    size: 10,
                    file_type: "text/plain".to_string(),
                    preview: None,
                    sha256: None,
                }],
            });
        }

        accept_transfer(&state, "s", &[]).unwrap();
        assert!(state
            .lock()
            .unwrap()
            .pending_requests
            .lock()
            .unwrap()
            .is_empty());
        assert!(state.lock().unwrap().pending_decisions.is_empty());
    }

    #[test]
    fn test_get_server_status_not_running() {
        let state = BridgeState::new();
        let status = get_server_status(&state);
        let parsed: Value = serde_json::from_str(&status).unwrap();
        assert!(!parsed["running"].as_bool().unwrap());
        assert_eq!(parsed["fingerprint"], "");
    }

    #[test]
    fn test_get_current_send_session_id_default() {
        let state = BridgeState::new();
        let sid = get_current_send_session_id(&state);
        assert!(sid.is_empty());
    }

    #[test]
    fn test_poll_pending_requests_empty() {
        let state = BridgeState::new();
        assert!(poll_pending_requests(&state).is_empty());
    }

    #[test]
    fn test_cancel_local_session_cleans_state() {
        let (state, mut event_rx) = new_state_with_event_tx();
        {
            let mut s = state.lock().unwrap();
            s.session_peers.insert(
                "s".to_string(),
                (
                    "192.168.1.5".to_string(),
                    53317,
                    localsend::model::discovery::ProtocolType::Https,
                ),
            );
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        cancel_local_session(&rt, &state, "s");

        let s = state.lock().unwrap();
        assert!(s.session_peers.is_empty());
        // 应推送 SessionEnd(Cancelled) 事件
        let ev = event_rx.try_recv().unwrap();
        assert!(matches!(
            ev,
            BridgeEvent::SessionEnd {
                reason: crate::bridge::event::SessionEndReason::Cancelled,
                ..
            }
        ));
    }

    #[test]
    fn test_cancel_local_session_nonexistent_no_panic() {
        let state = Mutex::new(BridgeState::new());
        let rt = tokio::runtime::Runtime::new().unwrap();
        cancel_local_session(&rt, &state, "nonexistent");
    }

    #[test]
    fn test_create_server_invalid_json() {
        let state = Arc::new(Mutex::new(BridgeState::new()));
        let result = tokio::runtime::Runtime::new()
            .unwrap()
            .block_on(async { create_server(state, "not json").await });
        assert!(result.is_err());
    }

    // ── 文件上传失败决策测试 ──

    #[test]
    fn test_fail_file_upload_drops_pending() {
        let state = Mutex::new(BridgeState::new());
        let (tx, mut rx) = oneshot::channel::<FileUploadTarget>();
        {
            let mut s = state.lock().unwrap();
            s.pending_file_uploads.insert(
                ("s-1".to_string(), "f-1".to_string()),
                PendingFileUpload {
                    tx,
                    meta: PendingFileUploadMeta::default(),
                },
            );
        }
        fail_file_upload(&state, "s-1", "f-1").unwrap();
        assert!(rx.try_recv().is_err());
        assert!(state.lock().unwrap().pending_file_uploads.is_empty());
    }

    #[test]
    fn test_fail_file_upload_no_pending_errors() {
        let state = Mutex::new(BridgeState::new());
        let result = fail_file_upload(&state, "s-none", "f-none");
        assert!(result.is_err());
    }

    #[test]
    fn test_fail_file_upload_no_pending_keeps_active_transfer() {
        let mut bs = BridgeState::new();
        let cancel = tokio_util::sync::CancellationToken::new();
        bs.active_transfers
            .insert("s-1".to_string(), cancel.clone());
        let state = Mutex::new(bs);

        let result = fail_file_upload(&state, "s-1", "f-other");
        assert!(result.is_err());
        assert!(!cancel.is_cancelled(), "单文件失败不应取消会话的活跃传输");
    }

    // ── 接收 Stream 写盘/校验/提交测试 ──

    #[test]
    fn test_handle_file_upload_throttles_progress_but_not_completion() {
        // 行为级验证（真实时钟）：高频分块下跨层中间进度事件数远小于分块数；
        // 提交成功后发送的 100% 完成事件不经过节流器、先于结果回传送达
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("throttle");
            let final_path = dir.join("th.bin");
            let temp_path = register_path_target(&state, "s-th", "f-th", &final_path);

            const CHUNK_SIZE: usize = 16 * 1024;
            const MSG_COUNT: usize = 200;
            let total = (CHUNK_SIZE * MSG_COUNT) as u64;
            let (binary_tx, result_rx) = start_stream_upload(
                &state,
                "s-th",
                "f-th",
                total,
                PendingFileUploadMeta::default(),
                true,
            )
            .await;
            let content = vec![0x5Au8; total as usize];
            for chunk in content.chunks(CHUNK_SIZE) {
                binary_tx
                    .send(Bytes::copy_from_slice(chunk))
                    .await
                    .expect("分块应被接收任务消费");
            }
            drop(binary_tx);
            assert_eq!(result_rx.await.unwrap(), Ok(()));
            let progresses = drain_progress(&mut event_rx);
            assert_eq!(
                progresses.last().copied(),
                Some(1.0),
                "100% 完成事件应在结果回传前送达且为最后一个进度: {progresses:?}"
            );
            let intermediate = progresses.iter().filter(|p| **p < 1.0).count();
            assert!(intermediate >= 1, "首条中间进度应送达: {progresses:?}");
            assert!(
                intermediate * 10 < MSG_COUNT,
                "高频分块下推送的中间进度事件应远小于分块数，实际 {intermediate}/{MSG_COUNT}"
            );
            assert_eq!(std::fs::read(&final_path).unwrap(), content);
            assert!(!temp_path.exists());
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_commits_with_matching_checksum() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("commit");
            let final_path = dir.join("照片.txt");
            let temp_path = register_path_target(&state, "s-ok", "f-ok", &final_path);
            let content = b"hello stream upload".to_vec();
            let sha = hex::encode(Sha256::digest(&content)).to_uppercase();
            let meta = PendingFileUploadMeta {
                sha256: Some(sha),
                ..Default::default()
            };
            let (binary_tx, result_rx) =
                start_stream_upload(&state, "s-ok", "f-ok", content.len() as u64, meta, true).await;
            for chunk in content.chunks(5) {
                binary_tx
                    .send(Bytes::copy_from_slice(chunk))
                    .await
                    .expect("分块应被消费");
            }
            drop(binary_tx);
            assert_eq!(result_rx.await.unwrap(), Ok(()));
            let progresses = drain_progress(&mut event_rx);
            assert_eq!(progresses.last().copied(), Some(1.0));
            assert!(progresses.iter().all(|p| *p <= 1.0));
            assert!(progresses.windows(2).all(|w| w[1] >= w[0]));
            assert_eq!(std::fs::read(&final_path).unwrap(), content);
            assert!(!temp_path.exists());
            assert!(!dir
                .join(crate::bridge::temp_workspace::TEMP_DIR_NAME)
                .exists());
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_hash_mismatch_does_not_commit() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("hash-mismatch");
            let final_path = dir.join("bad.bin");
            let temp_path = register_path_target(&state, "s-bad", "f-bad", &final_path);
            let content = b"content".to_vec();
            let meta = PendingFileUploadMeta {
                sha256: Some("deadbeef".to_string()),
                ..Default::default()
            };
            let (binary_tx, result_rx) =
                start_stream_upload(&state, "s-bad", "f-bad", content.len() as u64, meta, true)
                    .await;
            binary_tx
                .send(Bytes::copy_from_slice(&content))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            // 校验不匹配回 Ok，让上游按自身哈希判定 422/重试
            assert_eq!(result_rx.await.unwrap(), Ok(()));
            let progresses = drain_progress(&mut event_rx);
            assert!(
                progresses.iter().all(|p| *p < 1.0),
                "校验不匹配不得上报 100%: {progresses:?}"
            );
            assert!(!final_path.exists(), "校验不匹配不得提交最终文件");
            assert_eq!(std::fs::read(&temp_path).unwrap(), content);
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_skips_hash_when_verification_disabled() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("hash-off");
            let final_path = dir.join("off.bin");
            register_path_target(&state, "s-off", "f-off", &final_path);
            let content = b"unchecked".to_vec();
            let meta = PendingFileUploadMeta {
                sha256: Some("not-a-real-hash".to_string()),
                ..Default::default()
            };
            let (binary_tx, result_rx) =
                start_stream_upload(&state, "s-off", "f-off", content.len() as u64, meta, false)
                    .await;
            binary_tx
                .send(Bytes::copy_from_slice(&content))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            assert_eq!(result_rx.await.unwrap(), Ok(()));
            assert_eq!(drain_progress(&mut event_rx).last().copied(), Some(1.0));
            assert_eq!(std::fs::read(&final_path).unwrap(), content);
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_empty_file_commits_with_empty_hash() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("empty");
            let final_path = dir.join("empty.bin");
            let temp_path = register_path_target(&state, "s-empty", "f-empty", &final_path);
            let meta = PendingFileUploadMeta {
                sha256: Some(hex::encode(Sha256::digest(b""))),
                ..Default::default()
            };
            let (binary_tx, result_rx) =
                start_stream_upload(&state, "s-empty", "f-empty", 0, meta, true).await;
            drop(binary_tx);
            assert_eq!(result_rx.await.unwrap(), Ok(()));
            let progresses = drain_progress(&mut event_rx);
            assert_eq!(progresses, vec![1.0], "空文件只应发送终值 100%");
            assert!(final_path.exists());
            assert_eq!(std::fs::metadata(&final_path).unwrap().len(), 0);
            assert!(!temp_path.exists());
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_rejects_short_and_excess_length() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // 字节不足：流关闭时未写满应失败，不提交
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir_short = test_dir("short");
            let final_short = dir_short.join("short.bin");
            let temp_short = register_path_target(&state, "s-short", "f-short", &final_short);
            let (binary_tx, result_rx) = start_stream_upload(
                &state,
                "s-short",
                "f-short",
                10,
                PendingFileUploadMeta::default(),
                true,
            )
            .await;
            binary_tx
                .send(Bytes::from_static(b"12345"))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            assert!(result_rx.await.unwrap().is_err());
            assert!(!final_short.exists());
            assert!(temp_short.exists());
            assert!(drain_progress(&mut event_rx).iter().all(|p| *p < 1.0));
            let _ = std::fs::remove_dir_all(&dir_short);

            // 字节超出声明大小：立即失败，不提交
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir_excess = test_dir("excess");
            let final_excess = dir_excess.join("excess.bin");
            register_path_target(&state, "s-excess", "f-excess", &final_excess);
            let (binary_tx, result_rx) = start_stream_upload(
                &state,
                "s-excess",
                "f-excess",
                4,
                PendingFileUploadMeta::default(),
                true,
            )
            .await;
            binary_tx
                .send(Bytes::from_static(b"123"))
                .await
                .expect("首块应被消费");
            binary_tx
                .send(Bytes::from_static(b"45"))
                .await
                .expect("超长块应被消费以触发长度检查");
            drop(binary_tx);
            assert!(result_rx.await.unwrap().is_err());
            assert!(!final_excess.exists());
            assert!(drain_progress(&mut event_rx).iter().all(|p| *p < 1.0));
            let _ = std::fs::remove_dir_all(&dir_excess);
        });
    }

    #[test]
    fn test_stream_upload_rename_failure_reports_error() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("rename-fail");
            let final_path = dir.join("target.bin");
            // 最终路径被目录占用：rename 必然失败
            std::fs::create_dir(&final_path).unwrap();
            let temp_path = register_path_target(&state, "s-ren", "f-ren", &final_path);
            let content = b"rename failure payload".to_vec();
            let (binary_tx, result_rx) = start_stream_upload(
                &state,
                "s-ren",
                "f-ren",
                content.len() as u64,
                PendingFileUploadMeta::default(),
                true,
            )
            .await;
            binary_tx
                .send(Bytes::copy_from_slice(&content))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            assert!(result_rx.await.unwrap().is_err(), "提交失败应回 Err");
            assert!(drain_progress(&mut event_rx).iter().all(|p| *p < 1.0));
            assert!(final_path.is_dir(), "最终路径原目录不应被改动");
            assert_eq!(std::fs::read(&temp_path).unwrap(), content);
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_truncates_pre_existing_longer_target() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("set-len");
            let final_path = dir.join("target.bin");
            let temp_path = crate::bridge::temp_workspace::temp_path_for(
                &final_path,
                crate::bridge::temp_workspace::TEMP_SUBDIR_LOCAL_SEND,
            );
            std::fs::create_dir_all(temp_path.parent().unwrap()).unwrap();
            // 预写比上传内容更长的临时文件，以 fd >= 0 非截断打开并移交写句柄
            std::fs::write(&temp_path, vec![0xAAu8; 100]).unwrap();
            let file = std::fs::OpenOptions::new()
                .write(true)
                .open(&temp_path)
                .unwrap();
            let raw_fd = std::os::fd::IntoRawFd::into_raw_fd(file);
            register_recv_file_fd(
                &state,
                "s-len",
                "f-len",
                raw_fd,
                final_path.to_str().unwrap(),
            )
            .unwrap();
            let content = b"hello".to_vec();
            let (binary_tx, result_rx) = start_stream_upload(
                &state,
                "s-len",
                "f-len",
                content.len() as u64,
                PendingFileUploadMeta::default(),
                true,
            )
            .await;
            binary_tx
                .send(Bytes::copy_from_slice(&content))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            assert_eq!(result_rx.await.unwrap(), Ok(()));
            let saved = std::fs::read(&final_path).unwrap();
            assert_eq!(saved, content, "超出写入长度的旧内容应被截断");
            assert_eq!(std::fs::metadata(&final_path).unwrap().len(), 5);
            assert!(!temp_path.exists());
            assert_eq!(drain_progress(&mut event_rx).last().copied(), Some(1.0));
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_applies_metadata_timestamps() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("timestamps");
            let final_path = dir.join("times.bin");
            register_path_target(&state, "s-time", "f-time", &final_path);
            let modified = UNIX_EPOCH + Duration::from_secs(1_600_000_000);
            let accessed = UNIX_EPOCH + Duration::from_secs(1_650_000_000);
            let meta = PendingFileUploadMeta {
                sha256: None,
                modified: Some(modified),
                accessed: Some(accessed),
            };
            let content = b"timestamps".to_vec();
            let (binary_tx, result_rx) =
                start_stream_upload(&state, "s-time", "f-time", content.len() as u64, meta, true)
                    .await;
            binary_tx
                .send(Bytes::copy_from_slice(&content))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            assert_eq!(result_rx.await.unwrap(), Ok(()));
            let metadata = std::fs::metadata(&final_path).unwrap();
            assert!(
                time_diff(metadata.modified().unwrap(), modified) <= Duration::from_secs(1),
                "修改时间应保留"
            );
            assert!(
                time_diff(metadata.accessed().unwrap(), accessed) <= Duration::from_secs(1),
                "访问时间应保留"
            );
            assert_eq!(std::fs::read(&final_path).unwrap(), content);
            assert_eq!(drain_progress(&mut event_rx).last().copied(), Some(1.0));
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_write_failure_reports_error() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("write-fail");
            let final_path = dir.join("ro.bin");
            let temp_path = crate::bridge::temp_workspace::temp_path_for(
                &final_path,
                crate::bridge::temp_workspace::TEMP_SUBDIR_LOCAL_SEND,
            );
            std::fs::create_dir_all(temp_path.parent().unwrap()).unwrap();
            std::fs::write(&temp_path, b"").unwrap();
            // 只读句柄写入必然失败：应回 Err 且不提交
            let ro_file = std::fs::File::open(&temp_path).unwrap();
            let raw_fd = std::os::fd::IntoRawFd::into_raw_fd(ro_file);
            register_recv_file_fd(&state, "s-ro", "f-ro", raw_fd, final_path.to_str().unwrap())
                .unwrap();
            let (binary_tx, result_rx) = start_stream_upload(
                &state,
                "s-ro",
                "f-ro",
                4,
                PendingFileUploadMeta::default(),
                true,
            )
            .await;
            binary_tx
                .send(Bytes::from_static(b"data"))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            assert!(result_rx.await.unwrap().is_err());
            assert!(!final_path.exists());
            assert!(temp_path.exists());
            assert!(drain_progress(&mut event_rx).iter().all(|p| *p < 1.0));
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_stream_upload_upstream_abandoned_skips_commit() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, mut event_rx) = new_state_with_event_tx();
            let dir = test_dir("abandon");
            let final_path = dir.join("abandon.bin");
            let temp_path = register_path_target(&state, "s-ab", "f-ab", &final_path);
            let target_rx =
                insert_pending_upload(&state, "s-ab", "f-ab", PendingFileUploadMeta::default());
            let event_tx = lock(&state).event_tx.clone();
            handle_file_upload(&state, "s-ab", "f-ab", 4, &event_tx, true).await;
            let FileUploadTarget::Stream {
                binary_tx,
                result_rx,
            } = target_rx.await.expect("应收到 Stream 目标")
            else {
                panic!("应返回 Stream 目标");
            };
            // 模拟上游请求被丢弃/取消：提前关闭结果接收端
            drop(result_rx);
            binary_tx
                .send(Bytes::from_static(b"data"))
                .await
                .expect("分块应被消费");
            drop(binary_tx);
            // 等待写任务完成写盘与提交前检查（应在提交前发现结果接收端已关闭）
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert!(!final_path.exists(), "上游已放弃时不得提交最终文件");
            assert_eq!(std::fs::read(&temp_path).unwrap(), b"data");
            assert!(drain_progress(&mut event_rx).iter().all(|p| *p < 1.0));
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_handle_file_upload_missing_target_and_open_failure() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            // 无注册目标：pending 目标被丢弃，上游无应答
            let (state, _event_rx) = new_state_with_event_tx();
            let target_rx =
                insert_pending_upload(&state, "s-nofd", "f-nofd", PendingFileUploadMeta::default());
            let event_tx = lock(&state).event_tx.clone();
            handle_file_upload(&state, "s-nofd", "f-nofd", 100, &event_tx, true).await;
            assert!(target_rx.await.is_err(), "无注册目标时不应应答上传目标");
            assert!(lock(&state).pending_file_uploads.is_empty());

            // 打开预创建临时文件失败（父目录不存在）：同样丢弃待处理目标
            let (state, _event_rx) = new_state_with_event_tx();
            let dir = test_dir("open-fail");
            let final_path = dir.join("missing").join("target.bin");
            register_recv_file_fd(&state, "s-open", "f-open", -1, final_path.to_str().unwrap())
                .unwrap();
            let target_rx =
                insert_pending_upload(&state, "s-open", "f-open", PendingFileUploadMeta::default());
            let event_tx = lock(&state).event_tx.clone();
            handle_file_upload(&state, "s-open", "f-open", 100, &event_tx, true).await;
            assert!(
                target_rx.await.is_err(),
                "打开临时文件失败时不应应答上传目标"
            );
            assert!(!final_path.exists());
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_handle_file_upload_closes_fd_when_upstream_gone() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, _event_rx) = new_state_with_event_tx();
            let dir = test_dir("target-drop");
            let final_path = dir.join("target.bin");
            let temp_path = crate::bridge::temp_workspace::temp_path_for(
                &final_path,
                crate::bridge::temp_workspace::TEMP_SUBDIR_LOCAL_SEND,
            );
            std::fs::create_dir_all(temp_path.parent().unwrap()).unwrap();
            let file = std::fs::File::create(&temp_path).unwrap();
            let raw_fd = std::os::fd::IntoRawFd::into_raw_fd(file);
            register_recv_file_fd(
                &state,
                "s-drop",
                "f-drop",
                raw_fd,
                final_path.to_str().unwrap(),
            )
            .unwrap();
            let (target_tx, target_rx) = oneshot::channel::<FileUploadTarget>();
            lock(&state).pending_file_uploads.insert(
                ("s-drop".to_string(), "f-drop".to_string()),
                PendingFileUpload {
                    tx: target_tx,
                    meta: PendingFileUploadMeta::default(),
                },
            );
            drop(target_rx);
            let event_tx = lock(&state).event_tx.clone();
            handle_file_upload(&state, "s-drop", "f-drop", 10, &event_tx, true).await;
            let probe = unsafe { libc::fcntl(raw_fd, libc::F_GETFD) };
            assert_eq!(probe, -1, "上游已放弃目标时应收敛并关闭移交的 fd，避免泄漏");
            assert_eq!(
                std::io::Error::last_os_error().raw_os_error(),
                Some(libc::EBADF)
            );
            assert!(!final_path.exists());
            assert!(lock(&state).pending_file_uploads.is_empty());
            assert!(lock(&state).recv_target_fds.is_empty());
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    #[test]
    fn test_register_recv_file_fd_accepts_path_mode() {
        // 路径目标模式：fd = -1 合法，写入登记表；discard 时没有句柄可关
        let state = Mutex::new(BridgeState::new());
        register_recv_file_fd(&state, "s-path", "f-path", -1, "/tmp/target.bin").unwrap();
        {
            let s = state.lock().unwrap();
            let entry = s
                .recv_target_fds
                .get(&("s-path".to_string(), "f-path".to_string()))
                .expect("路径目标应进入登记表");
            assert_eq!(entry.fd, -1);
        }
        discard_recv_file_fds(&state, "s-path");
        assert!(state.lock().unwrap().recv_target_fds.is_empty());
    }

    #[test]
    fn test_register_recv_file_fd_rejects_invalid_negative_fd() {
        // 只允许 -1；更小的负数仍视为非法
        let state = Mutex::new(BridgeState::new());
        let result = register_recv_file_fd(&state, "s-neg", "f-neg", -2, "/tmp/target.bin");
        assert!(matches!(result, Err(BridgeError::InvalidArgument(_))));
        assert!(state.lock().unwrap().recv_target_fds.is_empty());
    }

    #[test]
    fn test_register_and_discard_recv_fd() {
        // fd 注册表生命周期：注册后存在，discard 时关闭未消费 fd 并清空
        let state = Mutex::new(BridgeState::new());
        let tmp = std::env::temp_dir().join(format!("handysend-fdreg-{}.bin", std::process::id()));
        let file = std::fs::File::create(&tmp).unwrap();
        let raw_fd = std::os::fd::IntoRawFd::into_raw_fd(file);
        register_recv_file_fd(&state, "s-fd", "f-fd", raw_fd, "/tmp/target.bin").unwrap();
        assert!(state
            .lock()
            .unwrap()
            .recv_target_fds
            .contains_key(&("s-fd".to_string(), "f-fd".to_string())));
        discard_recv_file_fds(&state, "s-fd");
        assert!(state.lock().unwrap().recv_target_fds.is_empty());
        let _ = std::fs::remove_file(&tmp);
    }

    #[test]
    fn test_handle_file_upload_without_registered_fd_fails() {
        // 未预注册接收目标的文件上传应按失败处理：target_tx 被丢弃、无落盘回退
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let (state, _event_rx) = new_state_with_event_tx();
            let target_rx =
                insert_pending_upload(&state, "s-nofd", "f-nofd", PendingFileUploadMeta::default());
            let event_tx = state.lock().unwrap().event_tx.clone();
            handle_file_upload(&state, "s-nofd", "f-nofd", 100, &event_tx, true).await;
            // 未注册目标：target_tx 应被丢弃（无 Stream 应答），上传方收 RecvError
            let result = target_rx.await;
            assert!(result.is_err(), "应无 FileUploadTarget 应答（失败路径）");
        });
    }
}
