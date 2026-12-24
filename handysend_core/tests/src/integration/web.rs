//! 自研 Web 服务集成测试（`bridge/web`）：路由与无副作用查询。
//!
//! 不经过 NAPI，直接起服 + 裸 TCP 断言。刻意不用 reqwest：
//! 一是 loopback 直连不受代理环境变量影响（reqwest 会读代理，
//! 沙箱 shell 下局域网 IP 会被送进代理拿 502），
//! 二是不依赖全局 rustls provider（`rustls-no-provider` 下
//! `Client::new` 会 panic，老用例靠执行顺序碰巧装好，不可学）。

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use handysend_core::bridge::web::caps::{CapsSnapshot, ShareState};
use handysend_core::bridge::web::server::{
    bind_loopback, run_server, ProgressEvent, WebServiceState,
};
use handysend_core::bridge::web::session::{FileSource, SharedFile};
use handysend_core::bridge::web::upload::UploadEndReason;
use tokio::sync::mpsc;

/// 起服并返回句柄、地址与进度接收端（调用方负责 abort）。
async fn spawn_test_server(
    build: impl FnOnce(&mut WebServiceState, &mut TestContext),
) -> (
    tokio::task::JoinHandle<()>,
    SocketAddr,
    Arc<WebServiceState>,
    mpsc::Receiver<ProgressEvent>,
    TestContext,
) {
    let (progress_tx, progress_rx) = mpsc::channel::<ProgressEvent>(64);
    let mut ctx = TestContext::default();
    let mut state = WebServiceState {
        progress_tx: Some(progress_tx),
        ..Default::default()
    };
    build(&mut state, &mut ctx);
    let state = Arc::new(state);
    let (listener, addr) = bind_loopback().await.expect("回环绑定失败");
    let handle = tokio::spawn(run_server(listener, Arc::clone(&state)));
    (handle, addr, state, progress_rx, ctx)
}

/// 测试上下文：临时文件目录（`Drop` 时清理）。
#[derive(Default)]
struct TestContext {
    dir: std::path::PathBuf,
}

impl TestContext {
    fn fresh() -> Self {
        let dir = std::env::temp_dir().join(format!(
            "handysend-web-own-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        Self { dir }
    }

    fn write_file(&self, name: &str, content: &[u8]) -> std::path::PathBuf {
        let path = self.dir.join(name);
        std::fs::write(&path, content).unwrap();
        path
    }
}

impl Drop for TestContext {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn test_file_dto(id: &str, name: &str, size: u64) -> localsend::model::transfer::FileDto {
    localsend::model::transfer::FileDto {
        id: id.to_string(),
        file_name: name.to_string(),
        size,
        file_type: "text/plain".to_string(),
        sha256: None,
        preview: None,
        metadata: None,
    }
}

/// 最小 HTTP/1.1 请求（空体必带 `Content-Length: 0`，
/// 否则服务端会等待请求体；`extra_headers` 追加自定义头），
/// 返回（状态码，响应头，响应体）。
async fn http_request_with_headers(
    addr: SocketAddr,
    method: &str,
    path: &str,
    extra_headers: &[(&str, &str)],
) -> (u16, Vec<(String, String)>, String) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let mut request: String = format!(
        "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nContent-Length: 0\r\n"
    );
    for (name, value) in extra_headers {
        request.push_str(&format!("{name}: {value}\r\n"));
    }
    request.push_str("\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut raw: Vec<u8> = Vec::new();
    stream.read_to_end(&mut raw).await.expect("响应读取失败");
    let text: String = String::from_utf8_lossy(&raw).into_owned();
    let (head, body) = text.split_once("\r\n\r\n").expect("缺头体分隔");
    let mut lines = head.lines();
    let status_line: &str = lines.next().expect("缺状态行");
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .expect("缺状态码")
        .parse()
        .expect("状态码非数字");
    let mut headers: Vec<(String, String)> = Vec::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.push((name.trim().to_ascii_lowercase(), value.trim().to_string()));
        }
    }
    (status, headers, body.to_string())
}

async fn http_request(
    addr: SocketAddr,
    method: &str,
    path: &str,
) -> (u16, Vec<(String, String)>, String) {
    http_request_with_headers(addr, method, path, &[]).await
}

async fn http_get(addr: SocketAddr, path: &str) -> (u16, Vec<(String, String)>, String) {
    http_request(addr, "GET", path).await
}

/// 读取二进制响应（ZIP 等）：保留原始字节用于 Content-Length 断言。
async fn http_get_bytes(addr: SocketAddr, path: &str) -> (u16, Vec<(String, String)>, Vec<u8>) {
    http_get_bytes_with_headers(addr, path, &[]).await
}

/// 读取二进制响应并携带自定义请求头（Range 预检等）。
async fn http_get_bytes_with_headers(
    addr: SocketAddr,
    path: &str,
    extra_headers: &[(&str, &str)],
) -> (u16, Vec<(String, String)>, Vec<u8>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let mut request = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n");
    for (name, value) in extra_headers {
        request.push_str(&format!("{name}: {value}\r\n"));
    }
    request.push_str("\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut raw: Vec<u8> = Vec::new();
    stream.read_to_end(&mut raw).await.expect("响应读取失败");
    let split = raw
        .windows(4)
        .position(|window| window == b"\r\n\r\n")
        .expect("缺头体分隔");
    let head = String::from_utf8_lossy(&raw[..split]).into_owned();
    let body = raw[split + 4..].to_vec();
    let mut lines = head.lines();
    let status: u16 = lines
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|value| value.parse().ok())
        .expect("状态码无效");
    let mut headers: Vec<(String, String)> = Vec::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.push((name.trim().to_ascii_lowercase(), value.trim().to_string()));
        }
    }
    (status, headers, body)
}

async fn http_get_prefix(addr: SocketAddr, path: &str) -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut buf = vec![0u8; 1024];
    let read = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf))
        .await
        .expect("读取 SSE 首包超时")
        .expect("读取 SSE 失败");
    String::from_utf8_lossy(&buf[..read]).into_owned()
}

async fn http_post(addr: SocketAddr, path: &str) -> (u16, Vec<(String, String)>, String) {
    http_request(addr, "POST", path).await
}

async fn http_post_bytes(
    addr: SocketAddr,
    path: &str,
    body: &[u8],
    extra_headers: &[(&str, &str)],
) -> (u16, Vec<(String, String)>, String) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let mut request: String = format!(
        "POST {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nContent-Length: {}\r\n",
        body.len()
    );
    for (name, value) in extra_headers {
        request.push_str(&format!("{name}: {value}\r\n"));
    }
    request.push_str("\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    stream.write_all(body).await.expect("请求体写入失败");
    let mut raw: Vec<u8> = Vec::new();
    stream.read_to_end(&mut raw).await.expect("响应读取失败");
    let text: String = String::from_utf8_lossy(&raw).into_owned();
    let (head, resp_body) = text.split_once("\r\n\r\n").expect("缺头体分隔");
    let mut lines = head.lines();
    let status_line: &str = lines.next().expect("缺状态行");
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .expect("缺状态码")
        .parse()
        .expect("状态码非数字");
    let mut headers: Vec<(String, String)> = Vec::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.push((name.trim().to_ascii_lowercase(), value.trim().to_string()));
        }
    }
    (status, headers, resp_body.to_string())
}

/// 按名取响应头（调用方已转小写）。
fn header<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
    headers
        .iter()
        .find(|(key, _)| key == name)
        .map(|(_, value)| value.as_str())
}

/// 直接 prepare 下载会话并返回 token（下载已无待确认状态）。
async fn prepare_download_token(addr: SocketAddr) -> String {
    let (status, _, body) = http_post(addr, "/web/prepare-download").await;
    assert_eq!(status, 200, "prepare-download 失败: {body}");
    let value: serde_json::Value = serde_json::from_str(&body).expect("文件表 JSON 无效");
    value["token"].as_str().expect("缺 token").to_string()
}

/// 带挂载文件的测试服务（Path 内容源）。
async fn spawn_with_files(
    files: Vec<(&str, &str, &[u8])>,
) -> (
    tokio::task::JoinHandle<()>,
    SocketAddr,
    Arc<WebServiceState>,
    mpsc::Receiver<ProgressEvent>,
    TestContext,
) {
    let ctx = TestContext::fresh();
    let mut table: HashMap<String, SharedFile> = HashMap::new();
    for (id, name, content) in files {
        let path = ctx.write_file(name, content);
        table.insert(
            id.to_string(),
            SharedFile {
                file: test_file_dto(id, name, content.len() as u64),
                source: FileSource::Path(path.to_string_lossy().into_owned()),
                last_modified_ms: None,
            },
        );
    }
    let (progress_tx, progress_rx) = mpsc::channel::<ProgressEvent>(64);
    let (file_events, _) = tokio::sync::broadcast::channel(8);
    let (session_events, _) = tokio::sync::broadcast::channel(8);
    let (caps_events, _) = tokio::sync::broadcast::channel(8);
    let state = WebServiceState {
        progress_tx: Some(progress_tx),
        file_events: Some(file_events),
        session_events: Some(session_events),
        caps_events: Some(caps_events),
        ..Default::default()
    };
    state.caps.lock().unwrap().share_state = ShareState::Active;
    *state.alias.lock().unwrap() = "TestDevice".to_string();
    *state.share_id.lock().unwrap() = "share-1".to_string();
    state.files.lock().unwrap().replace(table);
    let state = Arc::new(state);
    let (listener, addr) = bind_loopback().await.expect("回环绑定失败");
    let handle = tokio::spawn(run_server(listener, Arc::clone(&state)));
    (handle, addr, state, progress_rx, ctx)
}

#[tokio::test]
async fn test_caps_four_states_without_side_effects() {
    // 每组：换表次数（决定 revision）+ 挂载文件 + 展示字段 → 期望片段。
    // `has_download` 与 `file_revision` 取文件表实时值，不取展示字段。
    let placeholder = || SharedFile {
        file: test_file_dto("f", "f.txt", 1),
        source: FileSource::Path("/tmp/f".to_string()),
        last_modified_ms: None,
    };
    let cases: Vec<(usize, bool, CapsSnapshot, &str, &str)> = vec![
        (
            0,
            false,
            CapsSnapshot {
                share_state: ShareState::Stopped,
                ..Default::default()
            },
            "\"shareState\":\"stopped\"",
            "\"hasDownload\":false",
        ),
        (
            3,
            true,
            CapsSnapshot {
                share_state: ShareState::Active,
                ..Default::default()
            },
            "\"fileRevision\":3",
            "\"uploadEnabled\":false",
        ),
        (
            0,
            false,
            CapsSnapshot {
                upload_enabled: true,
                share_state: ShareState::Active,
                ..Default::default()
            },
            "\"uploadEnabled\":true",
            "\"hasDownload\":false",
        ),
        (
            2,
            true,
            CapsSnapshot {
                upload_enabled: true,
                share_state: ShareState::Active,
                https_hint: true,
                ..Default::default()
            },
            "\"httpsHint\":true",
            "\"shareState\":\"active\"",
        ),
    ];
    for (replaces, mount, caps, expect_a, expect_b) in cases {
        let (handle, addr, state, _rx, _ctx) = spawn_test_server(|_, _| {}).await;
        for _ in 0..replaces {
            let mut table: HashMap<String, SharedFile> = HashMap::new();
            if mount {
                table.insert("f".to_string(), placeholder());
            }
            state.files.lock().unwrap().replace(table);
        }
        *state.caps.lock().unwrap() = caps;
        let (status, headers, body) = http_get(addr, "/caps").await;
        assert_eq!(status, 200);
        assert!(
            header(&headers, "content-type")
                .unwrap_or("")
                .contains("application/json"),
            "caps 应为 JSON 响应"
        );
        assert!(body.contains(expect_a), "缺 {expect_a}，实际 {body}");
        assert!(body.contains(expect_b), "缺 {expect_b}，实际 {body}");
        handle.abort();
    }
}

/// caps 携带分享标识：页面据此判断服务是否已重启/更换分享。
#[tokio::test]
async fn test_caps_includes_share_id() {
    let (handle, addr, _state, _rx, _ctx) = spawn_upload_server().await;
    let (status, _, body) = http_get(addr, "/caps").await;
    assert_eq!(status, 200);
    assert!(body.contains("\"shareId\":\"share-up\""), "{body}");
    handle.abort();
}

#[tokio::test]
async fn test_single_page_and_unknown_path() {
    let (handle, addr, _state, _rx, _ctx) = spawn_test_server(|state, _ctx| {
        state.caps.lock().unwrap().share_state = ShareState::Active;
    })
    .await;
    let (status, headers, body) = http_get(addr, "/").await;
    assert_eq!(status, 200);
    assert!(
        header(&headers, "content-type")
            .unwrap_or("")
            .contains("text/html"),
        "单页应为 HTML 响应"
    );
    assert!(body.contains("id=\"app\""), "单页应含挂载点");
    assert!(body.contains("id=\"gate\""), "单页应含访问密码页");
    assert!(
        body.contains("data-auth=\"open\""),
        "未设置密码时首帧应直接展示内容页"
    );
    assert!(
        !body.contains("{{AUTH_STATE}}"),
        "服务端应替换访问密码门禁占位"
    );
    assert!(
        !body.contains("pin-modal"),
        "下载时 PIN 弹窗应已被入口密码页取代"
    );
    assert!(body.contains("data-section=\"download\""), "单页应含下载段");
    assert!(body.contains("data-section=\"upload\""), "单页应含上传段");
    assert!(body.contains("/caps"), "单页应按 caps 条件渲染");
    assert!(body.contains("id=\"upload-picker\""), "单页应含上传入口");
    assert!(
        body.contains("id=\"drop-overlay\""),
        "单页应支持拖拽文件上传"
    );
    assert!(
        body.contains("id=\"drag-hint\"") && body.contains("supportsFileDrag"),
        "桌面端应在选择文件入口提示可拖入文件"
    );
    assert!(
        body.contains("id=\"wechat-hint\"")
            && body.contains("id=\"wechat-hint-text\"")
            && body.contains("id=\"wechat-hint-copy\"")
            && body.contains("id=\"wechat-hint-copy-label\"")
            && body.contains("id=\"wechat-hint-error\"")
            && body.contains("id=\"wechat-guide\"")
            && body.contains("id=\"wechat-guide-title\"")
            && body.contains("id=\"wechat-guide-text\"")
            && body.contains("id=\"wechat-guide-hint\"")
            && body.contains("id=\"wechat-guide-error\"")
            && body.contains("id=\"wechat-guide-copy\"")
            && body.contains("id=\"wechat-guide-close\"")
            && body.contains("wechatHint")
            && body.contains("wechatGuideCopy")
            && body.contains("MicroMessenger")
            && body.contains("WindowsWechat")
            && body.contains("blockWechatDownload")
            && body.contains("prepareWechatHandoff")
            && body.contains("/web/handoff"),
        "单页应识别微信内置浏览器并拦截下载入口"
    );
    assert!(body.contains("prepare-upload"), "单页应含上传建会话逻辑");
    assert!(
        body.contains("waitForUploadAccept") && body.contains("waitingConfirm"),
        "单页应在建会话后轮询等待对方确认"
    );
    assert!(
        body.contains("isUploadRetryable") && body.contains("var settled = false"),
        "单文件上传只应在可恢复失败时重试，且同一次请求只处理一个终态"
    );
    assert!(
        body.contains("UPLOAD_END_TEXT")
            && body.contains("readUploadReason")
            && body.contains("uploadSizeMismatch"),
        "单页应按服务端原因码展示上传失败提示"
    );
    assert!(
        body.contains("handysend_dl_token"),
        "下载 token 应存于会话存储，刷新后可复用会话"
    );
    assert!(
        body.contains("handysend_ul_token") && body.contains("handysend_ul_share"),
        "上传 token 与分享标识应持久化，刷新后恢复上传状态"
    );
    assert!(
        body.contains("/web/upload-status") && body.contains("restoreUploadSession"),
        "单页应在刷新后恢复上传会话状态，结束前不允许再次发送"
    );
    assert!(
        body.contains("capsShareId") && body.contains("abandonRestoredUpload"),
        "单页应在分享更换后静默丢弃旧上传 token"
    );
    assert!(
        body.contains("handysend_ul_client") && body.contains("clientId"),
        "单页应持久化页面 client，用于建会话响应丢失后的重试复用"
    );
    assert!(
        body.contains("isReloadNavigation"),
        "新标签页/复制标签页应丢弃原标签页的上传会话"
    );
    assert!(
        body.contains("interruptRestoredUpload") && body.contains("restoreInterrupted"),
        "单页应在应用已接受但刷新后无法续传时结束会话"
    );
    assert!(body.contains("/i18n.json"), "单页应先拉取文案");
    assert!(body.contains("message.txt"), "单页应支持文本发送");
    assert!(
        body.contains("data-text-action=\"copy\""),
        "文本预览应提供复制入口"
    );
    assert!(
        body.contains("class=\"download-all-bar\""),
        "全选应与下载所选同排"
    );
    assert!(
        body.contains("applySelectionToDom"),
        "全选应原位更新勾选，不重建列表"
    );
    assert!(
        body.contains("previewCache"),
        "文本预览应缓存，重绘时不重新拉取"
    );
    assert!(
        body.contains("#download-status:not(:empty)"),
        "下载通知与操作区之间应保留间距"
    );
    assert!(
        body.contains("syncCapsPolling") && body.contains("checkEventsHealth"),
        "单页应具备 SSE 断线重建与兜底轮询"
    );
    assert!(
        body.contains("lastRevision = -1"),
        "登录/服务重启后应重置文件表版本基线，避免新服务的首个变化被丢弃"
    );
    assert!(
        body.contains("shareUpdatedRetry"),
        "单页应分流 410（分享已更新请刷新）"
    );
    assert!(
        body.contains("location.protocol"),
        "单页应按协议判定展示 HTTPS 自签提示"
    );
    assert!(body.contains("/web/finish"), "单页应上报完成回执");
    assert!(
        body.contains("/web/leave"),
        "页面离开应标记宽限，由刷新后的页面恢复上传状态"
    );
    assert!(
        !body.contains("download data-file-id"),
        "下载链接不应使用 download 属性，否则失效时错误页会被当成文件下载"
    );
    // 上传地址与下载地址同页：`/upload` 应返回同一单页。
    let (up_status, up_headers, up_body) = http_get(addr, "/upload").await;
    assert_eq!(up_status, 200);
    assert!(
        header(&up_headers, "content-type")
            .unwrap_or("")
            .contains("text/html"),
        "上传地址应为 HTML 响应"
    );
    assert!(up_body.contains("upload-section"), "上传地址应含上传段");
    let (missing_status, _, _) = http_get(addr, "/nope").await;
    assert_eq!(missing_status, 404);
    handle.abort();
}

/// fd 内容源：dup 副本直读，重复/并发下载内容一致。
#[tokio::test]
async fn test_download_fd_source_repeatable() {
    use std::os::fd::AsRawFd;
    let ctx = TestContext::fresh();
    let content: &[u8] = b"fd-content-12345";
    let path = ctx.write_file("fd.bin", content);
    let held = std::fs::File::open(&path).expect("打开源文件");
    let mut table: HashMap<String, SharedFile> = HashMap::new();
    table.insert(
        "f".to_string(),
        SharedFile {
            file: test_file_dto("f", "fd.bin", content.len() as u64),
            source: FileSource::Fd(held.as_raw_fd()),
            last_modified_ms: None,
        },
    );
    let (progress_tx, _progress_rx) = mpsc::channel::<ProgressEvent>(64);
    let state = WebServiceState {
        progress_tx: Some(progress_tx),
        ..Default::default()
    };
    state.caps.lock().unwrap().share_state = ShareState::Active;
    state.files.lock().unwrap().replace(table);
    let state = Arc::new(state);
    let (listener, addr) = bind_loopback().await.expect("回环绑定失败");
    let handle = tokio::spawn(run_server(listener, Arc::clone(&state)));
    let token = prepare_accepted(addr, &state).await;
    for _ in 0..2 {
        let (status, _, body) =
            http_get(addr, &format!("/web/download?token={token}&fileId=f")).await;
        assert_eq!(status, 200);
        assert_eq!(body.as_bytes(), content);
    }
    drop(held);
    handle.abort();
}

/// 文案下发：按语言返回对应文案集，无参回退简体中文。
#[tokio::test]
async fn test_i18n_by_language() {
    let (handle, addr, _state, _rx, _ctx) = spawn_test_server(|_, _| {}).await;
    let (status, headers, body) = http_get(addr, "/i18n.json?lang=en-US").await;
    assert_eq!(status, 200);
    assert!(header(&headers, "content-type")
        .unwrap_or("")
        .contains("application/json"));
    assert!(
        body.contains("\"downloadAll\":\"Download all\""),
        "英文文案缺失: {body}"
    );
    let (status, _, body_tw) = http_get(addr, "/i18n.json?lang=zh-TW").await;
    assert_eq!(status, 200);
    assert!(body_tw.contains("下載"), "繁体中文缺失");
    assert!(body.contains("shareUpdatedRetry"), "缺 410 分流文案键");
    assert!(body.contains("httpsHint"), "缺 HTTPS 提示文案键");
    assert!(body.contains("refreshPage"), "缺错误页刷新按钮文案键");
    let (status, _, body_default) = http_get(addr, "/i18n.json").await;
    assert_eq!(status, 200);
    assert!(body_default.contains("全部下载"), "缺省应为简体中文");
    handle.abort();
}

/// 浏览器列表顺序：以应用暂存顺序下发，不按文件名重新排序。
#[tokio::test]
async fn test_prepare_download_returns_app_file_order() {
    let (handle, addr, state, _rx, _ctx) =
        spawn_with_files(vec![("f1", "b.txt", b"b"), ("f2", "a.txt", b"a")]).await;
    *state.file_order.lock().unwrap() = vec!["f2".to_string(), "f1".to_string()];
    let (status, _, body) = http_post(addr, "/web/prepare-download").await;
    assert_eq!(status, 200, "prepare-download 失败: {body}");
    assert!(
        body.contains("\"fileOrder\":[\"f2\",\"f1\"]"),
        "文件顺序未按应用暂存顺序下发: {body}"
    );
    handle.abort();
}

/// 完整链路：prepare→复用→下载字节→批次事件。
#[tokio::test]
async fn test_prepare_download_batch_flow() {
    let content: &[u8] = b"hello web download";
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "hello.txt", content)]).await;
    let token = prepare_download_token(addr).await;
    // 访问事件只记录，不建任务。
    let mut saw_access = false;
    while let Ok(event) = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv()).await {
        if let ProgressEvent::WebAccess { file_count, .. } = event.expect("进度通道关闭") {
            assert_eq!(file_count, 1);
            saw_access = true;
            break;
        }
    }
    assert!(saw_access, "应收到网页访问事件");
    // 复用：同 token 同 IP 直接回表，不建新会话。
    let (reuse_status, _, reuse_body) =
        http_post(addr, &format!("/web/prepare-download?token={token}")).await;
    assert_eq!(reuse_status, 200);
    assert!(reuse_body.contains(&token));
    assert_eq!(state.sessions.lock().unwrap().sessions.len(), 1);
    // 下载：字节一致，头齐全。
    let (dl_status, dl_headers, dl_body) =
        http_get(addr, &format!("/web/download?token={token}&fileId=f1")).await;
    assert_eq!(dl_status, 200);
    assert_eq!(dl_body.as_bytes(), content);
    assert_eq!(
        header(&dl_headers, "content-length"),
        Some(content.len().to_string().as_str())
    );
    assert!(header(&dl_headers, "content-disposition").is_some());
    // 批次事件：started/progress/fileDone/ended。
    let mut saw_started = false;
    let mut saw_progress = false;
    let mut saw_file_done = false;
    let mut saw_ended = false;
    while let Ok(event) = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv()).await {
        match event.expect("进度通道关闭") {
            ProgressEvent::DownloadStarted { .. } => saw_started = true,
            ProgressEvent::DownloadProgress { .. } => saw_progress = true,
            ProgressEvent::DownloadFileDone { .. } => saw_file_done = true,
            ProgressEvent::DownloadEnded { outcome, .. } => {
                assert_eq!(outcome.as_str(), "succeeded");
                saw_ended = true;
            }
            _ => {}
        }
        if saw_started && saw_progress && saw_file_done && saw_ended {
            break;
        }
    }
    assert!(saw_started && saw_progress && saw_file_done && saw_ended);
    // 下载完成回执不再移除下载会话；会话由 TTL 清理。
    let (finish_status, _, _) = http_post(addr, &format!("/web/finish?token={token}")).await;
    assert_eq!(finish_status, 200);
    assert!(state.sessions.lock().unwrap().contains(&token));
    handle.abort();
}

/// 文件表换表时向 SSE 订阅者广播新版本号。
#[tokio::test]
async fn test_file_events_broadcasts_revision() {
    let (handle, _addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    let mut events = state
        .file_events
        .as_ref()
        .expect("测试服务应启用文件表广播")
        .subscribe();
    state.update_files(HashMap::new());
    let revision = tokio::time::timeout(Duration::from_secs(5), events.recv())
        .await
        .expect("等待换表广播超时")
        .expect("换表广播通道关闭");
    assert!(revision.revision >= 2, "换表后版本号应递增");
    assert_eq!(revision.removed.len(), 1, "应带上删除摘要");
    handle.abort();
}

/// 会话结束广播：应用主动结束或超时回收时通知 SSE 页面并携带原因码。
#[tokio::test]
async fn test_session_end_broadcasts_token() {
    let (handle, _addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    let mut events = state
        .session_events
        .as_ref()
        .expect("测试服务应启用会话事件广播")
        .subscribe();
    state.broadcast_session_end("token-1", UploadEndReason::Declined);
    let payload = tokio::time::timeout(Duration::from_secs(5), events.recv())
        .await
        .expect("等待会话结束广播超时")
        .expect("会话事件通道关闭");
    let value: serde_json::Value = serde_json::from_str(&payload).expect("广播应为原因 JSON");
    assert_eq!(value["token"].as_str(), Some("token-1"));
    assert_eq!(value["reason"].as_str(), Some("declined"));
    handle.abort();
}

/// SSE：连接后先收到当前文件表版本，供页面立即校准。
#[tokio::test]
async fn test_file_events_stream_initial_revision() {
    let (handle, addr, _state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    let prefix = http_get_prefix(addr, "/web/events").await;
    assert!(
        prefix.contains("content-type: text/event-stream"),
        "缺 SSE 头"
    );
    assert!(prefix.contains("data: "), "缺初始版本事件");
    assert!(prefix.contains("\"revision\""), "初始事件应带 revision");
    assert!(prefix.contains("\"added\""), "初始事件应带变化摘要字段");
    assert!(
        prefix.contains("retry: 3000"),
        "初始帧应声明重连间隔，帮助 Safari 断线后快速恢复"
    );
    handle.abort();
}

/// 上传入口开关变更经 SSE caps 事件即时推送，页面无需等待轮询。
#[tokio::test]
async fn test_caps_events_stream_pushes_upload_toggle() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!("GET /web/events HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut buf = vec![0u8; 1024];
    let read = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf))
        .await
        .expect("读取 SSE 首包超时")
        .expect("读取 SSE 失败");
    let mut received: String = String::from_utf8_lossy(&buf[..read]).into_owned();
    assert!(
        received.contains("content-type: text/event-stream"),
        "缺 SSE 头：{received}"
    );
    state
        .caps_events
        .as_ref()
        .expect("测试服务应启用 caps 广播")
        .send(())
        .expect("caps 广播失败");
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while !received.contains("event: caps") {
        assert!(
            tokio::time::Instant::now() < deadline,
            "未收到 caps 事件：{received}"
        );
        let read = tokio::time::timeout(Duration::from_secs(1), stream.read(&mut buf)).await;
        match read {
            Ok(Ok(count)) if count > 0 => {
                received.push_str(&String::from_utf8_lossy(&buf[..count]));
            }
            _ => break,
        }
    }
    assert!(
        received.contains("event: caps"),
        "应推送 caps 事件：{received}"
    );
    handle.abort();
}

/// 全部下载：POST 登记批次 → GET ZIP 一次下发。
#[tokio::test]
async fn test_download_batch_streams_zip() {
    let (handle, addr, _state, _rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", b"aaa"), ("f2", "b.txt", b"bbb")]).await;
    let token = prepare_download_token(addr).await;
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId");
    let (zip_status, zip_headers, zip_body) =
        http_get_bytes(addr, &format!("/web/download-batch?batch={batch_id}")).await;
    assert_eq!(zip_status, 200);
    assert!(header(&zip_headers, "content-type")
        .unwrap_or("")
        .contains("application/zip"));
    assert_eq!(
        header(&zip_headers, "content-length").and_then(|v| v.parse::<usize>().ok()),
        Some(zip_body.len()),
        "Content-Length 应等于实际 ZIP 字节数"
    );
    let zip_text = String::from_utf8_lossy(&zip_body);
    assert!(zip_text.contains("a.txt"), "ZIP 缺少 a.txt");
    assert!(zip_text.contains("b.txt"), "ZIP 缺少 b.txt");
    assert!(header(&zip_headers, "content-disposition")
        .unwrap_or("")
        .contains("handysend-"));
    handle.abort();
}

/// 浏览器下载前的 Range 预检不应消费批次，也不应创建下载任务。
#[tokio::test]
async fn test_download_batch_range_probe_keeps_batch() {
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", b"aaa"), ("f2", "b.txt", b"bbb")]).await;
    let token = prepare_download_token(addr).await;
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");

    let (probe_status, probe_headers, probe_body) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=0-0")]).await;
    assert_eq!(probe_status, 206, "预检应回 206");
    assert_eq!(probe_body, b"P", "预检只需返回 ZIP 前导字节");
    let total = header(&probe_headers, "content-range")
        .and_then(|value| value.rsplit('/').next())
        .and_then(|value| value.parse::<usize>().ok())
        .expect("预检缺 Content-Range");
    assert!(total > probe_body.len());
    // 预检不应创建下载任务；渠道里只可能有建会话的 WebAccess。
    while let Ok(event) = progress_rx.try_recv() {
        if let ProgressEvent::DownloadStarted { batch_id: id, .. } = event {
            panic!("Range 预检不应创建下载任务: {id}");
        }
    }
    // 预检之后同一个 batchId 仍可正常下载。
    let (zip_status, zip_headers, zip_body) = http_get_bytes(addr, &path).await;
    assert_eq!(zip_status, 200, "预检后整包下载失败");
    assert_eq!(
        header(&zip_headers, "content-length").and_then(|v| v.parse::<usize>().ok()),
        Some(zip_body.len())
    );
    assert!(String::from_utf8_lossy(&zip_body).contains("a.txt"));
    // 等待成功收口：小 ZIP 的探测可能读完整包，成功也不能消费批次。
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待下载结束超时")
            .expect("进度通道关闭");
        if let ProgressEvent::DownloadEnded { outcome, .. } = event {
            assert_eq!(outcome.as_str(), "succeeded");
            break;
        }
    }
    assert_eq!(
        state.pending_batches.lock().unwrap().len(),
        1,
        "成功下发后批次仍应保留到 TTL"
    );
    let (repeat_status, _, repeat_body) = http_get_bytes(addr, &path).await;
    assert_eq!(repeat_status, 200, "成功后的重复请求仍应可下载");
    assert!(!repeat_body.is_empty());
    handle.abort();
}

/// `Range: bytes=0-` 等价整包：回 206 与完整 Content-Range，成功后批次保留。
#[tokio::test]
async fn test_download_batch_range_from_zero_is_partial() {
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", b"aaa"), ("f2", "b.txt", b"bbb")]).await;
    let token = prepare_download_token(addr).await;
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");

    let (zip_status, zip_headers, zip_body) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=0-")]).await;
    assert_eq!(zip_status, 206);
    assert_eq!(
        header(&zip_headers, "content-length").and_then(|v| v.parse::<usize>().ok()),
        Some(zip_body.len())
    );
    assert_eq!(
        header(&zip_headers, "content-range"),
        Some(format!("bytes 0-{}/{}", zip_body.len() - 1, zip_body.len()).as_str())
    );
    assert!(String::from_utf8_lossy(&zip_body).contains("a.txt"));
    assert!(String::from_utf8_lossy(&zip_body).contains("b.txt"));
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待下载结束超时")
            .expect("进度通道关闭");
        if let ProgressEvent::DownloadEnded { outcome, .. } = event {
            assert_eq!(outcome.as_str(), "succeeded");
            break;
        }
    }
    assert_eq!(
        state.pending_batches.lock().unwrap().len(),
        1,
        "整包成功也保留批次到 TTL"
    );
    handle.abort();
}

/// 非零起点 Range：只回剩余字节，不建任务、不消费批次；随后整包仍可下载。
#[tokio::test]
async fn test_download_batch_resume_range_keeps_batch() {
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", b"aaa"), ("f2", "b.txt", b"bbb")]).await;
    let token = prepare_download_token(addr).await;
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");

    let (probe_status, probe_headers, _) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=0-0")]).await;
    assert_eq!(probe_status, 206);
    let total = header(&probe_headers, "content-range")
        .and_then(|value| value.rsplit('/').next())
        .and_then(|value| value.parse::<usize>().ok())
        .expect("预检缺 Content-Range");
    while progress_rx.try_recv().is_ok() {}

    let (resume_status, resume_headers, resume_body) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=1-")]).await;
    assert_eq!(resume_status, 206);
    assert_eq!(resume_body.len(), total - 1);
    assert_eq!(
        header(&resume_headers, "content-length").and_then(|v| v.parse::<usize>().ok()),
        Some(total - 1)
    );
    assert_eq!(
        header(&resume_headers, "content-range"),
        Some(format!("bytes 1-{}/{}", total - 1, total).as_str())
    );
    assert_eq!(
        resume_body.first().copied(),
        Some(b'K'),
        "应从 ZIP 第二字节开始"
    );
    while let Ok(event) = progress_rx.try_recv() {
        if let ProgressEvent::DownloadStarted { .. } = event {
            panic!("非零起点 Range 不应创建下载任务");
        }
    }
    assert_eq!(
        state.pending_batches.lock().unwrap().len(),
        1,
        "非零起点 Range 不应消费批次"
    );

    // 落在首个本地头内的小分片：提前返回路径也要正确截断。
    let (head_status, head_headers, head_body) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=4-9")]).await;
    assert_eq!(head_status, 206);
    assert_eq!(head_body.len(), 6);
    assert_eq!(
        header(&head_headers, "content-range"),
        Some(format!("bytes 4-9/{total}").as_str())
    );
    assert_eq!(state.pending_batches.lock().unwrap().len(), 1);

    // 分片之后整包仍可下载，批次保留到 TTL。
    let (full_status, _, full_body) = http_get_bytes(addr, &path).await;
    assert_eq!(full_status, 200);
    assert_eq!(full_body.len(), total);
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待下载结束超时")
            .expect("进度通道关闭");
        if let ProgressEvent::DownloadEnded { outcome, .. } = event {
            assert_eq!(outcome.as_str(), "succeeded");
            break;
        }
    }
    assert_eq!(state.pending_batches.lock().unwrap().len(), 1);
    handle.abort();
}

/// 下载管理器先探测后真正下载：首次连接中断后的确认/重试空档不得误取消任务，同批次重试复用同一任务。
#[tokio::test]
async fn test_download_batch_retry_after_client_abort() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let content = vec![b'x'; 32 * 1024 * 1024];
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "big.bin", &content)]).await;
    let token = prepare_download_token(addr).await;
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");
    while progress_rx.try_recv().is_ok() {}

    // 首次连接：读到响应头就断开，模拟浏览器确认下载前的预检请求。
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut buf = vec![0u8; 4096];
    let _ = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut buf))
        .await
        .expect("读取响应超时")
        .expect("读取响应失败");
    drop(stream);

    let mut events: Vec<ProgressEvent> = Vec::new();
    let started_deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut saw_started = false;
    while !saw_started && tokio::time::Instant::now() < started_deadline {
        let remain = started_deadline.saturating_duration_since(tokio::time::Instant::now());
        let event = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待 DownloadStarted 超时")
            .expect("进度通道关闭");
        if matches!(event, ProgressEvent::DownloadStarted { .. }) {
            saw_started = true;
        }
        events.push(event);
    }
    assert!(saw_started, "首次请求应启动下载任务");

    // 浏览器确认弹窗/下载管理器接管需要数秒：宽限内不得自动取消任务。
    tokio::time::sleep(Duration::from_millis(500)).await;
    while let Ok(event) = progress_rx.try_recv() {
        assert!(
            !matches!(event, ProgressEvent::DownloadEnded { .. }),
            "确认/重试空档内不得提前取消任务: {event:?}"
        );
        events.push(event);
    }
    assert_eq!(state.pending_batches.lock().unwrap().len(), 1);

    // 同一 batchId 重试应复用同一协调任务并完整成功，只产生一次 Started/Ended。
    let (zip_status, _, zip_body) = http_get_bytes(addr, &path).await;
    assert_eq!(zip_status, 200, "中断后重试失败");
    assert!(!zip_body.is_empty());
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待下载结束超时")
            .expect("进度通道关闭");
        let ended = matches!(event, ProgressEvent::DownloadEnded { .. });
        events.push(event);
        if ended {
            break;
        }
    }
    let started_count = events
        .iter()
        .filter(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
        .count();
    let succeeded = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. } if outcome.as_str() == "succeeded"
            )
        })
        .count();
    let other_ended = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. } if outcome.as_str() != "succeeded"
            )
        })
        .count();
    assert_eq!(started_count, 1, "重试应复用同一任务: {events:?}");
    assert_eq!(succeeded, 1, "完整覆盖后应成功收口一次: {events:?}");
    assert_eq!(other_ended, 0, "不得出现误取消/失败终态: {events:?}");
    assert_eq!(state.pending_batches.lock().unwrap().len(), 1);
    handle.abort();
}

/// 小 ZIP 的探测请求可能读完整个响应：成功后仍要允许真正的下载再次请求。
#[tokio::test]
async fn test_download_batch_repeat_after_success() {
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", b"aaa"), ("f2", "b.txt", b"bbb")]).await;
    let token = prepare_download_token(addr).await;
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");

    let (first_status, _, first_body) = http_get_bytes(addr, &path).await;
    assert_eq!(first_status, 200);
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待下载结束超时")
            .expect("进度通道关闭");
        if let ProgressEvent::DownloadEnded { outcome, .. } = event {
            assert_eq!(outcome.as_str(), "succeeded");
            break;
        }
    }
    assert_eq!(
        state.pending_batches.lock().unwrap().len(),
        1,
        "成功后批次应保留到 TTL，供真正的下载请求重试"
    );
    let (second_status, _, second_body) = http_get_bytes(addr, &path).await;
    assert_eq!(second_status, 200, "成功后的重复请求不应回 410");
    assert_eq!(second_body.len(), first_body.len());
    handle.abort();
}

/// 复现浏览器下载管理器行为：先发整包 GET 后立即断开，随后用多个并发 Range 分片覆盖整个 ZIP。
/// 单流断开不得取消任务；所有分片共同覆盖完整 ZIP 后只收口一次成功，进度按文件单调到满。
#[tokio::test]
async fn test_download_batch_multi_range_streams_keep_task_and_succeed() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let content_a = vec![b'a'; 32 * 1024 * 1024];
    let content_b: Vec<u8> = (0..(96 * 1024)).map(|i| (i % 251) as u8).collect();
    let content_c = vec![b'c'; 2 * 1024 * 1024];
    let (handle, addr, state, mut progress_rx, _ctx) = spawn_with_files(vec![
        ("f1", "a.bin", content_a.as_slice()),
        ("f2", "b.bin", content_b.as_slice()),
        ("f3", "c.bin", content_c.as_slice()),
    ])
    .await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");
    let (probe_status, probe_headers, _) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=0-0")]).await;
    assert_eq!(probe_status, 206);
    let total_len: u64 = header(&probe_headers, "content-range")
        .and_then(|value| value.rsplit('/').next())
        .and_then(|value| value.parse().ok())
        .expect("预检缺 Content-Range");

    // 1) 初始整包 GET 读到响应头/少量字节后立即断开（浏览器探测/切换多 Range 下载）。
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut buf = vec![0u8; 256];
    let first_read = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut buf))
        .await
        .expect("读取响应超时")
        .expect("读取响应失败");
    assert!(first_read > 0, "应收到响应头/首块字节");
    drop(stream);

    let mut events: Vec<ProgressEvent> = Vec::new();
    let wait_started_deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut saw_started = false;
    while !saw_started && tokio::time::Instant::now() < wait_started_deadline {
        let remain = wait_started_deadline.saturating_duration_since(tokio::time::Instant::now());
        let Some(event) = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待 DownloadStarted 超时")
        else {
            panic!("进度通道提前关闭");
        };
        if matches!(event, ProgressEvent::DownloadStarted { .. }) {
            saw_started = true;
        }
        events.push(event);
    }
    assert!(saw_started, "整包 GET 应启动下载任务");

    // 空闲宽限内不得因单流断开立即发取消终态；等待期间继续排空可能到达的进度事件。
    let quiet_deadline = tokio::time::Instant::now() + Duration::from_millis(300);
    loop {
        let now = tokio::time::Instant::now();
        if now >= quiet_deadline {
            break;
        }
        match tokio::time::timeout(quiet_deadline - now, progress_rx.recv()).await {
            Ok(Some(ProgressEvent::DownloadEnded { outcome, error, .. })) => {
                panic!("单流断开不应立即收口任务: outcome={outcome:?} error={error:?}")
            }
            Ok(Some(event)) => events.push(event),
            Ok(None) => panic!("进度通道提前关闭"),
            Err(_) => break,
        }
    }

    // 后续 Range 流在宽限内到达并共同覆盖整个 ZIP。
    let collect_events = tokio::spawn(async move {
        let mut rest: Vec<ProgressEvent> = Vec::new();
        loop {
            let Some(event) = tokio::time::timeout(Duration::from_secs(10), progress_rx.recv())
                .await
                .expect("等待下载结束超时")
            else {
                panic!("进度通道在终态前关闭");
            };
            let ended = matches!(event, ProgressEvent::DownloadEnded { .. });
            rest.push(event);
            if ended {
                break;
            }
        }
        rest
    });

    let chunk_count = 8u64;
    let mut range_tasks = Vec::new();
    for index in 0..chunk_count {
        let start = total_len * index / chunk_count;
        let end_exclusive = total_len * (index + 1) / chunk_count;
        let range_value = format!("bytes={}-{}", start, end_exclusive - 1);
        let path_for_task = path.clone();
        range_tasks.push(tokio::spawn(async move {
            let (status, headers, body) = http_get_bytes_with_headers(
                addr,
                &path_for_task,
                &[("Range", range_value.as_str())],
            )
            .await;
            (status, headers, body, start, end_exclusive)
        }));
    }
    for task in range_tasks {
        let (status, headers, body, start, end_exclusive) = task.await.expect("Range 请求任务失败");
        assert_eq!(status, 206, "Range 请求应回 206");
        assert_eq!(
            body.len() as u64,
            end_exclusive - start,
            "Range 区间 {start}-{} 返回长度不符",
            end_exclusive - 1
        );
        assert!(header(&headers, "content-range").is_some());
    }
    let tail_events = collect_events.await.expect("事件收集任务失败");
    events.extend(tail_events);

    let started_count = events
        .iter()
        .filter(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
        .count();
    assert_eq!(started_count, 1, "同一批次并发 Range 只能产生一个任务");
    let ended_succeeded = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. }
                    if *outcome == handysend_core::bridge::web::server::DownloadOutcome::Succeeded
            )
        })
        .count();
    let ended_not_succeeded = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. }
                    if *outcome != handysend_core::bridge::web::server::DownloadOutcome::Succeeded
            )
        })
        .count();
    assert_eq!(ended_succeeded, 1, "覆盖完整 ZIP 后应只成功收口一次");
    assert_eq!(
        ended_not_succeeded, 0,
        "多 Range 下载不得出现取消/失败终态: {events:?}"
    );

    for (file_id, total_bytes) in [
        ("f1", content_a.len() as u64),
        ("f2", content_b.len() as u64),
        ("f3", content_c.len() as u64),
    ] {
        let done_count = events
            .iter()
            .filter(|event| {
                matches!(
                    event,
                    ProgressEvent::DownloadFileDone { file_id: id, .. } if id == file_id
                )
            })
            .count();
        assert_eq!(done_count, 1, "文件 {file_id} 应完成一次");
        let mut last_sent = 0u64;
        for event in &events {
            if let ProgressEvent::DownloadProgress {
                file_id: id,
                sent_bytes,
                total_bytes: total,
                ..
            } = event
            {
                if id == file_id {
                    assert_eq!(*total, total_bytes);
                    assert!(*sent_bytes <= total_bytes, "进度不得超过总大小");
                    assert!(*sent_bytes >= last_sent, "单文件进度不得回退: {file_id}");
                    last_sent = *sent_bytes;
                }
            }
        }
        assert_eq!(last_sent, total_bytes, "文件 {file_id} 最终进度应到满");
    }
    assert_eq!(
        state.pending_batches.lock().unwrap().len(),
        1,
        "成功后批次仍应保留到 TTL"
    );
    handle.abort();
}

/// 纯数据 Range 快速路径与完整 ZIP 生成路线逐字节一致，且跨头分片回退同样一致。
#[tokio::test]
async fn test_download_batch_range_data_slice_matches_full_zip() {
    let content_a: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
    let content_b = vec![0x3cu8; 180_000];
    let (handle, addr, _state, mut progress_rx, _ctx) = spawn_with_files(vec![
        ("f1", "a.bin", content_a.as_slice()),
        ("f2", "b.bin", content_b.as_slice()),
    ])
    .await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");

    let (full_status, _, full_zip) = http_get_bytes(addr, &path).await;
    assert_eq!(full_status, 200);
    // 等待整包任务成功收口，后续 Range 复用同批次但不新建任务。
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待整包结束超时")
            .expect("进度通道关闭");
        if matches!(event, ProgressEvent::DownloadEnded { .. }) {
            break;
        }
    }
    let layout = handysend_core::bridge::web::zip_plan::layout(&[
        handysend_core::bridge::web::zip_plan::SizeEntry {
            name_len: "a.bin".len(),
            size: content_a.len() as u64,
        },
        handysend_core::bridge::web::zip_plan::SizeEntry {
            name_len: "b.bin".len(),
            size: content_b.len() as u64,
        },
    ])
    .unwrap();
    assert_eq!(
        full_zip.len() as u64,
        layout.total_len,
        "ZIP 实际长度应与布局一致"
    );
    let data_start = layout.entries[0].header_start + 30 + "a.bin".len() as u64;

    // 完全落在首个大文件数据区内的 Range：走源文件显式偏移直读快速路径。
    let start = data_start + 1234;
    let end_exclusive = start + 70_000;
    let range_value = format!("bytes={start}-{}", end_exclusive - 1);
    let (status, headers, body) =
        http_get_bytes_with_headers(addr, &path, &[("Range", range_value.as_str())]).await;
    assert_eq!(status, 206);
    assert_eq!(
        header(&headers, "content-range"),
        Some(
            format!(
                "bytes {start}-{}/{total}",
                end_exclusive - 1,
                total = full_zip.len()
            )
            .as_str()
        )
    );
    assert_eq!(
        body.as_slice(),
        &full_zip[start as usize..end_exclusive as usize],
        "纯数据 Range 输出必须与完整 ZIP 对应切片逐字节一致"
    );

    // 第二个条目的数据区同样走纯数据直读，验证跨条目偏移计算。
    let second_data_start = layout.entries[1].header_start + 30 + "b.bin".len() as u64;
    let second_start = second_data_start + 100;
    let second_end_exclusive = second_start + 20_000;
    let second_value = format!("bytes={second_start}-{}", second_end_exclusive - 1);
    let (status, _, body) =
        http_get_bytes_with_headers(addr, &path, &[("Range", second_value.as_str())]).await;
    assert_eq!(status, 206);
    assert_eq!(
        body.as_slice(),
        &full_zip[second_start as usize..second_end_exclusive as usize],
        "第二条目纯数据 Range 输出应与完整 ZIP 一致"
    );

    // 跨本地文件头的 Range：回退完整 ZIP 生成路径，但区间字节仍需与完整 ZIP 一致。
    let cross_start = data_start - 20;
    let cross_end_exclusive = data_start + 10_000;
    let cross_value = format!("bytes={cross_start}-{}", cross_end_exclusive - 1);
    let (status, _, body) =
        http_get_bytes_with_headers(addr, &path, &[("Range", cross_value.as_str())]).await;
    assert_eq!(status, 206);
    assert_eq!(
        body.as_slice(),
        &full_zip[cross_start as usize..cross_end_exclusive as usize],
        "跨头 Range 回退路径输出必须与完整 ZIP 一致"
    );

    tokio::time::sleep(Duration::from_millis(50)).await;
    while let Ok(event) = progress_rx.try_recv() {
        assert!(
            !matches!(
                event,
                ProgressEvent::DownloadStarted { .. } | ProgressEvent::DownloadEnded { .. }
            ),
            "已完成批次上的分片复用不应再产生任务终态: {event:?}"
        );
    }
    handle.abort();
}

/// 登录成功后 Cookie 放行 caps / 单页 / 建会话，且建会话不再需要 PIN 参数。
#[tokio::test]
async fn test_pin_gate() {
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.expected_pin.lock().unwrap() = Some("123456".to_string());
    // 单页首帧即锁定，不展示文件内容。
    let (page_status, _, page) = http_get(addr, "/").await;
    assert_eq!(page_status, 200);
    assert!(page.contains("data-auth=\"locked\""));
    // 未登录接口一律 401。
    let (caps_status, _, _) = http_get(addr, "/caps").await;
    assert_eq!(caps_status, 401);
    let (prepare_status, _, _) = http_post(addr, "/web/prepare-download").await;
    assert_eq!(prepare_status, 401);
    // 连续三次错误后进入窗口锁，正确密码也回 429。
    for _ in 0..3 {
        let (wrong_status, _, _) = http_post_bytes(
            addr,
            "/web/auth",
            b"{\"password\":\"000000\"}",
            &[("Content-Type", "application/json")],
        )
        .await;
        assert_eq!(wrong_status, 401);
    }
    let (locked_status, locked_headers, _) = http_post_bytes(
        addr,
        "/web/auth",
        b"{\"password\":\"123456\"}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(locked_status, 429);
    let retry_after = header(&locked_headers, "retry-after")
        .expect("429 应携带 Retry-After")
        .parse::<u64>()
        .expect("Retry-After 应为秒数");
    assert!((1..=60).contains(&retry_after));
    handle.abort();
    // 新服务重新计数：正确密码换取 Cookie 后放行。
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.expected_pin.lock().unwrap() = Some("123456".to_string());
    let (login_status, login_headers, _) = http_post_bytes(
        addr,
        "/web/auth",
        b"{\"password\":\"123456\"}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(login_status, 200);
    let cookie = header(&login_headers, "set-cookie")
        .expect("登录应下发 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();
    assert!(cookie.starts_with("handysend_web_auth="));
    let (caps_status, _, _) =
        http_request_with_headers(addr, "GET", "/caps", &[("Cookie", cookie.as_str())]).await;
    assert_eq!(caps_status, 200);
    let (_, _, page) =
        http_request_with_headers(addr, "GET", "/", &[("Cookie", cookie.as_str())]).await;
    assert!(page.contains("data-auth=\"open\""));
    // 已授权后建下载会话：密码即授权，服务端直接回文件表，不再等待应用确认。
    let (status, _, body) = http_request_with_headers(
        addr,
        "POST",
        "/web/prepare-download",
        &[("Cookie", cookie.as_str())],
    )
    .await;
    assert_eq!(status, 200);
    let json: serde_json::Value = serde_json::from_str(&body).expect("文件表应为 JSON");
    let token: String = json["token"].as_str().expect("应下发 token").to_string();
    assert!(
        state.sessions.lock().unwrap().contains(&token),
        "访问密码正确时应直接建下载会话"
    );
    // 同一浏览器/同 IP 的再次 prepare（如页面响应丢失后重试）复用会话。
    let (again_status, _, again_body) = http_request_with_headers(
        addr,
        "POST",
        &format!("/web/prepare-download?token={token}"),
        &[("Cookie", cookie.as_str())],
    )
    .await;
    assert_eq!(again_status, 200);
    let again_json: serde_json::Value =
        serde_json::from_str(&again_body).expect("复用响应应为 JSON");
    assert_eq!(
        again_json["token"].as_str().unwrap(),
        token,
        "不应重复创建下载会话"
    );
    // 下载链接同样受 Cookie 门禁保护：未带 Cookie 401，带 Cookie 200。
    let download_path = format!("/web/download?token={token}&fileId=f1");
    let (no_cookie, _, _) = http_get(addr, &download_path).await;
    assert_eq!(no_cookie, 401);
    let (with_cookie, _, content) =
        http_request_with_headers(addr, "GET", &download_path, &[("Cookie", cookie.as_str())])
            .await;
    assert_eq!(with_cookie, 200);
    assert_eq!(content.as_bytes(), b"abc");
    handle.abort();
}

/// 能力令牌门禁：二维码与访问密码是并列入口。
/// 裸地址设了密码时给密码页（书签可登录），扫码免密进入；
/// Cookie 绑定 User-Agent，扫码即授权下载。
#[tokio::test]
async fn test_capability_token_exchange_and_binding() {
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.capability.lock().unwrap() = Some("cap-123".to_string());
    *state.expected_pin.lock().unwrap() = Some("123456".to_string());
    // 裸地址无令牌：设了密码 → 密码页（书签/手动输入入口）。
    let (no_token_status, no_token_headers, no_token_body) = http_get(addr, "/").await;
    assert_eq!(no_token_status, 200);
    assert!(header(&no_token_headers, "content-type")
        .unwrap_or("")
        .contains("text/html"));
    assert!(no_token_body.contains("data-auth=\"locked\""));
    // 错误令牌：提示链接失效。
    let (bad_status, _, bad_body) = http_get(addr, "/?t=wrong").await;
    assert_eq!(bad_status, 403);
    assert!(bad_body.contains("访问链接已失效"));
    // 正确令牌：302 到干净地址并下发能力 Cookie。
    let (exchange_status, exchange_headers, _) =
        http_request_with_headers(addr, "GET", "/?t=cap-123", &[("User-Agent", "BrowserA")]).await;
    assert_eq!(exchange_status, 302);
    assert_eq!(header(&exchange_headers, "location"), Some("/"));
    let cap_cookie = header(&exchange_headers, "set-cookie")
        .expect("换令牌应下发 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();
    assert!(cap_cookie.starts_with("handysend_web_cap="));
    // 持 Cookie + 相同 UA：扫码免密码，直接进入内容页。
    let (page_status, _, page) = http_request_with_headers(
        addr,
        "GET",
        "/",
        &[("Cookie", cap_cookie.as_str()), ("User-Agent", "BrowserA")],
    )
    .await;
    assert_eq!(page_status, 200);
    assert!(page.contains("data-auth=\"open\""));
    // UA 变化视为另一个客户端：Cookie 失效。
    let (ua_status, _, _) = http_request_with_headers(
        addr,
        "GET",
        "/caps",
        &[("Cookie", cap_cookie.as_str()), ("User-Agent", "BrowserB")],
    )
    .await;
    assert_eq!(ua_status, 401);
    // 裸地址直接提交密码：不要求先持能力 Cookie（书签场景）。
    let (login_status, login_headers, _) = http_post_bytes(
        addr,
        "/web/auth",
        b"{\"password\":\"123456\"}",
        &[
            ("Content-Type", "application/json"),
            ("User-Agent", "BrowserA"),
        ],
    )
    .await;
    assert_eq!(login_status, 200);
    let auth_cookie = header(&login_headers, "set-cookie")
        .expect("登录应下发密码 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();
    // 仅密码 Cookie 也可进入内容页。
    let (pin_page_status, _, pin_page) = http_request_with_headers(
        addr,
        "GET",
        "/",
        &[("Cookie", auth_cookie.as_str()), ("User-Agent", "BrowserA")],
    )
    .await;
    assert_eq!(pin_page_status, 200);
    assert!(pin_page.contains("data-auth=\"open\""));
    // 仅密码 Cookie 也通过页面门禁（书签登录后可访问接口）。
    let (pin_caps_status, _, _) = http_request_with_headers(
        addr,
        "GET",
        "/caps",
        &[("Cookie", auth_cookie.as_str()), ("User-Agent", "BrowserA")],
    )
    .await;
    assert_eq!(pin_caps_status, 200);
    // 扫码即授权：能力 Cookie 建下载会话直接回文件表，不再等待应用确认。
    let (prepare_status, _, prepare_body) = http_request_with_headers(
        addr,
        "POST",
        "/web/prepare-download",
        &[("Cookie", cap_cookie.as_str()), ("User-Agent", "BrowserA")],
    )
    .await;
    assert_eq!(prepare_status, 200);
    assert!(prepare_body.contains("\"token\""));
    handle.abort();
}

/// 门禁组合矩阵：无门禁、仅访问码、仅能力令牌、两者并存时 API 与 `/` 页面口径一致。
#[tokio::test]
async fn test_auth_gate_matrix_protects_all_api_routes() {
    for mode in ["none", "pin", "cap", "both"] {
        let (handle, addr, state, _rx, _ctx) =
            spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
        match mode {
            "pin" | "both" => {
                *state.expected_pin.lock().unwrap() = Some("123456".to_string());
            }
            _ => {}
        }
        if mode == "cap" || mode == "both" {
            *state.capability.lock().unwrap() = Some("cap-123".to_string());
        }
        let gated = mode != "none";
        let expected_caps = if gated { 401 } else { 200 };
        let (status, _, _) =
            http_request_with_headers(addr, "GET", "/caps", &[("User-Agent", "BrowserA")]).await;
        assert_eq!(status, expected_caps, "{mode} /caps 未带凭据");
        let (status, _, _) = http_request_with_headers(
            addr,
            "POST",
            "/web/prepare-download",
            &[("User-Agent", "BrowserA")],
        )
        .await;
        assert_eq!(status, expected_caps, "{mode} prepare-download 未带凭据");
        let (status, _, _) = http_request_with_headers(
            addr,
            "GET",
            "/web/download?token=missing&fileId=f1",
            &[("User-Agent", "BrowserA")],
        )
        .await;
        assert_eq!(
            status,
            if gated { 401 } else { 403 },
            "{mode} download 未带凭据"
        );
        let (status, _, _) =
            http_request_with_headers(addr, "POST", "/web/handoff", &[("User-Agent", "BrowserA")])
                .await;
        assert_eq!(status, expected_caps, "{mode} handoff 未带凭据");

        let wrong_headers = [
            ("User-Agent", "BrowserA"),
            (
                "Cookie",
                "handysend_web_auth=wrong; handysend_web_cap=wrong",
            ),
        ];
        let (status, _, _) = http_request_with_headers(addr, "GET", "/caps", &wrong_headers).await;
        assert_eq!(status, expected_caps, "{mode} /caps 错误 Cookie");
        let (status, _, _) =
            http_request_with_headers(addr, "POST", "/web/prepare-download", &wrong_headers).await;
        assert_eq!(status, expected_caps, "{mode} prepare-download 错误 Cookie");
        let (status, _, _) = http_request_with_headers(
            addr,
            "GET",
            "/web/download?token=missing&fileId=f1",
            &wrong_headers,
        )
        .await;
        assert_eq!(
            status,
            if gated { 401 } else { 403 },
            "{mode} download 错误 Cookie"
        );
        let (status, _, _) =
            http_request_with_headers(addr, "POST", "/web/handoff", &wrong_headers).await;
        assert_eq!(status, expected_caps, "{mode} handoff 错误 Cookie");

        let mut cookies: Vec<String> = Vec::new();
        if mode == "pin" || mode == "both" {
            let (status, headers, body) = http_post_bytes(
                addr,
                "/web/auth",
                b"{\"password\":\"123456\"}",
                &[
                    ("Content-Type", "application/json"),
                    ("User-Agent", "BrowserA"),
                ],
            )
            .await;
            assert_eq!(status, 200, "{mode} 访问码登录失败: {body}");
            cookies.push(
                header(&headers, "set-cookie")
                    .expect("登录应下发 Cookie")
                    .split(';')
                    .next()
                    .unwrap()
                    .to_string(),
            );
        }
        if mode == "cap" || mode == "both" {
            let (status, headers, _) = http_request_with_headers(
                addr,
                "GET",
                "/?t=cap-123",
                &[("User-Agent", "BrowserA")],
            )
            .await;
            assert_eq!(status, 302, "{mode} 能力令牌换取失败");
            cookies.push(
                header(&headers, "set-cookie")
                    .expect("换码应下发 Cookie")
                    .split(';')
                    .next()
                    .unwrap()
                    .to_string(),
            );
        }
        if cookies.is_empty() {
            cookies.push(String::new());
        }
        for cookie in cookies {
            let mut headers: Vec<(&str, &str)> = vec![("User-Agent", "BrowserA")];
            if !cookie.is_empty() {
                headers.push(("Cookie", cookie.as_str()));
            }
            let (status, _, _) = http_request_with_headers(addr, "GET", "/caps", &headers).await;
            assert_eq!(status, 200, "{mode} 正确凭据 /caps");
            let (status, _, body) =
                http_request_with_headers(addr, "POST", "/web/prepare-download", &headers).await;
            assert_eq!(status, 200, "{mode} 正确凭据 prepare-download: {body}");
            let json: serde_json::Value = serde_json::from_str(&body).unwrap();
            let token = json["token"].as_str().unwrap();
            let (status, _, content) = http_request_with_headers(
                addr,
                "GET",
                &format!("/web/download?token={token}&fileId=f1"),
                &headers,
            )
            .await;
            assert_eq!(status, 200, "{mode} 正确凭据 download");
            assert_eq!(content.as_bytes(), b"abc");
            let (status, _, _) =
                http_request_with_headers(addr, "POST", "/web/handoff", &headers).await;
            assert_eq!(status, 200, "{mode} 正确凭据 handoff");
        }
        handle.abort();
    }
}

/// 原始 UTF-8 查询串（如 `%中`）不得触发 percent_decode panic，服务保持可用。
#[tokio::test]
async fn test_raw_utf8_query_does_not_panic_server() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (handle, addr, _state, _rx, _ctx) = spawn_test_server(|_, _| {}).await;
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("连接失败");
    let request = format!("GET /?x=%中 HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.expect("响应读取失败");
    let text = String::from_utf8_lossy(&raw);
    assert!(
        text.starts_with("HTTP/1.1 200"),
        "原始 UTF-8 查询不应触发 panic: {text}"
    );
    let (status, _, _) = http_get(addr, "/i18n.json").await;
    assert_eq!(status, 200, "异常查询后服务应继续可用");
    handle.abort();
}

/// 协议切换后 Cookie 名必须隔离：HTTPS 下发的 Cookie 带 `Secure`，
/// 浏览器禁止 HTTP 源用同名非 Secure Cookie 覆盖它。若沿用同名，关闭加密传输后
/// 输入正确访问码虽然服务端返回 200，`Set-Cookie` 却被浏览器丢弃，页面反复回到访问码页。
#[tokio::test]
async fn test_protocol_switch_uses_distinct_cookie_names() {
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.expected_pin.lock().unwrap() = Some("123456".to_string());

    // 关闭加密传输（HTTP）：Cookie 不带 Secure，使用 HTTP 名。
    let (http_status, http_headers, _) = http_post_bytes(
        addr,
        "/web/auth",
        b"{\"password\":\"123456\"}",
        &[
            ("Content-Type", "application/json"),
            ("User-Agent", "BrowserA"),
        ],
    )
    .await;
    assert_eq!(http_status, 200);
    let http_cookie = header(&http_headers, "set-cookie").expect("登录应下发 Cookie");
    assert!(http_cookie.starts_with("handysend_web_auth="));
    assert!(!http_cookie.contains("Secure"));

    // 打开加密传输（HTTPS）：改为 HTTPS 名并带 Secure。
    state.caps.lock().unwrap().https_hint = true;
    let (https_status, https_headers, _) = http_post_bytes(
        addr,
        "/web/auth",
        b"{\"password\":\"123456\"}",
        &[
            ("Content-Type", "application/json"),
            ("User-Agent", "BrowserA"),
        ],
    )
    .await;
    assert_eq!(https_status, 200);
    let https_cookie = header(&https_headers, "set-cookie").expect("登录应下发 Cookie");
    assert!(https_cookie.starts_with("handysend_web_auth_https="));
    assert!(https_cookie.contains("Secure"));
    let http_pair = http_cookie.split(';').next().expect("Cookie 格式非法");
    let https_pair = https_cookie.split(';').next().expect("Cookie 格式非法");
    assert_ne!(http_pair, https_pair, "两种协议的 Cookie 名不能相同");

    // HTTPS 下只认 HTTPS 名：HTTP 名残留不放行，新 Cookie 放行（UA 需与登录时一致）。
    let (old_cookie_status, _, _) = http_request_with_headers(
        addr,
        "GET",
        "/caps",
        &[("Cookie", http_pair), ("User-Agent", "BrowserA")],
    )
    .await;
    assert_eq!(old_cookie_status, 401);
    let (new_cookie_status, _, _) = http_request_with_headers(
        addr,
        "GET",
        "/caps",
        &[("Cookie", https_pair), ("User-Agent", "BrowserA")],
    )
    .await;
    assert_eq!(new_cookie_status, 200);

    // 能力令牌 Cookie 同样按协议隔离：两次换取得到不同的 Cookie 名。
    *state.capability.lock().unwrap() = Some("cap-https".to_string());
    let (_, cap_https_headers, _) =
        http_request_with_headers(addr, "GET", "/?t=cap-https", &[("User-Agent", "BrowserA")])
            .await;
    let cap_https = header(&cap_https_headers, "set-cookie").expect("换令牌应下发 Cookie");
    assert!(cap_https.starts_with("handysend_web_cap_https="));
    assert!(cap_https.contains("Secure"));

    // 再次关闭加密传输：服务按新配置重建（新能力令牌），HTTP 名可正常写入。
    state.caps.lock().unwrap().https_hint = false;
    *state.capability.lock().unwrap() = Some("cap-http".to_string());
    let (_, cap_http_headers, _) =
        http_request_with_headers(addr, "GET", "/?t=cap-http", &[("User-Agent", "BrowserA")]).await;
    let cap_http = header(&cap_http_headers, "set-cookie").expect("换令牌应下发 Cookie");
    assert!(cap_http.starts_with("handysend_web_cap="));
    assert!(!cap_http.contains("Secure"));
    handle.abort();
}

/// 微信扫码后生成短期浏览器交接令牌：微信页面保留 `?h=` 供「在浏览器打开」携带，
/// 系统浏览器兑换后免访问码；令牌单次有效，失效时回退访问码页。
#[tokio::test]
async fn test_wechat_browser_handoff() {
    let wechat_ua: &str = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) \
        AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 MicroMessenger/8.0.50";
    let browser_ua: &str = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) \
        AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.capability.lock().unwrap() = Some("cap-wechat".to_string());
    *state.expected_pin.lock().unwrap() = Some("123456".to_string());

    // 微信扫码：302 到带交接令牌的地址，并下发微信 WebView 能力 Cookie。
    let (status, headers, _) =
        http_request_with_headers(addr, "GET", "/?t=cap-wechat", &[("User-Agent", wechat_ua)])
            .await;
    assert_eq!(status, 302);
    let location: String = header(&headers, "location")
        .expect("微信入口应重定向")
        .to_string();
    assert!(
        location.starts_with("/?h="),
        "微信入口应带浏览器交接令牌: {location}"
    );
    let wechat_cookie: String = header(&headers, "set-cookie")
        .expect("微信入口应下发能力 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();

    // 微信页面带 ?h= 打开：不消费交接令牌，按能力 Cookie 正常渲染内容页。
    let (page_status, _, page) = http_request_with_headers(
        addr,
        "GET",
        &location,
        &[
            ("Cookie", wechat_cookie.as_str()),
            ("User-Agent", wechat_ua),
        ],
    )
    .await;
    assert_eq!(page_status, 200);
    assert!(page.contains("data-auth=\"open\""));

    // 系统浏览器打开同一地址：消费交接令牌，302 到干净地址并下发浏览器能力 Cookie。
    let (browser_status, browser_headers, _) =
        http_request_with_headers(addr, "GET", &location, &[("User-Agent", browser_ua)]).await;
    assert_eq!(browser_status, 302);
    assert_eq!(header(&browser_headers, "location"), Some("/"));
    let browser_cookie: String = header(&browser_headers, "set-cookie")
        .expect("浏览器交接应下发能力 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();
    let (page_status, _, page) = http_request_with_headers(
        addr,
        "GET",
        "/",
        &[
            ("Cookie", browser_cookie.as_str()),
            ("User-Agent", browser_ua),
        ],
    )
    .await;
    assert_eq!(page_status, 200);
    assert!(page.contains("data-auth=\"open\""));

    // 交接令牌一次性：第三个浏览器再用同一地址只能回到访问码页。
    let (reuse_status, _, reuse_body) = http_request_with_headers(
        addr,
        "GET",
        &location,
        &[("User-Agent", "ThirdBrowser/1.0")],
    )
    .await;
    assert_eq!(reuse_status, 200);
    assert!(reuse_body.contains("data-auth=\"locked\""));

    // 微信页面可主动取一条新交接令牌（复制浏览器链接兜底）。
    let (handoff_status, _, handoff_body) = http_request_with_headers(
        addr,
        "POST",
        "/web/handoff",
        &[
            ("Cookie", wechat_cookie.as_str()),
            ("User-Agent", wechat_ua),
        ],
    )
    .await;
    assert_eq!(handoff_status, 200);
    let handoff_json: serde_json::Value =
        serde_json::from_str(&handoff_body).expect("交接响应应为 JSON");
    let handoff_token: &str = handoff_json["token"].as_str().expect("交接响应缺 token");
    let handoff_path: String = format!("/?h={handoff_token}");
    let (copy_status, copy_headers, _) =
        http_request_with_headers(addr, "GET", &handoff_path, &[("User-Agent", browser_ua)]).await;
    assert_eq!(copy_status, 302);
    assert_eq!(header(&copy_headers, "location"), Some("/"));
    handle.abort();
}

/// 同一 IP 的浏览器交接令牌有上限：重复生成会淘汰最早一枚，避免有效凭据无限堆积。
#[tokio::test]
async fn test_handoff_token_limit_per_ip() {
    let wechat_ua: &str = "WeChat MicroMessenger/8.0.50";
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.capability.lock().unwrap() = Some("cap-native".to_string());
    *state.expected_pin.lock().unwrap() = Some("123456".to_string());
    // 微信扫码：拿到一枚二维码原生交接令牌与微信 WebView 能力 Cookie。
    let (qr_status, qr_headers, _) =
        http_request_with_headers(addr, "GET", "/?t=cap-native", &[("User-Agent", wechat_ua)])
            .await;
    assert_eq!(qr_status, 302);
    let qr_location: String = header(&qr_headers, "location")
        .expect("扫码应重定向到交接地址")
        .to_string();
    let native_token: String = qr_location
        .strip_prefix("/?h=")
        .expect("二维码交接地址应带 h 参数")
        .to_string();
    let wechat_cookie: String = header(&qr_headers, "set-cookie")
        .expect("扫码应下发能力 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();
    let mut tokens: Vec<String> = Vec::new();
    for _ in 0..9 {
        let (status, _, body) = http_request_with_headers(
            addr,
            "POST",
            "/web/handoff",
            &[
                ("Cookie", wechat_cookie.as_str()),
                ("User-Agent", wechat_ua),
            ],
        )
        .await;
        assert_eq!(status, 200);
        let json: serde_json::Value = serde_json::from_str(&body).expect("交接响应应为 JSON");
        tokens.push(
            json["token"]
                .as_str()
                .expect("交接响应缺 token")
                .to_string(),
        );
    }
    // 复制链接上限 8：最早一枚已被淘汰，浏览器打开只会回退到访问码页。
    let old_path = format!("/?h={}", tokens[0]);
    let (old_status, old_headers, old_body) =
        http_request_with_headers(addr, "GET", &old_path, &[("User-Agent", "Safari/17.0")]).await;
    assert_eq!(old_status, 200);
    assert!(old_body.contains("data-auth=\"locked\""));
    assert_eq!(header(&old_headers, "location"), None);
    // 复制令牌的淘汰不影响二维码原生交接令牌。
    let native_path = format!("/?h={native_token}");
    let (native_status, native_headers, _) =
        http_request_with_headers(addr, "GET", &native_path, &[("User-Agent", "Safari/17.0")])
            .await;
    assert_eq!(native_status, 302);
    assert_eq!(header(&native_headers, "location"), Some("/"));
    // 最后一枚复制令牌仍可兑换。
    let new_path = format!("/?h={}", tokens[8]);
    let (new_status, new_headers, _) =
        http_request_with_headers(addr, "GET", &new_path, &[("User-Agent", "Safari/17.0")]).await;
    assert_eq!(new_status, 302);
    assert_eq!(header(&new_headers, "location"), Some("/"));
    handle.abort();
}

/// 仅能力令牌门禁时，prepare-download 也应直接授权，不等待应用确认。
#[tokio::test]
async fn test_capability_prepare_download_auto_accepts() {
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.capability.lock().unwrap() = Some("cap-auto".to_string());
    let (exchange_status, exchange_headers, _) =
        http_request_with_headers(addr, "GET", "/?t=cap-auto", &[("User-Agent", "BrowserA")]).await;
    assert_eq!(exchange_status, 302);
    let cookie = header(&exchange_headers, "set-cookie")
        .expect("换令牌应下发 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();
    let prepare = tokio::time::timeout(
        Duration::from_secs(2),
        http_request_with_headers(
            addr,
            "POST",
            "/web/prepare-download",
            &[("Cookie", cookie.as_str()), ("User-Agent", "BrowserA")],
        ),
    )
    .await;
    let (status, _, body) = prepare.expect("能力令牌模式下 prepare-download 不应等待确认");
    assert_eq!(status, 200);
    assert!(body.contains("a.txt"));
    handle.abort();
}

/// 未设访问密码时：裸地址仍要求扫码，扫码后直接进入内容页。
#[tokio::test]
async fn test_capability_required_without_password() {
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    *state.capability.lock().unwrap() = Some("cap-123".to_string());
    let (status, _, body) = http_get(addr, "/").await;
    assert_eq!(status, 403);
    assert!(body.contains("请扫描发送方出示的二维码"));
    let (exchange_status, exchange_headers, _) =
        http_request_with_headers(addr, "GET", "/?t=cap-123", &[("User-Agent", "BrowserA")]).await;
    assert_eq!(exchange_status, 302);
    let cookie = header(&exchange_headers, "set-cookie")
        .expect("换令牌应下发 Cookie")
        .split(';')
        .next()
        .expect("Cookie 格式非法")
        .to_string();
    let (page_status, _, page) = http_request_with_headers(
        addr,
        "GET",
        "/",
        &[("Cookie", cookie.as_str()), ("User-Agent", "BrowserA")],
    )
    .await;
    assert_eq!(page_status, 200);
    assert!(page.contains("data-auth=\"open\""));
    handle.abort();
}

/// 同 token 再次 prepare 复用会话，不新增会话。
#[tokio::test]
async fn test_prepare_reuses_token() {
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    let token = prepare_download_token(addr).await;
    let (status, _, body) = http_post(addr, &format!("/web/prepare-download?token={token}")).await;
    assert_eq!(status, 200);
    assert!(body.contains(&token));
    assert_eq!(state.sessions.lock().unwrap().sessions.len(), 1);
    handle.abort();
}

/// revision 隔离：A 取旧表，换表后 B 取新表，并发互不串；
/// 保留期内旧文件可下，过期后 410。
#[tokio::test]
async fn test_revision_isolation_with_retained_files() {
    let (handle, addr, state, _rx, _ctx) =
        spawn_with_files(vec![("a", "a.txt", b"AAA"), ("b", "b.txt", b"BBB")]).await;
    // A 建会话（快照 rev1：a/b）。
    let token_a = prepare_download_token(addr).await;
    // 换表为 b/c（rev2）。
    let mut next: HashMap<String, SharedFile> = HashMap::new();
    let dir = state
        .files
        .lock()
        .unwrap()
        .files
        .get("b")
        .and_then(|entry| match &entry.source {
            FileSource::Path(path) => Some(path.clone()),
            _ => None,
        })
        .expect("b 应在现表");
    let path_c = {
        let c_path = std::env::temp_dir().join(format!(
            "handysend-web-own-c-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::write(&c_path, b"CCC").unwrap();
        c_path.to_string_lossy().into_owned()
    };
    next.insert(
        "b".to_string(),
        SharedFile {
            file: test_file_dto("b", "b.txt", 3),
            source: FileSource::Path(dir),
            last_modified_ms: None,
        },
    );
    next.insert(
        "c".to_string(),
        SharedFile {
            file: test_file_dto("c", "c.txt", 3),
            source: FileSource::Path(path_c.clone()),
            last_modified_ms: None,
        },
    );
    state.update_files(next);
    assert_eq!(state.files.lock().unwrap().revision, 2);
    // B 建会话（快照 rev2：b/c）。
    let token_b = prepare_download_token(addr).await;
    assert_ne!(token_a, token_b);
    // A 下 a（保留期内，200）；A 下 c（不在快照，403）。
    let (a_old_status, _, a_old_body) =
        http_get(addr, &format!("/web/download?token={token_a}&fileId=a")).await;
    assert_eq!(a_old_status, 200);
    assert_eq!(a_old_body.as_bytes(), b"AAA");
    let (a_new_status, _, _) =
        http_get(addr, &format!("/web/download?token={token_a}&fileId=c")).await;
    assert_eq!(a_new_status, 403);
    // B 下 c（200）；B 下 a（不在快照，403）。
    let (b_new_status, _, b_new_body) =
        http_get(addr, &format!("/web/download?token={token_b}&fileId=c")).await;
    assert_eq!(b_new_status, 200);
    assert_eq!(b_new_body.as_bytes(), b"CCC");
    let (b_old_status, _, _) =
        http_get(addr, &format!("/web/download?token={token_b}&fileId=a")).await;
    assert_eq!(b_old_status, 403);
    // 保留过期后，A 下 a 回 410 友好错误页。
    state.retained.lock().unwrap().clear();
    let (gone_status, gone_headers, gone_body) =
        http_get(addr, &format!("/web/download?token={token_a}&fileId=a")).await;
    assert_eq!(gone_status, 410);
    assert!(
        header(&gone_headers, "content-type")
            .unwrap_or("")
            .contains("text/html"),
        "内容失效的直链应为 HTML 错误页"
    );
    assert!(
        gone_body.contains("分享内容已更新"),
        "应提示分享内容已更新：{gone_body}"
    );
    let _ = std::fs::remove_file(&path_c);
    handle.abort();
}

/// 同一会话在换表后再次 prepare：文件表刷新为新版本，旧文件不再出现在快照。
#[tokio::test]
async fn test_session_refreshes_on_revision() {
    let (handle, addr, state, _rx, ctx) = spawn_with_files(vec![("a", "a.txt", b"AAA")]).await;
    let token = prepare_download_token(addr).await;
    let path_b = ctx.write_file("b.txt", b"BBB");
    let mut next: HashMap<String, SharedFile> = HashMap::new();
    next.insert(
        "b".to_string(),
        SharedFile {
            file: test_file_dto("b", "b.txt", 3),
            source: FileSource::Path(path_b.to_string_lossy().into_owned()),
            last_modified_ms: None,
        },
    );
    state.update_files(next);
    let (reuse_status, _, reuse_body) =
        http_post(addr, &format!("/web/prepare-download?token={token}")).await;
    assert_eq!(reuse_status, 200);
    assert!(reuse_body.contains("b.txt"));
    assert!(!reuse_body.contains("a.txt"));
    let (b_status, _, b_body) =
        http_get(addr, &format!("/web/download?token={token}&fileId=b")).await;
    assert_eq!(b_status, 200);
    assert_eq!(b_body.as_bytes(), b"BBB");
    let (a_status, _, _) = http_get(addr, &format!("/web/download?token={token}&fileId=a")).await;
    assert_eq!(a_status, 403);
    handle.abort();
}

/// fd 内容源：换表后 ArkTS 会关闭旧句柄，保留区必须持有 dup 副本，
/// 宽限内旧会话仍能读回正确内容，而不是已关闭/被复用的 fd。
#[tokio::test]
async fn test_retained_fd_survives_handle_close() {
    use std::os::fd::AsRawFd;
    let ctx = TestContext::fresh();
    let path_a = ctx.write_file("a.bin", b"AAA");
    let path_b = ctx.write_file("b.bin", b"BBB");
    let held_a = std::fs::File::open(&path_a).expect("打开 a");
    let held_b = std::fs::File::open(&path_b).expect("打开 b");
    let mut table: HashMap<String, SharedFile> = HashMap::new();
    table.insert(
        "a".to_string(),
        SharedFile {
            file: test_file_dto("a", "a.bin", 3),
            source: FileSource::Fd(held_a.as_raw_fd()),
            last_modified_ms: None,
        },
    );
    table.insert(
        "b".to_string(),
        SharedFile {
            file: test_file_dto("b", "b.bin", 3),
            source: FileSource::Fd(held_b.as_raw_fd()),
            last_modified_ms: None,
        },
    );
    let (progress_tx, progress_rx) = mpsc::channel::<ProgressEvent>(64);
    let (file_events, _) = tokio::sync::broadcast::channel(8);
    let (session_events, _) = tokio::sync::broadcast::channel(8);
    let state = WebServiceState {
        progress_tx: Some(progress_tx),
        file_events: Some(file_events),
        session_events: Some(session_events),
        ..Default::default()
    };
    state.caps.lock().unwrap().share_state = ShareState::Active;
    state.files.lock().unwrap().replace(table);
    let state = Arc::new(state);
    let (listener, addr) = bind_loopback().await.expect("回环绑定失败");
    let handle = tokio::spawn(run_server(listener, Arc::clone(&state)));
    // A 会话快照包含 a/b。
    let token = prepare_download_token(addr).await;
    // 换表只保留 b（新句柄），随后关闭旧句柄（模拟 ArkTS 交接）。
    drop(progress_rx);
    let held_b2 = std::fs::File::open(&path_b).expect("重新打开 b");
    let mut next: HashMap<String, SharedFile> = HashMap::new();
    next.insert(
        "b".to_string(),
        SharedFile {
            file: test_file_dto("b", "b.bin", 3),
            source: FileSource::Fd(held_b2.as_raw_fd()),
            last_modified_ms: None,
        },
    );
    state.update_files(next);
    drop(held_a);
    drop(held_b);
    // 保留区内的 a 仍可下完。
    let (a_status, _, a_body) =
        http_get(addr, &format!("/web/download?token={token}&fileId=a")).await;
    assert_eq!(a_status, 200);
    assert_eq!(a_body.as_bytes(), b"AAA");
    // 宽限结束后 a 不再可用。
    state.retained.lock().unwrap().clear();
    let (gone_status, _, _) =
        http_get(addr, &format!("/web/download?token={token}&fileId=a")).await;
    assert_eq!(gone_status, 410);
    drop(held_b2);
    handle.abort();
}

/// 未知 token / 未知文件一律 403；分享停止回 404。
#[tokio::test]
async fn test_invalid_token_and_stopped_share() {
    let (handle, addr, state, _rx, _ctx) = spawn_with_files(vec![("f1", "a.txt", b"abc")]).await;
    let (unknown_status, unknown_headers, unknown_body) =
        http_get(addr, "/web/download?token=nope&fileId=f1").await;
    assert_eq!(unknown_status, 403);
    assert!(
        header(&unknown_headers, "content-type")
            .unwrap_or("")
            .contains("text/html"),
        "未知 token 的直链应回 HTML 错误页"
    );
    assert!(unknown_body.contains("刷新页面"), "应给出刷新入口");
    // 错误页文案跟随 Accept-Language。
    let (_, _, english_body) = http_request_with_headers(
        addr,
        "GET",
        "/web/download?token=nope&fileId=f1",
        &[("Accept-Language", "en-US,en;q=0.9")],
    )
    .await;
    assert!(
        english_body.contains("Refresh the page"),
        "英文请求应回英文结束提示：{english_body}"
    );
    // 建有效会话后下未知文件。
    let token = prepare_download_token(addr).await;
    let (bad_file_status, _, _) =
        http_get(addr, &format!("/web/download?token={token}&fileId=nope")).await;
    assert_eq!(bad_file_status, 403);
    // 分享停止后新建会话回 404；未知 token 的完成回执仍 200（幂等）。
    state.caps.lock().unwrap().share_state = ShareState::Stopped;
    let (stopped_status, _, _) = http_post(addr, "/web/prepare-download").await;
    assert_eq!(stopped_status, 404);
    let (finish_unknown_status, _, _) = http_post(addr, "/web/finish?token=nope").await;
    assert_eq!(finish_unknown_status, 200);
    handle.abort();
}

/// 建下载会话并返回 token（各下载用例的前置）。
async fn prepare_accepted(addr: SocketAddr, _state: &Arc<WebServiceState>) -> String {
    prepare_download_token(addr).await
}

/// Range 分片：起止/后缀/越界三种形态与终值语义。
#[tokio::test]
async fn test_range_partial_content() {
    // "hello web download" 共 18 字节。
    let content: &[u8] = b"hello web download";
    assert_eq!(content.len(), 18);
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", content)]).await;
    let token = prepare_accepted(addr, &state).await;
    let base = format!("/web/download?token={token}&fileId=f1");
    // 起止分片：bytes=0-4 → "hello"；中途分片不发终值。
    let (status, headers, body) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=0-4")]).await;
    assert_eq!(status, 206);
    assert_eq!(body.as_bytes(), b"hello");
    assert_eq!(header(&headers, "content-range"), Some("bytes 0-4/18"));
    let deadline = tokio::time::Instant::now() + Duration::from_millis(200);
    while tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(50), progress_rx.recv()).await {
            Ok(Some(ProgressEvent::DownloadFileDone { .. })) => {
                panic!("中途分片不应发文件终值");
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }
    // 起始分片：bytes=4- → "o web download"，206。
    let (status, headers, body) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=4-")]).await;
    assert_eq!(status, 206);
    assert_eq!(body.as_bytes(), b"o web download");
    assert_eq!(header(&headers, "content-length"), Some("14"));
    assert_eq!(header(&headers, "content-range"), Some("bytes 4-17/18"));
    // 后缀分片：bytes=-5 → "nload"。
    let (status, _, body) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=-5")]).await;
    assert_eq!(status, 206);
    assert_eq!(body.as_bytes(), b"nload");
    // 越界：416 + 可恢复标记。
    let (status, headers, _) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=99-")]).await;
    assert_eq!(status, 416);
    assert_eq!(header(&headers, "content-range"), Some("bytes */18"));
    // 文本预览（preview=1）只读内容，不建批次/任务。
    let (preview_status, _, preview_body) = http_request_with_headers(
        addr,
        "GET",
        &format!("{base}&preview=1"),
        &[("Range", "bytes=0-4")],
    )
    .await;
    assert_eq!(preview_status, 206);
    assert_eq!(preview_body.as_bytes(), b"hello");
    // 覆盖到末尾但仍非整包的分片：只回字节，不新建任务也不发任务事件。
    let (status, _, _) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=10-")]).await;
    assert_eq!(status, 206);
    tokio::time::sleep(Duration::from_millis(80)).await;
    while let Ok(event) = progress_rx.try_recv() {
        assert!(
            !matches!(
                event,
                ProgressEvent::DownloadStarted { .. }
                    | ProgressEvent::DownloadProgress { .. }
                    | ProgressEvent::DownloadFileDone { .. }
                    | ProgressEvent::DownloadEnded { .. }
            ),
            "纯 Range 分片不应产生任务事件: {event:?}"
        );
    }
    assert!(
        state.single_downloads.lock().unwrap().is_empty(),
        "纯分片结束后协调状态应清理"
    );
    // 整包下载：单流完整下载行为不变，只建一个任务并按 Started→FileDone→Ended 收口。
    let (status, _, body) = http_get(addr, &base).await;
    assert_eq!(status, 200);
    assert_eq!(body.as_bytes(), content);
    let mut events: Vec<ProgressEvent> = Vec::new();
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待整包下载结束超时")
            .expect("进度通道关闭");
        let ended = matches!(event, ProgressEvent::DownloadEnded { .. });
        events.push(event);
        if ended {
            break;
        }
    }
    let started_count = events
        .iter()
        .filter(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
        .count();
    let started_pos = events
        .iter()
        .position(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
        .expect("整包下载应发 Started");
    let done_pos = events
        .iter()
        .position(|event| matches!(event, ProgressEvent::DownloadFileDone { .. }))
        .expect("整包下载应发 FileDone");
    let ended_pos = events
        .iter()
        .position(|event| matches!(event, ProgressEvent::DownloadEnded { .. }))
        .expect("整包下载应发 Ended");
    assert_eq!(started_count, 1);
    assert!(started_pos < done_pos && done_pos < ended_pos);
    assert!(matches!(
        events.last(),
        Some(ProgressEvent::DownloadEnded { outcome, .. })
            if *outcome == handysend_core::bridge::web::server::DownloadOutcome::Succeeded
    ));
    assert!(state.single_downloads.lock().unwrap().is_empty());
    handle.abort();
}

/// 停止分享只标记 stopped 并清空数据，服务仍可响应结束页/ caps。
#[tokio::test]
async fn test_mark_stopped_clears_files_and_broadcasts_caps() {
    let (handle, addr, state, _progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", b"hello")]).await;
    let token = prepare_accepted(addr, &state).await;
    let mut caps_events = state
        .caps_events
        .as_ref()
        .expect("测试服务应启用 caps 广播")
        .subscribe();
    state.mark_stopped();
    tokio::time::timeout(Duration::from_secs(2), caps_events.recv())
        .await
        .expect("停止态应广播 caps")
        .expect("caps 广播通道应可用");
    let (status, _headers, body) = http_request(addr, "GET", "/caps").await;
    assert_eq!(status, 200);
    assert!(body.contains("\"shareState\":\"stopped\""));
    assert!(body.contains("\"hasDownload\":false"));
    // 会话已清空：旧 token 不能再下载。
    let (status, _, _) = http_request(
        addr,
        "GET",
        &format!("/web/download?token={token}&fileId=f1"),
    )
    .await;
    assert_eq!(status, 403);
    handle.abort();
}

/// 关闭信号会结束已建立的旧连接（避免浏览器复用旧连接读到旧状态）。
#[tokio::test]
async fn test_shutdown_signal_closes_existing_connections() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let (handle, addr, state, _progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.txt", b"hello")]).await;
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("连接失败");
    let request = format!("GET /web/events HTTP/1.1\r\nHost: {addr}\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut buf = [0u8; 1024];
    let first = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf))
        .await
        .expect("应收到 SSE 初始响应")
        .expect("SSE 响应读取失败");
    assert!(first > 0, "应收到 SSE 初始响应");
    state.shutdown.trigger();
    loop {
        match tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf)).await {
            Ok(Ok(0)) => break,
            Ok(Ok(_)) => continue,
            Ok(Err(e)) => panic!("关闭后读连接失败: {e}"),
            Err(_) => panic!("关闭信号后连接未及时结束"),
        }
    }
    handle.abort();
}

/// 文本预览允许读取建会话后新增的当前文件；真实下载仍被会话快照隔离。
#[tokio::test]
async fn test_preview_reads_file_added_after_session_snapshot() {
    let (handle, addr, state, _progress_rx, ctx) =
        spawn_with_files(vec![("f1", "old.txt", b"old")]).await;
    let token = prepare_accepted(addr, &state).await;
    // 建会话后换表新增 f2：旧 token 的会话快照只有 f1。
    let path = ctx.write_file("new.txt", b"new preview");
    let mut table: HashMap<String, SharedFile> = HashMap::new();
    table.insert(
        "f2".to_string(),
        SharedFile {
            file: test_file_dto("f2", "new.txt", 11),
            source: FileSource::Path(path.to_string_lossy().into_owned()),
            last_modified_ms: None,
        },
    );
    state.update_files(table);
    let base = format!("/web/download?token={token}&fileId=f2");
    let (status, _headers, body) = http_request_with_headers(
        addr,
        "GET",
        &format!("{base}&preview=1"),
        &[("Range", "bytes=0-2")],
    )
    .await;
    assert_eq!(status, 206);
    assert_eq!(body.as_bytes(), b"new");
    // 预览放行新文件不代表下载放行：无 preview 时仍按旧快照拒绝。
    let (status, _, _) = http_request(addr, "GET", &base).await;
    assert_eq!(status, 403);
    handle.abort();
}

/// 文本预览必须带 Range，范围从 0 开始且不超过 128KiB；空文件预览返回 200 空体。
#[tokio::test]
async fn test_preview_enforces_range_limit_and_empty_file() {
    let large = vec![b'a'; 200 * 1024];
    let (handle, addr, state, _rx, _ctx) =
        spawn_with_files(vec![("f1", "big.txt", &large), ("f2", "empty.txt", b"")]).await;
    let token = prepare_accepted(addr, &state).await;
    let base = format!("/web/download?token={token}&fileId=f1&preview=1");
    let (status, _, _) = http_request(addr, "GET", &base).await;
    assert_eq!(status, 400, "预览缺少 Range 不应整文件下发");
    let (status, _, _) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=1-4")]).await;
    assert_eq!(status, 400, "预览 Range 起点非 0 应拒绝");
    let (status, _, _) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=0-")]).await;
    assert_eq!(status, 400, "预览不限上界且超过 128KiB 应拒绝");
    let (status, _, _) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=0-131072")]).await;
    assert_eq!(status, 400, "预览范围超过 128KiB 应拒绝");
    let (status, headers, body) =
        http_request_with_headers(addr, "GET", &base, &[("Range", "bytes=0-131071")]).await;
    assert_eq!(status, 206);
    assert_eq!(body.as_bytes().len(), 128 * 1024);
    assert_eq!(
        header(&headers, "content-length").as_deref(),
        Some("131072")
    );

    let empty_base = format!("/web/download?token={token}&fileId=f2&preview=1");
    let (status, _, body) =
        http_request_with_headers(addr, "GET", &empty_base, &[("Range", "bytes=0-131071")]).await;
    assert_eq!(status, 200, "空文件预览应返回 200 空体");
    assert!(body.is_empty());
    handle.abort();
}

/// 上传建会话并接受，返回 token。
async fn prepare_upload_accepted(
    addr: SocketAddr,
    state: &Arc<WebServiceState>,
    files_json: &str,
) -> String {
    let body: Vec<u8> = files_json.as_bytes().to_vec();
    let (status, _, resp_body) = http_post_bytes(addr, "/web/prepare-upload", &body, &[]).await;
    assert_eq!(status, 202, "建会话应返回 202: {resp_body}");
    let json: serde_json::Value = serde_json::from_str(&resp_body).expect("建会话响应 JSON");
    let token = json["token"]
        .as_str()
        .expect("建会话响应缺 token")
        .to_string();
    state
        .uploads
        .lock()
        .unwrap()
        .accept(&token, Instant::now())
        .unwrap();
    token
}

/// 起上传专用服务（上传目录为临时目录）。
async fn spawn_upload_server() -> (
    tokio::task::JoinHandle<()>,
    SocketAddr,
    Arc<WebServiceState>,
    mpsc::Receiver<ProgressEvent>,
    TestContext,
) {
    let ctx = TestContext::fresh();
    let (progress_tx, progress_rx) = mpsc::channel::<ProgressEvent>(64);
    let (file_events, _) = tokio::sync::broadcast::channel(8);
    let (session_events, _) = tokio::sync::broadcast::channel(8);
    let state = WebServiceState {
        progress_tx: Some(progress_tx),
        file_events: Some(file_events),
        session_events: Some(session_events),
        ..Default::default()
    };
    state.caps.lock().unwrap().share_state = ShareState::Active;
    state.caps.lock().unwrap().upload_enabled = true;
    *state.alias.lock().unwrap() = "TestDevice".to_string();
    *state.share_id.lock().unwrap() = "share-up".to_string();
    *state.upload_dir.lock().unwrap() = ctx.dir.clone();
    let state = Arc::new(state);
    let (listener, addr) = bind_loopback().await.expect("回环绑定失败");
    let handle = tokio::spawn(run_server(listener, Arc::clone(&state)));
    (handle, addr, state, progress_rx, ctx)
}

/// 上传全链路：建会话→接受→分片上传→落盘一致→终值→完成回执。
#[tokio::test]
async fn test_upload_flow_to_disk() {
    let (handle, addr, state, mut progress_rx, _ctx) = spawn_upload_server().await;
    let content: &[u8] = b"upload content here";
    let token = prepare_upload_accepted(
        addr,
        &state,
        &format!(
            "{{\"files\":[{{\"id\":\"u1\",\"fileName\":\"up.txt\",\"size\":{},\"fileType\":\"text/plain\",\"preview\":\"hello\"}}]}}",
            content.len()
        ),
    )
    .await;
    // 待确认事件已发射（NAPI 侧转确认弹窗用）。
    let mut saw_prepare = false;
    while let Ok(event) = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv()).await {
        match event.expect("进度通道关闭") {
            ProgressEvent::PrepareUploadRequested {
                token: event_token,
                files,
                ..
            } if event_token == token => {
                assert_eq!(files.len(), 1, "待确认事件应携带一个文件");
                assert_eq!(
                    files[0].preview.as_deref(),
                    Some("hello"),
                    "文本消息 preview 应透传"
                );
                saw_prepare = true;
                break;
            }
            _ => {}
        }
    }
    assert!(saw_prepare, "应收到上传待确认事件");
    // 复用：同 token 直接回表。
    let (reuse_status, _, _) = http_post(addr, &format!("/web/prepare-upload?token={token}")).await;
    assert_eq!(reuse_status, 200);
    // 上传字节。
    let (up_status, _, up_body) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u1"),
        content,
        &[],
    )
    .await;
    assert_eq!(up_status, 200);
    assert!(up_body.contains("\"ok\":true"));
    // 落盘一致。
    let landed = state.upload_dir.lock().unwrap().join("up.txt");
    assert_eq!(std::fs::read(&landed).unwrap(), content);
    // 终值携带最终路径。
    let mut saw_done = false;
    while let Ok(event) = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv()).await {
        match event.expect("进度通道关闭") {
            ProgressEvent::UploadDone {
                token: done_token,
                path,
                ..
            } if done_token == token => {
                assert!(path.ends_with("up.txt"));
                saw_done = true;
                break;
            }
            _ => {}
        }
    }
    assert!(saw_done, "应收到上传终值");
    // 重复上传同一文件按幂等成功返回，不重复发完成事件，也不改动已落盘文件。
    let (dup_status, _, dup_body) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u1"),
        content,
        &[],
    )
    .await;
    assert_eq!(dup_status, 200, "重复上传已完成文件应幂等成功: {dup_body}");
    assert!(
        dup_body.contains("\"alreadyDone\":true"),
        "幂等响应应标明已完成: {dup_body}"
    );
    assert_eq!(std::fs::read(&landed).unwrap(), content);
    // 完成回执回收会话，但不得删除已经交付的最终文件。
    let (finish_status, _, _) = http_post(addr, &format!("/web/finish?token={token}")).await;
    assert_eq!(finish_status, 200);
    assert!(!state.uploads.lock().unwrap().contains(&token));
    assert!(landed.exists(), "完成回执不应删除已落盘文件");
    assert_eq!(std::fs::read(&landed).unwrap(), content);
    let part_dir = state.upload_dir.lock().unwrap().join(".handysend-temp/web");
    assert!(!part_dir.exists(), "会话终结后空临时目录应被删除");
    handle.abort();
}

/// 上传中同文件并发请求保留 409，不误报成功。
#[tokio::test]
async fn test_upload_rejects_concurrent_same_file_with_409() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let content: &[u8] = b"abc";
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"u1\",\"fileName\":\"up.txt\",\"size\":3}]}",
    )
    .await;
    {
        let mut uploads = state.uploads.lock().unwrap();
        uploads
            .sessions
            .get_mut(&token)
            .unwrap()
            .files
            .get_mut("u1")
            .unwrap()
            .uploading = true;
    }
    let (status, _, body) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u1"),
        content,
        &[],
    )
    .await;
    assert_eq!(status, 409);
    assert!(body.contains("文件正在上传中"));
    handle.abort();
}

/// 上传建会话超过单批文件数上限时返回 JSON 原因码；恰好上限仍允许进入待确认。
#[tokio::test]
async fn test_upload_prepare_file_count_limit_returns_reason_code() {
    let (handle, addr, _state, _rx, _ctx) = spawn_upload_server().await;
    let make_body = |count: usize| {
        let files: Vec<String> = (0..count)
            .map(|index| {
                format!("{{\"id\":\"f{index}\",\"fileName\":\"f{index}.txt\",\"size\":1}}")
            })
            .collect();
        format!("{{\"files\":[{}]}}", files.join(","))
    };
    const MAX_UPLOAD_FILES: usize = 64;
    let over = make_body(MAX_UPLOAD_FILES + 1);
    let (status, _headers, body) =
        http_post_bytes(addr, "/web/prepare-upload", over.as_bytes(), &[]).await;
    assert_eq!(status, 400);
    let json: serde_json::Value = serde_json::from_str(&body).expect("超限响应应为 JSON 原因码");
    assert_eq!(json["reason"].as_str(), Some("too_many_files"));

    let exact = make_body(MAX_UPLOAD_FILES);
    let (status, _, _) = http_post_bytes(addr, "/web/prepare-upload", exact.as_bytes(), &[]).await;
    assert_eq!(status, 202, "恰好 64 个文件应允许建会话");
    handle.abort();
}

/// 上传状态查询：刷新后恢复用，返回会话状态与文件清单；不改变会话状态。
#[tokio::test]
async fn test_upload_status_reports_session_state() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let content: &[u8] = b"abc";
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"f0\",\"fileName\":\"a.txt\",\"size\":3}]}",
    )
    .await;
    let (status, _, body) = http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert_eq!(status, 200, "状态查询失败: {body}");
    assert!(body.contains("\"state\":\"accepted\""), "{body}");
    assert!(body.contains("\"declaredFiles\":1"), "{body}");
    assert!(body.contains("\"fileName\":\"a.txt\""), "{body}");
    assert!(body.contains("\"done\":false"), "{body}");
    // 上传完成后 done 同步。
    let (up_status, _, _) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=f0"),
        content,
        &[],
    )
    .await;
    assert_eq!(up_status, 200);
    let (_, _, body) = http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert!(body.contains("\"done\":true"), "{body}");
    // 未知 token 回 404，页面据此结束恢复态。
    let (missing, _, _) = http_get(addr, "/web/upload-status?token=missing").await;
    assert_eq!(missing, 404);
    handle.abort();
}

/// 建会话 202 后页面持有 token：同 client 重试复用、不同 client 各自建会话。
#[tokio::test]
async fn test_upload_status_reports_pending_session() {
    let (handle, addr, _state, _rx, _ctx) = spawn_upload_server().await;
    let body = b"{\"files\":[{\"id\":\"f0\",\"fileName\":\"a.txt\",\"size\":3}]}".to_vec();
    // 建会话立即 202，页面据此持有 token。
    let (status, _, resp) =
        http_post_bytes(addr, "/web/prepare-upload?client=page-1", &body, &[]).await;
    assert_eq!(status, 202, "建会话应返回 202: {resp}");
    let json: serde_json::Value = serde_json::from_str(&resp).expect("建会话响应 JSON");
    let token = json["token"].as_str().expect("token").to_string();
    assert!(json["shareId"].as_str().expect("shareId").len() > 0);
    // 同一 client 重试（响应丢失）：复用同一会话。
    let (again, _, again_resp) =
        http_post_bytes(addr, "/web/prepare-upload?client=page-1", &body, &[]).await;
    assert_eq!(again, 202);
    let again_json: serde_json::Value = serde_json::from_str(&again_resp).expect("重试响应 JSON");
    assert_eq!(again_json["token"].as_str().unwrap(), token);
    // 状态查询返回待确认。
    let (status, _, resp) = http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert_eq!(status, 200);
    assert!(resp.contains("\"state\":\"pending\""), "{resp}");
    // 不同 client（新标签页/重开页面）：各自建会话，不复用。
    let (other, _, other_resp) =
        http_post_bytes(addr, "/web/prepare-upload?client=page-2", &body, &[]).await;
    assert_eq!(other, 202);
    let other_json: serde_json::Value = serde_json::from_str(&other_resp).expect("新页面响应 JSON");
    assert_ne!(other_json["token"].as_str().unwrap(), token);
    // 同一 client 换一批文件：结束旧会话，建新会话。
    let changed_body = b"{\"files\":[{\"id\":\"f0\",\"fileName\":\"b.txt\",\"size\":4}]}".to_vec();
    let (changed, _, changed_resp) = http_post_bytes(
        addr,
        "/web/prepare-upload?client=page-1",
        &changed_body,
        &[],
    )
    .await;
    assert_eq!(changed, 202);
    let changed_json: serde_json::Value =
        serde_json::from_str(&changed_resp).expect("换批响应 JSON");
    assert_ne!(changed_json["token"].as_str().unwrap(), token);
    let (old_missing, _, _) = http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert_eq!(old_missing, 404, "换批后旧会话应结束");
    handle.abort();
}

/// 进程被强制终止遗留的半成品：下次接受上传时只清理应用保留临时区，
/// 不触碰目标目录里的用户文件，也不影响最终交付文件。
#[tokio::test]
async fn test_stale_upload_parts_cleaned_on_next_upload() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let dir = state.upload_dir.lock().unwrap().clone();
    let part_dir = dir.join(".handysend-temp/web");
    std::fs::create_dir_all(&part_dir).unwrap();
    let orphan = part_dir.join("orphan.txt");
    let user_file = dir.join("user.txt");
    std::fs::write(&orphan, b"stale-half").unwrap();
    std::fs::write(&user_file, b"user-owned").unwrap();
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":3}]}",
    )
    .await;
    // ArkTS 确认后下发最终落盘目标，触发临时区清理。
    let target = dir.join("a.txt").to_string_lossy().into_owned();
    assert_eq!(
        state
            .uploads
            .lock()
            .unwrap()
            .set_targets(&token, &[("u1".to_string(), target)]),
        1
    );
    assert!(!orphan.exists(), "上次进程遗留的半成品应被清理");
    assert!(user_file.exists(), "目标目录里的用户文件不能删");
    // 正常上传仍可完成并落到最终路径。
    let (up_status, _, _) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u1"),
        b"abc",
        &[],
    )
    .await;
    assert_eq!(up_status, 200);
    assert_eq!(std::fs::read(dir.join("a.txt")).unwrap(), b"abc");
    handle.abort();
}

/// 上传拒绝与过期：会话移除后状态查询回 404 并携带原因码，临时文件清理。
#[tokio::test]
async fn test_upload_decline_and_expire() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let files = "{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":3}]}";
    let body: Vec<u8> = files.as_bytes().to_vec();
    // 拒绝：202 建会话 → decline → 状态查询 404 + declined 原因。
    let (status, _, resp) = http_post_bytes(addr, "/web/prepare-upload", &body, &[]).await;
    assert_eq!(status, 202);
    let json: serde_json::Value = serde_json::from_str(&resp).expect("建会话响应 JSON");
    let token = json["token"].as_str().expect("token").to_string();
    let removed = state.uploads.lock().unwrap().decline(&token);
    assert!(removed.is_some());
    let (missing, _, missing_body) =
        http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert_eq!(missing, 404);
    assert!(
        missing_body.contains("\"reason\":\"declined\""),
        "拒绝原因应随状态查询下发: {missing_body}"
    );
    let (upload_status, _, upload_body) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u1"),
        b"abc",
        &[],
    )
    .await;
    assert_eq!(upload_status, 403);
    assert!(
        upload_body.contains("\"reason\":\"declined\""),
        "已拒绝会话的上传请求应携带原因: {upload_body}"
    );
    // 过期：202 建会话 → expire → 状态查询 404 + pending_timeout 原因。
    let (status, _, resp) = http_post_bytes(addr, "/web/prepare-upload", &body, &[]).await;
    assert_eq!(status, 202);
    let json: serde_json::Value = serde_json::from_str(&resp).expect("建会话响应 JSON");
    let token = json["token"].as_str().expect("token").to_string();
    assert_eq!(
        state
            .uploads
            .lock()
            .unwrap()
            .expire(&token, Some(UploadEndReason::PendingTimeout)),
        Some(UploadEndReason::PendingTimeout)
    );
    let (missing, _, missing_body) =
        http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert_eq!(missing, 404);
    assert!(
        missing_body.contains("\"reason\":\"pending_timeout\""),
        "超时原因应随状态查询下发: {missing_body}"
    );
    handle.abort();
}

/// 上传超时回收：SSE 会话结束与状态查询 404 均携带原因码，页面可按原因提示。
#[tokio::test]
async fn test_upload_timeout_sweep_reports_reason() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let mut events = state
        .session_events
        .as_ref()
        .expect("测试服务应启用会话事件广播")
        .subscribe();
    state.uploads.lock().unwrap().timeouts.pending = Duration::from_millis(10);
    let body = b"{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":3}]}";
    let (status, _, resp) = http_post_bytes(addr, "/web/prepare-upload", body, &[]).await;
    assert_eq!(status, 202);
    let json: serde_json::Value = serde_json::from_str(&resp).expect("建会话响应 JSON");
    let token = json["token"].as_str().expect("token").to_string();
    std::thread::sleep(Duration::from_millis(30));
    // 任一请求入口都会触发惰性打扫：发一个非法建会话请求触发 sweep_all。
    let (sweep_status, _, _) = http_post_bytes(addr, "/web/prepare-upload", b"{}", &[]).await;
    assert_eq!(sweep_status, 400);
    let payload = tokio::time::timeout(Duration::from_secs(5), events.recv())
        .await
        .expect("等待会话结束广播超时")
        .expect("会话事件通道关闭");
    let value: serde_json::Value = serde_json::from_str(&payload).expect("广播应为原因 JSON");
    assert_eq!(value["token"].as_str(), Some(token.as_str()));
    assert_eq!(value["reason"].as_str(), Some("pending_timeout"));
    let (missing, _, missing_body) =
        http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert_eq!(missing, 404);
    assert!(
        missing_body.contains("\"reason\":\"pending_timeout\""),
        "超时回收原因应可查询: {missing_body}"
    );
    handle.abort();
}

/// 上传长度校验：超声明 413，短包 400。
#[tokio::test]
async fn test_upload_size_enforcement() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":3}]}",
    )
    .await;
    // 超声明。
    let (status, _, body) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u1"),
        b"toolong",
        &[],
    )
    .await;
    assert_eq!(status, 413);
    assert!(
        body.contains("\"reason\":\"size_mismatch\""),
        "413 应携带大小不符原因: {body}"
    );
    let part_dir = state.upload_dir.lock().unwrap().join(".handysend-temp/web");
    assert!(!part_dir.exists(), "超量失败后空临时目录应被删除");
    // 短包。
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"u2\",\"fileName\":\"b.txt\",\"size\":10}]}",
    )
    .await;
    let (status, _, body) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u2"),
        b"short",
        &[],
    )
    .await;
    assert_eq!(status, 400);
    assert!(
        body.contains("\"reason\":\"interrupted\""),
        "短包应携带传输中断原因: {body}"
    );
    assert!(!part_dir.exists(), "短包失败后空临时目录应被删除");
    handle.abort();
}

/// 单文件落盘失败回 500 + save_failed 原因码，页面提示接收端保存失败。
#[tokio::test]
async fn test_upload_save_failed_reports_reason() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"u1\",\"fileName\":\"blocked.txt\",\"size\":3}]}",
    )
    .await;
    // 目标最终路径被同名目录占用：临时文件改名落盘失败。
    let dir = state.upload_dir.lock().unwrap().clone();
    std::fs::create_dir(dir.join("blocked.txt")).unwrap();
    let (status, _, body) = http_post_bytes(
        addr,
        &format!("/web/upload?token={token}&fileId=u1"),
        b"abc",
        &[],
    )
    .await;
    assert_eq!(status, 500);
    assert!(
        body.contains("\"reason\":\"save_failed\""),
        "落盘失败应携带保存失败原因: {body}"
    );
    handle.abort();
}

/// 双浏览器并发上传：互不 409，进度各算各的。
#[tokio::test]
async fn test_concurrent_browsers_upload() {
    let (handle, addr, state, mut progress_rx, _ctx) = spawn_upload_server().await;
    let content_a: &[u8] = b"browser A file";
    let content_b: &[u8] = b"browser B file!!";
    let token_a = prepare_upload_accepted(
        addr,
        &state,
        &format!(
            "{{\"files\":[{{\"id\":\"a\",\"fileName\":\"a.txt\",\"size\":{}}}]}}",
            content_a.len()
        ),
    )
    .await;
    let token_b = prepare_upload_accepted(
        addr,
        &state,
        &format!(
            "{{\"files\":[{{\"id\":\"b\",\"fileName\":\"b.txt\",\"size\":{}}}]}}",
            content_b.len()
        ),
    )
    .await;
    assert_ne!(token_a, token_b);
    let path_a = format!("/web/upload?token={token_a}&fileId=a");
    let path_b = format!("/web/upload?token={token_b}&fileId=b");
    let up_a = tokio::spawn(async move { http_post_bytes(addr, &path_a, content_a, &[]).await });
    let up_b = tokio::spawn(async move { http_post_bytes(addr, &path_b, content_b, &[]).await });
    let (res_a, res_b) = tokio::join!(up_a, up_b);
    let (status_a, _, _) = res_a.unwrap();
    let (status_b, _, _) = res_b.unwrap();
    assert_eq!(status_a, 200);
    assert_eq!(status_b, 200);
    assert_eq!(
        std::fs::read(state.upload_dir.lock().unwrap().join("a.txt")).unwrap(),
        content_a
    );
    assert_eq!(
        std::fs::read(state.upload_dir.lock().unwrap().join("b.txt")).unwrap(),
        content_b
    );
    // 两会话各收到自己的终值。
    let mut done_tokens: Vec<String> = Vec::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while done_tokens.len() < 2 && tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(100), progress_rx.recv()).await {
            Ok(Some(ProgressEvent::UploadDone { token, .. })) => done_tokens.push(token),
            Ok(_) => {}
            Err(_) => break,
        }
    }
    assert!(done_tokens.contains(&token_a), "A 应收到终值");
    assert!(done_tokens.contains(&token_b), "B 应收到终值");
    handle.abort();
}

/// 上传未开放与分享停止：404，不建会话。
#[tokio::test]
async fn test_upload_not_enabled_and_stopped() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    state.caps.lock().unwrap().upload_enabled = false;
    let files = "{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":3}]}";
    let body: Vec<u8> = files.as_bytes().to_vec();
    let (status, _, resp) = http_post_bytes(addr, "/web/prepare-upload", &body, &[]).await;
    assert_eq!(status, 404);
    assert!(
        resp.contains("\"reason\":\"upload_disabled\""),
        "上传未开放应携带原因: {resp}"
    );
    assert!(!state
        .uploads
        .lock()
        .unwrap()
        .sessions
        .values()
        .any(|_| true));
    state.caps.lock().unwrap().upload_enabled = true;
    state.caps.lock().unwrap().share_state = ShareState::Stopped;
    let (status, _, resp) = http_post_bytes(addr, "/web/prepare-upload", &body, &[]).await;
    assert_eq!(status, 404);
    assert!(
        resp.contains("\"reason\":\"share_ended\""),
        "分享结束应携带原因: {resp}"
    );
    handle.abort();
}

/// 已接受但从未上传：按等待首包超时收尾并清理。
#[tokio::test]
async fn test_upload_peer_no_upload_sweep() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    state.uploads.lock().unwrap().timeouts =
        handysend_core::bridge::web::session::SessionTimeouts {
            pending: Duration::from_secs(60),
            wait_first_file: Duration::from_millis(10),
            idle: Duration::from_secs(30),
        };
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":3}]}",
    )
    .await;
    std::thread::sleep(Duration::from_millis(30));
    let ended = state
        .uploads
        .lock()
        .unwrap()
        .sweep(std::time::Instant::now());
    assert_eq!(ended.len(), 1);
    assert_eq!(ended[0].0.token, token);
    assert!(!state.uploads.lock().unwrap().contains(&token));
    let (missing, _, missing_body) =
        http_get(addr, &format!("/web/upload-status?token={token}")).await;
    assert_eq!(missing, 404);
    assert!(
        missing_body.contains("\"reason\":\"peer_no_upload\""),
        "未上传超时应可查到原因: {missing_body}"
    );
    handle.abort();
}

/// pending batch 登记时冻结 ZIP 计划：页面刷新 prepare-download 换表后同 batchId 仍按旧计划下发。
#[tokio::test]
async fn test_download_batch_plan_frozen_across_prepare_refresh() {
    let content: Vec<u8> = (0..300u32).map(|index| (index % 251) as u8).collect();
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "a.bin", content.as_slice())]).await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"files\":[\"f1\"],\"all\":false}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();

    // 模拟分享表变更后浏览器页面再次 prepare-download 刷新 token 会话快照。
    {
        let mut files = state.files.lock().unwrap();
        let entry = files.files.get_mut("f1").expect("缺少 f1");
        entry.file.file_name = "renamed.bin".to_string();
        entry.file.size = 1;
    }
    let (refresh_status, _, refresh_body) =
        http_post(addr, &format!("/web/prepare-download?token={token}")).await;
    assert_eq!(refresh_status, 200, "刷新快照失败: {refresh_body}");
    assert!(
        refresh_body.contains("renamed.bin"),
        "刷新后会话应看到新元数据"
    );

    let (status, headers, body) =
        http_get_bytes(addr, &format!("/web/download-batch?batch={batch_id}")).await;
    assert_eq!(status, 200, "冻结计划后的批次下载仍应成功");
    let old_layout = handysend_core::bridge::web::zip_plan::layout(&[
        handysend_core::bridge::web::zip_plan::SizeEntry {
            name_len: "a.bin".len(),
            size: content.len() as u64,
        },
    ])
    .unwrap();
    assert_eq!(
        header(&headers, "content-length").and_then(|value| value.parse::<u64>().ok()),
        Some(old_layout.total_len),
        "Content-Length 必须与登记时冻结的旧计划一致"
    );
    assert_eq!(body.len() as u64, old_layout.total_len);
    assert!(!String::from_utf8_lossy(&body).contains("renamed.bin"));
    let old_data_start = old_layout.entries[0].header_start + 30 + "a.bin".len() as u64;
    assert_eq!(
        &body[old_data_start as usize..old_data_start as usize + content.len()],
        content.as_slice(),
        "ZIP 条目数据应保持登记时冻结的旧大小/内容"
    );
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待冻结计划任务结束超时")
            .expect("进度通道关闭");
        if let ProgressEvent::DownloadEnded { outcome, .. } = event {
            assert_eq!(outcome.as_str(), "succeeded");
            break;
        }
    }
    handle.abort();
}

/// 纯 Range 分片（无整包/bytes=0-）共同覆盖完整个 ZIP：不得产生没有 Started 的任务事件。
#[tokio::test]
async fn test_download_batch_pure_ranges_full_coverage_emit_no_task_events() {
    let content: Vec<u8> = (0..(4 * 1024 * 1024u32))
        .map(|index| (index % 251) as u8)
        .collect();
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "big.bin", content.as_slice())]).await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");
    let (probe_status, probe_headers, _) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=0-0")]).await;
    assert_eq!(probe_status, 206);
    let total: u64 = header(&probe_headers, "content-range")
        .and_then(|value| value.rsplit('/').next())
        .and_then(|value| value.parse().ok())
        .expect("预检缺 Content-Range");
    let mid = total / 2;
    let first_range = format!("bytes=0-{}", mid - 1);
    let second_range = format!("bytes={}-{}", mid, total - 1);
    let path_a = path.clone();
    let path_b = path.clone();
    let task_a = tokio::spawn(async move {
        http_get_bytes_with_headers(addr, &path_a, &[("Range", first_range.as_str())]).await
    });
    let task_b = tokio::spawn(async move {
        http_get_bytes_with_headers(addr, &path_b, &[("Range", second_range.as_str())]).await
    });
    let (status_a, _, body_a) = task_a.await.expect("Range A 任务失败");
    let (status_b, _, body_b) = task_b.await.expect("Range B 任务失败");
    assert_eq!(status_a, 206);
    assert_eq!(status_b, 206);
    assert_eq!(body_a.len() as u64 + body_b.len() as u64, total);
    tokio::time::sleep(Duration::from_millis(100)).await;
    while let Ok(event) = progress_rx.try_recv() {
        assert!(
            !matches!(
                event,
                ProgressEvent::DownloadStarted { .. }
                    | ProgressEvent::DownloadProgress { .. }
                    | ProgressEvent::DownloadFileDone { .. }
                    | ProgressEvent::DownloadEnded { .. }
            ),
            "纯 Range 覆盖完整 ZIP 不得发任务事件: {event:?}"
        );
    }
    assert!(state.zip_batches.lock().unwrap().is_empty());
    handle.abort();
}

/// 构建 entries 中途源缺失失败时，前面已 dup 的 fd 必须释放，不能逐次请求泄漏。
#[tokio::test]
async fn test_download_batch_missing_source_does_not_leak_duplicated_fds() {
    use std::os::fd::AsRawFd;
    let (handle, addr, state, _progress_rx, ctx) =
        spawn_with_files(vec![("f1", "a.bin", b"aaaa"), ("f2", "b.bin", b"bbbb")]).await;
    let f1_path = ctx.dir.join("a.bin");
    let f1_path_string = f1_path.to_string_lossy().into_owned();
    let held_f1 = std::fs::File::open(&f1_path).expect("打开 a.bin 失败");
    {
        let mut files = state.files.lock().unwrap();
        let entry = files.files.get_mut("f1").expect("缺少 f1");
        entry.source = FileSource::Fd(held_f1.as_raw_fd());
    }
    let token = prepare_download_token(addr).await;
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"files\":[\"f1\",\"f2\"],\"all\":false}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    // 移除第二个文件源，使构建 entries 在 f2 处提前返回 410。
    state.files.lock().unwrap().files.remove("f2");
    let count_open_fds_for = |target: &str| -> usize {
        let mut count = 0usize;
        if let Ok(entries) = std::fs::read_dir("/proc/self/fd") {
            for entry in entries.flatten() {
                if let Ok(link) = std::fs::read_link(entry.path()) {
                    if link.to_string_lossy() == target {
                        count += 1;
                    }
                }
            }
        }
        count
    };
    let before = count_open_fds_for(&f1_path_string);
    for _ in 0..20 {
        let status = http_get_bytes(addr, &format!("/web/download-batch?batch={batch_id}"))
            .await
            .0;
        assert_eq!(status, 410);
    }
    tokio::time::sleep(Duration::from_millis(50)).await;
    let after = count_open_fds_for(&f1_path_string);
    assert_eq!(
        after, before,
        "构建 entries 失败不应泄漏 dup fd: before={before} after={after}"
    );
    drop(held_f1);
    handle.abort();
}

/// 单文件越界 Range 返回 416 时也必须关闭已 dup 的 fd，不能逐次请求泄漏。
#[tokio::test]
async fn test_single_file_unsatisfiable_range_does_not_leak_duplicated_fds() {
    use std::os::fd::AsRawFd;
    let (handle, addr, state, _progress_rx, ctx) =
        spawn_with_files(vec![("f1", "a.bin", b"aaaa")]).await;
    let f1_path = ctx.dir.join("a.bin");
    let f1_path_string = f1_path.to_string_lossy().into_owned();
    let held_f1 = std::fs::File::open(&f1_path).expect("打开 a.bin 失败");
    {
        let mut files = state.files.lock().unwrap();
        let entry = files.files.get_mut("f1").expect("缺少 f1");
        entry.source = FileSource::Fd(held_f1.as_raw_fd());
    }
    let token = prepare_download_token(addr).await;
    let path = format!("/web/download?token={token}&fileId=f1");
    let count_open_fds_for = |target: &str| -> usize {
        let mut count = 0usize;
        if let Ok(entries) = std::fs::read_dir("/proc/self/fd") {
            for entry in entries.flatten() {
                if let Ok(link) = std::fs::read_link(entry.path()) {
                    if link.to_string_lossy() == target {
                        count += 1;
                    }
                }
            }
        }
        count
    };
    let before = count_open_fds_for(&f1_path_string);
    for _ in 0..20 {
        let (status, headers, _) =
            http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=99-")]).await;
        assert_eq!(status, 416);
        assert_eq!(header(&headers, "content-range"), Some("bytes */4"));
    }
    tokio::time::sleep(Duration::from_millis(50)).await;
    let after = count_open_fds_for(&f1_path_string);
    assert_eq!(
        after, before,
        "越界 Range 提前返回不应泄漏 dup fd: before={before} after={after}"
    );
    drop(held_f1);
    handle.abort();
}

/// 单文件下载被浏览器拆成整包探测 + 并发 Range 分片：聚合为同一任务并成功收口。
#[tokio::test]
async fn test_single_file_multi_range_streams_share_task_and_succeed() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let content: Vec<u8> = (0..(16 * 1024 * 1024u32))
        .map(|index| (index % 251) as u8)
        .collect();
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "big.bin", content.as_slice())]).await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let path = format!("/web/download?token={token}&fileId=f1");

    // 1) 初始整包 GET 读到响应头/少量字节后断开（浏览器切换多 Range 下载）。
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut buf = [0u8; 256];
    let first_read = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut buf))
        .await
        .expect("读取响应超时")
        .expect("读取响应失败");
    assert!(first_read > 0);
    drop(stream);

    let mut events: Vec<ProgressEvent> = Vec::new();
    let mut saw_started = false;
    let started_deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while !saw_started && tokio::time::Instant::now() < started_deadline {
        let remain = started_deadline.saturating_duration_since(tokio::time::Instant::now());
        let event = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待单文件 Started 超时")
            .expect("进度通道关闭");
        if matches!(event, ProgressEvent::DownloadStarted { .. }) {
            saw_started = true;
        }
        events.push(event);
    }
    assert!(saw_started, "整包 GET 应启动单文件任务");

    let collect_events = tokio::spawn(async move {
        let mut rest: Vec<ProgressEvent> = Vec::new();
        loop {
            let event = tokio::time::timeout(Duration::from_secs(10), progress_rx.recv())
                .await
                .expect("等待单文件结束超时")
                .expect("进度通道关闭");
            let ended = matches!(event, ProgressEvent::DownloadEnded { .. });
            rest.push(event);
            if ended {
                break;
            }
        }
        rest
    });

    let total = content.len();
    let chunks = 4usize;
    let mut range_tasks = Vec::new();
    for index in 0..chunks {
        let start = total * index / chunks;
        let end_exclusive = total * (index + 1) / chunks;
        let range_value = format!("bytes={start}-{}", end_exclusive - 1);
        let path_for_task = path.clone();
        range_tasks.push(tokio::spawn(async move {
            let (status, headers, body) = http_get_bytes_with_headers(
                addr,
                &path_for_task,
                &[("Range", range_value.as_str())],
            )
            .await;
            (status, headers, body, start, end_exclusive)
        }));
    }
    for task in range_tasks {
        let (status, headers, body, start, end_exclusive) = task.await.expect("Range 请求任务失败");
        assert_eq!(status, 206);
        assert_eq!(header(&headers, "content-range").is_some(), true);
        assert_eq!(&body, &content[start..end_exclusive]);
    }
    let tail_events = collect_events.await.expect("事件收集任务失败");
    events.extend(tail_events);

    let started_count = events
        .iter()
        .filter(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
        .count();
    assert_eq!(
        started_count, 1,
        "同文件并发 Range 只能产生一个任务 Started"
    );
    let done_count = events
        .iter()
        .filter(|event| matches!(event, ProgressEvent::DownloadFileDone { .. }))
        .count();
    assert_eq!(done_count, 1, "整文件完成事件只能发一次");
    let ended_succeeded = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. }
                    if *outcome == handysend_core::bridge::web::server::DownloadOutcome::Succeeded
            )
        })
        .count();
    let ended_other = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. }
                    if *outcome != handysend_core::bridge::web::server::DownloadOutcome::Succeeded
            )
        })
        .count();
    assert_eq!(ended_succeeded, 1);
    assert_eq!(
        ended_other, 0,
        "并发 Range 不得产生取消/失败终态: {events:?}"
    );
    let mut last_progress = 0u64;
    for event in &events {
        if let ProgressEvent::DownloadProgress {
            sent_bytes,
            total_bytes,
            ..
        } = event
        {
            assert_eq!(*total_bytes, content.len() as u64);
            assert!(*sent_bytes <= content.len() as u64);
            assert!(*sent_bytes >= last_progress);
            last_progress = *sent_bytes;
        }
    }
    assert_eq!(last_progress, content.len() as u64);
    assert!(state.single_downloads.lock().unwrap().is_empty());
    assert!(state.active_batches.lock().unwrap().is_empty());
    handle.abort();
}

/// 应用取消 ZIP 下载批次：立即终结旧任务、截断活动流，并拒绝同 batchId 的后续 GET/Range 重试。
#[tokio::test]
async fn test_download_batch_app_cancel_rejects_retries_and_stops_streams() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let content = vec![b'c'; 32 * 1024 * 1024];
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "big.bin", &content)]).await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let (batch_status, _, batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(batch_status, 200, "批次登记失败: {batch_body}");
    let batch: serde_json::Value = serde_json::from_str(&batch_body).unwrap();
    let batch_id = batch["batchId"].as_str().expect("缺 batchId").to_string();
    let path = format!("/web/download-batch?batch={batch_id}");

    // 发起整包下载并暂停读取，保持一个活动响应流模拟浏览器正在下载。
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let mut events: Vec<ProgressEvent> = Vec::new();
    let started_deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut saw_started = false;
    while !saw_started && tokio::time::Instant::now() < started_deadline {
        let remain = started_deadline.saturating_duration_since(tokio::time::Instant::now());
        let event = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待 DownloadStarted 超时")
            .expect("进度通道关闭");
        if matches!(event, ProgressEvent::DownloadStarted { .. }) {
            saw_started = true;
        }
        events.push(event);
    }
    assert!(saw_started, "整包下载应启动任务");
    let mut head = [0u8; 1024];
    let first_read = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut head))
        .await
        .expect("读取响应超时")
        .expect("读取响应失败");
    assert!(first_read > 0, "应收到响应头/首块字节");

    state
        .cancel_download_batch(&batch_id)
        .expect("应用取消下载批次失败");
    let ended_deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    loop {
        let remain = ended_deadline.saturating_duration_since(tokio::time::Instant::now());
        let event = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待取消终态超时")
            .expect("进度通道关闭");
        let ended = matches!(event, ProgressEvent::DownloadEnded { .. });
        events.push(event);
        if ended {
            break;
        }
    }
    // 取消后同一批次任何重试（整包、bytes=0-、续传 Range）都必须被拒绝。
    let (full_status, _, _) = http_get(addr, &path).await;
    assert_eq!(full_status, 410, "取消后同批次整包请求应被拒绝");
    let (range_status, _, _) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=0-")]).await;
    assert_eq!(range_status, 410, "取消后同批次 Range 重试应被拒绝");
    let (resume_status, _, _) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=1000-")]).await;
    assert_eq!(resume_status, 410, "取消后同批次续传分片应被拒绝");
    // 原活动流应被尽快截断，不能继续下发完整内容。
    let mut rest = Vec::new();
    tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut rest))
        .await
        .expect("取消后旧连接未及时结束")
        .expect("读取旧连接失败");
    assert!(
        first_read + rest.len() < content.len(),
        "取消后活动流不应继续下发完整内容: received={}",
        first_read + rest.len()
    );
    tokio::time::sleep(Duration::from_millis(100)).await;
    while let Ok(event) = progress_rx.try_recv() {
        events.push(event);
    }
    let started_count = events
        .iter()
        .filter(|event| matches!(event, ProgressEvent::DownloadStarted { .. }))
        .count();
    let cancelled_count = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. } if outcome.as_str() == "cancelled"
            )
        })
        .count();
    let success_or_failed = events
        .iter()
        .filter(|event| {
            matches!(
                event,
                ProgressEvent::DownloadEnded { outcome, .. } if outcome.as_str() != "cancelled"
            )
        })
        .count();
    assert_eq!(started_count, 1, "取消后不得为旧批次新建任务: {events:?}");
    assert_eq!(cancelled_count, 1, "取消终态只能发一次: {events:?}");
    assert_eq!(
        success_or_failed, 0,
        "取消后不得出现成功/失败终态: {events:?}"
    );

    // 取消按 batchId 隔离：页面重新登记的新批次仍可正常下载。
    let (new_batch_status, _, new_batch_body) = http_post_bytes(
        addr,
        &format!("/web/download-batch?token={token}"),
        b"{\"all\":true}",
        &[("Content-Type", "application/json")],
    )
    .await;
    assert_eq!(new_batch_status, 200, "新批次登记失败: {new_batch_body}");
    let new_batch: serde_json::Value = serde_json::from_str(&new_batch_body).unwrap();
    let new_batch_id = new_batch["batchId"].as_str().expect("缺新 batchId");
    assert_ne!(new_batch_id, batch_id.as_str());
    let (new_status, _, new_body) =
        http_get_bytes(addr, &format!("/web/download-batch?batch={new_batch_id}")).await;
    assert_eq!(new_status, 200, "新批次应可正常下载");
    assert!(!new_body.is_empty());
    handle.abort();
}

/// 应用取消单文件下载：同 dl 尝试的重试被拒绝、旧流被截断；重新点击生成的新 dl 仍可下载。
#[tokio::test]
async fn test_single_file_app_cancel_rejects_same_attempt_and_allows_new_attempt() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let content = vec![b's'; 32 * 1024 * 1024];
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "big.bin", &content)]).await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let path = format!("/web/download?token={token}&fileId=f1&dl=attempt-1");
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .expect("请求写入失败");
    let started_deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut old_batch_id = String::new();
    while old_batch_id.is_empty() && tokio::time::Instant::now() < started_deadline {
        let remain = started_deadline.saturating_duration_since(tokio::time::Instant::now());
        let event = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待 DownloadStarted 超时")
            .expect("进度通道关闭");
        if let ProgressEvent::DownloadStarted { batch_id, .. } = event {
            old_batch_id = batch_id;
        }
    }
    assert!(!old_batch_id.is_empty(), "整包下载应启动任务");
    let mut head = [0u8; 1024];
    let first_read = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut head))
        .await
        .expect("读取响应超时")
        .expect("读取响应失败");
    assert!(first_read > 0, "应收到响应头/首块字节");

    state
        .cancel_download_batch(&old_batch_id)
        .expect("应用取消单文件下载失败");
    let ended_deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    loop {
        let remain = ended_deadline.saturating_duration_since(tokio::time::Instant::now());
        let event = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待取消终态超时")
            .expect("进度通道关闭");
        if let ProgressEvent::DownloadEnded { outcome, .. } = event {
            assert_eq!(outcome.as_str(), "cancelled");
            break;
        }
    }
    // 同一 dl 尝试的整包/Range 重试一律拒绝。
    let (same_status, _, _) = http_get(addr, &path).await;
    assert_eq!(same_status, 410, "取消后同 dl 尝试应被拒绝");
    let (same_range_status, _, _) =
        http_get_bytes_with_headers(addr, &path, &[("Range", "bytes=0-")]).await;
    assert_eq!(same_range_status, 410, "取消后同 dl Range 重试应被拒绝");
    // 旧活动流应迅速截断。
    let mut rest = Vec::new();
    tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut rest))
        .await
        .expect("取消后旧连接未及时结束")
        .expect("读取旧连接失败");
    assert!(
        first_read + rest.len() < content.len(),
        "取消后旧流不应继续下发完整内容: received={}",
        first_read + rest.len()
    );

    // 用户重新点击下载生成新 dl：允许建立新任务并完整成功。
    let new_path = format!("/web/download?token={token}&fileId=f1&dl=attempt-2");
    let (new_status, _, new_body) = http_get_bytes(addr, &new_path).await;
    assert_eq!(new_status, 200, "新下载尝试应可正常开始");
    assert_eq!(new_body.len(), content.len(), "新尝试应下发完整文件");
    let mut new_batch_id = String::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut new_ended_succeeded = false;
    while !new_ended_succeeded && tokio::time::Instant::now() < deadline {
        let remain = deadline.saturating_duration_since(tokio::time::Instant::now());
        let event = tokio::time::timeout(remain, progress_rx.recv())
            .await
            .expect("等待新下载事件超时")
            .expect("进度通道关闭");
        match event {
            ProgressEvent::DownloadStarted { batch_id, .. } => new_batch_id = batch_id,
            ProgressEvent::DownloadEnded { outcome, .. } if outcome.as_str() == "succeeded" => {
                new_ended_succeeded = true;
            }
            _ => {}
        }
    }
    assert!(!new_batch_id.is_empty(), "新尝试应产生新的任务标识");
    assert_ne!(new_batch_id, old_batch_id);
    assert!(new_ended_succeeded, "新尝试应成功收口");
    handle.abort();
}

/// 0 字节单文件整包下载：无数据块也能产生 Started→FileDone(0)→Ended(succeeded)。
#[tokio::test]
async fn test_single_file_zero_byte_download_emits_success() {
    let (handle, addr, state, mut progress_rx, _ctx) =
        spawn_with_files(vec![("f1", "empty.bin", b"")]).await;
    let token = prepare_download_token(addr).await;
    while progress_rx.try_recv().is_ok() {}
    let (status, _, body) =
        http_get_bytes(addr, &format!("/web/download?token={token}&fileId=f1")).await;
    assert_eq!(status, 200);
    assert!(body.is_empty());
    let mut events: Vec<ProgressEvent> = Vec::new();
    loop {
        let event = tokio::time::timeout(Duration::from_secs(5), progress_rx.recv())
            .await
            .expect("等待 0 字节下载结束超时")
            .expect("进度通道关闭");
        let ended = matches!(event, ProgressEvent::DownloadEnded { .. });
        events.push(event);
        if ended {
            break;
        }
    }
    assert!(matches!(
        events.first(),
        Some(ProgressEvent::DownloadStarted { .. })
    ));
    assert_eq!(
        events
            .iter()
            .filter(|event| matches!(
                event,
                ProgressEvent::DownloadFileDone { total_bytes: 0, .. }
            ))
            .count(),
        1
    );
    assert!(matches!(
        events.last(),
        Some(ProgressEvent::DownloadEnded { outcome, .. })
            if *outcome == handysend_core::bridge::web::server::DownloadOutcome::Succeeded
    ));
    assert!(state.single_downloads.lock().unwrap().is_empty());
    handle.abort();
}

/// prepare-upload 重复 fileId 直接拒绝，避免 declaredFiles 与条目数不一致。
#[tokio::test]
async fn test_upload_prepare_rejects_duplicate_file_id() {
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let body = b"{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":1},{\"id\":\"u1\",\"fileName\":\"b.txt\",\"size\":2}]}";
    let (status, _, _) = http_post_bytes(addr, "/web/prepare-upload", body, &[]).await;
    assert_eq!(status, 400);
    assert!(state.uploads.lock().unwrap().sessions.is_empty());
    handle.abort();
}

/// 卡死/断网的上传请求体应在空闲超时后退出并清理临时文件，会话仍可被 sweep 回收。
#[tokio::test]
async fn test_stalled_upload_body_times_out_and_cleans_resources() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (handle, addr, state, _rx, _ctx) = spawn_upload_server().await;
    let token = prepare_upload_accepted(
        addr,
        &state,
        "{\"files\":[{\"id\":\"u1\",\"fileName\":\"a.txt\",\"size\":100}]}",
    )
    .await;
    state.uploads.lock().unwrap().timeouts.idle = Duration::from_millis(150);
    let dir = state.upload_dir.lock().unwrap().clone();
    let part_dir = dir.join(".handysend-temp/web");
    let mut stream = tokio::net::TcpStream::connect(addr)
        .await
        .expect("回环连接失败");
    let request = format!(
        "POST /web/upload?token={token}&fileId=u1 HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nContent-Length: 100\r\n\r\n"
    );
    stream.write_all(request.as_bytes()).await.unwrap();
    // 只发少量字节后保持连接不结束，等待服务端读超时。
    stream.write_all(b"abc").await.unwrap();
    let mut raw = Vec::new();
    tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut raw))
        .await
        .expect("上传请求体读超时后应在限定时间内返回响应")
        .expect("读取响应失败");
    let text = String::from_utf8_lossy(&raw);
    assert!(text.starts_with("HTTP/1.1 400"), "超时应回 400: {text}");
    {
        let uploads = state.uploads.lock().unwrap();
        let session = uploads.sessions.get(&token).expect("会话应仍待 sweep 回收");
        assert!(
            !session.files["u1"].uploading,
            "超时后应解除 uploading 标记"
        );
    }
    assert!(!part_dir.exists(), "请求体超时后应清理临时文件/空目录");
    let ended = state
        .uploads
        .lock()
        .unwrap()
        .sweep(Instant::now() + Duration::from_millis(500));
    assert_eq!(ended.len(), 1);
    assert_eq!(ended[0].0.token, token);
    assert_eq!(
        ended[0].1,
        handysend_core::bridge::web::session::SessionEndReason::PeerIdle
    );
    assert!(!state.uploads.lock().unwrap().contains(&token));
    handle.abort();
}
