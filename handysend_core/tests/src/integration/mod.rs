#![cfg(test)]

//! HandySend 桥接集成测试——通过 event_tx/event_rx 直接消费事件流，
//! 验证桥接层事件管道通畅。无 mock、无轮询。

use std::path::Path;
use std::sync::{Arc, Mutex};

use handysend_core::bridge::server;
use handysend_core::bridge::state::BridgeState;
use handysend_core::bridge::temp_workspace;

/// 为接收端预注册路径目标（fd = -1）：按 ArkTS 约定预创建空临时文件，
/// 使测试中的接收上传走与生产一致的 Stream 写盘/校验/提交路径。
pub(crate) fn register_recv_target(
    state: &Arc<Mutex<BridgeState>>,
    session_id: &str,
    file_id: &str,
    final_path: &Path,
) {
    let temp_path =
        temp_workspace::temp_path_for(final_path, temp_workspace::TEMP_SUBDIR_LOCAL_SEND);
    std::fs::create_dir_all(temp_path.parent().expect("临时文件应有父目录"))
        .expect("创建临时目录失败");
    std::fs::File::create(&temp_path).expect("创建空临时文件失败");
    server::register_recv_file_fd(
        state,
        session_id,
        file_id,
        -1,
        final_path.to_str().expect("最终路径应为 UTF-8"),
    )
    .expect("注册接收目标失败");
}

mod client_flow;
mod config_matrix;
mod discovery_flow;
mod mta_flow;
mod server_flow;
mod web;

// NAPI 封装完整性校验（跨平台 guard，替代已删除的 scripts/napi-bridge-guard.sh）
mod napi_guard;
