//! 客户端操作——发送 / 接收 / 取消 / 注册。
//!
//! 核心函数接收 `&Mutex<BridgeState>` 参数，错误通过 `Result<_, BridgeError>` 返回，
//! 进度通过 `state.event_tx` 推送 `BridgeEvent::UploadProgress`（可丢弃事件）。

use crate::bridge::config;
use crate::bridge::lock;
use std::collections::HashMap;
use std::os::fd::FromRawFd;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use localsend::http::client::{ClientError, LsHttpClient, LsHttpClientV2, LsHttpClientVersion};
use localsend::http::dto::RegisterDto;
use localsend::model::discovery::{DeviceType, PROTOCOL_VERSION_V2};
use localsend::model::transfer::{FileContent, FileDto, FileMetadata};

use crate::bridge::adapter::client::{adapt_client_error, client_error_to_json};
use crate::bridge::event::{send_event, BridgeError, BridgeEvent};
use crate::bridge::identity;
use crate::bridge::state::BridgeState;
use crate::bridge::throttle::ProgressThrottle;

// ── 发送操作 ──────────────────────────────────────────────────────────

/// 关闭尚未被上传流程消费的文件描述符（fd 所有权契约的收口）。
///
/// 被消费的 fd 经 from_raw_fd 包装后在读取完成时自动关闭；此处仅负责
/// 关闭发送失败/取消/未轮到上传而遗留的 fd，避免泄漏。
fn close_remaining_fds(fds: &mut HashMap<String, i32>) {
    for (_, fd) in fds.drain() {
        // 将裸 fd 包装进 File 并立即释放即完成关闭（不依赖 libc/nix）
        let _ = unsafe { std::fs::File::from_raw_fd(fd) };
    }
}

/// 清理某次发送的取消键（含接收方会话标识别名），并在槽位仍指向发送键时
/// 复位「当前发送会话」。
///
/// 并发多设备发送下该槽位只用于诊断/兼容查询，取消分发一律按会话自己的键，
/// 故槽位被其他会话覆盖时不回写，避免误伤。
fn cleanup_send_cancel_keys(state: &Mutex<BridgeState>, cancel_key: &str, remote_session_id: &str) {
    let mut s = lock(state);
    s.active_transfers.remove(cancel_key);
    // 别名仅在拿到接收方会话标识后存在
    if !remote_session_id.is_empty() {
        s.active_transfers.remove(remote_session_id);
    }
    let mut sid = lock(&s.current_send_session_id);
    if *sid == cancel_key {
        *sid = String::new();
    }
}

/// 发送 prepare-upload 请求，返回包含 sessionId 和文件 token 的 JSON。
///
/// `cancel` 由调用方（`send_files`）创建并持有：取消它即中止等待对端确认的请求。
/// 取消令牌的登记与生命周期归调用方，本函数不触碰 `active_transfers`，
/// 避免并发发送时共享同一个「当前会话」槽位。
#[allow(clippy::too_many_arguments)]
pub async fn prepare_send(
    state: &Mutex<BridgeState>,
    target_ip: &str,
    target_port: u16,
    target_protocol: localsend::model::discovery::ProtocolType,
    files_json: &str,
    pin: Option<String>,
    expected_fingerprint: Option<String>,
    public_key: Option<String>,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<String, BridgeError> {
    log::debug!(
        "准备发送：ip={} port={} proto={:?} has_fp={} has_pk={}",
        target_ip,
        target_port,
        target_protocol,
        expected_fingerprint.is_some(),
        public_key.is_some()
    );
    let (alias, device_type, device_model, fingerprint, cert_pem, key_pem, protocol, local_port) = {
        let s = lock(state);
        (
            s.local_alias.clone(),
            s.device_type.clone(),
            s.device_model.clone(),
            s.fingerprint.clone(),
            s.cert_pem.clone(),
            s.key_pem.clone(),
            identity::current_protocol(&s),
            s.local_port,
        )
    };

    let files: Vec<FileDto> = serde_json::from_str(files_json)
        .map_err(|e| BridgeError::InvalidArgument(format!("文件 JSON 解析失败: {e}")))?;
    let files_map: std::collections::HashMap<String, FileDto> =
        files.into_iter().map(|f| (f.id.clone(), f)).collect();

    let payload = localsend::http::dto::PrepareUploadRequestDto {
        info: RegisterDto {
            alias: alias.clone(),
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: Some(device_model),
            device_type: Some(device_type),
            token: fingerprint.clone(),
            // 协议要求 info.port 为发送方自己的服务器端口
            // （接收方取消会话时向该端口回调 /cancel），不能填对端端口
            port: local_port,
            protocol,
            has_web_interface: false,
        },
        files: files_map,
    };

    let client = LsHttpClient::new(
        &key_pem,
        &cert_pem,
        LsHttpClientVersion::V2,
        expected_fingerprint,
        // 等待接收方确认（接受/拒绝）的超时：对端用户确认可能较慢，过短会误判"未响应"
        Some(Duration::from_secs(30)),
    )
    .map_err(|e| adapt_client_error(&e))?;

    let result = client
        .prepare_upload(
            target_protocol,
            target_ip,
            target_port,
            public_key,
            payload,
            pin.as_deref(),
            cancel,
        )
        .await
        // 错误保留原始 ClientError 类型（不走 adapt_client_error 字符串化）：
        // send_files 依赖 downcast_ref::<ClientError>() 还原结构化 JSON（kind/status），
        // 401 PIN 重试、409 busy 重试与 ArkTS 侧超时判定均以该结构为准
        .map_err(|e| BridgeError::Upstream(anyhow::Error::new(e)))?;

    match result.response {
        Some(resp) => Ok(json!({
            "sessionId": resp.session_id,
            "files": resp.files,
            "statusCode": result.status_code,
        })
        .to_string()),
        None => Ok(json!({
            "statusCode": result.status_code,
        })
        .to_string()),
    }
}

/// 由发送文件 JSON 的 `lastModified`（Unix 毫秒）构造文件元数据，
/// 用于接收端落盘后还原修改时间。字段缺失或不可表示时返回 `None`，
/// 保持既有的 `metadata` 缺省行为（不改变现有发送路径）。
fn metadata_from_json(file: &Value) -> Option<FileMetadata> {
    let ms = file["lastModified"].as_i64()?;
    let nanos = (ms as i128).checked_mul(1_000_000)?;
    let datetime = time::OffsetDateTime::from_unix_timestamp_nanos(nanos).ok()?;
    let modified = datetime
        .format(&time::format_description::well_known::Rfc3339)
        .ok()?;
    Some(FileMetadata {
        modified: Some(modified),
        accessed: None,
    })
}

/// 发送文件到目标设备（prepare-upload → 逐文件上传 → 汇总结果）。
///
/// `send_key` 是调用方（ArkTS 会话）为本会话生成的原生发送键：同一键贯穿
/// prepare 与上传阶段，取消时按该键精确触发本会话的取消令牌，不会波及并发发送。
/// 空键仅用于兼容旧调用方/测试，此时内部生成一次性键。
/// prepare 成功后另以接收方会话标识登记同一令牌的别名，供对端发起取消时
/// （ArkTS 收到 `cancelReceived` 后按该标识调用本地取消）仍能精确中止本会话。
pub async fn send_files(
    state: &Mutex<BridgeState>,
    target_json: &str,
    _sender_alias: &str,
    files_json: &str,
    send_key: &str,
) -> Result<String, BridgeError> {
    let target: Value = serde_json::from_str(target_json)
        .map_err(|e| BridgeError::InvalidArgument(format!("目标 JSON 解析失败: {e}")))?;
    // ip/port 为必填字段：设备 DTO 恒有值，缺失说明调用方传参错误
    let target_ip = config::req_str_field(&target, "ip")?;
    let target_port = config::req_u16_field(&target, "port")?;
    let target_protocol = identity::parse_protocol(target["protocol"].as_str().unwrap_or("https"));
    let target_fingerprint = target["fingerprint"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string());

    let files: Vec<Value> = serde_json::from_str(files_json)
        .map_err(|e| BridgeError::InvalidArgument(format!("文件 JSON 解析失败: {e}")))?;

    // 尚未被上传流程消费的 fd（fileId → fd）。
    // 契约：nativeSendFiles 调用后，Rust 对全部传入 fd 负全责——被上传消费的经
    // from_raw_fd 随读取完成关闭，未消费的在函数退出前统一关闭；ArkTS 侧不再触碰。
    let mut remaining_fds: HashMap<String, i32> = files
        .iter()
        .filter_map(|f| {
            let id = f["fileId"].as_str().unwrap_or("");
            let fd = f["fd"].as_i64().unwrap_or(-1);
            // 越界句柄视为无效，避免截断回绕
            let fd = i32::try_from(fd).ok().filter(|v| *v >= 0)?;
            if id.is_empty() {
                return None;
            }
            Some((id.to_string(), fd))
        })
        .collect();

    let files_for_prepare: Vec<FileDto> = files
        .iter()
        .map(|f| FileDto {
            id: f["fileId"].as_str().unwrap_or("").to_string(),
            file_name: f["fileName"].as_str().unwrap_or("").to_string(),
            size: f["size"].as_u64().unwrap_or(0),
            file_type: f["fileType"].as_str().unwrap_or("").to_string(),
            sha256: f["sha256"].as_str().map(|s| s.to_string()),
            preview: f["preview"].as_str().map(|s| s.to_string()),
            metadata: metadata_from_json(f),
        })
        .collect();

    let files_json_str = serde_json::to_string(&files_for_prepare)
        .map_err(|e| BridgeError::InvalidArgument(format!("文件序列化失败: {e}")))?;

    let pin = target["pin"].as_str().map(|s| s.to_string());
    let target_public_key = target["publicKey"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string());

    // 会话级取消键：同一键贯穿 prepare 与上传阶段，调用方始终按本会话自己的键取消。
    // 不使用进程级「当前发送会话」槽位——多设备并发发送时该槽位会被相互覆盖。
    let cancel_key = if send_key.is_empty() {
        format!("prepare_{}", uuid::Uuid::new_v4())
    } else {
        send_key.to_string()
    };
    let session_cancel = tokio_util::sync::CancellationToken::new();
    {
        let mut s = lock(state);
        s.active_transfers
            .insert(cancel_key.clone(), session_cancel.clone());
        let mut sid = lock(&s.current_send_session_id);
        *sid = cancel_key.clone();
    }

    let prepare_result = match prepare_send(
        state,
        &target_ip,
        target_port,
        target_protocol,
        &files_json_str,
        pin,
        target_fingerprint.clone(),
        target_public_key.clone(),
        session_cancel.clone(),
    )
    .await
    {
        Ok(r) => r,
        Err(e) => {
            let error_json = match e {
                BridgeError::Upstream(inner) => {
                    if let Some(ce) = inner.downcast_ref::<ClientError>() {
                        client_error_to_json(ce)
                    } else {
                        json!({
                            "kind": "other",
                            "message": format!("{inner:#}"),
                        })
                    }
                }
                other => json!({
                    "kind": "other",
                    "message": format!("{other}"),
                }),
            };
            // prepare 阶段失败（含 401 PIN / 409 busy 等可重试错误）：
            // 关闭全部传入 fd——ArkTS 侧每次 nativeSendFiles 调用前会重新打开；
            // 同时清理本会话取消键，避免并发发送下残留脏键
            close_remaining_fds(&mut remaining_fds);
            cleanup_send_cancel_keys(state, &cancel_key, "");
            return Ok(json!({
                "sessionId": "",
                "success": false,
                "failedFiles": [],
                "sourceFailedFiles": [],
                "error": error_json,
            })
            .to_string());
        }
    };
    let prepare_data: Value = match serde_json::from_str(&prepare_result) {
        Ok(v) => v,
        Err(e) => {
            cleanup_send_cancel_keys(state, &cancel_key, "");
            // 解析失败以 Err 返回：fd 仍由调用方（ArkTS catch）关闭，此处不可重复关闭
            return Err(BridgeError::InvalidArgument(format!(
                "prepare 结果解析失败: {e}"
            )));
        }
    };

    let session_id = prepare_data["sessionId"].as_str().unwrap_or("").to_string();

    // prepare 未返回会话标识：204 表示接收方未选择任何文件；单条文本消息走「仅预览送达」，
    // 混合批次则表示没有任何文件被接收。服务端不创建会话，因此没有 sessionId 与文件 token。
    // 必须在此直接收口，不能进入上传循环：上传循环会把「缺少 token」计为文件失败并返回
    // partialFailure，使发送结局与接收方实际选择不一致。
    if session_id.is_empty() {
        cleanup_send_cancel_keys(state, &cancel_key, "");
        close_remaining_fds(&mut remaining_fds);
        let status = prepare_data["statusCode"].as_u64().unwrap_or(0);
        let error_json = if status == 204 {
            json!({
                "kind": "statusCode",
                "status": 204,
                "message": "接收方未接收文件",
            })
        } else {
            json!({
                "kind": "other",
                "message": format!("prepare-upload 未返回会话标识（HTTP {status}）"),
            })
        };
        log::debug!(
            "prepare 未返回会话标识（HTTP {status}），跳过上传：文件数={}",
            files.len()
        );
        return Ok(json!({
            "sessionId": "",
            "success": false,
            "failedFiles": [],
            "sourceFailedFiles": [],
            "error": error_json,
        })
        .to_string());
    }

    let file_tokens = &prepare_data["files"];

    // 对端已确认接收（prepare-upload 成功返回会话标识）：立即发关键事件通知 ArkTS，
    // 使任务在对端确认的瞬间从「待确认」切换为「传输中」，不再等首个字节进度
    let accepted_tx = lock(state).event_tx.clone();
    send_event(
        &accepted_tx,
        BridgeEvent::SendPrepareAccepted {
            send_key: cancel_key.clone(),
            session_id: session_id.clone(),
        },
    )
    .await;

    {
        let s = lock(state);
        let mut sid = lock(&s.current_send_session_id);
        *sid = session_id.clone();
    }

    // 接收方会话标识别名：对端发起取消时，ArkTS 侧 cancelReceived 处理会按该标识
    // 调用 nativeCancelTransferLocal；别名与发送键指向同一令牌，保证能中止本会话。
    // 本地取消始终使用发送键，此别名只用于兼容远端取消回调。
    if !session_id.is_empty() {
        let mut s = lock(state);
        s.active_transfers
            .insert(session_id.clone(), session_cancel.clone());
    }

    let mut cancelled = false;
    let mut failed_files: Vec<String> = Vec::new();
    // 因本地源文件打不开/读取失败而失败的文件：ArkTS 只对这些路径模式条目
    // 改用句柄回退重试，对端 HTTP 错误不得触发回退（否则对端重复收到请求）
    let mut source_failed_files: Vec<String> = Vec::new();
    let total_files = files.len();

    // 会话级 HTTP 客户端：进入逐文件循环前构造一次，会话内全部文件共用
    // 同一实例与连接池，消除逐文件重建 TCP 连接与慢启动。
    // 构造参数与原每文件构造完全一致（timeout 300s + 证书/指纹）。
    let (cert_pem, key_pem) = {
        let s = lock(state);
        (s.cert_pem.clone(), s.key_pem.clone())
    };
    let session_client = LsHttpClient::new(
        &key_pem,
        &cert_pem,
        LsHttpClientVersion::V2,
        target_fingerprint.clone(),
        Some(Duration::from_secs(300)),
    );

    for (idx, file) in files.iter().enumerate() {
        if session_cancel.is_cancelled() {
            log::debug!(
                "发送文件：文件 {}/{} 发送前已取消，中断循环",
                idx + 1,
                total_files
            );
            cancelled = true;
            break;
        }

        let file_id = file["fileId"].as_str().unwrap_or("");
        let file_path = file["filePath"].as_str().unwrap_or("");
        let file_fd = file["fd"]
            .as_i64()
            .and_then(|v| i32::try_from(v).ok())
            .unwrap_or(-1);
        let file_size = file["size"].as_u64().unwrap_or(0);

        let token = match file_tokens.get(file_id) {
            Some(t) => t.as_str().unwrap_or("").to_string(),
            None => {
                failed_files.push(file_id.to_string());
                continue;
            }
        };

        let upload_result = match &session_client {
            Ok(client) => {
                upload_file_with_cancel(
                    state,
                    client,
                    &target_ip,
                    target_port,
                    target_protocol,
                    &session_id,
                    file_id,
                    &token,
                    file_path,
                    file_fd,
                    file_size,
                    target_public_key.clone(),
                    &session_cancel,
                    &mut remaining_fds,
                )
                .await
            }
            // 会话客户端构造失败：全部文件计入 failed_files，与原每文件
            // 构造失败的表现一致（维持既有失败语义，不重试）
            Err(e) => Err(UploadFailure {
                error: adapt_client_error(e),
                source_read_failed: false,
            }),
        };
        match upload_result {
            Ok(()) => {}
            Err(failure) => {
                if session_cancel.is_cancelled() {
                    cancelled = true;
                    failed_files.push(file_id.to_string());
                    break;
                }
                log::warn!(
                    "发送文件：文件 {}/{} 上传失败 ({}): {}",
                    idx + 1,
                    total_files,
                    file_id,
                    failure.error
                );
                if failure.source_read_failed {
                    source_failed_files.push(file_id.to_string());
                }
                failed_files.push(file_id.to_string());
            }
        }
    }

    // 清理会话级取消键（prepare 与上传共用同一发送键，另清理接收方会话别名）
    cleanup_send_cancel_keys(state, &cancel_key, &session_id);

    // 关闭上传循环结束后仍未消费的 fd（取消中断/未轮到上传的文件）
    close_remaining_fds(&mut remaining_fds);

    let success = !cancelled && failed_files.is_empty();
    let error_json = if success {
        Value::Null
    } else if cancelled {
        json!({
            "kind": "cancelled",
            "message": "Transfer cancelled".to_string(),
        })
    } else {
        json!({
            "kind": "partialFailure",
            "message": format!("{} of {} files failed", failed_files.len(), files.len()),
        })
    };

    Ok(json!({
        "sessionId": session_id,
        "success": success,
        "failedFiles": failed_files,
        "sourceFailedFiles": source_failed_files,
        "error": error_json,
    })
    .to_string())
}

/// 以 pread 从文件头读取 fd，构造不依赖共享文件偏移的字节流。
///
/// 核心库的 `FileContent::Fd` 走顺序 read，多个发送会话复用同一暂存句柄的 dup 副本时
/// 会互相推进共享偏移；这里改用显式偏移的 pread，各会话都从 0 读，互不影响。
/// fd 所有权随任务移交，读毕或接收方结束（通道关闭）后由包装的 File 关闭。
///
/// 读取失败通过 `read_error_tx` 上报，上传侧据此中止请求，避免把截断内容
/// 当作完整文件发送。
#[cfg(unix)]
fn fd_pread_content(
    fd: i32,
    file_label: &str,
    read_error_tx: tokio::sync::oneshot::Sender<std::io::Error>,
) -> FileContent {
    // 预读上限 2 MiB/流（4 × 512 KiB），与上游核心库一致，
    // 避免多目标并发发送时每流 8 MiB 的内存放大。
    const CHANNEL_CAPACITY: usize = 4;
    let (tx, rx) = tokio::sync::mpsc::channel::<bytes::Bytes>(CHANNEL_CAPACITY);
    let label = file_label.to_string();
    // 后台阻塞读取：显式丢弃 JoinHandle，fd 所有权已由任务接管
    drop(tokio::task::spawn_blocking(move || {
        read_fd_into_channel(fd, label, tx, read_error_tx);
    }));
    FileContent::Stream(rx)
}

/// 以文件路径构造发送内容流（路径模式）。
///
/// 与核心库的 `FileContent::Path` 一样从路径读取，差别在于本地打开/读取失败经
/// `read_error_tx` 上报：该失败源自发送方自己的源文件，路径模式可改用句柄回退重试；
/// 对端返回 HTTP 错误（如保存目录无权限时的 500）则不能回退，否则对端会重复收到
/// 发送请求。
#[cfg(unix)]
fn path_stream_content(
    file_path: &str,
    read_error_tx: tokio::sync::oneshot::Sender<std::io::Error>,
) -> FileContent {
    const CHANNEL_CAPACITY: usize = 4;
    let (tx, rx) = tokio::sync::mpsc::channel::<bytes::Bytes>(CHANNEL_CAPACITY);
    let label = file_path.to_string();
    drop(tokio::task::spawn_blocking(move || {
        let opened = std::fs::File::open(&label);
        match opened {
            Ok(file) => read_file_into_channel(file, label, tx, read_error_tx),
            Err(e) => {
                log::error!("发送文件：按路径打开失败 file={label}: {e}");
                let _ = read_error_tx.send(e);
            }
        }
    }));
    FileContent::Stream(rx)
}

/// 从已接管所有权的 fd 以显式偏移（pread）读取并投递到通道；读失败时通过 `read_error_tx` 上报。
///
/// 生产环境仅在 Android / 鸿蒙使用（开发机上由路径分支复用同一读取实现）。
#[cfg(unix)]
fn read_fd_into_channel(
    fd: i32,
    label: String,
    tx: tokio::sync::mpsc::Sender<bytes::Bytes>,
    read_error_tx: tokio::sync::oneshot::Sender<std::io::Error>,
) {
    // SAFETY: fd 所有权由本任务接管；调用方已把该 fd 从剩余表移除，
    // 任务结束时 File drop 关闭，不会重复关闭。
    let file = unsafe { std::fs::File::from_raw_fd(fd) };
    read_file_into_channel(file, label, tx, read_error_tx);
}

/// 从已打开的文件以显式偏移读取并投递到通道；读失败时通过 `read_error_tx` 上报。
#[cfg(unix)]
fn read_file_into_channel(
    file: std::fs::File,
    label: String,
    tx: tokio::sync::mpsc::Sender<bytes::Bytes>,
    read_error_tx: tokio::sync::oneshot::Sender<std::io::Error>,
) {
    use std::os::unix::fs::FileExt;

    const READ_CHUNK: usize = 512 * 1024;
    let mut offset: u64 = 0;
    let mut buffer = bytes::BytesMut::with_capacity(READ_CHUNK);
    loop {
        buffer.resize(READ_CHUNK, 0);
        match file.read_at(&mut buffer[..], offset) {
            Ok(0) => break,
            Ok(n) => {
                offset += n as u64;
                buffer.truncate(n);
                if tx.blocking_send(buffer.split().freeze()).is_err() {
                    // 接收方（上传请求）已结束：正常提前退出
                    break;
                }
            }
            Err(e) => {
                log::error!("发送文件：pread 读取失败 file={label} offset={offset}: {e}");
                let _ = read_error_tx.send(e);
                break;
            }
        }
    }
    log::debug!("发送文件：pread 读取结束 file={label} 字节={offset}");
}

/// 单个文件上传的失败信息。
struct UploadFailure {
    /// 失败原因（向外传递的错误文本与事件日志使用）
    error: BridgeError,
    /// 是否源于本地源文件打开/读取失败。路径模式下该文件可改用句柄回退重试；
    /// 对端 HTTP 错误、网络中断等重试无意义，只会让对端重复收到发送请求。
    source_read_failed: bool,
}

/// 上传单个文件（使用会话级取消令牌与会话级 HTTP 客户端）。
///
/// `client` 由 `send_files` 会话级构造并传入，会话内复用同一连接池。
#[allow(clippy::too_many_arguments)]
async fn upload_file_with_cancel(
    state: &Mutex<BridgeState>,
    client: &LsHttpClient,
    target_ip: &str,
    target_port: u16,
    target_protocol: localsend::model::discovery::ProtocolType,
    session_id: &str,
    file_id: &str,
    token: &str,
    file_path: &str,
    fd: i32,
    file_size: u64,
    public_key: Option<String>,
    session_cancel: &tokio_util::sync::CancellationToken,
    remaining_fds: &mut HashMap<String, i32>,
) -> Result<(), UploadFailure> {
    {
        let s = lock(state);
        let mut sid = lock(&s.current_send_session_id);
        *sid = session_id.to_string();
    }

    // fd ≥ 0 时以调用方上报的大小为准（fd 无路径语义、无法走 std::fs::metadata），
    // 否则回退按沙箱路径 stat 获取大小
    let total_bytes = if fd >= 0 {
        file_size
    } else {
        std::fs::metadata(file_path).map(|m| m.len()).unwrap_or(0)
    };

    // fd ≥ 0：所有权在此移交读取任务，先从剩余表移除；取消/提前返回时由读取任务收尾，
    // 避免收尾路径重复关闭
    #[cfg(unix)]
    if fd >= 0 {
        remaining_fds.remove(file_id);
    }

    // fd ≥ 0：pread 从文件头读取（不依赖共享偏移，多个会话可并发复用同一暂存句柄）；
    // fd < 0：按路径读取。两条分支的本地读取失败都经 read_error_rx 上报，
    // 供上层区分「路径模式源文件不可读」与对端 HTTP 错误。
    #[cfg(unix)]
    let (content, read_error_rx) = if fd >= 0 {
        let (read_error_tx, read_error_rx) = tokio::sync::oneshot::channel();
        (
            fd_pread_content(fd, file_path, read_error_tx),
            read_error_rx,
        )
    } else {
        let (read_error_tx, read_error_rx) = tokio::sync::oneshot::channel();
        (path_stream_content(file_path, read_error_tx), read_error_rx)
    };
    #[cfg(not(unix))]
    let content = FileContent::Path(std::path::PathBuf::from(file_path));
    #[cfg(unix)]
    let mut source_read_failed = false;
    #[cfg(not(unix))]
    let source_read_failed = false;
    let cancel = session_cancel.clone();

    if cancel.is_cancelled() {
        return Err(UploadFailure {
            error: BridgeError::Upstream(anyhow::anyhow!("传输已在上传前取消")),
            source_read_failed: false,
        });
    }

    let event_tx = lock(state).event_tx.clone();
    let sid = session_id.to_string();
    let fid = file_id.to_string();
    let total = total_bytes;
    let throttle = std::sync::Arc::new(std::sync::Mutex::new(ProgressThrottle::new()));

    // 进度闭包：钳制上报不超过 total-1，100% 仅由上传成功后的最终事件报告。
    // UploadProgress 为可丢弃事件，直接 try_send（同步，不阻塞上传循环）。
    let event_tx_progress = event_tx.clone();
    let sid_progress = sid.clone();
    let fid_progress = fid.clone();
    let throttle_ref = throttle.clone();
    let progress = move |sent: u64| {
        let reported = if total > 0 { sent.min(total - 1) } else { 0 };
        let should_update = lock(&throttle_ref).allow(Instant::now());
        if should_update || sent >= total {
            if let Some(tx) = &event_tx_progress {
                let progress = if total > 0 {
                    reported as f64 / total as f64
                } else {
                    0.0
                };
                let _ = tx.try_send(BridgeEvent::UploadProgress {
                    session_id: sid_progress.clone(),
                    file_id: fid_progress.clone(),
                    direction: "send".to_string(),
                    progress,
                    speed: 0.0,
                });
            }
        }
    };

    // 非句柄平台未消费该表，显式标记已考虑，避免未使用告警
    #[cfg(not(unix))]
    let _ = remaining_fds;

    let upload = client.upload(
        target_protocol,
        target_ip,
        target_port,
        public_key,
        session_id,
        file_id,
        token,
        content,
        progress,
        cancel,
    );

    #[cfg(unix)]
    let result = tokio::select! {
        // 本地读取失败优先：两者同时就绪时不得按对端错误收口，
        // 否则路径模式可能漏判源文件不可读而失去句柄回退
        biased;
        // 读取失败：丢弃上传 future，连接随之中止，避免接收方
        // 把截断内容当作完整文件。该失败来自本地源文件，
        // 路径模式下可改用句柄回退重试。
        Ok(read_error) = read_error_rx => {
            source_read_failed = true;
            Err(ClientError::Other(
                anyhow::anyhow!("读取文件失败: {read_error}"),
            ))
        }
        res = upload => res,
    };
    #[cfg(not(unix))]
    let result = upload.await;

    // 上传成功：推送 100% 进度 + 完成（关键事件用 send）
    match result {
        Ok(_) => {
            send_event(
                &event_tx,
                BridgeEvent::UploadProgress {
                    session_id: sid.clone(),
                    file_id: fid.clone(),
                    direction: "send".to_string(),
                    progress: 1.0,
                    speed: 0.0,
                },
            )
            .await;
            Ok(())
        }
        Err(e) => {
            let msg = format!("{e}");
            // 用户主动取消时上传 future 以 Cancelled 结束，属预期路径：
            // 不发 Error 事件，避免取消操作被记录为原生错误。
            if !session_cancel.is_cancelled() {
                send_event(
                    &event_tx,
                    BridgeEvent::Error {
                        context: format!("upload:{session_id}:{file_id}"),
                        message: msg.clone(),
                    },
                )
                .await;
            }
            Err(UploadFailure {
                error: BridgeError::Upstream(anyhow::anyhow!("{msg}")),
                source_read_failed,
            })
        }
    }
}

// ── 远程取消 ────────────────────────────────────────────────────────────

/// 向远端发送取消请求。
pub async fn cancel_transfer_remote(
    state: &Mutex<BridgeState>,
    target_json: &str,
    session_id: &str,
) -> Result<(), BridgeError> {
    let target: Value = serde_json::from_str(target_json)
        .map_err(|e| BridgeError::InvalidArgument(format!("目标 JSON 解析失败: {e}")))?;
    // ip/port 为必填字段：设备 DTO 恒有值，缺失说明调用方传参错误
    let target_ip = config::req_str_field(&target, "ip")?;
    let target_port = config::req_u16_field(&target, "port")?;
    let target_protocol = identity::parse_protocol(target["protocol"].as_str().unwrap_or("https"));

    let (cert_pem, key_pem) = {
        let s = lock(state);
        (s.cert_pem.clone(), s.key_pem.clone())
    };

    let client = LsHttpClient::new(
        &key_pem,
        &cert_pem,
        LsHttpClientVersion::V2,
        None,
        Some(Duration::from_secs(5)),
    )
    .map_err(|e| adapt_client_error(&e))?;

    client
        .cancel(target_protocol, &target_ip, target_port, session_id)
        .await
        .map_err(|e| adapt_client_error(&e))?;

    Ok(())
}

/// 本地取消：触发指定取消键的 CancellationToken（不向远端发请求）。
///
/// 局域网发送以调用方生成、随 `send_files` 下传的 sendKey 为键；
/// 接收等场景以会话标识为键。并发发送下不同会话的键互不相同。
/// MTA 接收下载的令牌登记在 `mta_receive_transfers`，这里一并查找。
pub fn cancel_transfer(state: &BridgeState, session_id: &str) {
    if let Some(cancel) = state.active_transfers.get(session_id) {
        log::debug!("取消：触发取消 session={}", session_id);
        cancel.cancel();
    } else if let Some(cancel) = state.mta_receive_transfers.get(session_id) {
        log::debug!("取消：触发取消 MTA 接收 task={}", session_id);
        cancel.cancel();
    } else {
        log::debug!("取消：无取消令牌记录 session={}", session_id);
    }
}

// ── 发现注册（支持 mTLS）────────────────────────────────────────

/// 通过 HTTP/HTTPS 向远程设备注册本设备（支持 mTLS）。
#[allow(clippy::too_many_arguments)]
pub async fn register_device(
    state: &Mutex<BridgeState>,
    target_ip: &str,
    target_port: u16,
    our_alias: &str,
    our_fingerprint: &str,
    our_protocol: &str,
    our_device_model: &str,
    our_device_type: &str,
    our_port: u16,
    _our_ip: &str,
) -> Result<String, BridgeError> {
    let (cert_pem, key_pem) = {
        let s = lock(state);
        (s.cert_pem.clone(), s.key_pem.clone())
    };

    let protocol_enum = identity::parse_protocol(our_protocol);

    let payload = RegisterDto {
        alias: our_alias.to_string(),
        version: PROTOCOL_VERSION_V2.to_string(),
        device_model: if our_device_model.is_empty() {
            None
        } else {
            Some(our_device_model.to_string())
        },
        device_type: Some(identity::parse_device_type(our_device_type)),
        token: our_fingerprint.to_string(),
        port: our_port,
        protocol: protocol_enum,
        has_web_interface: false,
    };

    // 优先 our_protocol，再回退到另一种
    let protocols_to_try: Vec<localsend::model::discovery::ProtocolType> = match protocol_enum {
        localsend::model::discovery::ProtocolType::Https => vec![
            localsend::model::discovery::ProtocolType::Https,
            localsend::model::discovery::ProtocolType::Http,
        ],
        localsend::model::discovery::ProtocolType::Http => vec![
            localsend::model::discovery::ProtocolType::Http,
            localsend::model::discovery::ProtocolType::Https,
        ],
    };

    let client = LsHttpClient::new(
        &key_pem,
        &cert_pem,
        LsHttpClientVersion::V2,
        None,
        Some(Duration::from_secs(5)),
    )
    .map_err(|e| BridgeError::Upstream(anyhow::anyhow!("客户端创建失败: {e:#}")))?;

    let mut last_error = String::from("No protocol attempted");

    for proto in &protocols_to_try {
        match client
            .register(*proto, target_ip, target_port, payload.clone())
            .await
        {
            Ok(result) => {
                let resp = result.body;
                let resp_protocol = proto.as_str();
                let cert_fp = result.cert_fingerprint.unwrap_or_default();
                let pub_key = result.public_key.unwrap_or_default();
                let ret = json!({
                    "alias": resp.alias,
                    "version": resp.version,
                    "deviceModel": resp.device_model.unwrap_or_default(),
                    "deviceType": identity::device_type_to_string(
                        &resp.device_type.unwrap_or(DeviceType::Desktop),
                    ),
                    "fingerprint": resp.token,
                    "protocol": resp_protocol,
                    "certFingerprint": cert_fp,
                    "publicKey": pub_key,
                });
                log::info!("注册成功：{}", resp.alias);
                log::debug!(
                    "注册详情：{} 位于 {}:{} 经由 {}",
                    resp.alias,
                    target_ip,
                    target_port,
                    resp_protocol
                );
                return Ok(ret.to_string());
            }
            Err(e) => {
                last_error =
                    format!("{proto:?} register to {target_ip}:{target_port} failed: {e:#}");
                log::debug!("注册失败：{last_error}");
                continue;
            }
        }
    }

    Err(BridgeError::Upstream(anyhow::anyhow!(
        "Register failed to {target_ip}:{target_port}: {last_error}"
    )))
}

// ── 客户端信息 ──────────────────────────────────────────────────────────

/// 从远程设备获取设备信息（GET /api/localsend/v2/info）。
pub async fn client_info(
    state: &Mutex<BridgeState>,
    protocol: localsend::model::discovery::ProtocolType,
    ip: &str,
    port: u16,
) -> Result<String, BridgeError> {
    let (cert_pem, key_pem) = {
        let s = lock(state);
        (s.cert_pem.clone(), s.key_pem.clone())
    };

    let client = LsHttpClientV2::try_new(&key_pem, &cert_pem, None, Some(Duration::from_secs(5)))
        .map_err(|e| adapt_client_error(&e))?;

    let resp = client
        .info(protocol, ip, port)
        .await
        .map_err(|e| adapt_client_error(&e))?;

    let ret = json!({
        "alias": resp.alias,
        "version": resp.version,
        "deviceModel": resp.device_model.unwrap_or_default(),
        "deviceType": resp.device_type.as_ref().map(identity::device_type_to_string).unwrap_or("desktop"),
        "fingerprint": resp.fingerprint,
        "download": resp.download,
        "protocol": protocol.as_str(),
    });
    Ok(ret.to_string())
}

// ── 单元测试 ────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::state::BridgeState;

    /// 目录 fd 的 `read_at` 返回 EISDIR，用于覆盖读取失败的上报路径。
    #[cfg(unix)]
    #[tokio::test]
    async fn test_fd_read_error_is_reported() {
        use std::os::fd::IntoRawFd;

        let dir = std::fs::File::open(std::env::temp_dir()).unwrap();
        let (tx, _rx) = tokio::sync::mpsc::channel(4);
        let (error_tx, error_rx) = tokio::sync::oneshot::channel();
        read_fd_into_channel(dir.into_raw_fd(), "dir".to_string(), tx, error_tx);

        let error = error_rx.await.expect("读取失败必须上报");
        assert!(error.raw_os_error().is_some());
    }

    /// 正常读到 EOF 后关闭错误通道，上传侧不会收到误报。
    #[cfg(unix)]
    #[tokio::test]
    async fn test_fd_read_success_reports_no_error() {
        use std::os::fd::IntoRawFd;

        let path = std::env::temp_dir().join(format!("handysend-fd-{}", uuid::Uuid::new_v4()));
        std::fs::write(&path, b"hello").unwrap();
        let file = std::fs::File::open(&path).unwrap();
        let (tx, mut rx) = tokio::sync::mpsc::channel(4);
        let (error_tx, error_rx) = tokio::sync::oneshot::channel();
        let reader = tokio::task::spawn_blocking(move || {
            read_fd_into_channel(file.into_raw_fd(), "test".to_string(), tx, error_tx);
        });

        let mut content = Vec::new();
        while let Some(chunk) = rx.recv().await {
            content.extend_from_slice(&chunk);
        }
        reader.await.unwrap();
        let _ = std::fs::remove_file(&path);

        assert_eq!(content, b"hello");
        assert!(error_rx.await.is_err(), "正常结束不应上报读取错误");
    }

    #[test]
    fn test_cancel_transfer_existing_session() {
        let mut state = BridgeState::new();
        let cancel = tokio_util::sync::CancellationToken::new();
        state
            .active_transfers
            .insert("session-1".to_string(), cancel.clone());
        cancel_transfer(&state, "session-1");
        assert!(cancel.is_cancelled());
    }

    #[test]
    fn test_cancel_transfer_mta_receive() {
        let mut state = BridgeState::new();
        let cancel = tokio_util::sync::CancellationToken::new();
        state
            .mta_receive_transfers
            .insert("mta-task-1".to_string(), cancel.clone());
        cancel_transfer(&state, "mta-task-1");
        assert!(cancel.is_cancelled());
    }

    #[test]
    fn test_cancel_transfer_nonexistent_session() {
        let state = BridgeState::new();
        // 不应 panic
        cancel_transfer(&state, "nonexistent");
    }

    #[test]
    fn test_cancel_transfer_cancels_only_given_send_key() {
        let mut state = BridgeState::new();
        let first = tokio_util::sync::CancellationToken::new();
        let second = tokio_util::sync::CancellationToken::new();
        state
            .active_transfers
            .insert("send_first".to_string(), first.clone());
        state
            .active_transfers
            .insert("send_second".to_string(), second.clone());

        cancel_transfer(&state, "send_first");

        assert!(first.is_cancelled());
        assert!(!second.is_cancelled(), "并发发送的其他会话不应被取消");
    }

    #[test]
    fn test_cleanup_send_cancel_keys_removes_alias() {
        let state = Mutex::new(BridgeState::new());
        let token = tokio_util::sync::CancellationToken::new();
        {
            let mut s = state.lock().unwrap();
            s.active_transfers
                .insert("send_key".to_string(), token.clone());
            s.active_transfers.insert("recv-session".to_string(), token);
        }

        cleanup_send_cancel_keys(&state, "send_key", "recv-session");

        assert!(
            state.lock().unwrap().active_transfers.is_empty(),
            "发送键与接收方会话别名应一并清理"
        );
    }

    #[test]
    fn test_prepare_send_invalid_files_json() {
        let state = Mutex::new(BridgeState::new());
        let result = tokio::runtime::Runtime::new().unwrap().block_on(async {
            prepare_send(
                &state,
                "192.168.1.5",
                53317,
                localsend::model::discovery::ProtocolType::Http,
                "not json",
                None,
                None,
                None,
                tokio_util::sync::CancellationToken::new(),
            )
            .await
        });
        assert!(matches!(result, Err(BridgeError::InvalidArgument(_))));
    }

    #[test]
    fn test_send_files_prepare_failure_cleans_cancel_key() {
        let state = Mutex::new(BridgeState::new());
        // 生成临时身份，使 LsHttpClient 构造成功、走到真实网络阶段
        identity::init_with_persisted_identity(
            &state,
            "test".to_string(),
            DeviceType::Headless,
            "",
        )
        .unwrap();

        // 连接本机保留端口必然被拒，触发 prepare 失败路径
        let result = tokio::runtime::Runtime::new().unwrap().block_on(async {
            send_files(
                &state,
                r#"{"ip":"127.0.0.1","port":1,"protocol":"http"}"#,
                "alias",
                "[]",
                "send_test_failure",
            )
            .await
        });
        assert!(result.is_ok(), "prepare 失败应以结构化结果返回");
        let value: Value = serde_json::from_str(&result.unwrap()).unwrap();
        assert_eq!(value["success"], false);

        let s = state.lock().unwrap();
        assert!(
            s.active_transfers.is_empty(),
            "prepare 失败后本会话取消键应被清理"
        );
        let sid = s.current_send_session_id.lock().unwrap();
        assert!(
            sid.is_empty(),
            "prepare 失败后 current_send_session_id 应回复位"
        );
    }

    #[test]
    fn test_send_files_invalid_target_json() {
        let state = Mutex::new(BridgeState::new());
        let result = tokio::runtime::Runtime::new().unwrap().block_on(async {
            send_files(&state, "not json", "alias", "[]", "send_invalid").await
        });
        assert!(matches!(result, Err(BridgeError::InvalidArgument(_))));
    }

    #[test]
    fn test_register_device_invalid_protocol_falls_back() {
        let state = Mutex::new(BridgeState::new());
        // 未初始化身份时创建客户端失败 → Upstream 错误
        let result = tokio::runtime::Runtime::new().unwrap().block_on(async {
            register_device(
                &state,
                "192.168.1.5",
                53317,
                "alias",
                "fp",
                "https",
                "model",
                "mobile",
                53317,
                "192.168.1.1",
            )
            .await
        });
        assert!(result.is_err());
    }

    #[test]
    fn test_cancel_transfer_remote_invalid_target() {
        let state = Mutex::new(BridgeState::new());
        let result = tokio::runtime::Runtime::new()
            .unwrap()
            .block_on(async { cancel_transfer_remote(&state, "not json", "sess").await });
        assert!(matches!(result, Err(BridgeError::InvalidArgument(_))));
    }

    #[test]
    fn test_metadata_from_json_present() {
        // Unix 毫秒 → RFC 3339；1600000000000ms = 2020-09-13T12:26:40Z
        let file = json!({
            "fileId": "f1",
            "fileName": "photo.jpg",
            "lastModified": 1_600_000_000_000i64,
        });
        let metadata = metadata_from_json(&file).expect("应从 lastModified 构造元数据");
        assert_eq!(metadata.modified.as_deref(), Some("2020-09-13T12:26:40Z"));
        assert!(metadata.accessed.is_none());
    }

    #[test]
    fn test_metadata_from_json_absent_is_none() {
        let file = json!({ "fileId": "f1", "fileName": "photo.jpg" });
        assert!(metadata_from_json(&file).is_none());
    }

    #[test]
    fn test_metadata_from_json_out_of_range_is_none() {
        // 超出可表示范围的毫秒值应回退为缺省（不填 metadata）
        let file = json!({ "fileId": "f1", "lastModified": i64::MAX });
        assert!(metadata_from_json(&file).is_none());
    }
}
