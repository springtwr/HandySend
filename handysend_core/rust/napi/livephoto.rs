//! 动态照片 NAPI 入口：检测、拆分、Google/OpenHarmony/OPPO/vivo 写入。

use std::path::PathBuf;

use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

use crate::bridge::livephoto::{self, LivePhotoInfo, SplitResult, WriteResult};

/// 动态照片布局信息（NAPI 对象）。
#[napi(object)]
pub struct NativeLivePhotoInfo {
    pub kind: String,
    pub image_size: i64,
    pub video_offset: i64,
    pub video_size: i64,
    pub total_size: i64,
    pub still_time_ms: i64,
}

/// 检测结果。
#[napi(object)]
pub struct NativeLivePhotoInspectResult {
    pub live: bool,
    pub info: Option<NativeLivePhotoInfo>,
}

/// 拆分结果。
#[napi(object)]
pub struct NativeLivePhotoSplitResult {
    pub image_path: String,
    pub video_path: String,
    pub info: NativeLivePhotoInfo,
}

/// 写入结果。
#[napi(object)]
pub struct NativeLivePhotoWriteResult {
    pub output_path: String,
    pub size: i64,
    pub kind: String,
}

impl From<LivePhotoInfo> for NativeLivePhotoInfo {
    fn from(value: LivePhotoInfo) -> Self {
        Self {
            kind: value.kind,
            image_size: value.image_size as i64,
            video_offset: value.video_offset as i64,
            video_size: value.video_size as i64,
            total_size: value.total_size as i64,
            still_time_ms: value.still_time_ms as i64,
        }
    }
}

impl From<SplitResult> for NativeLivePhotoSplitResult {
    fn from(value: SplitResult) -> Self {
        Self {
            image_path: value.image_path,
            video_path: value.video_path,
            info: value.info.into(),
        }
    }
}

impl From<WriteResult> for NativeLivePhotoWriteResult {
    fn from(value: WriteResult) -> Self {
        Self {
            output_path: value.output_path,
            size: value.size as i64,
            kind: value.kind,
        }
    }
}

/// 检测单文件是否为动态照片。
#[napi]
pub fn native_live_photo_inspect(path: String) -> Result<NativeLivePhotoInspectResult> {
    let info = livephoto::inspect(&PathBuf::from(path))
        .map_err(|error| Error::from_reason(format!("检测动态照片失败: {error}")))?;
    Ok(NativeLivePhotoInspectResult {
        live: info.is_some(),
        info: info.map(Into::into),
    })
}

/// 拆分动态照片为图片与视频。
#[napi]
pub async fn native_live_photo_split(
    path: String,
    out_dir: String,
) -> Result<NativeLivePhotoSplitResult> {
    let result = tokio::task::spawn_blocking(move || {
        livephoto::split(&PathBuf::from(path), &PathBuf::from(out_dir))
    })
    .await
    .map_err(|error| Error::from_reason(format!("拆分任务失败: {error}")))?
    .map_err(|error| Error::from_reason(format!("拆分动态照片失败: {error}")))?;
    Ok(result.into())
}

/// 写入 Google Motion Photo。
#[napi]
pub async fn native_live_photo_write_google(
    image_path: String,
    video_path: String,
    output_path: String,
    still_time_ms: f64,
    micro_video: bool,
) -> Result<NativeLivePhotoWriteResult> {
    let still_time_ms = normalized_millis(still_time_ms);
    let result = tokio::task::spawn_blocking(move || {
        livephoto::write_google(
            &PathBuf::from(image_path),
            &PathBuf::from(video_path),
            &PathBuf::from(output_path),
            still_time_ms,
            micro_video,
        )
    })
    .await
    .map_err(|error| Error::from_reason(format!("写入任务失败: {error}")))?
    .map_err(|error| Error::from_reason(format!("写入 Google 动态照片失败: {error}")))?;
    Ok(result.into())
}

/// 写入 OPPO O-Live Photo。
#[napi]
pub async fn native_live_photo_write_oppo(
    image_path: String,
    video_path: String,
    output_path: String,
    still_time_ms: f64,
) -> Result<NativeLivePhotoWriteResult> {
    let still_time_ms = normalized_millis(still_time_ms);
    let result = tokio::task::spawn_blocking(move || {
        livephoto::write_oppo(
            &PathBuf::from(image_path),
            &PathBuf::from(video_path),
            &PathBuf::from(output_path),
            still_time_ms,
        )
    })
    .await
    .map_err(|error| Error::from_reason(format!("写入任务失败: {error}")))?
    .map_err(|error| Error::from_reason(format!("写入 OPPO 动态照片失败: {error}")))?;
    Ok(result.into())
}

/// 写入 vivo 新单文件 Live Photo。
#[napi]
pub async fn native_live_photo_write_vivo(
    image_path: String,
    video_path: String,
    output_path: String,
    still_time_ms: f64,
    width: u32,
    height: u32,
) -> Result<NativeLivePhotoWriteResult> {
    let still_time_ms = normalized_millis(still_time_ms);
    let result = tokio::task::spawn_blocking(move || {
        livephoto::write_vivo(
            &PathBuf::from(image_path),
            &PathBuf::from(video_path),
            &PathBuf::from(output_path),
            still_time_ms,
            width,
            height,
        )
    })
    .await
    .map_err(|error| Error::from_reason(format!("写入任务失败: {error}")))?
    .map_err(|error| Error::from_reason(format!("写入 vivo 动态照片失败: {error}")))?;
    Ok(result.into())
}

/// 同步拆分动态照片（供同步接收链路使用）。
#[napi]
pub fn native_live_photo_split_sync(
    path: String,
    out_dir: String,
) -> Result<NativeLivePhotoSplitResult> {
    let result = livephoto::split(&PathBuf::from(path), &PathBuf::from(out_dir))
        .map_err(|error| Error::from_reason(format!("拆分动态照片失败: {error}")))?;
    Ok(result.into())
}

/// 写入 OpenHarmony 动态照片。
#[napi]
pub async fn native_live_photo_write_openharmony(
    image_path: String,
    video_path: String,
    output_path: String,
    still_time_ms: f64,
) -> Result<NativeLivePhotoWriteResult> {
    let still_time_ms = normalized_millis(still_time_ms);
    let result = tokio::task::spawn_blocking(move || {
        livephoto::write_openharmony(
            &PathBuf::from(image_path),
            &PathBuf::from(video_path),
            &PathBuf::from(output_path),
            still_time_ms,
        )
    })
    .await
    .map_err(|error| Error::from_reason(format!("写入任务失败: {error}")))?
    .map_err(|error| Error::from_reason(format!("写入 OpenHarmony 动态照片失败: {error}")))?;
    Ok(result.into())
}

fn normalized_millis(value: f64) -> u64 {
    if value.is_finite() && value > 0.0 {
        value as u64
    } else {
        0
    }
}
