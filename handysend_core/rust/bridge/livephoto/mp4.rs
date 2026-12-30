//! MP4 边界识别与 OpenHarmony 60 字节尾标编解码。
//!
//! 只依赖字节结构，不做完整 MP4 解析；动态照片只关心视频起点、长度和尾标。

use crate::bridge::livephoto::types::LivePhotoInfo;
use crate::bridge::livephoto::{find_bytes, LivePhotoError};

type Result<T> = std::result::Result<T, LivePhotoError>;

/// OpenHarmony 动态照片尾标长度（字节）。
pub const TRAILER_LEN: usize = 60;
const FIELD_LEN: usize = 20;

/// 大端 u32。
pub fn read_u32(data: &[u8], offset: usize) -> Option<u32> {
    if offset + 4 > data.len() {
        return None;
    }
    Some(u32::from_be_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
    ]))
}

/// 从 `start` 起查找顶层 `ftyp` box，返回 box 起始偏移。
pub fn find_ftyp(data: &[u8], start: usize) -> Option<usize> {
    if data.len() < 8 || start >= data.len() {
        return None;
    }
    let mut index = start;
    while index + 4 <= data.len() {
        if &data[index..index + 4] == b"ftyp" && index >= 4 {
            let box_start = index - 4;
            let size = read_u32(data, box_start)? as usize;
            if size >= 8 && box_start + size <= data.len() {
                return Some(box_start);
            }
        }
        index += 1;
    }
    None
}

/// 判断 `offset` 处是否是一个合法的 `ftyp` box。
pub fn is_ftyp_at(data: &[u8], offset: usize) -> bool {
    if offset + 8 > data.len() {
        return false;
    }
    let size = match read_u32(data, offset) {
        Some(value) => value as usize,
        None => return false,
    };
    &data[offset + 4..offset + 8] == b"ftyp" && size >= 8 && offset + size <= data.len()
}

/// 找到追加视频的起始位置；`start` 通常为 JPEG EOI 之后。
pub fn video_start(data: &[u8], start: usize) -> Option<usize> {
    if is_ftyp_at(data, start) {
        return Some(start);
    }
    find_ftyp(data, start)
}

/// 构造 OpenHarmony 60 字节尾标。
///
/// `LIVE_` 字段保存视频大小 + 版本标签长度（20），与
/// `MovingPhotoFileUtils::GetVideoInfoTag` 一致。
pub fn build_trailer(video_size: u64, still_time_ms: u64, frame_index: u32) -> [u8; TRAILER_LEN] {
    let version = format!("v3_f{}", frame_index);
    let cover = still_time_ms;
    let play = if cover < 600 {
        format!("0:{}", cover)
    } else {
        format!("{}:{}", cover - 600, cover)
    };
    let live = format!("LIVE_{}", video_size.saturating_add(FIELD_LEN as u64));

    let mut trailer = [b' '; TRAILER_LEN];
    write_padded(&mut trailer[0..20], &version);
    write_padded(&mut trailer[20..40], &play);
    write_padded(&mut trailer[40..60], &live);
    trailer
}

fn write_padded(target: &mut [u8], value: &str) {
    let bytes = value.as_bytes();
    let len = bytes.len().min(target.len());
    target[..len].copy_from_slice(&bytes[..len]);
}

/// 解析 OpenHarmony 尾标。
pub fn parse_trailer(data: &[u8], total: u64) -> Option<LivePhotoInfo> {
    if data.len() < TRAILER_LEN || total < TRAILER_LEN as u64 {
        return None;
    }
    let trailer = &data[data.len() - TRAILER_LEN..];
    let live_text = trim_ascii(&trailer[40..60]);
    if !live_text.starts_with("LIVE_") {
        return None;
    }
    let live_value = live_text[5..].trim().parse::<u64>().ok()?;
    if live_value < FIELD_LEN as u64 {
        return None;
    }
    let image_size = total
        .checked_sub(live_value)?
        .checked_sub((TRAILER_LEN - FIELD_LEN) as u64)?;
    if image_size == 0 || image_size >= total {
        return None;
    }
    let video_offset = image_size;
    let video_size = total
        .checked_sub(TRAILER_LEN as u64)?
        .checked_sub(video_offset)?;
    if video_size == 0 {
        return None;
    }
    let play_text = trim_ascii(&trailer[20..40]);
    let still_time_ms = play_text
        .rsplit(':')
        .next()
        .and_then(|value| value.trim().parse::<u64>().ok())
        .unwrap_or(0);
    Some(LivePhotoInfo {
        kind: "openharmony".to_string(),
        image_size,
        video_offset,
        video_size,
        total_size: total,
        still_time_ms,
    })
}

fn trim_ascii(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).trim().to_string()
}

/// 从文件内容中提取 OpenHarmony 尾标（供测试/调试）。
pub fn trailer_field(data: &[u8]) -> Result<(String, String, String)> {
    if data.len() < TRAILER_LEN {
        return Err(LivePhotoError::Invalid("文件过短".to_string()));
    }
    let trailer = &data[data.len() - TRAILER_LEN..];
    Ok((
        trim_ascii(&trailer[0..20]),
        trim_ascii(&trailer[20..40]),
        trim_ascii(&trailer[40..60]),
    ))
}

/// 判断字节中是否包含 `ftyp`（调试用）。
pub fn has_ftyp(data: &[u8]) -> bool {
    find_bytes(data, b"ftyp").is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trailer_layout() {
        let trailer = build_trailer(123_456, 400, 12);
        assert_eq!(&trailer[0..20], b"v3_f12              ");
        assert_eq!(&trailer[20..40], b"0:400               ");
        assert_eq!(&trailer[40..60], b"LIVE_123476         ");
    }

    #[test]
    fn trailer_play_window() {
        let trailer = build_trailer(1000, 1283, 40);
        assert_eq!(&trailer[20..40], b"683:1283            ");
    }

    #[test]
    fn parse_roundtrip() {
        let video = vec![0u8; 100];
        let mut data = vec![0u8; 50];
        data.extend_from_slice(&video);
        data.extend_from_slice(&build_trailer(video.len() as u64, 500, 15));
        let info = parse_trailer(&data, data.len() as u64).unwrap();
        assert_eq!(info.image_size, 50);
        assert_eq!(info.video_offset, 50);
        assert_eq!(info.video_size, 100);
        assert_eq!(info.still_time_ms, 500);
    }
}
