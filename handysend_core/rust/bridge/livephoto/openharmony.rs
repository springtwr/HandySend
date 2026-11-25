//! OpenHarmony 动态照片（华为/荣耀）写入与读取。

use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

use crate::bridge::livephoto::jpeg;
use crate::bridge::livephoto::mp4;
use crate::bridge::livephoto::types::{LivePhotoInfo, WriteResult};
use crate::bridge::livephoto::{path_to_string, LivePhotoError};

type Result<T> = std::result::Result<T, LivePhotoError>;

/// 写入：图片原样复制 + 视频追加 + 60 字节尾标。
pub fn write(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
) -> Result<WriteResult> {
    let image = fs::read(image_path)?;
    if image.is_empty() {
        return Err(LivePhotoError::Invalid("图片为空".to_string()));
    }
    // 来源可能是已带 XMP 的单文件动态照片：先去掉旧的动态 XMP，
    // 避免输出同时带 OpenHarmony 尾标与 Google/厂商 XMP 两套标记。
    let image = if jpeg::is_jpeg(&image) {
        jpeg::strip_motion_xmp(&image)?
    } else {
        image
    };
    let video_size = fs::metadata(video_path)?.len();
    if video_size == 0 {
        return Err(LivePhotoError::Invalid("视频为空".to_string()));
    }

    let frame_index = still_time_ms.saturating_mul(30) / 1000;
    let trailer = mp4::build_trailer(video_size, still_time_ms, frame_index as u32);

    let mut output = File::create(output_path)?;
    output.write_all(&image)?;
    let mut video = File::open(video_path)?;
    let mut buffer = vec![0u8; 256 * 1024];
    loop {
        let read = video.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        output.write_all(&buffer[..read])?;
    }
    output.write_all(&trailer)?;
    output.flush()?;

    let size = fs::metadata(output_path)?.len();
    Ok(WriteResult {
        output_path: path_to_string(output_path),
        size,
        kind: "openharmony".to_string(),
    })
}

/// 读取文件末尾的 OpenHarmony 尾标；非该格式返回 `None`。
pub fn inspect(path: &Path, total: u64) -> Result<Option<LivePhotoInfo>> {
    if total < mp4::TRAILER_LEN as u64 {
        return Ok(None);
    }
    let mut file = File::open(path)?;
    file.seek(SeekFrom::End(-(mp4::TRAILER_LEN as i64)))?;
    let mut trailer = [0u8; mp4::TRAILER_LEN];
    let mut read = 0usize;
    while read < trailer.len() {
        let n = file.read(&mut trailer[read..])?;
        if n == 0 {
            break;
        }
        read += n;
    }
    if read != trailer.len() {
        return Ok(None);
    }
    let combined = trailer.to_vec();
    Ok(mp4::parse_trailer(&combined, total))
}
