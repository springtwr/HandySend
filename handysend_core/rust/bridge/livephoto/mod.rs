//! 动态照片格式核心：单文件检测、拆分与目标格式写入。
//!
//! 覆盖四类单文件载体：
//! - OpenHarmony：图片 + MP4 + 60 字节尾标（华为/荣耀）
//! - Google Motion Photo：JPEG + 追加 MP4 + XMP（小米/Windows/通用 Android）
//! - OPPO O-Live Photo：JPEG + XMP + EXIF + 追加 MP4
//! - vivo 新单文件 Live Photo：JPEG + XMP + `cameralbum!` 边界 + MP4 + UUID 扩展盒
//!
//! 字节格式参考：
//! - `openharmony/multimedia_media_library` 的 `moving_photo_file_utils.cpp`
//! - `AsBrings/HarmonyOS-LivePhoto-Converter` 的尾标与 mdta 生成
//! - Google Motion Photo 1.0 规范

use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

pub mod jpeg;
pub mod motionphoto;
pub mod mp4;
pub mod openharmony;
pub mod oppo;
pub mod types;
pub mod vivo;

pub use types::{LivePhotoInfo, SplitResult, WriteResult};

/// 动态照片处理错误。
#[derive(Debug, thiserror::Error)]
pub enum LivePhotoError {
    #[error("IO 错误: {0}")]
    Io(#[from] std::io::Error),
    #[error("格式错误: {0}")]
    Invalid(String),
}

type Result<T> = std::result::Result<T, LivePhotoError>;

/// 检测单文件动态照片；非动态照片返回 `None`。
pub fn inspect(path: &Path) -> Result<Option<LivePhotoInfo>> {
    let metadata = fs::metadata(path)?;
    let total = metadata.len();
    if total < 64 {
        return Ok(None);
    }

    // OpenHarmony 尾标优先：只读末尾 60 字节即可判断。
    if let Some(info) = openharmony::inspect(path, total)? {
        return Ok(Some(info));
    }

    // Google/小米等 JPEG + 追加 MP4。
    motionphoto::inspect(path, total)
}

/// 拆分单文件动态照片为图片与视频。
pub fn split(path: &Path, out_dir: &Path) -> Result<SplitResult> {
    let info = inspect(path)?
        .ok_or_else(|| LivePhotoError::Invalid("不是可识别的动态照片".to_string()))?;
    fs::create_dir_all(out_dir)?;

    let stem = path
        .file_stem()
        .and_then(|value| value.to_str())
        .filter(|value| !value.is_empty())
        .unwrap_or("live_photo");
    let image_ext = image_extension(path);
    let image_path = out_dir.join(format!("{stem}.{image_ext}"));
    let video_path = out_dir.join(format!("{stem}.mp4"));

    copy_range(path, 0, info.image_size, &image_path)?;
    copy_range(
        path,
        info.video_offset,
        info.video_offset + info.video_size,
        &video_path,
    )?;

    Ok(SplitResult {
        image_path: path_to_string(&image_path),
        video_path: path_to_string(&video_path),
        info,
    })
}

/// 写入 Google Motion Photo（JPEG + 追加 MP4 + XMP）。
pub fn write_google(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
    micro_video: bool,
) -> Result<WriteResult> {
    if let Some(parent) = output_path.parent() {
        fs::create_dir_all(parent)?;
    }
    motionphoto::write_google(
        image_path,
        video_path,
        output_path,
        still_time_ms,
        micro_video,
    )
}

/// 写入 OPPO O-Live Photo。
pub fn write_oppo(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
) -> Result<WriteResult> {
    if let Some(parent) = output_path.parent() {
        fs::create_dir_all(parent)?;
    }
    oppo::write(image_path, video_path, output_path, still_time_ms)
}

/// 写入 vivo 新单文件 Live Photo。
pub fn write_vivo(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
    width: u32,
    height: u32,
) -> Result<WriteResult> {
    if let Some(parent) = output_path.parent() {
        fs::create_dir_all(parent)?;
    }
    vivo::write(
        image_path,
        video_path,
        output_path,
        still_time_ms,
        width,
        height,
    )
}

/// 写入 OpenHarmony 动态照片（图片 + 追加 MP4 + 60 字节尾标）。
pub fn write_openharmony(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
) -> Result<WriteResult> {
    if let Some(parent) = output_path.parent() {
        fs::create_dir_all(parent)?;
    }
    openharmony::write(image_path, video_path, output_path, still_time_ms)
}

/// 按范围复制文件（左闭右开）。
pub(crate) fn copy_range(source: &Path, start: u64, end: u64, target: &Path) -> Result<()> {
    if end < start {
        return Err(LivePhotoError::Invalid("复制范围无效".to_string()));
    }
    let mut src = File::open(source)?;
    src.seek(SeekFrom::Start(start))?;
    let mut dst = File::create(target)?;
    let mut remaining = end - start;
    let mut buffer = vec![0u8; 256 * 1024];
    while remaining > 0 {
        let want = remaining.min(buffer.len() as u64) as usize;
        let read = src.read(&mut buffer[..want])?;
        if read == 0 {
            return Err(LivePhotoError::Invalid(
                "源文件在复制范围内提前结束".to_string(),
            ));
        }
        dst.write_all(&buffer[..read])?;
        remaining -= read as u64;
    }
    Ok(())
}

fn image_extension(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|value| value.to_str())
        .map(|value| value.to_ascii_lowercase())
        .as_deref()
    {
        Some("heic") => "heic",
        Some("heif") => "heif",
        _ => "jpg",
    }
}

/// 将路径转为字符串（非 UTF-8 部分替换为 U+FFFD）。
pub(crate) fn path_to_string(path: &Path) -> String {
    path.to_string_lossy().to_string()
}

/// 在字节切片中查找子串首次出现的偏移。
pub(crate) fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(name: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("handysend-livephoto-{name}-{stamp}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn test_jpeg() -> Vec<u8> {
        let mut data = Vec::new();
        data.extend_from_slice(&[0xFF, 0xD8]);
        // APP0 最小段
        data.extend_from_slice(&[0xFF, 0xE0, 0x00, 0x10]);
        data.extend_from_slice(b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0");
        // SOS + 假熵数据 + EOI
        data.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00]);
        data.extend_from_slice(&[0x11, 0x22, 0x33, 0x44]);
        data.extend_from_slice(&[0xFF, 0xD9]);
        data
    }

    fn test_mp4() -> Vec<u8> {
        let mut data = Vec::new();
        data.extend_from_slice(&20u32.to_be_bytes());
        data.extend_from_slice(b"ftyp");
        data.extend_from_slice(b"isom");
        data.extend_from_slice(&0u32.to_be_bytes());
        data.extend_from_slice(b"isom");
        data.extend_from_slice(&8u32.to_be_bytes());
        data.extend_from_slice(b"free");
        data
    }

    #[test]
    fn google_roundtrip_and_split() {
        let dir = temp_dir("google");
        let image = dir.join("image.jpg");
        let video = dir.join("video.mp4");
        let output = dir.join("live.jpg");
        fs::write(&image, test_jpeg()).unwrap();
        fs::write(&video, test_mp4()).unwrap();

        let written = write_google(&image, &video, &output, 500, true).unwrap();
        assert_eq!(written.kind, "motionphoto");
        let info = inspect(&output).unwrap().expect("应识别为动态照片");
        assert_eq!(info.kind, "motionphoto");
        assert_eq!(info.video_size, test_mp4().len() as u64);

        let split = split(&output, &dir.join("split")).unwrap();
        assert!(Path::new(&split.image_path).exists());
        assert!(Path::new(&split.video_path).exists());
        assert_eq!(fs::read(&split.video_path).unwrap(), test_mp4());
    }

    #[test]
    fn openharmony_roundtrip_and_trailer() {
        let dir = temp_dir("ohos");
        let image = dir.join("image.jpg");
        let video = dir.join("video.mp4");
        let output = dir.join("live.heic");
        fs::write(&image, test_jpeg()).unwrap();
        fs::write(&video, test_mp4()).unwrap();

        let written = write_openharmony(&image, &video, &output, 500).unwrap();
        assert_eq!(written.kind, "openharmony");
        let data = fs::read(&output).unwrap();
        let trailer = &data[data.len() - 60..];
        let version = String::from_utf8_lossy(&trailer[0..20]);
        let play = String::from_utf8_lossy(&trailer[20..40]);
        let live = String::from_utf8_lossy(&trailer[40..60]);
        assert!(version.trim().starts_with("v3_f"));
        assert!(play.trim().starts_with("0:500"));
        assert!(live.trim().starts_with("LIVE_"));

        let info = inspect(&output)
            .unwrap()
            .expect("应识别为 OpenHarmony 动态照片");
        assert_eq!(info.kind, "openharmony");
        assert_eq!(info.video_size, test_mp4().len() as u64);
        assert_eq!(info.still_time_ms, 500);
    }

    #[test]
    fn non_live_file_returns_none() {
        let dir = temp_dir("plain");
        let path = dir.join("plain.jpg");
        fs::write(&path, test_jpeg()).unwrap();
        assert!(inspect(&path).unwrap().is_none());
    }

    #[test]
    fn openharmony_writer_strips_motion_xmp() {
        let dir = temp_dir("ohos-strip-xmp");
        let image = dir.join("image.jpg");
        let video = dir.join("video.mp4");
        let output = dir.join("live.jpg");
        let xml = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:Description \
                   GCamera:MotionPhoto=\"1\"/></x:xmpmeta>";
        let image_data = jpeg::inject_xmp(&test_jpeg(), xml).unwrap();
        fs::write(&image, image_data).unwrap();
        fs::write(&video, test_mp4()).unwrap();

        write_openharmony(&image, &video, &output, 500).unwrap();
        let data = fs::read(&output).unwrap();
        assert!(find_bytes(&data, b"GCamera:MotionPhoto").is_none());
        let info = inspect(&output)
            .unwrap()
            .expect("应识别为 OpenHarmony 动态照片");
        assert_eq!(info.kind, "openharmony");
    }

    #[test]
    fn openharmony_writer_drops_trailing_old_video() {
        let dir = temp_dir("ohos-trailing-video");
        let image = dir.join("image.jpg");
        let video1 = dir.join("old.mp4");
        let video2 = dir.join("new.mp4");
        let google_live = dir.join("old_live.jpg");
        let output = dir.join("new_live.jpg");
        fs::write(&image, test_jpeg()).unwrap();
        fs::write(&video1, test_mp4()).unwrap();
        let mut video2_data = test_mp4();
        video2_data.extend_from_slice(b"new-video-marker");
        fs::write(&video2, &video2_data).unwrap();

        write_google(&image, &video1, &google_live, 500, true).unwrap();
        write_openharmony(&google_live, &video2, &output, 500).unwrap();

        let info = inspect(&output)
            .unwrap()
            .expect("应识别为 OpenHarmony 动态照片");
        assert_eq!(info.kind, "openharmony");
        assert_eq!(info.video_size, video2_data.len() as u64);
        let split = split(&output, &dir.join("split")).unwrap();
        let split_image = fs::read(&split.image_path).unwrap();
        assert!(split_image.ends_with(&[0xFF, 0xD9]));
        assert!(
            find_bytes(&split_image, b"ftyp").is_none(),
            "主图不应残留旧的追加视频"
        );
        assert_eq!(fs::read(&split.video_path).unwrap(), video2_data);
    }

    /// 手动样本回归：`HANDYSEND_LIVE_PHOTO_SAMPLES=<目录> cargo test ...`。
    #[test]
    fn sample_files_inspect_and_split() {
        let dir = match std::env::var("HANDYSEND_LIVE_PHOTO_SAMPLES") {
            Ok(value) => PathBuf::from(value),
            Err(_) => return,
        };
        if !dir.is_dir() {
            return;
        }
        let mut checked = 0;
        for entry in fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().and_then(|value| value.to_str()) != Some("jpg") {
                continue;
            }
            let info = inspect(&path)
                .unwrap()
                .unwrap_or_else(|| panic!("{} 未识别为动态照片", path.display()));
            let split = split(&path, &temp_dir("sample-split")).unwrap();
            let image = fs::read(&split.image_path).unwrap();
            assert!(image.len() >= 2 && image[0] == 0xFF && image[1] == 0xD8);
            let video = fs::read(&split.video_path).unwrap();
            assert!(find_bytes(&video, b"ftyp").is_some());
            println!(
                "{}: kind={} video={} still={}",
                path.file_name().unwrap().to_string_lossy(),
                info.kind,
                info.video_size,
                info.still_time_ms
            );
            checked += 1;
        }
        println!("共检查 {checked} 个样本");
    }
}
