//! 上传会话（浏览器 → 本机，每客户端独立槽）。
//!
//! 与下载对称：token 键代替旧 v2 全局单槽，多浏览器同传不 409。
//! 字节落盘由服务端直接写暂存目录（测试）/接收目录（生产接线时
//! ArkTS 指定）；完成路径经进度事件上报，由 ArkTS 归档到
//! Download 与接收历史。接受即全量（不再逐文件挑）。
//!
//! 未完成的字节写在目标目录下的应用保留子目录
//! `.handysend-temp/web/`，完成后同目录原子改名。会话终结时删除未完成文件并
//! 移除已空的子目录；网页协议子目录由本应用独占，进程被强制终止时遗留的
//! 半成品在下次接受上传时清理，不会触碰其他协议临时文件或用户文件。旧名
//! `.handysend-upload-part/` 作为 legacy 目录 best-effort 清理。

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use tokio::sync::oneshot;

use crate::bridge::temp_workspace;
use crate::bridge::web::session::{SessionEndReason, SessionTimeouts};

/// 上传失败/终结原因（HTTP JSON、SSE 与墓碑共用原因码，页面据此展示具体提示）。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum UploadEndReason {
    /// 应用端拒绝接收（含确认前落盘目标准备失败）。
    Declined,
    /// 等待确认超时。
    PendingTimeout,
    /// 已接受但浏览器未开始上传。
    PeerNoUpload,
    /// 传输中长时间无数据。
    PeerIdle,
    /// 应用端主动结束任务。
    UserCancelled,
    /// 页面关闭宽限到期。
    PageClosed,
    /// 分享结束或服务停止。
    ShareEnded,
    /// 网页上传入口未开启。
    UploadDisabled,
    /// 接收端落盘失败（写盘/改名失败或上传目录不可用）。
    SaveFailed,
    /// 文件大小与声明不一致。
    SizeMismatch,
    /// 单次上传文件数量超过上限。
    TooManyFiles,
    /// 上传请求体读取失败/传输中断。
    Interrupted,
}

impl UploadEndReason {
    /// 稳定原因码（页面按此映射文案，修改需同步单页映射表）。
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Declined => "declined",
            Self::PendingTimeout => "pending_timeout",
            Self::PeerNoUpload => "peer_no_upload",
            Self::PeerIdle => "peer_idle",
            Self::UserCancelled => "user_cancelled",
            Self::PageClosed => "page_closed",
            Self::ShareEnded => "share_ended",
            Self::UploadDisabled => "upload_disabled",
            Self::SaveFailed => "save_failed",
            Self::SizeMismatch => "size_mismatch",
            Self::TooManyFiles => "too_many_files",
            Self::Interrupted => "interrupted",
        }
    }

    /// 解析 ArkTS 传入的原因码；未知值返回 `None`，由调用方按会话阶段推断。
    pub fn from_code(code: &str) -> Option<Self> {
        match code {
            "declined" => Some(Self::Declined),
            "pending_timeout" => Some(Self::PendingTimeout),
            "peer_no_upload" => Some(Self::PeerNoUpload),
            "peer_idle" => Some(Self::PeerIdle),
            "user_cancelled" => Some(Self::UserCancelled),
            "page_closed" => Some(Self::PageClosed),
            "share_ended" => Some(Self::ShareEnded),
            "upload_disabled" => Some(Self::UploadDisabled),
            "save_failed" => Some(Self::SaveFailed),
            "size_mismatch" => Some(Self::SizeMismatch),
            "too_many_files" => Some(Self::TooManyFiles),
            "interrupted" => Some(Self::Interrupted),
            _ => None,
        }
    }
}

impl From<SessionEndReason> for UploadEndReason {
    fn from(reason: SessionEndReason) -> Self {
        match reason {
            SessionEndReason::Declined => Self::Declined,
            SessionEndReason::PendingTimeout => Self::PendingTimeout,
            SessionEndReason::PeerNoDownload => Self::PeerNoUpload,
            SessionEndReason::PeerIdle => Self::PeerIdle,
        }
    }
}

/// 终结原因墓碑保留时长：足够页面轮询或刷新恢复拿到具体失败原因。
const UPLOAD_END_TTL: Duration = Duration::from_secs(300);

/// 已终结上传会话的原因墓碑（token 移除后短期保留供页面查询）。
#[derive(Clone, Debug)]
struct UploadEnd {
    /// 终结原因码。
    reason: UploadEndReason,
    /// 归属对端 IP（只对本客户端下发的 token 生效）。
    peer_ip: String,
    /// 记录时刻。
    at: Instant,
}

/// 未完成上传的临时目录（网页协议子目录；与最终文件同父目录，保证原子改名）。
pub(crate) fn part_dir(final_path: &str) -> PathBuf {
    temp_workspace::temp_dir(final_path, temp_workspace::TEMP_SUBDIR_WEB)
}

/// 未完成上传的临时文件路径（文件名与最终文件同名，父目录为网页协议子目录）。
pub(crate) fn part_path(final_path: &str) -> PathBuf {
    temp_workspace::temp_path(final_path, temp_workspace::TEMP_SUBDIR_WEB)
}

/// 上传会话状态：待确认 / 已接受。
#[derive(Debug)]
pub enum UploadState {
    /// 待确认。`decision_tx` 在当前生产路径为 `None`，仅测试注入决策发送端。
    Pending {
        decision_tx: Option<oneshot::Sender<bool>>,
    },
    /// 已接受：可按文件清单逐个上传。
    Accepted,
}

/// 单个待上传文件（服务端落盘进度）。
#[derive(Clone, Debug)]
pub struct UploadFile {
    /// 客户端侧文件标识（浏览器生成，上传 URL 复用它）。
    pub file_id: String,
    /// 文件名（落盘时清洗分隔符）。
    pub file_name: String,
    /// 声明类型（展示用）。
    pub file_type: String,
    /// 文本消息内容（仅手动输入的文本携带；普通文件为空）。
    pub preview: Option<String>,
    /// 声明大小（字节；超量即 413）。
    pub size: u64,
    /// 已接收字节。
    pub received: u64,
    /// 最终落盘路径（确认前由 ArkTS 指定；缺省为上传目录）。
    /// 完成前写保留子目录中的同名临时文件，完成后改名（同目录原子操作）。
    pub path: String,
    /// 是否已完成。
    pub done: bool,
    /// 是否有请求正在写入（同文件并发上传回 409，避免交错写坏）。
    pub uploading: bool,
}

/// 上传会话（一浏览器一 token，与下载会话相互独立）。
#[derive(Debug)]
pub struct UploadSession {
    /// 浏览器 UUID。
    pub token: String,
    /// 页面实例标识（同标签页刷新保留；关闭/新标签页不同）。
    pub client_id: String,
    /// 建会话声明清单的指纹（同 client 重试时用于判断是否同一批文件）。
    pub batch_key: String,
    /// 归属分享标识。
    pub share_id: String,
    /// 创建时的对端 IP。
    pub peer_ip: String,
    /// 浏览器标识（诊断用）。
    pub user_agent: Option<String>,
    /// 建会话时刻。
    pub created_at: Instant,
    /// 最近文件活动时刻。
    pub last_activity: Instant,
    /// 当前状态。
    pub state: UploadState,
    /// 本次允许上传的文件表。
    pub files: HashMap<String, UploadFile>,
    /// 建会话时声明的文件数（文件条目可能因 413/落盘失败被移除，用于判定清单是否完整）。
    pub declared_files: usize,
    /// 是否已开始上传（任一文件收到首字节）。
    pub download_started: bool,
}

/// 上传会话存储（token → 会话）。
#[derive(Debug, Default)]
pub struct UploadStore {
    /// 活跃会话表。
    pub sessions: HashMap<String, UploadSession>,
    /// 上传超时配置（仅用于上传会话）。
    pub timeouts: SessionTimeouts,
    /// 已终结会话的原因墓碑（token → 原因；短期保留，防无限增长）。
    ended: HashMap<String, UploadEnd>,
}

impl UploadStore {
    /// 登记待确认会话。
    pub fn insert_pending(&mut self, session: UploadSession) {
        self.sessions.insert(session.token.clone(), session);
    }

    /// 是否存在会话。
    pub fn contains(&self, token: &str) -> bool {
        self.sessions.contains_key(token)
    }

    /// 接受：待确认转已接受并刷新时刻；已接受幂等成功。
    pub fn accept(&mut self, token: &str, now: Instant) -> Result<(), SessionEndReason> {
        let Some(session) = self.sessions.get_mut(token) else {
            return Err(SessionEndReason::PendingTimeout);
        };
        match &mut session.state {
            UploadState::Pending { decision_tx } => {
                if let Some(tx) = decision_tx.take() {
                    let _ = tx.send(true);
                }
                session.state = UploadState::Accepted;
                session.last_activity = now;
                Ok(())
            }
            UploadState::Accepted => {
                session.last_activity = now;
                Ok(())
            }
        }
    }

    /// 记录终结原因墓碑并清理过期条目。
    fn record_end(&mut self, session: &UploadSession, reason: UploadEndReason, now: Instant) {
        self.ended
            .retain(|_, entry| now.saturating_duration_since(entry.at) < UPLOAD_END_TTL);
        self.ended.insert(
            session.token.clone(),
            UploadEnd {
                reason,
                peer_ip: session.peer_ip.clone(),
                at: now,
            },
        );
    }

    /// 移除会话并记录终结原因（调用方负责清理已落盘的临时文件）。
    pub fn end(&mut self, token: &str, reason: UploadEndReason) -> Option<UploadSession> {
        let session = self.sessions.remove(token)?;
        self.record_end(&session, reason, Instant::now());
        Some(session)
    }

    /// 全部活跃会话按同一原因终结（停止分享/服务切换），返回被终结会话供清理。
    pub fn end_all(&mut self, reason: UploadEndReason) -> HashMap<String, UploadSession> {
        let sessions = std::mem::take(&mut self.sessions);
        let now = Instant::now();
        for session in sessions.values() {
            self.record_end(session, reason, now);
        }
        sessions
    }

    /// 查询已终结会话的原因（仅令牌归属 IP 且墓碑未过期时返回）。
    pub fn lookup_end(&self, token: &str, peer_ip: &str) -> Option<UploadEndReason> {
        let entry = self.ended.get(token)?;
        if entry.peer_ip != peer_ip {
            return None;
        }
        if Instant::now().saturating_duration_since(entry.at) >= UPLOAD_END_TTL {
            return None;
        }
        Some(entry.reason)
    }

    /// 按会话当前阶段推断未显式指定原因时的终结原因。
    fn infer_end_reason(session: &UploadSession) -> UploadEndReason {
        match &session.state {
            UploadState::Pending { .. } => UploadEndReason::PendingTimeout,
            UploadState::Accepted if !session.download_started => UploadEndReason::PeerNoUpload,
            UploadState::Accepted => UploadEndReason::PeerIdle,
        }
    }

    /// 拒绝：发送拒绝、移除会话并记录拒绝原因墓碑（调用方负责清理临时文件）。
    pub fn decline(&mut self, token: &str) -> Option<UploadSession> {
        let mut session = self.end(token, UploadEndReason::Declined)?;
        if let UploadState::Pending { decision_tx } = &mut session.state {
            if let Some(tx) = decision_tx.take() {
                let _ = tx.send(false);
            }
        }
        Some(session)
    }

    /// 过期/应用主动结束：移除会话、记录终结原因并清理未完成的临时文件；
    /// 未显式给出原因时按会话阶段推断。返回实际生效的原因（会话不存在返回 `None`）。
    pub fn expire(
        &mut self,
        token: &str,
        reason: Option<UploadEndReason>,
    ) -> Option<UploadEndReason> {
        let session = self.sessions.remove(token)?;
        let actual = reason.unwrap_or_else(|| Self::infer_end_reason(&session));
        self.record_end(&session, actual, Instant::now());
        // 只清理未完成的临时文件：已完成条目已改名为最终交付文件，
        // 不能因为会话过期把用户已收到的文件删掉。
        cleanup_session_parts(&session);
        Some(actual)
    }

    /// 刷新活动时刻。
    pub fn touch(&mut self, token: &str, now: Instant) {
        if let Some(session) = self.sessions.get_mut(token) {
            session.last_activity = now;
        }
    }

    /// 设置落盘目标（确认前由 ArkTS 指定最终路径；未知条目忽略）。
    /// 返回实际生效条目数（调用方可据此发现标识漂移）。
    ///
    /// 接受新一批上传前顺带清理目标目录内应用保留临时区的遗留文件：
    /// 进程被强制终止时这些半成品不会走到过期/拒绝路径，只能在此兜底；
    /// 清理范围仅限网页协议子目录 `.handysend-temp/web/` 内且不属于任何
    /// 活跃上传会话的文件，不会删除最终交付文件、其他协议临时文件或用户文件。
    pub fn set_targets(&mut self, token: &str, targets: &[(String, String)]) -> usize {
        let Some(session) = self.sessions.get_mut(token) else {
            return 0;
        };
        let mut applied: usize = 0;
        for (file_id, path) in targets {
            if path.is_empty() {
                continue;
            }
            if let Some(entry) = session.files.get_mut(file_id) {
                if !entry.done {
                    entry.path = path.clone();
                    applied += 1;
                }
            }
        }
        // 收集仍需保留的活跃临时文件，避免清理正在上传的其他会话。
        let active: HashSet<PathBuf> = self
            .sessions
            .values()
            .flat_map(|session| session.files.values())
            .filter(|file| !file.done)
            .map(|file| part_path(&file.path))
            .collect();
        let mut dirs: HashSet<PathBuf> = HashSet::new();
        for (_, path) in targets {
            if !path.is_empty() {
                if let Some(parent) = Path::new(path).parent() {
                    dirs.insert(parent.to_path_buf());
                }
            }
        }
        for dir in dirs {
            // 只清理网页协议自己的临时子目录与旧版本 legacy 目录，
            // 不触碰 LocalSend/MTA 正在写入的临时文件。
            temp_workspace::cleanup_namespace(&dir, temp_workspace::TEMP_SUBDIR_WEB, &active);
            temp_workspace::cleanup_legacy(&dir, &active);
            // 旧版协议子目录（如 local-send）新版本不再写入，升级后一并清掉。
            temp_workspace::cleanup_legacy_subdirs(&dir);
        }
        applied
    }

    /// 终结超时的上传会话并返回（会话，原因）：待确认超 `pending`；
    /// 已接受且从未开始上传超 `wait_first_file`；已开始上传后无活动超 `idle`。
    /// 同时记录终结原因墓碑；返回完整会话，调用方负责清理临时文件。
    pub fn sweep(&mut self, now: Instant) -> Vec<(UploadSession, SessionEndReason)> {
        self.ended
            .retain(|_, entry| now.saturating_duration_since(entry.at) < UPLOAD_END_TTL);
        let timeouts = self.timeouts;
        let expired: Vec<(String, SessionEndReason)> = self
            .sessions
            .iter()
            .filter_map(|(token, session)| {
                let reason = match &session.state {
                    UploadState::Pending { .. }
                        if now.duration_since(session.created_at) >= timeouts.pending =>
                    {
                        Some(SessionEndReason::PendingTimeout)
                    }
                    UploadState::Accepted
                        if !session.download_started
                            && now.duration_since(session.last_activity)
                                >= timeouts.wait_first_file =>
                    {
                        Some(SessionEndReason::PeerNoDownload)
                    }
                    // 已开始上传后长时间无活动：即使有请求正在写盘（`uploading`）
                    // 也要按最近活动时刻回收——持续传输会随进度刷新活动时刻，
                    // 只有真正卡死/断网的 uploading 会话才会落入这里。
                    UploadState::Accepted
                        if session.download_started
                            && now.duration_since(session.last_activity) >= timeouts.idle =>
                    {
                        Some(SessionEndReason::PeerIdle)
                    }
                    _ => None,
                };
                reason.map(|reason| (token.clone(), reason))
            })
            .collect();
        let mut ended: Vec<(UploadSession, SessionEndReason)> = Vec::new();
        for (token, reason) in expired {
            if let Some(session) = self.sessions.remove(&token) {
                self.record_end(&session, reason.into(), now);
                ended.push((session, reason));
            }
        }
        ended
    }
}

/// 清理会话未完成的临时文件，并尝试移除已空的临时目录。
///
/// 已完成条目已改名为最终交付文件，不能删除；目录非空说明同目录
/// 还有其他活跃上传，删除失败时保留，由最后一个结束的会话清理。
pub(crate) fn cleanup_session_parts(session: &UploadSession) {
    let mut dirs: HashSet<PathBuf> = HashSet::new();
    for file in session.files.values() {
        if file.path.is_empty() {
            continue;
        }
        if !file.done {
            let _ = std::fs::remove_file(part_path(&file.path));
        }
        dirs.insert(part_dir(&file.path));
    }
    for dir in dirs {
        let _ = std::fs::remove_dir(&dir);
        if let Some(root) = dir.parent() {
            let _ = std::fs::remove_dir(root);
        }
    }
}

/// 删除未完成的临时文件，并尝试移除已空的临时目录。
///
/// 用于上传失败分支：文件条目可能随后被移出会话，届时无法再从清单
/// 反推临时目录，因此在这里顺手清理。
pub(crate) fn remove_part_file_and_dir(path: &Path) {
    temp_workspace::remove_temp_file(path);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn pending_session(token: &str) -> (UploadSession, oneshot::Receiver<bool>) {
        let (tx, rx) = oneshot::channel();
        let now = Instant::now();
        let session = UploadSession {
            token: token.to_string(),
            client_id: "client-1".to_string(),
            batch_key: "batch-1".to_string(),
            share_id: "share-1".to_string(),
            peer_ip: "192.168.1.2".to_string(),
            user_agent: None,
            created_at: now,
            last_activity: now,
            state: UploadState::Pending {
                decision_tx: Some(tx),
            },
            files: HashMap::new(),
            declared_files: 0,
            download_started: false,
        };
        (session, rx)
    }

    #[test]
    fn test_accept_pending_upload_notifies_true() {
        let mut store = UploadStore::default();
        let (session, mut rx) = pending_session("up-1");
        store.insert_pending(session);
        store.accept("up-1", Instant::now()).unwrap();
        assert_eq!(rx.try_recv().unwrap(), true);
        assert!(store.contains("up-1"));
    }

    #[test]
    fn test_decline_upload_notifies_false_and_removes() {
        let mut store = UploadStore::default();
        let (session, mut rx) = pending_session("up-2");
        store.insert_pending(session);
        assert!(store.decline("up-2").is_some());
        assert_eq!(rx.try_recv().unwrap(), false);
        assert!(!store.contains("up-2"));
        assert_eq!(
            store.lookup_end("up-2", "192.168.1.2"),
            Some(UploadEndReason::Declined)
        );
        assert_eq!(store.lookup_end("up-2", "192.168.1.3"), None);
    }

    #[test]
    fn test_expire_upload_drops_decision_sender() {
        let mut store = UploadStore::default();
        let (session, mut rx) = pending_session("up-3");
        store.insert_pending(session);
        assert_eq!(
            store.expire("up-3", None),
            Some(UploadEndReason::PendingTimeout)
        );
        assert!(rx.try_recv().is_err());
        assert_eq!(
            store.lookup_end("up-3", "192.168.1.2"),
            Some(UploadEndReason::PendingTimeout)
        );
    }

    #[test]
    fn test_expire_upload_uses_explicit_reason() {
        let mut store = UploadStore::default();
        let (mut session, _rx) = pending_session("up-explicit");
        session.state = UploadState::Accepted;
        session.download_started = true;
        store.insert_pending(session);
        assert_eq!(
            store.expire("up-explicit", Some(UploadEndReason::UserCancelled)),
            Some(UploadEndReason::UserCancelled)
        );
        assert_eq!(
            store.lookup_end("up-explicit", "192.168.1.2"),
            Some(UploadEndReason::UserCancelled)
        );
    }

    #[test]
    fn test_end_all_records_share_ended_for_each_session() {
        let mut store = UploadStore::default();
        let (first, _rx) = pending_session("up-all-1");
        let (second, _rx) = pending_session("up-all-2");
        store.insert_pending(first);
        store.insert_pending(second);
        let ended = store.end_all(UploadEndReason::ShareEnded);
        assert_eq!(ended.len(), 2);
        assert!(store.sessions.is_empty());
        assert_eq!(
            store.lookup_end("up-all-1", "192.168.1.2"),
            Some(UploadEndReason::ShareEnded)
        );
        assert_eq!(
            store.lookup_end("up-all-2", "192.168.1.2"),
            Some(UploadEndReason::ShareEnded)
        );
    }

    #[test]
    fn test_set_targets_applies_known_files_only() {
        let mut store = UploadStore::default();
        let (mut session, _rx) = pending_session("up-4");
        session.files.insert(
            "f1".to_string(),
            UploadFile {
                file_id: "f1".to_string(),
                file_name: "a.txt".to_string(),
                file_type: "text/plain".to_string(),
                preview: None,
                size: 3,
                received: 0,
                path: "/tmp/staging/a.txt".to_string(),
                done: false,
                uploading: false,
            },
        );
        store.insert_pending(session);
        let applied = store.set_targets(
            "up-4",
            &[
                ("f1".to_string(), "/dl/a.txt".to_string()),
                ("nope".to_string(), "/dl/x".to_string()),
                ("f1".to_string(), "".to_string()),
            ],
        );
        assert_eq!(applied, 1);
        assert_eq!(
            store.sessions["up-4"].files["f1"].path,
            "/dl/a.txt".to_string()
        );
        assert_eq!(store.set_targets("missing", &[]), 0);
    }

    fn upload_file(file_id: &str, path: &str) -> UploadFile {
        UploadFile {
            file_id: file_id.to_string(),
            file_name: "a.txt".to_string(),
            file_type: "text/plain".to_string(),
            preview: None,
            size: 3,
            received: 0,
            path: path.to_string(),
            done: false,
            uploading: false,
        }
    }

    #[test]
    fn test_part_path_stays_in_reserved_dir() {
        let expected_dir = PathBuf::from("/dl/dir")
            .join(temp_workspace::TEMP_DIR_NAME)
            .join(temp_workspace::TEMP_SUBDIR_WEB);
        assert_eq!(part_path("/dl/dir/a.txt"), expected_dir.join("a.txt"));
        assert_eq!(part_dir("/dl/dir/a.txt"), expected_dir);
    }

    #[test]
    fn test_cleanup_session_parts_removes_empty_dir() {
        let root = std::env::temp_dir().join(format!(
            "handysend-part-cleanup-empty-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        let final_path = root.join("a.txt").to_string_lossy().into_owned();
        let part = part_path(&final_path);
        std::fs::create_dir_all(part.parent().unwrap()).unwrap();
        std::fs::write(&part, b"half").unwrap();

        let (mut session, _rx) = pending_session("up-clean-empty");
        session
            .files
            .insert("f1".to_string(), upload_file("f1", &final_path));
        cleanup_session_parts(&session);

        assert!(!part.exists(), "未完成临时文件应被删除");
        assert!(!part_dir(&final_path).exists(), "空临时目录应被删除");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn test_cleanup_session_parts_keeps_non_empty_dir() {
        let root = std::env::temp_dir().join(format!(
            "handysend-part-cleanup-nonempty-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        let final_path = root.join("a.txt").to_string_lossy().into_owned();
        let dir = part_dir(&final_path);
        std::fs::create_dir_all(&dir).unwrap();
        let mine = part_path(&final_path);
        let other = dir.join("other.txt");
        std::fs::write(&mine, b"half").unwrap();
        std::fs::write(&other, b"inflight").unwrap();

        let (mut session, _rx) = pending_session("up-clean-nonempty");
        session
            .files
            .insert("f1".to_string(), upload_file("f1", &final_path));
        cleanup_session_parts(&session);

        assert!(!mine.exists(), "本会话的临时文件应被删除");
        assert!(other.exists(), "其他活跃上传的临时文件不能删");
        assert!(dir.exists(), "目录非空时应保留");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn test_cleanup_session_parts_keeps_delivered_file() {
        let root = std::env::temp_dir().join(format!(
            "handysend-part-cleanup-done-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let final_path = root.join("a.txt").to_string_lossy().into_owned();
        std::fs::write(&final_path, b"done").unwrap();

        let (mut session, _rx) = pending_session("up-clean-done");
        let mut file = upload_file("f1", &final_path);
        file.done = true;
        session.files.insert("f1".to_string(), file);
        cleanup_session_parts(&session);

        assert!(
            std::path::Path::new(&final_path).exists(),
            "已交付文件不能删"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn test_set_targets_cleans_stale_parts_only() {
        let dir = std::env::temp_dir().join(format!("handysend-part-clean-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let web_temp = part_dir(&dir.join("probe.txt").to_string_lossy());
        std::fs::create_dir_all(&web_temp).unwrap();
        // 上轮进程遗留的半成品、另一活跃会话的半成品、用户自己的文件。
        let orphan = web_temp.join("orphan.txt");
        let other_final = dir.join("keep.txt").to_string_lossy().into_owned();
        let active = part_path(&other_final);
        let user = dir.join("user.txt");
        std::fs::write(&orphan, b"stale").unwrap();
        std::fs::write(&active, b"inflight").unwrap();
        std::fs::write(&user, b"mine").unwrap();

        let mut store = UploadStore::default();
        let (mut current, _rx) = pending_session("up-current");
        current.files.insert(
            "f1".to_string(),
            upload_file("f1", &dir.join("new.txt").to_string_lossy()),
        );
        store.insert_pending(current);
        let (mut other, _rx) = pending_session("up-other");
        other
            .files
            .insert("f1".to_string(), upload_file("f1", &other_final));
        store.insert_pending(other);

        let target = dir.join("new.txt").to_string_lossy().into_owned();
        assert_eq!(
            store.set_targets("up-current", &[("f1".to_string(), target)]),
            1
        );
        assert!(!orphan.exists(), "上轮遗留的半成品应被清理");
        assert!(active.exists(), "正在上传的临时文件不能删");
        assert!(user.exists(), "目标目录里的用户文件不能删");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_set_targets_keeps_other_protocol_temp() {
        let dir = std::env::temp_dir().join(format!(
            "handysend-part-cross-protocol-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let final_path = dir.join("new.txt").to_string_lossy().into_owned();
        let web_temp = part_dir(&final_path);
        std::fs::create_dir_all(&web_temp).unwrap();
        let orphan = web_temp.join("orphan.txt");
        std::fs::write(&orphan, b"stale").unwrap();
        // LocalSend/MTA 正在写入的临时文件，网页清理不能触碰。
        let local_temp =
            temp_workspace::temp_dir(&final_path, temp_workspace::TEMP_SUBDIR_LOCAL_SEND);
        let mta_temp = temp_workspace::temp_dir(&final_path, temp_workspace::TEMP_SUBDIR_MTA);
        std::fs::create_dir_all(&local_temp).unwrap();
        std::fs::create_dir_all(&mta_temp).unwrap();
        let local_file = local_temp.join("new.txt");
        let mta_file = mta_temp.join("new.txt");
        std::fs::write(&local_file, b"inflight").unwrap();
        std::fs::write(&mta_file, b"inflight").unwrap();
        // 升级前旧协议子目录（local-send）中的残留，新版本不再写入。
        let legacy_dir = dir
            .join(temp_workspace::TEMP_DIR_NAME)
            .join(temp_workspace::LEGACY_TEMP_SUBDIRS[0]);
        std::fs::create_dir_all(&legacy_dir).unwrap();
        let legacy_file = legacy_dir.join("old.txt");
        std::fs::write(&legacy_file, b"old").unwrap();

        let mut store = UploadStore::default();
        let (mut current, _rx) = pending_session("up-cross-protocol");
        current
            .files
            .insert("f1".to_string(), upload_file("f1", &final_path));
        store.insert_pending(current);

        assert_eq!(
            store.set_targets("up-cross-protocol", &[("f1".to_string(), final_path)]),
            1
        );
        assert!(!orphan.exists(), "网页协议自身的遗留半成品应被清理");
        assert!(local_file.exists(), "LocalSend 正在写入的临时文件不能删");
        assert!(mta_file.exists(), "MTA 正在写入的临时文件不能删");
        assert!(!legacy_file.exists(), "旧版协议子目录的残留应被清理");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_sweep_pending_upload_timeout() {
        let mut store = UploadStore {
            timeouts: SessionTimeouts {
                pending: Duration::from_millis(10),
                ..Default::default()
            },
            ..Default::default()
        };
        let (session, _rx) = pending_session("up-4");
        store.insert_pending(session);
        std::thread::sleep(Duration::from_millis(20));
        let now = Instant::now();
        let ended = store.sweep(now);
        assert_eq!(ended.len(), 1);
        assert_eq!(ended[0].0.token, "up-4");
        assert_eq!(ended[0].1, SessionEndReason::PendingTimeout);
        assert_eq!(
            store.lookup_end("up-4", "192.168.1.2"),
            Some(UploadEndReason::PendingTimeout)
        );
        // 墓碑到期后清扫：不再向页面下发旧原因。
        store.sweep(now + UPLOAD_END_TTL + Duration::from_secs(1));
        assert_eq!(store.lookup_end("up-4", "192.168.1.2"), None);
    }

    #[test]
    fn test_sweep_accepted_upload_with_uploading_file_still_expires() {
        let mut store = UploadStore {
            timeouts: SessionTimeouts {
                idle: Duration::from_millis(10),
                ..Default::default()
            },
            ..Default::default()
        };
        let (mut session, _rx) = pending_session("up-uploading");
        session.state = UploadState::Accepted;
        session.download_started = true;
        let mut file = upload_file("f1", "/tmp/uploading-a.txt");
        file.uploading = true;
        session.files.insert("f1".to_string(), file);
        store.insert_pending(session);
        std::thread::sleep(Duration::from_millis(25));
        let ended = store.sweep(Instant::now());
        assert_eq!(ended.len(), 1);
        assert_eq!(ended[0].0.token, "up-uploading");
        assert_eq!(ended[0].1, SessionEndReason::PeerIdle);
        assert!(!store.contains("up-uploading"));
    }
}
