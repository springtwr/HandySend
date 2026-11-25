//! vivo 新单文件 Live Photo 写入（X300 及之后）。
//!
//! 参考 `AnimPhoto` 的 `target_writer.dart` / `vendor_metadata.dart`：
//! JPEG + Motion Photo XMP + `cameralbum!` 边界 + MP4 + vivo UUID 扩展盒。
//! 旧款双文件格式不在本模块内。

use std::fs::{self, File};
use std::io::Write;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::bridge::livephoto::jpeg;
use crate::bridge::livephoto::types::WriteResult;
use crate::bridge::livephoto::{path_to_string, LivePhotoError};

type Result<T> = std::result::Result<T, LivePhotoError>;

const VIVO_BOUNDARY: &[u8] = b"cameralbum!";
const VIVO_FIXED_TAIL: [u8; 15] = [
    0xFF, 0xFF, 0xFF, 0xFF, 0x1B, 0x2A, 0x39, 0x48, 0x57, 0x66, 0x75, 0x84, 0x93, 0xA2, 0xB3,
];

// `vivoMediaEStream` 载荷固定前缀；宽度、高度、JSON 长度在偏移 50/56/62 处覆盖。
const VIVO_STREAM_PREFIX: &[u8] = &[
    0x73, 0x74, 0x72, 0x65, 0x61, 0x6D, 0x64, 0x61, 0x74, 0x61, 0x44, 0x45, 0x47, 0x53, 0x00, 0x02,
    0xFE, 0x01, 0x00, 0x00, 0xFE, 0x02, 0x00, 0x00, 0xFE, 0x03, 0x00, 0x01, 0x00, 0x00, 0xFE, 0x04,
    0x00, 0x00, 0x00, 0x00, 0xFE, 0x05, 0x00, 0x00, 0x00, 0x00, 0xFE, 0x06, 0x00, 0x00, 0x00, 0x00,
    0xFE, 0x07, 0x00, 0x00, 0x10, 0x00, 0xFE, 0x08, 0x00, 0x00, 0x09, 0x00, 0xFE, 0x0A, 0x00, 0x00,
    0x01, 0x79, 0xFE, 0x0B, 0x00, 0x00, 0x00, 0x5A, 0xFE, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x44, 0x45,
    0x47, 0x45, 0x73, 0x74, 0x72, 0x65, 0x61, 0x6D, 0x69, 0x6E, 0x66, 0x6F, 0x00, 0x06, 0x00, 0x01,
    0x06, 0x00, 0x00, 0x00, 0x48, 0x73, 0x74, 0x72, 0x65, 0x61, 0x6D, 0x63, 0x6F, 0x75, 0x6E, 0x74,
    0x00, 0x01,
];

/// 写入 vivo 新单文件 Live Photo。
pub fn write(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
    width: u32,
    height: u32,
) -> Result<WriteResult> {
    let image = fs::read(image_path)?;
    if !jpeg::is_jpeg(&image) {
        return Err(LivePhotoError::Invalid(
            "vivo 动态照片的目标主图必须是 JPEG".to_string(),
        ));
    }
    let video_size = fs::metadata(video_path)?.len();
    if video_size == 0 {
        return Err(LivePhotoError::Invalid("视频为空".to_string()));
    }
    let extensions = build_extensions(width, height)?;
    let output_video_size = video_size + extensions.len() as u64;
    let still_us = still_time_ms.saturating_mul(1000);
    let xml = build_xmp(output_video_size, still_us);
    let with_xmp = jpeg::inject_xmp(&image, &xml)?;

    let mut output = File::create(output_path)?;
    output.write_all(&with_xmp)?;
    output.write_all(VIVO_BOUNDARY)?;
    let mut video = File::open(video_path)?;
    let mut buffer = vec![0u8; 256 * 1024];
    loop {
        let read = std::io::Read::read(&mut video, &mut buffer)?;
        if read == 0 {
            break;
        }
        output.write_all(&buffer[..read])?;
    }
    output.write_all(&extensions)?;
    output.flush()?;

    let size = fs::metadata(output_path)?.len();
    Ok(WriteResult {
        output_path: path_to_string(output_path),
        size,
        kind: "vivo".to_string(),
    })
}

fn build_extensions(width: u32, height: u32) -> Result<Vec<u8>> {
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| LivePhotoError::Invalid(format!("系统时间异常: {error}")))?
        .as_millis() as u64;
    let id = format!("motionphoto{:017}", now_ms % 100_000_000_000_000_000);
    let clock = now_ms % 1_000_000_000_000;
    let metadata = serde_json::json!({
        "com.android.camera.compensation": format!("[{clock}, {}]", clock + 76746),
        "com.android.camera.takenmodel": "vivo",
        "com.android.camera.camerafacing": 0,
        "com.android.camera.imageTime": 33,
        "com.android.camera.livePhoto.firstFrame": clock,
        "com.android.camera.moduleid": "photo",
        "version": 2103,
        "com.android.camera.livephoto": id,
        "com.android.camera.faceInfo": {},
    });
    let json = metadata.to_string().into_bytes();

    let mut ext_info = Vec::new();
    ext_info.extend_from_slice(b"vivo");
    ext_info.extend_from_slice(&json);
    ext_info.extend_from_slice(&(json.len() as u32).to_be_bytes());
    ext_info.extend_from_slice(VIVO_BOUNDARY);
    let tail_length = 4 + id.len() as u32 + VIVO_FIXED_TAIL.len() as u32;
    ext_info.extend_from_slice(&tail_length.to_be_bytes());
    ext_info.extend_from_slice(id.as_bytes());
    ext_info.extend_from_slice(&VIVO_FIXED_TAIL);

    let mut stream = VIVO_STREAM_PREFIX.to_vec();
    let long_edge = width.max(height);
    let short_edge = width.min(height);
    write_be32(&mut stream, 50, long_edge);
    write_be32(&mut stream, 56, short_edge);
    write_be32(&mut stream, 62, json.len().saturating_sub(12) as u32);

    let mut output = Vec::new();
    output.extend_from_slice(&uuid_box(b"vivoMediaEStream", &stream)?);
    output.extend_from_slice(&uuid_box(b"vivoMediaExtInfo", &ext_info)?);
    Ok(output)
}

fn build_xmp(video_size: u64, still_us: u64) -> String {
    let mut xml = String::new();
    xml.push_str("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"HandySend\">\n");
    xml.push_str("  <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n");
    xml.push_str("    <rdf:Description rdf:about=\"\"\n");
    xml.push_str("        xmlns:GCamera=\"http://ns.google.com/photos/1.0/camera/\"\n");
    xml.push_str("        xmlns:Container=\"http://ns.google.com/photos/1.0/container/\"\n");
    xml.push_str("        xmlns:Item=\"http://ns.google.com/photos/1.0/container/item/\"\n");
    xml.push_str("        xmlns:VCamera=\"http://ns.vivo.com/photos/1.0/camera/\"\n");
    xml.push_str("        GCamera:MotionPhoto=\"1\"\n");
    xml.push_str("        GCamera:MotionPhotoVersion=\"1\"\n");
    xml.push_str(&format!(
        "        GCamera:MotionPhotoPresentationTimestampUs=\"{}\"\n",
        still_us
    ));
    xml.push_str("        VCamera:VMotionPhotoVersion=\"1\"\n");
    xml.push_str("        VCamera:VMotionPhotoSource=\"1\"\n");
    xml.push_str("        VCamera:VMediaKitVersion=\"1.0.0.5\"\n");
    xml.push_str("        >\n");
    xml.push_str("      <Container:Directory>\n");
    xml.push_str("        <rdf:Seq>\n");
    xml.push_str("          <rdf:li rdf:parseType=\"Resource\">\n");
    xml.push_str(
        "            <Container:Item Item:Mime=\"image/jpeg\" Item:Semantic=\"Primary\" \
         Item:Length=\"0\"/>\n",
    );
    xml.push_str("          </rdf:li>\n");
    xml.push_str("          <rdf:li rdf:parseType=\"Resource\">\n");
    xml.push_str(&format!(
        "            <Container:Item Item:Mime=\"video/mp4\" Item:Semantic=\"MotionPhoto\" \
         Item:Length=\"{}\" Item:Padding=\"0\"/>\n",
        video_size
    ));
    xml.push_str("          </rdf:li>\n");
    xml.push_str("        </rdf:Seq>\n");
    xml.push_str("      </Container:Directory>\n");
    xml.push_str("    </rdf:Description>\n");
    xml.push_str("  </rdf:RDF>\n");
    xml.push_str("</x:xmpmeta>");
    xml
}

fn uuid_box(user_type: &[u8], payload: &[u8]) -> Result<Vec<u8>> {
    if user_type.len() != 16 {
        return Err(LivePhotoError::Invalid(
            "vivo UUID 类型必须为 16 字节".to_string(),
        ));
    }
    let size = 24 + payload.len() as u32;
    let mut output = Vec::with_capacity(size as usize);
    output.extend_from_slice(&size.to_be_bytes());
    output.extend_from_slice(b"uuid");
    output.extend_from_slice(user_type);
    output.extend_from_slice(payload);
    Ok(output)
}

fn write_be32(target: &mut [u8], offset: usize, value: u32) {
    target[offset..offset + 4].copy_from_slice(&value.to_be_bytes());
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::livephoto;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn test_jpeg() -> Vec<u8> {
        let mut data = vec![0xFF, 0xD8];
        data.extend_from_slice(&[0xFF, 0xE0, 0x00, 0x10]);
        data.extend_from_slice(b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0");
        data.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00]);
        data.extend_from_slice(&[0x11, 0x22, 0x33, 0x44, 0xFF, 0xD9]);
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
    fn vivo_extension_offsets() {
        let extensions = build_extensions(1920, 1080).unwrap();
        assert!(extensions.len() > 100);
        let payload = 24usize;
        assert_eq!(
            u32::from_be_bytes([
                extensions[payload + 50],
                extensions[payload + 51],
                extensions[payload + 52],
                extensions[payload + 53],
            ]),
            1920
        );
        assert_eq!(
            u32::from_be_bytes([
                extensions[payload + 56],
                extensions[payload + 57],
                extensions[payload + 58],
                extensions[payload + 59],
            ]),
            1080
        );
    }

    #[test]
    fn vivo_roundtrip_and_extensions() {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("handysend-vivo-{stamp}"));
        fs::create_dir_all(&dir).unwrap();
        let image = dir.join("image.jpg");
        let video = dir.join("video.mp4");
        let output = dir.join("live.jpg");
        fs::write(&image, test_jpeg()).unwrap();
        fs::write(&video, test_mp4()).unwrap();

        let written = write(&image, &video, &output, 500, 1920, 1080).unwrap();
        assert_eq!(written.kind, "vivo");
        let data = fs::read(&output).unwrap();
        assert!(livephoto::find_bytes(&data, b"VCamera:VMotionPhotoVersion").is_some());
        assert!(livephoto::find_bytes(&data, b"vivoMediaEStream").is_some());
        assert!(livephoto::find_bytes(&data, b"cameralbum!").is_some());
        let info = livephoto::inspect(&output)
            .unwrap()
            .expect("应识别为动态照片");
        assert_eq!(info.kind, "motionphoto");
        assert!(info.video_size > test_mp4().len() as u64);
    }
}
