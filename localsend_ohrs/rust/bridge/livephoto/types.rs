//! 动态照片公共数据类型。

use serde::Serialize;

/// 单文件动态照片的布局信息。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LivePhotoInfo {
    /// `openharmony` 或 `motionphoto`
    pub kind: String,
    /// 图片区域字节数（从文件头 0 开始）
    pub image_size: u64,
    /// 视频起始偏移
    pub video_offset: u64,
    /// 视频字节数
    pub video_size: u64,
    /// 总字节数
    pub total_size: u64,
    /// 封面时间（毫秒；未知时为 0）
    pub still_time_ms: u64,
}

/// 拆分结果。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SplitResult {
    pub image_path: String,
    pub video_path: String,
    pub info: LivePhotoInfo,
}

/// 写入结果。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WriteResult {
    pub output_path: String,
    pub size: u64,
    pub kind: String,
}
