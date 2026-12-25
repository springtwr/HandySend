//! 配置矩阵测试——验证设置开关（HTTPS/PIN/校验和）与发送模式下的传输成败，
//! 覆盖多接收者/多文件、失败回退、文本消息仅预览（204）、进度、取消、
//! 协议安全边界等 happy path 之外的参数化行为。
//!
//! 与 server_flow.rs（链路畅通）互补：本文件专注"开关打开/关闭后成败语义"。

#![cfg(test)]

use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::StreamExt;
use serde_json::json;

use localsend::http::client::{ClientError, LsHttpClientV2};
use localsend::http::dto_v2::PrepareUploadRequestDtoV2;
use localsend::model::discovery::{DeviceType, ProtocolType, PROTOCOL_VERSION_V2};
use localsend::model::transfer::FileDto;

use handysend_core::bridge::client;
use handysend_core::bridge::event::{BridgeEvent, SessionEndReason};
use handysend_core::bridge::identity;
use handysend_core::bridge::server;
use handysend_core::bridge::state::BridgeState;

/// 从事件流中等待下一个匹配谓词的桥接事件。
async fn wait_for_event(
    event_rx: &mut tokio::sync::mpsc::Receiver<BridgeEvent>,
    predicate: impl Fn(&BridgeEvent) -> bool,
) -> BridgeEvent {
    loop {
        let event = event_rx.recv().await.expect("事件流已关闭，等待事件失败");
        if predicate(&event) {
            return event;
        }
    }
}

/// 构造一个带 event_tx 的 BridgeState。
fn new_state_with_event_tx() -> (
    Arc<Mutex<BridgeState>>,
    tokio::sync::mpsc::Receiver<BridgeEvent>,
) {
    let (event_tx, event_rx) = tokio::sync::mpsc::channel::<BridgeEvent>(64);
    let state = Arc::new(Mutex::new(BridgeState::new()));
    state.lock().unwrap().event_tx = Some(event_tx);
    (state, event_rx)
}

/// 初始化身份（生成自签名证书与指纹）。
fn init_identity(state: &Arc<Mutex<BridgeState>>, tag: &str) {
    identity::init_with_persisted_identity(state, format!("Server-{tag}"), DeviceType::Mobile, "")
        .unwrap();
}

fn sender_info() -> localsend::http::dto_v2::RegisterDtoV2 {
    localsend::http::dto_v2::RegisterDtoV2 {
        alias: "Matrix-Sender".to_string(),
        version: PROTOCOL_VERSION_V2.to_string(),
        device_model: Some("HarmonyOS".to_string()),
        device_type: None,
        fingerprint: "matrix-sender-fp".to_string(),
        port: 53317,
        protocol: ProtocolType::Http,
        download: false,
    }
}

/// 构造文件 DTO（sha256 可指定，用于校验和矩阵）。
fn file_dto(id: &str, name: &str, size: u64, sha256: Option<String>) -> FileDto {
    FileDto {
        id: id.to_string(),
        file_name: name.to_string(),
        size,
        file_type: "application/octet-stream".to_string(),
        sha256,
        preview: None,
        metadata: None,
    }
}

fn prepare_upload_request(files: &[FileDto]) -> PrepareUploadRequestDtoV2 {
    PrepareUploadRequestDtoV2 {
        info: sender_info(),
        files: files
            .iter()
            .map(|file| (file.id.clone(), file.clone()))
            .collect(),
    }
}

/// 读取 state 中身份材料（证书/私钥/指纹）。
fn identity_materials(state: &Arc<Mutex<BridgeState>>) -> (String, String, String) {
    let s = state.lock().unwrap();
    (s.cert_pem.clone(), s.key_pem.clone(), s.fingerprint.clone())
}

/// 上传文件内容并返回上传结果。
async fn upload_content(
    client: &LsHttpClientV2,
    port: u16,
    protocol: ProtocolType,
    session_id: &str,
    file_id: &str,
    token: &str,
    content: &[u8],
) -> Result<(), ClientError> {
    let (tx, rx) = tokio::sync::mpsc::channel::<bytes::Bytes>(4);
    let tx_for_send = tx.clone();
    let bytes = content.to_vec();
    tokio::spawn(async move {
        for chunk in bytes.chunks(16) {
            if tx_for_send
                .send(bytes::Bytes::copy_from_slice(chunk))
                .await
                .is_err()
            {
                break;
            }
        }
    });
    drop(tx);
    let body = localsend::reqwest::Body::wrap_stream(
        tokio_stream::wrappers::ReceiverStream::new(rx)
            .map(move |chunk: bytes::Bytes| Ok::<bytes::Bytes, std::io::Error>(chunk)),
    );
    client
        .upload(
            protocol,
            "127.0.0.1",
            port,
            None,
            session_id,
            file_id,
            token,
            body,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
}

/// 统一 prepare 模式：prepare-upload 在后台 task 执行（服务器等 decision），
/// 主流程从事件流收 PrepareUpload 后 accept_transfer，最后取回 task 结果。
/// 返回 (client, session_id, token)。
async fn prepare_in_background_and_accept(
    state: &Arc<Mutex<BridgeState>>,
    event_rx: &mut tokio::sync::mpsc::Receiver<BridgeEvent>,
    port: u16,
    protocol: ProtocolType,
    file_id: &str,
    files: &[FileDto],
    pin: Option<&str>,
    target_dir: Option<&std::path::Path>,
) -> (LsHttpClientV2, String, String) {
    let (cert, key, fp) = identity_materials(state);
    let client = LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10)))
        .expect("客户端创建失败");
    let prepare_client = LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10)))
        .expect("prepare 客户端创建失败");
    // 克隆进后台 task（spawn 要求 'static）
    let files_owned: Vec<FileDto> = files.to_vec();
    let pin_owned: Option<String> = pin.map(|s| s.to_string());
    let is_https = protocol == ProtocolType::Https;

    let prepare_task = tokio::spawn(async move {
        let mut request = prepare_upload_request(&files_owned);
        // TLS 下声明的指纹必须与客户端证书一致
        if is_https {
            request.info.fingerprint = fp;
        }
        prepare_client
            .prepare_upload(
                protocol,
                "127.0.0.1",
                port,
                None,
                request,
                pin_owned.as_deref(),
                tokio_util::sync::CancellationToken::new(),
            )
            .await
    });

    // 服务器收到 PrepareUpload 事件后等待 decision——先 accept 再取 task 结果
    let prepare_event =
        wait_for_event(event_rx, |e| matches!(e, BridgeEvent::PrepareUpload { .. })).await;
    let session_id = match &prepare_event {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    if let Some(dir) = target_dir {
        for file in files {
            super::register_recv_target(state, &session_id, &file.id, &dir.join(&file.file_name));
        }
    }
    server::accept_transfer(state, &session_id, &[file_id.to_string()])
        .expect("accept_transfer 失败");

    let result = prepare_task
        .await
        .expect("prepare 任务异常")
        .expect("prepare-upload 失败");
    let session_id = result
        .response
        .as_ref()
        .expect("应返回会话")
        .session_id
        .clone();
    let token = result.response.as_ref().unwrap().files[file_id].clone();
    (client, session_id, token)
}

// ── HTTPS 开关：开启后使用 TLS + 指纹校验的完整传输 ───────────────

#[tokio::test]
async fn test_https_transfer_succeeds() {
    let (state, mut event_rx) = new_state_with_event_tx();
    init_identity(&state, "https");
    // 接收目录（避免上传文件写入测试运行目录）
    let save_dir = format!("{}/handysend-https/", std::env::temp_dir().display());
    std::fs::create_dir_all(&save_dir).unwrap();
    {
        let mut s = state.lock().unwrap();
        s.save_dir = save_dir.clone();
    }

    // use_https=true：服务器用 state 身份证书提供 TLS
    let port = server::start_server(state.clone(), 0, true, true, None, None)
        .await
        .expect("HTTPS 服务器启动失败");
    let _ = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::ServerStarted { .. })
    })
    .await;

    // 客户端：同一身份对 + 期望指纹（回环 mTLS）
    let (_cert, _key, _fp) = identity_materials(&state);

    let content = b"https hello".to_vec();
    let files = vec![file_dto("f-https", "https.txt", content.len() as u64, None)];

    // prepare 后台 + 主流程 accept（HTTPS + 指纹校验）
    let (upload_client, session_id, token) = prepare_in_background_and_accept(
        &state,
        &mut event_rx,
        port,
        ProtocolType::Https,
        "f-https",
        &files,
        None,
        Some(std::path::Path::new(&save_dir)),
    )
    .await;

    upload_content(
        &upload_client,
        port,
        ProtocolType::Https,
        &session_id,
        "f-https",
        &token,
        &content,
    )
    .await
    .expect("HTTPS 上传应成功");

    let saved_path = std::path::Path::new(&save_dir).join("https.txt");
    assert_eq!(
        std::fs::read(&saved_path).expect("HTTPS 上传文件应落盘"),
        content
    );

    let end = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::SessionEnd { .. })
    })
    .await;
    assert!(matches!(
        end,
        BridgeEvent::SessionEnd {
            reason: SessionEndReason::Finished,
            ..
        }
    ));
    server::stop_server(&state);
    let _ = std::fs::remove_dir_all(&save_dir);
}

// ── PIN 开关：开启后无/错/对 pin 的成败矩阵 ─────────────────────

#[tokio::test]
async fn test_pin_matrix() {
    // 服务器开启 PIN "1234"
    let (state, mut event_rx) = new_state_with_event_tx();
    init_identity(&state, "pin");
    let port = server::start_server(
        state.clone(),
        0,
        false,
        true,
        Some("1234".to_string()),
        None,
    )
    .await
    .expect("服务器启动失败");

    let (cert, key, _fp) = identity_materials(&state);
    let files = vec![file_dto("f-pin", "pin.txt", 10, None)];

    // 无 pin → 401（PIN required）
    let client_no_pin =
        LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(5))).unwrap();
    let no_pin_result = client_no_pin
        .prepare_upload(
            ProtocolType::Http,
            "127.0.0.1",
            port,
            None,
            prepare_upload_request(&files),
            None,
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
    assert!(no_pin_result.is_err(), "无 pin 应被拒绝（401）");

    // 错 pin → 被拒绝
    let client_wrong =
        LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(5))).unwrap();
    let wrong_result = client_wrong
        .prepare_upload(
            ProtocolType::Http,
            "127.0.0.1",
            port,
            None,
            prepare_upload_request(&files),
            Some("9999"),
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
    assert!(wrong_result.is_err(), "错误 pin 应被拒绝");

    // 正确 pin → 成功建立会话（prepare 后台 + 主流程 accept）
    let (client_ok, _session_id, _token) = prepare_in_background_and_accept(
        &state,
        &mut event_rx,
        port,
        ProtocolType::Http,
        "f-pin",
        &files,
        Some("1234"),
        None,
    )
    .await;
    drop(client_ok);
    server::stop_server(&state);
}

// ── 校验和开关：verifyChecksums 开/关 + sha256 匹配/不匹配的成败 ──

/// 执行一次"prepare→accept→上传"完整流程，返回上传结果。
async fn run_transfer(
    state: &Arc<Mutex<BridgeState>>,
    event_rx: &mut tokio::sync::mpsc::Receiver<BridgeEvent>,
    port: u16,
    file_id: &str,
    file_name: &str,
    content: &[u8],
    sha256: Option<String>,
    save_dir: &std::path::Path,
) -> Result<(), ClientError> {
    let files = vec![file_dto(file_id, file_name, content.len() as u64, sha256)];
    let (client, session_id, token) = prepare_in_background_and_accept(
        state,
        event_rx,
        port,
        ProtocolType::Http,
        file_id,
        &files,
        None,
        Some(save_dir),
    )
    .await;
    upload_content(
        &client,
        port,
        ProtocolType::Http,
        &session_id,
        file_id,
        &token,
        content,
    )
    .await
}

#[tokio::test]
async fn test_verify_checksums_matrix() {
    use sha2::{Digest, Sha256};
    let content = b"checksum test content".to_vec();
    let real_sha = Sha256::digest(&content)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();

    // 1) verifyChecksums=true + sha256 与内容一致 → 成功
    let (state1, mut rx1) = new_state_with_event_tx();
    init_identity(&state1, "cs-on");
    let save_dir1 = format!("{}/handysend-cs-on/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir1);
    std::fs::create_dir_all(&save_dir1).unwrap();
    state1.lock().unwrap().save_dir = save_dir1.clone();
    let port1 = server::start_server(state1.clone(), 0, false, true, None, None)
        .await
        .expect("服务器启动失败");
    let ok = run_transfer(
        &state1,
        &mut rx1,
        port1,
        "f-cs-ok",
        "ok.txt",
        &content,
        Some(real_sha.clone()),
        std::path::Path::new(&save_dir1),
    )
    .await;
    assert!(ok.is_ok(), "开启校验且 sha256 一致时应成功: {:?}", ok.err());
    assert_eq!(
        std::fs::read(std::path::Path::new(&save_dir1).join("ok.txt")).unwrap(),
        content
    );
    server::stop_server(&state1);
    let _ = std::fs::remove_dir_all(&save_dir1);

    // 2) verifyChecksums=true + sha256 与内容不一致 → 失败（422 Checksum mismatch）
    let (state2, mut rx2) = new_state_with_event_tx();
    init_identity(&state2, "cs-bad");
    let save_dir2 = format!("{}/handysend-cs-bad/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir2);
    std::fs::create_dir_all(&save_dir2).unwrap();
    state2.lock().unwrap().save_dir = save_dir2.clone();
    let port2 = server::start_server(state2.clone(), 0, false, true, None, None)
        .await
        .expect("服务器启动失败");
    let bad = run_transfer(
        &state2,
        &mut rx2,
        port2,
        "f-cs-bad",
        "bad.txt",
        &content,
        Some("deadbeef".to_string()),
        std::path::Path::new(&save_dir2),
    )
    .await;
    assert!(bad.is_err(), "开启校验且 sha256 不一致时应失败: {:?}", bad);
    assert!(
        !std::path::Path::new(&save_dir2).join("bad.txt").exists(),
        "校验和不匹配不得提交最终文件"
    );
    server::stop_server(&state2);
    let _ = std::fs::remove_dir_all(&save_dir2);

    // 3) verifyChecksums=false + 无 sha256 → 成功
    let (state3, mut rx3) = new_state_with_event_tx();
    init_identity(&state3, "cs-off");
    let save_dir3 = format!("{}/handysend-cs-off/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir3);
    std::fs::create_dir_all(&save_dir3).unwrap();
    state3.lock().unwrap().save_dir = save_dir3.clone();
    let port3 = server::start_server(state3.clone(), 0, false, false, None, None)
        .await
        .expect("服务器启动失败");
    let off = run_transfer(
        &state3,
        &mut rx3,
        port3,
        "f-cs-off",
        "off.txt",
        &content,
        None,
        std::path::Path::new(&save_dir3),
    )
    .await;
    assert!(off.is_ok(), "关闭校验且无 sha256 时应成功: {:?}", off.err());
    assert_eq!(
        std::fs::read(std::path::Path::new(&save_dir3).join("off.txt")).unwrap(),
        content
    );
    server::stop_server(&state3);
    let _ = std::fs::remove_dir_all(&save_dir3);

    // 4) verifyChecksums=true + 空文件 + 空内容 SHA-256 → 成功
    let (state4, mut rx4) = new_state_with_event_tx();
    init_identity(&state4, "cs-empty");
    let save_dir4 = format!("{}/handysend-cs-empty/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir4);
    std::fs::create_dir_all(&save_dir4).unwrap();
    state4.lock().unwrap().save_dir = save_dir4.clone();
    let port4 = server::start_server(state4.clone(), 0, false, true, None, None)
        .await
        .expect("服务器启动失败");
    let empty_sha = Sha256::digest(b"")
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let empty = run_transfer(
        &state4,
        &mut rx4,
        port4,
        "f-cs-empty",
        "empty.txt",
        b"",
        Some(empty_sha),
        std::path::Path::new(&save_dir4),
    )
    .await;
    assert!(empty.is_ok(), "空文件校验应成功: {:?}", empty.err());
    assert_eq!(
        std::fs::metadata(std::path::Path::new(&save_dir4).join("empty.txt"))
            .unwrap()
            .len(),
        0
    );
    server::stop_server(&state4);
    let _ = std::fs::remove_dir_all(&save_dir4);
}

// ── 提交（rename）失败：发送方不得收到成功，接收方不得上报 100% ──

#[tokio::test]
async fn test_rename_failure_reports_error_and_no_completion() {
    let (state, mut event_rx) = new_state_with_event_tx();
    init_identity(&state, "rename-fail");
    let save_dir = format!("{}/handysend-rename-fail/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir);
    std::fs::create_dir_all(&save_dir).unwrap();
    state.lock().unwrap().save_dir = save_dir.clone();
    let port = server::start_server(state.clone(), 0, false, true, None, None)
        .await
        .expect("服务器启动失败");

    let content = b"rename failure e2e".to_vec();
    let files = vec![file_dto("f-ren", "rename.txt", content.len() as u64, None)];
    let (cert, key, _fp) = identity_materials(&state);
    let prepare_client =
        LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10))).unwrap();
    let files_for_prepare = files.clone();
    let prepare_task = tokio::spawn(async move {
        prepare_client
            .prepare_upload(
                ProtocolType::Http,
                "127.0.0.1",
                port,
                None,
                prepare_upload_request(&files_for_prepare),
                None,
                tokio_util::sync::CancellationToken::new(),
            )
            .await
    });
    let prepare_event = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::PrepareUpload { .. })
    })
    .await;
    let session_id = match &prepare_event {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    let final_path = std::path::Path::new(&save_dir).join("rename.txt");
    super::register_recv_target(&state, &session_id, "f-ren", &final_path);
    // 最终路径被非空目录占用：提交 rename 必须失败
    std::fs::create_dir(&final_path).unwrap();
    std::fs::write(final_path.join("occupied"), b"x").unwrap();
    server::accept_transfer(&state, &session_id, &["f-ren".to_string()]).unwrap();

    let result = prepare_task
        .await
        .expect("prepare 异常")
        .expect("prepare 失败");
    let session_id = result.response.as_ref().unwrap().session_id.clone();
    let token = result.response.as_ref().unwrap().files["f-ren"].clone();
    let client = LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10))).unwrap();
    let upload_result = upload_content(
        &client,
        port,
        ProtocolType::Http,
        &session_id,
        "f-ren",
        &token,
        &content,
    )
    .await;
    assert!(
        upload_result.is_err(),
        "提交失败时发送方不得收到成功响应: {upload_result:?}"
    );
    // 接收方事件流中不得出现 100% 完成事件
    let mut progressed = Vec::new();
    while let Ok(event) = event_rx.try_recv() {
        if let BridgeEvent::UploadProgress { progress, .. } = event {
            progressed.push(progress);
        }
    }
    assert!(
        progressed.iter().all(|p| *p < 1.0),
        "提交失败不得上报 100%: {progressed:?}"
    );
    assert!(final_path.is_dir(), "最终路径原目录不应被覆盖");
    assert_eq!(std::fs::read(final_path.join("occupied")).unwrap(), b"x");
    let temp_path = handysend_core::bridge::temp_workspace::temp_path_for(
        &final_path,
        handysend_core::bridge::temp_workspace::TEMP_SUBDIR_LOCAL_SEND,
    );
    assert_eq!(
        std::fs::read(&temp_path).unwrap(),
        content,
        "提交失败时临时文件保留完整内容供上层清理"
    );

    server::stop_server(&state);
    let _ = std::fs::remove_dir_all(&save_dir);
}

// ── 文件元数据时间戳：经 prepare-upload 传递到接收落盘文件 ─────────

#[tokio::test]
async fn test_receive_preserves_metadata_timestamps() {
    use localsend::model::transfer::FileMetadata;
    let (state, mut event_rx) = new_state_with_event_tx();
    init_identity(&state, "meta-time");
    let save_dir = format!("{}/handysend-meta-time/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir);
    std::fs::create_dir_all(&save_dir).unwrap();
    state.lock().unwrap().save_dir = save_dir.clone();
    let port = server::start_server(state.clone(), 0, false, true, None, None)
        .await
        .expect("服务器启动失败");

    let content = b"metadata payload".to_vec();
    let mut file = file_dto("f-time", "time.txt", content.len() as u64, None);
    file.metadata = Some(FileMetadata {
        modified: Some("2020-09-13T12:26:40Z".to_string()),
        accessed: Some("2022-04-15T05:20:00Z".to_string()),
    });
    let files = vec![file];
    let (client, session_id, token) = prepare_in_background_and_accept(
        &state,
        &mut event_rx,
        port,
        ProtocolType::Http,
        "f-time",
        &files,
        None,
        Some(std::path::Path::new(&save_dir)),
    )
    .await;
    upload_content(
        &client,
        port,
        ProtocolType::Http,
        &session_id,
        "f-time",
        &token,
        &content,
    )
    .await
    .expect("上传失败");
    let _ = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::SessionEnd { .. })
    })
    .await;

    let final_path = std::path::Path::new(&save_dir).join("time.txt");
    let metadata = std::fs::metadata(&final_path).unwrap();
    let expected_modified = std::time::UNIX_EPOCH + Duration::from_secs(1_600_000_000);
    let expected_accessed = std::time::UNIX_EPOCH + Duration::from_secs(1_650_000_000);
    let diff = |a: std::time::SystemTime, b: std::time::SystemTime| match a.duration_since(b) {
        Ok(d) => d,
        Err(e) => e.duration(),
    };
    assert!(
        diff(metadata.modified().unwrap(), expected_modified) <= Duration::from_secs(1),
        "修改时间应保留: {:?}",
        metadata.modified()
    );
    assert!(
        diff(metadata.accessed().unwrap(), expected_accessed) <= Duration::from_secs(1),
        "访问时间应保留: {:?}",
        metadata.accessed()
    );
    assert_eq!(std::fs::read(&final_path).unwrap(), content);

    server::stop_server(&state);
    let _ = std::fs::remove_dir_all(&save_dir);
}

// ── 多个接收者模式：并发向多台接收服务器发送，各自验证落盘 ──────

#[tokio::test]
async fn test_multi_receiver_parallel_send() {
    let receivers: usize = 3;
    let mut receiver_setups = Vec::new();

    // 创建 3 台独立接收服务器（各自 save_dir），收集后逐个 move 进并发 task
    for i in 0..receivers {
        let (state, rx) = new_state_with_event_tx();
        init_identity(&state, &format!("recv-{i}"));
        let save_dir = format!(
            "{}/handysend-multi-recv-{i}/",
            std::env::temp_dir().display()
        );
        let _ = std::fs::remove_dir_all(&save_dir);
        std::fs::create_dir_all(&save_dir).unwrap();
        {
            let mut s = state.lock().unwrap();
            s.save_dir = save_dir.clone();
        }
        let port = server::start_server(state.clone(), 0, false, true, None, None)
            .await
            .expect("接收服务器启动失败");
        receiver_setups.push((state, rx, port, save_dir));
    }

    // 并发：每台接收方一个 task（prepare 后台 → 等事件 → 接受 → 上传 → 验证落盘）
    let mut handles = Vec::new();
    for (i, (state, mut rx, port, save_dir)) in receiver_setups.into_iter().enumerate() {
        handles.push(tokio::spawn(async move {
            let content = format!("multi-receiver-{i}").into_bytes();
            let (cert, key, _fp) = identity_materials(&state);
            let file_id = format!("f-multi-{i}");
            let file_name = format!("multi_{i}.txt");
            let files = vec![file_dto(&file_id, &file_name, content.len() as u64, None)];

            // prepare 在子 task 后台执行（服务器等 decision）
            let prepare_client =
                LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10))).unwrap();
            let files_for_prepare = files.clone();
            let prepare_task = tokio::spawn(async move {
                prepare_client
                    .prepare_upload(
                        ProtocolType::Http,
                        "127.0.0.1",
                        port,
                        None,
                        prepare_upload_request(&files_for_prepare),
                        None,
                        tokio_util::sync::CancellationToken::new(),
                    )
                    .await
            });

            // 主 task 收 PrepareUpload 事件 → accept
            let prepare_event =
                wait_for_event(&mut rx, |e| matches!(e, BridgeEvent::PrepareUpload { .. })).await;
            let session_id = match &prepare_event {
                BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
                _ => unreachable!(),
            };
            let final_path = std::path::Path::new(&save_dir).join(&file_name);
            super::register_recv_target(&state, &session_id, &file_id, &final_path);
            server::accept_transfer(&state, &session_id, std::slice::from_ref(&file_id)).unwrap();

            let result = prepare_task
                .await
                .expect("prepare 任务异常")
                .expect("prepare 失败");
            let session_id = result.response.as_ref().unwrap().session_id.clone();
            let token = result.response.as_ref().unwrap().files[&file_id].clone();

            let client =
                LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10))).unwrap();
            upload_content(
                &client,
                port,
                ProtocolType::Http,
                &session_id,
                &file_id,
                &token,
                &content,
            )
            .await
            .expect("上传失败");

            let end =
                wait_for_event(&mut rx, |e| matches!(e, BridgeEvent::SessionEnd { .. })).await;
            assert!(matches!(
                end,
                BridgeEvent::SessionEnd {
                    reason: SessionEndReason::Finished,
                    ..
                }
            ));

            // 验证该接收方落盘内容
            let saved_path = format!("{save_dir}{file_name}");
            assert!(
                std::path::Path::new(&saved_path).exists(),
                "接收方文件应保存: {saved_path}"
            );
            assert_eq!(std::fs::read(&saved_path).unwrap(), content);
            server::stop_server(&state);
            let _ = std::fs::remove_dir_all(&save_dir);
        }));
    }

    for h in handles {
        h.await.expect("接收方任务异常");
    }
}
// ── 桥接层 send_files 的参数传递：多接收者模式走完整桥接层 ────────

#[tokio::test]
async fn test_bridge_send_files_to_multi_receivers() {
    // 两台接收服务器 + 桥接层 client::send_files（验证桥接层目标参数传递）
    let (recv_a, mut rx_a) = new_state_with_event_tx();
    init_identity(&recv_a, "multi-a");
    let (recv_b, mut rx_b) = new_state_with_event_tx();
    init_identity(&recv_b, "multi-b");
    let dir_a = format!(
        "{}/handysend-bridge-multi-a/",
        std::env::temp_dir().display()
    );
    let dir_b = format!(
        "{}/handysend-bridge-multi-b/",
        std::env::temp_dir().display()
    );
    for d in [&dir_a, &dir_b] {
        let _ = std::fs::remove_dir_all(d);
        std::fs::create_dir_all(d).unwrap();
    }
    {
        let mut s = recv_a.lock().unwrap();
        s.save_dir = dir_a.clone();
    }
    {
        let mut s = recv_b.lock().unwrap();
        s.save_dir = dir_b.clone();
    }
    let port_a = server::start_server(recv_a.clone(), 0, false, true, None, None)
        .await
        .unwrap();
    let port_b = server::start_server(recv_b.clone(), 0, false, true, None, None)
        .await
        .unwrap();

    // 发送方身份（独立 state）
    let (sender, mut sender_rx) = new_state_with_event_tx();
    init_identity(&sender, "bridge-sender");

    // 发送文件（真实临时文件）
    let send_file = format!(
        "{}/handysend-bridge-send.txt",
        std::env::temp_dir().display()
    );
    let content = b"bridge multi receiver".to_vec();
    std::fs::write(&send_file, &content).unwrap();
    let files_json = json!([{
        "fileId": "bm-1",
        "fileName": "bridge_multi.txt",
        "size": content.len(),
        "fileType": "text/plain",
        "filePath": send_file,
        "preview": null,
        "sha256": null,
    }])
    .to_string();

    // 向接收方 A 发送（走完整桥接层 send_files）
    let target_a = json!({
        "ip": "127.0.0.1", "port": port_a, "protocol": "http",
        "fingerprint": "", "pin": null, "publicKey": null,
    })
    .to_string();
    let send_task_a = tokio::spawn({
        let sender = sender.clone();
        let files_json = files_json.clone();
        async move {
            client::send_files(
                &sender,
                &target_a,
                "HandySend",
                &files_json,
                "send_target_a",
            )
            .await
        }
    });
    let prepare_a = wait_for_event(&mut rx_a, |e| {
        matches!(e, BridgeEvent::PrepareUpload { .. })
    })
    .await;
    // 发送期间取消令牌以调用方下传的发送键为键登记（并发发送可按各自键精确取消）
    assert!(
        sender
            .lock()
            .unwrap()
            .active_transfers
            .contains_key("send_target_a"),
        "发送键应作为取消令牌的键登记"
    );
    let session_a = match &prepare_a {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    super::register_recv_target(
        &recv_a,
        &session_a,
        "bm-1",
        &std::path::Path::new(&dir_a).join("bridge_multi.txt"),
    );
    server::accept_transfer(&recv_a, &session_a, &["bm-1".to_string()]).unwrap();
    // 对端确认后桥接层在首个上传进度之前发出 sendPrepareAccepted（供 ArkTS 立即切换状态）
    let accepted_a = wait_for_event(&mut sender_rx, |e| {
        matches!(e, BridgeEvent::SendPrepareAccepted { .. })
    })
    .await;
    match accepted_a {
        BridgeEvent::SendPrepareAccepted {
            send_key,
            session_id,
        } => {
            assert_eq!(send_key, "send_target_a");
            assert_eq!(session_id, session_a);
        }
        _ => unreachable!(),
    }
    let res_a = send_task_a.await.unwrap().unwrap();
    let val_a: serde_json::Value = serde_json::from_str(&res_a).unwrap();
    assert_eq!(val_a["success"], true, "发送给 A 应成功: {res_a}");

    // 向接收方 B 发送
    let target_b = json!({
        "ip": "127.0.0.1", "port": port_b, "protocol": "http",
        "fingerprint": "", "pin": null, "publicKey": null,
    })
    .to_string();
    let send_task_b = tokio::spawn({
        let sender = sender.clone();
        let files_json = files_json.clone();
        async move {
            client::send_files(
                &sender,
                &target_b,
                "HandySend",
                &files_json,
                "send_target_b",
            )
            .await
        }
    });
    let prepare_b = wait_for_event(&mut rx_b, |e| {
        matches!(e, BridgeEvent::PrepareUpload { .. })
    })
    .await;
    assert!(
        sender
            .lock()
            .unwrap()
            .active_transfers
            .contains_key("send_target_b"),
        "第二个会话的发送键应独立登记，不与前一会话共用"
    );
    let session_b = match &prepare_b {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    super::register_recv_target(
        &recv_b,
        &session_b,
        "bm-1",
        &std::path::Path::new(&dir_b).join("bridge_multi.txt"),
    );
    server::accept_transfer(&recv_b, &session_b, &["bm-1".to_string()]).unwrap();
    let accepted_b = wait_for_event(&mut sender_rx, |e| {
        matches!(e, BridgeEvent::SendPrepareAccepted { .. })
    })
    .await;
    match accepted_b {
        BridgeEvent::SendPrepareAccepted {
            send_key,
            session_id,
        } => {
            assert_eq!(send_key, "send_target_b");
            assert_eq!(session_id, session_b);
        }
        _ => unreachable!(),
    }
    let res_b = send_task_b.await.unwrap().unwrap();
    let val_b: serde_json::Value = serde_json::from_str(&res_b).unwrap();
    assert_eq!(val_b["success"], true, "发送给 B 应成功: {res_b}");

    // 两端都落盘且内容一致
    for (dir, name) in [(&dir_a, "bridge_multi.txt"), (&dir_b, "bridge_multi.txt")] {
        let p = format!("{dir}{name}");
        assert!(std::path::Path::new(&p).exists(), "文件应保存: {p}");
        assert_eq!(std::fs::read(&p).unwrap(), content);
    }

    server::stop_server(&recv_a);
    server::stop_server(&recv_b);
    for d in [dir_a, dir_b] {
        let _ = std::fs::remove_dir_all(&d);
    }
}

// ── 文本消息仅预览送达：接收方不接收文件时返回 204，发送方不得进入上传循环 ──

#[tokio::test]
async fn test_bridge_send_text_message_no_content_reports_204() {
    // 接收方对 prepare-upload 接受空集合（文本消息只取预览）时，服务端返回 204
    // 且不建会话。发送方必须原样返回 statusCode=204：若继续走上传循环，缺少
    // token 会被计为文件失败并返回 partialFailure，ArkTS 侧随后按路径模式回退，
    // 把同一条文本预览再发一次，接收方收到重复消息。
    let (recv, mut rx) = new_state_with_event_tx();
    init_identity(&recv, "text-no-content");
    let port = server::start_server(recv.clone(), 0, false, true, None, None)
        .await
        .unwrap();

    let sender = new_state_with_event_tx().0;
    init_identity(&sender, "text-sender");
    let send_file = format!(
        "{}/handysend-bridge-text.txt",
        std::env::temp_dir().display()
    );
    let content = b"hi".to_vec();
    std::fs::write(&send_file, &content).unwrap();
    let files_json = json!([{
        "fileId": "txt-1",
        "fileName": "text.txt",
        "size": content.len(),
        "fileType": "text/plain",
        "filePath": send_file,
        "preview": "hi",
        "sha256": null,
    }])
    .to_string();
    let target = json!({
        "ip": "127.0.0.1", "port": port, "protocol": "http",
        "fingerprint": "", "pin": null, "publicKey": null,
    })
    .to_string();

    let send_task = tokio::spawn({
        let sender = sender.clone();
        async move {
            client::send_files(&sender, &target, "HandySend", &files_json, "send_text_204").await
        }
    });
    let prepare = wait_for_event(&mut rx, |e| matches!(e, BridgeEvent::PrepareUpload { .. })).await;
    let session_id = match &prepare {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    // 空接受集合 → 服务端 204，不创建会话
    server::accept_transfer(&recv, &session_id, &[]).unwrap();

    let res = send_task.await.unwrap().unwrap();
    let val: serde_json::Value = serde_json::from_str(&res).unwrap();
    assert_eq!(val["success"], false, "204 不是上传成功: {res}");
    assert_eq!(val["sessionId"], "", "204 不创建会话: {res}");
    assert_eq!(val["error"]["kind"], "statusCode", "应原样上报 204: {res}");
    assert_eq!(val["error"]["status"], 204, "应原样上报 204: {res}");

    server::stop_server(&recv);
    let _ = std::fs::remove_file(&send_file);
}

// ── 接收方保存失败（如目录不存在/无权限）属于对端错误，不得标记为可回退 ──

#[tokio::test]
async fn test_bridge_send_receiver_save_failure_not_retryable() {
    let (recv, mut rx) = new_state_with_event_tx();
    init_identity(&recv, "save-fail");
    // 保存目录不存在：接收端创建文件失败，对上传返回 500
    let missing_dir = format!(
        "{}/handysend-bridge-missing-{}/",
        std::env::temp_dir().display(),
        std::process::id()
    );
    let _ = std::fs::remove_dir_all(&missing_dir);
    recv.lock().unwrap().save_dir = missing_dir.clone();
    let port = server::start_server(recv.clone(), 0, false, true, None, None)
        .await
        .unwrap();

    let sender = new_state_with_event_tx().0;
    init_identity(&sender, "save-fail-sender");
    let send_file = format!(
        "{}/handysend-bridge-save-fail.txt",
        std::env::temp_dir().display()
    );
    let content = b"receiver save failure".to_vec();
    std::fs::write(&send_file, &content).unwrap();
    let files_json = json!([{
        "fileId": "sf-1",
        "fileName": "bridge_save_fail.txt",
        "size": content.len(),
        "fileType": "text/plain",
        "filePath": send_file,
        "preview": null,
        "sha256": null,
    }])
    .to_string();
    let target = json!({
        "ip": "127.0.0.1", "port": port, "protocol": "http",
        "fingerprint": "", "pin": null, "publicKey": null,
    })
    .to_string();

    let send_task = tokio::spawn({
        let sender = sender.clone();
        let files_json = files_json.clone();
        async move {
            client::send_files(&sender, &target, "HandySend", &files_json, "send_save_fail").await
        }
    });
    let prepare = wait_for_event(&mut rx, |e| matches!(e, BridgeEvent::PrepareUpload { .. })).await;
    let session_id = match &prepare {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    // 注册一个父目录不存在的路径目标：上传到达时打开临时文件失败 → HTTP 500
    server::register_recv_file_fd(
        &recv,
        &session_id,
        "sf-1",
        -1,
        &format!("{missing_dir}bridge_save_fail.txt"),
    )
    .unwrap();
    server::accept_transfer(&recv, &session_id, &["sf-1".to_string()]).unwrap();

    let res = send_task.await.unwrap().unwrap();
    let val: serde_json::Value = serde_json::from_str(&res).unwrap();
    assert_eq!(val["success"], false, "接收方保存失败应报失败: {res}");
    assert_eq!(val["failedFiles"], json!(["sf-1"]));
    // 失败来自接收端写盘（HTTP 500），不是本地源文件读取：sourceFailedFiles 必须为空，
    // ArkTS 据此不触发句柄回退，避免接收方重复收到同一批文件
    assert_eq!(
        val["sourceFailedFiles"],
        json!([]),
        "对端保存失败不得标记为可回退: {res}"
    );

    server::stop_server(&recv);
    let _ = std::fs::remove_file(&send_file);
}

// ── 本地源文件打不开：路径模式失败标记为可回退（ArkTS 改用句柄重试）──

#[tokio::test]
async fn test_bridge_send_missing_source_marks_retryable() {
    let (recv, mut rx) = new_state_with_event_tx();
    init_identity(&recv, "source-missing");
    let save_dir = format!(
        "{}/handysend-source-missing-{}/",
        std::env::temp_dir().display(),
        std::process::id()
    );
    let _ = std::fs::remove_dir_all(&save_dir);
    std::fs::create_dir_all(&save_dir).unwrap();
    recv.lock().unwrap().save_dir = save_dir.clone();
    let port = server::start_server(recv.clone(), 0, false, true, None, None)
        .await
        .unwrap();

    let sender = new_state_with_event_tx().0;
    init_identity(&sender, "source-missing-sender");
    // 不存在的本地源文件：prepare 不受影响，上传阶段按路径打开失败
    let missing_path = format!(
        "{}/handysend-bridge-missing-source-{}.txt",
        std::env::temp_dir().display(),
        std::process::id()
    );
    let _ = std::fs::remove_file(&missing_path);
    let files_json = json!([{
        "fileId": "ms-1",
        "fileName": "bridge_missing_source.txt",
        "size": 5,
        "fileType": "text/plain",
        "filePath": missing_path,
        "preview": null,
        "sha256": null,
    }])
    .to_string();
    let target = json!({
        "ip": "127.0.0.1", "port": port, "protocol": "http",
        "fingerprint": "", "pin": null, "publicKey": null,
    })
    .to_string();

    let send_task = tokio::spawn({
        let sender = sender.clone();
        let files_json = files_json.clone();
        async move {
            client::send_files(
                &sender,
                &target,
                "HandySend",
                &files_json,
                "send_source_missing",
            )
            .await
        }
    });
    let prepare = wait_for_event(&mut rx, |e| matches!(e, BridgeEvent::PrepareUpload { .. })).await;
    let session_id = match &prepare {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    super::register_recv_target(
        &recv,
        &session_id,
        "ms-1",
        &std::path::Path::new(&save_dir).join("bridge_missing_source.txt"),
    );
    server::accept_transfer(&recv, &session_id, &["ms-1".to_string()]).unwrap();

    let res = send_task.await.unwrap().unwrap();
    let val: serde_json::Value = serde_json::from_str(&res).unwrap();
    assert_eq!(val["success"], false, "源文件不可读应报失败: {res}");
    assert_eq!(val["failedFiles"], json!(["ms-1"]));
    // 本地源文件读取失败是路径模式唯一可回退的情形
    assert_eq!(
        val["sourceFailedFiles"],
        json!(["ms-1"]),
        "本地源文件失败应标记为可回退: {res}"
    );

    server::stop_server(&recv);
    let _ = std::fs::remove_dir_all(&save_dir);
}

// ── 多文件传输：一次发送多个文件，全部落盘且内容一致 ──────────────

#[tokio::test]
async fn test_multi_file_transfer_succeeds() {
    let (state, mut event_rx) = new_state_with_event_tx();
    init_identity(&state, "multi-file");
    let save_dir = format!("{}/handysend-multifile/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir);
    std::fs::create_dir_all(&save_dir).unwrap();
    {
        let mut s = state.lock().unwrap();
        s.save_dir = save_dir.clone();
    }
    let port = server::start_server(state.clone(), 0, false, true, None, None)
        .await
        .expect("服务器启动失败");

    // 3 个不同大小的文件
    let specs: Vec<(&str, &str, Vec<u8>)> = vec![
        ("f-a", "a.txt", b"aaa".repeat(10)),
        ("f-b", "b.txt", b"bbb".repeat(50)),
        ("f-c", "c.txt", b"ccc".repeat(100)),
    ];
    let files: Vec<FileDto> = specs
        .iter()
        .map(|(id, name, content)| file_dto(id, name, content.len() as u64, None))
        .collect();

    // prepare 后台 + 主流程 accept（接受全部文件）
    let (cert, key, _fp) = identity_materials(&state);
    let prepare_client =
        LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10))).unwrap();
    let files_for_prepare = files.clone();
    let prepare_task = tokio::spawn(async move {
        prepare_client
            .prepare_upload(
                ProtocolType::Http,
                "127.0.0.1",
                port,
                None,
                prepare_upload_request(&files_for_prepare),
                None,
                tokio_util::sync::CancellationToken::new(),
            )
            .await
    });
    let prepare_event = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::PrepareUpload { .. })
    })
    .await;
    let session_id = match &prepare_event {
        BridgeEvent::PrepareUpload {
            session_id, files, ..
        } => {
            assert_eq!(files.len(), 3, "PrepareUpload 应包含 3 个文件");
            session_id.clone()
        }
        _ => unreachable!(),
    };
    let all_ids: Vec<String> = specs.iter().map(|(id, _, _)| id.to_string()).collect();
    for file in &files {
        super::register_recv_target(
            &state,
            &session_id,
            &file.id,
            &std::path::Path::new(&save_dir).join(&file.file_name),
        );
    }
    server::accept_transfer(&state, &session_id, &all_ids).unwrap();

    let result = prepare_task
        .await
        .expect("prepare 异常")
        .expect("prepare 失败");
    let session_id = result.response.as_ref().unwrap().session_id.clone();
    let tokens = result.response.as_ref().unwrap().files.clone();

    // 逐文件上传
    let client = LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(30))).unwrap();
    for (id, _name, content) in &specs {
        let token = tokens[*id].clone();
        upload_content(
            &client,
            port,
            ProtocolType::Http,
            &session_id,
            id,
            &token,
            content,
        )
        .await
        .unwrap_or_else(|err| panic!("文件 {id} 上传失败: {err}"));
    }

    // 会话正常结束
    let end = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::SessionEnd { .. })
    })
    .await;
    assert!(matches!(
        end,
        BridgeEvent::SessionEnd {
            reason: SessionEndReason::Finished,
            ..
        }
    ));

    // 3 个文件全部落盘且内容一致
    for (id, name, content) in &specs {
        let p = format!("{save_dir}{name}");
        assert!(std::path::Path::new(&p).exists(), "文件 {id} 应保存: {p}");
        assert_eq!(std::fs::read(&p).unwrap(), *content, "文件 {id} 内容应一致");
    }

    server::stop_server(&state);
    let _ = std::fs::remove_dir_all(&save_dir);
}

// ── 协议安全边界：服务器只接受匹配协议的请求 ────────────────────────
//
// 注意：协议协商策略（发送方 HTTPS 拒绝降级 / 发送方 HTTP 升级 HTTPS）
// 是 ArkTS 层 `resolveSendProtocol` 的决策逻辑，由 SendLogic 测试
// 覆盖 4 种组合。本测试验证协商结果对应的真实传输边界：
// - 即使发送方错误地用明文 HTTP 请求 HTTPS 服务器，也会被 TLS 边界拒绝
//   （加密兜底：任何情况下明文都不会意外到达加密接收方）
// - HTTPS 请求发到 HTTP 端口同样无法建立
// - 正确路径：发送方按协商结果用 HTTPS（携带证书）连接 HTTPS 接收方成功，
//   由 test_https_transfer_succeeds 覆盖

#[tokio::test]
async fn test_protocol_security_boundaries() {
    let (state, mut event_rx) = new_state_with_event_tx();
    init_identity(&state, "mismatch");
    // HTTPS 接收方
    let port = server::start_server(state.clone(), 0, true, true, None, None)
        .await
        .expect("HTTPS 服务器启动失败");
    let _ = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::ServerStarted { .. })
    })
    .await;

    // 明文（HTTP）客户端不带证书请求 HTTPS 服务器 → TLS 边界拒绝
    let client_http = LsHttpClientV2::try_new_without_cert().expect("HTTP 客户端创建失败");
    let files = vec![file_dto("f-http", "http.txt", 10, None)];
    let result = client_http
        .prepare_upload(
            ProtocolType::Http,
            "127.0.0.1",
            port,
            None,
            prepare_upload_request(&files),
            None,
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
    assert!(
        result.is_err(),
        "明文请求不应到达 HTTPS 服务器（协议安全边界）"
    );

    // 反向：HTTPS 请求发送到 HTTP 端口——无法建立
    server::stop_server(&state);
    let (state2, mut rx2) = new_state_with_event_tx();
    init_identity(&state2, "mismatch-http");
    let port2 = server::start_server(state2.clone(), 0, false, true, None, None)
        .await
        .expect("HTTP 服务器启动失败");
    let _ = wait_for_event(&mut rx2, |e| matches!(e, BridgeEvent::ServerStarted { .. })).await;
    let (cert, key, _fp) = identity_materials(&state2);
    let client_https =
        LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(5))).unwrap();
    let files2 = vec![file_dto("f-https", "https.txt", 10, None)];
    let result2 = client_https
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            port2,
            None,
            prepare_upload_request(&files2),
            None,
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
    assert!(result2.is_err(), "HTTPS 客户端请求 HTTP 端口应失败");
    server::stop_server(&state2);
}

// ── 传输进度：事件流中进度值序列递增且最终 100% ───────────────────

#[tokio::test]
async fn test_upload_progress_sequence() {
    let (state, mut event_rx) = new_state_with_event_tx();
    init_identity(&state, "progress");
    let save_dir = format!("{}/handysend-progress/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&save_dir);
    std::fs::create_dir_all(&save_dir).unwrap();
    {
        let mut s = state.lock().unwrap();
        s.save_dir = save_dir.clone();
    }
    let port = server::start_server(state.clone(), 0, false, true, None, None)
        .await
        .expect("服务器启动失败");

    // 稍大文件（500KB）确保产生中间进度事件
    let content: Vec<u8> = (0..500_000u32).map(|i| (i % 251) as u8).collect();
    let files = vec![file_dto("f-p", "p.bin", content.len() as u64, None)];

    let (cert, key, _fp) = identity_materials(&state);
    let prepare_client =
        LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(10))).unwrap();
    let files_for_prepare = files.clone();
    let prepare_task = tokio::spawn(async move {
        prepare_client
            .prepare_upload(
                ProtocolType::Http,
                "127.0.0.1",
                port,
                None,
                prepare_upload_request(&files_for_prepare),
                None,
                tokio_util::sync::CancellationToken::new(),
            )
            .await
    });
    let prepare_event = wait_for_event(&mut event_rx, |e| {
        matches!(e, BridgeEvent::PrepareUpload { .. })
    })
    .await;
    let session_id = match &prepare_event {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id.clone(),
        _ => unreachable!(),
    };
    super::register_recv_target(
        &state,
        &session_id,
        "f-p",
        &std::path::Path::new(&save_dir).join("p.bin"),
    );
    server::accept_transfer(&state, &session_id, &["f-p".to_string()]).unwrap();

    let result = prepare_task
        .await
        .expect("prepare 异常")
        .expect("prepare 失败");
    let token = result.response.as_ref().unwrap().files["f-p"].clone();

    let client = LsHttpClientV2::try_new(&key, &cert, None, Some(Duration::from_secs(30))).unwrap();
    // 上传 + 同时收集进度事件直到 SessionEnd
    let upload_task = tokio::spawn({
        let client = client;
        let content = content.clone();
        let token = token.clone();
        let session_id = session_id.clone();
        async move {
            upload_content(
                &client,
                port,
                ProtocolType::Http,
                &session_id,
                "f-p",
                &token,
                &content,
            )
            .await
        }
    });

    // 主流程收集进度事件
    let mut progresses: Vec<f64> = Vec::new();
    let mut end_received = false;
    while !end_received {
        let ev = event_rx.recv().await.expect("事件流已关闭");
        match ev {
            BridgeEvent::UploadProgress {
                direction,
                progress,
                ..
            } => {
                if direction == "recv" {
                    progresses.push(progress);
                }
            }
            BridgeEvent::SessionEnd { .. } => end_received = true,
            _ => {}
        }
    }
    upload_task.await.expect("上传任务异常").expect("上传失败");

    // 进度断言：存在 100% 完成事件 + 存在中间进度（<1.0），方向为 recv
    assert!(
        progresses.iter().any(|p| *p >= 1.0),
        "应存在 100% 进度事件，实际: {:?}",
        progresses
    );
    assert!(
        progresses.iter().any(|p| *p > 0.0 && *p < 1.0),
        "应存在中间进度事件，实际: {:?}",
        progresses
    );
    assert_eq!(
        progresses.last().copied(),
        Some(1.0),
        "100% 应为最后一个进度并先于 SessionEnd 到达，实际: {:?}",
        progresses
    );
    // 单调不减（try_send 可能丢弃部分事件，但保留的应单调不减）
    for w in progresses.windows(2) {
        assert!(w[1] >= w[0], "进度应单调不减: {} -> {}", w[0], w[1]);
    }
    assert_eq!(
        std::fs::read(std::path::Path::new(&save_dir).join("p.bin")).unwrap(),
        content,
        "接收文件应已提交且内容一致"
    );

    server::stop_server(&state);
    let _ = std::fs::remove_dir_all(&save_dir);
}

// ── 接收方取消经会话标识别名精确中止本机发送 ──────────────────────

#[tokio::test]
async fn test_bridge_send_cancel_by_receiver_session_alias() {
    let (recv, mut rx) = new_state_with_event_tx();
    init_identity(&recv, "alias-recv");
    let recv_dir = format!("{}/handysend-alias-recv/", std::env::temp_dir().display());
    let _ = std::fs::remove_dir_all(&recv_dir);
    std::fs::create_dir_all(&recv_dir).unwrap();
    recv.lock().unwrap().save_dir = recv_dir.clone();
    let port = server::start_server(recv.clone(), 0, false, true, None, None)
        .await
        .unwrap();

    let (sender, mut sender_events) = new_state_with_event_tx();
    init_identity(&sender, "alias-sender");

    // 稀疏大文件：保证取消发生在传输中，避免与“已完成”竞态
    let send_path = format!("{}/handysend-alias-big.bin", std::env::temp_dir().display());
    let size: u64 = 64 * 1024 * 1024;
    {
        let f = std::fs::File::create(&send_path).unwrap();
        f.set_len(size).unwrap();
    }
    let files_json = json!([{
        "fileId": "alias-1",
        "fileName": "alias-big.bin",
        "size": size,
        "fileType": "application/octet-stream",
        "filePath": send_path,
        "preview": null,
        "sha256": null,
    }])
    .to_string();
    let target = json!({
        "ip": "127.0.0.1", "port": port, "protocol": "http",
        "fingerprint": "", "pin": null, "publicKey": null,
    })
    .to_string();

    let send_task = tokio::spawn({
        let sender = sender.clone();
        async move {
            client::send_files(&sender, &target, "HandySend", &files_json, "send_alias_key").await
        }
    });

    let prepare = wait_for_event(&mut rx, |e| matches!(e, BridgeEvent::PrepareUpload { .. })).await;
    let session_id = match prepare {
        BridgeEvent::PrepareUpload { session_id, .. } => session_id,
        _ => unreachable!(),
    };
    super::register_recv_target(
        &recv,
        &session_id,
        "alias-1",
        &std::path::Path::new(&recv_dir).join("alias-big.bin"),
    );
    server::accept_transfer(&recv, &session_id, &["alias-1".to_string()]).unwrap();

    // prepare 成功后发送方以接收方会话标识登记同一取消令牌的别名；
    // 模拟 ArkTS 收到 cancelReceived 后按该标识调用 nativeCancelTransferLocal
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        if sender
            .lock()
            .unwrap()
            .active_transfers
            .contains_key(&session_id)
        {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "接收方会话标识别名未登记"
        );
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    {
        let s = sender.lock().unwrap();
        client::cancel_transfer(&s, &session_id);
    }

    let result = send_task.await.unwrap().unwrap();
    let value: serde_json::Value = serde_json::from_str(&result).unwrap();
    assert_eq!(value["success"], false, "别名取消后发送应失败: {result}");
    assert_eq!(
        value["error"]["kind"], "cancelled",
        "应为取消终态: {result}"
    );

    let s = sender.lock().unwrap();
    assert!(
        !s.active_transfers.contains_key("send_alias_key"),
        "发送键应清理"
    );
    assert!(
        !s.active_transfers.contains_key(&session_id),
        "接收方会话别名应清理"
    );
    drop(s);

    // 取消属预期路径：上传中止不应上报为 Error 事件
    while let Ok(event) = sender_events.try_recv() {
        assert!(
            !matches!(event, BridgeEvent::Error { .. }),
            "取消不应产生 Error 事件: {event:?}"
        );
    }

    server::stop_server(&recv);
    let _ = std::fs::remove_dir_all(&recv_dir);
    let _ = std::fs::remove_file(&send_path);
}
