//! Google Motion Photo v2（JPEG + 追加 MP4 + XMP）写入与读取。
//!
//! 参考：
//! - Android Motion Photo 1.0：GCamera + Container:Directory
//! - 小米旧格式：MicroVideo / MicroVideoOffset（与 MotionPhoto 字段并存）

use std::fs::{self, File};
use std::io::Write;
use std::path::Path;

use crate::bridge::livephoto::jpeg;
use crate::bridge::livephoto::mp4;
use crate::bridge::livephoto::types::{LivePhotoInfo, WriteResult};
use crate::bridge::livephoto::{parse_number_after, path_to_string, LivePhotoError};

type Result<T> = std::result::Result<T, LivePhotoError>;

/// 写入 Google Motion Photo。
pub fn write_google(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
    micro_video: bool,
) -> Result<WriteResult> {
    let image = fs::read(image_path)?;
    if !jpeg::is_jpeg(&image) {
        return Err(LivePhotoError::Invalid(
            "Google Motion Photo 的目标主图必须是 JPEG".to_string(),
        ));
    }
    let video_size = fs::metadata(video_path)?.len();
    if video_size == 0 {
        return Err(LivePhotoError::Invalid("视频为空".to_string()));
    }
    let still_us = still_time_ms.saturating_mul(1000);
    let xml = build_xmp(video_size, still_us, micro_video);
    let with_xmp = jpeg::inject_xmp(&image, &xml)?;

    let mut output = File::create(output_path)?;
    output.write_all(&with_xmp)?;
    let mut video = File::open(video_path)?;
    let mut buffer = vec![0u8; 256 * 1024];
    loop {
        let read = std::io::Read::read(&mut video, &mut buffer)?;
        if read == 0 {
            break;
        }
        output.write_all(&buffer[..read])?;
    }
    output.flush()?;

    let size = fs::metadata(output_path)?.len();
    Ok(WriteResult {
        output_path: path_to_string(output_path),
        size,
        kind: "motionphoto".to_string(),
    })
}

/// 读取 JPEG/HEIF + 追加 MP4 的动态照片；非该格式返回 `None`。
pub fn inspect(path: &Path, total: u64) -> Result<Option<LivePhotoInfo>> {
    if total < 16 {
        return Ok(None);
    }
    let data = fs::read(path)?;
    let (image_size, video_offset) = if jpeg::is_jpeg(&data) {
        let image_end = match jpeg::find_image_end(&data) {
            Ok(value) => value,
            Err(_) => return Ok(None),
        };
        let video_offset = match mp4::video_start(&data, image_end) {
            Some(value) => value,
            None => return Ok(None),
        };
        (image_end, video_offset)
    } else if is_heif(&data) {
        // HEIF 没有 JPEG EOI 可依，第二个顶层 ftyp 盒即追加视频起点。
        let video_offset = match heif_video_start(&data) {
            Some(value) => value,
            None => return Ok(None),
        };
        (video_offset, video_offset)
    } else {
        return Ok(None);
    };
    if video_offset >= data.len() {
        return Ok(None);
    }
    let video_size = (data.len() - video_offset) as u64;
    if video_size < 8 {
        return Ok(None);
    }
    let still_time_ms = read_still_time_ms(&data).unwrap_or(0);
    Ok(Some(LivePhotoInfo {
        kind: "motionphoto".to_string(),
        image_size: image_size as u64,
        video_offset: video_offset as u64,
        video_size,
        total_size: total,
        still_time_ms,
    }))
}

/// 是否为 HEIF/HEIC/AVIF 容器（首盒 ftyp 的品牌）。
fn is_heif(data: &[u8]) -> bool {
    if data.len() < 12 || &data[4..8] != b"ftyp" {
        return false;
    }
    let brand = &data[8..12];
    brand == b"heic"
        || brand == b"heix"
        || brand == b"heim"
        || brand == b"heis"
        || brand == b"hevc"
        || brand == b"hevx"
        || brand == b"hevm"
        || brand == b"hevs"
        || brand == b"mif1"
        || brand == b"msf1"
        || brand == b"avif"
        || brand == b"avis"
}

/// 在 HEIF 顶层盒之后查找第二个 ftyp（追加 MP4 的起点）。
fn heif_video_start(data: &[u8]) -> Option<usize> {
    let mut offset = 0usize;
    while offset + 8 <= data.len() {
        let size32 = mp4::read_u32(data, offset)? as u64;
        let kind = &data[offset + 4..offset + 8];
        if kind == b"ftyp" && offset > 0 {
            return Some(offset);
        }
        let header = if size32 == 1 { 16u64 } else { 8u64 };
        let size = if size32 == 0 {
            (data.len() - offset) as u64
        } else if size32 == 1 {
            if offset + 16 > data.len() {
                break;
            }
            let mut bytes = [0u8; 8];
            bytes.copy_from_slice(&data[offset + 8..offset + 16]);
            u64::from_be_bytes(bytes)
        } else {
            size32
        };
        if size < header || offset as u64 + size > data.len() as u64 {
            break;
        }
        offset += size as usize;
    }
    // 顶层盒解析失败（例如 mdat 大小覆盖到文件尾）时，退化为扫描第二个 ftyp 盒。
    let mut index = 8usize;
    while index + 4 <= data.len() {
        if &data[index..index + 4] == b"ftyp" {
            let box_start = index - 4;
            let size = mp4::read_u32(data, box_start)? as usize;
            if size >= 8 && box_start + size <= data.len() {
                return Some(box_start);
            }
        }
        index += 1;
    }
    None
}

fn read_still_time_ms(data: &[u8]) -> Option<u64> {
    let us = parse_number_after(data, b"MotionPhotoPresentationTimestampUs")
        .or_else(|| parse_number_after(data, b"MicroVideoPresentationTimestampUs"))?;
    Some(us / 1000)
}

/// 构造 Google Motion Photo XMP。
fn build_xmp(video_size: u64, still_us: u64, micro_video: bool) -> String {
    let mut xml = String::new();
    xml.push_str("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"HandySend\">\n");
    xml.push_str("  <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n");
    xml.push_str("    <rdf:Description rdf:about=\"\"\n");
    xml.push_str("        xmlns:GCamera=\"http://ns.google.com/photos/1.0/camera/\"\n");
    xml.push_str("        xmlns:Container=\"http://ns.google.com/photos/1.0/container/\"\n");
    xml.push_str("        xmlns:Item=\"http://ns.google.com/photos/1.0/container/item/\"\n");
    xml.push_str("        GCamera:MotionPhoto=\"1\"\n");
    xml.push_str("        GCamera:MotionPhotoVersion=\"1\"\n");
    xml.push_str(&format!(
        "        GCamera:MotionPhotoPresentationTimestampUs=\"{}\"\n",
        still_us
    ));
    if micro_video {
        xml.push_str("        GCamera:MicroVideo=\"1\"\n");
        xml.push_str("        GCamera:MicroVideoVersion=\"1\"\n");
        xml.push_str(&format!(
            "        GCamera:MicroVideoOffset=\"{}\"\n",
            video_size
        ));
        xml.push_str(&format!(
            "        GCamera:MicroVideoPresentationTimestampUs=\"{}\"\n",
            still_us
        ));
    }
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
         Item:Length=\"{}\"/>\n",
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_path(name: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("handysend-motionphoto-{name}-{stamp}"));
        fs::create_dir_all(&dir).unwrap();
        dir.join("live.heic")
    }

    fn heif_header(brand: &[u8; 4]) -> Vec<u8> {
        let mut data = Vec::new();
        data.extend_from_slice(&24u32.to_be_bytes());
        data.extend_from_slice(b"ftyp");
        data.extend_from_slice(brand);
        data.extend_from_slice(&0u32.to_be_bytes());
        data.extend_from_slice(brand);
        data
    }

    #[test]
    fn xmp_contains_required_fields() {
        let xml = build_xmp(1234, 500_000, true);
        assert!(xml.contains("GCamera:MotionPhoto=\"1\""));
        assert!(xml.contains("Item:Semantic=\"MotionPhoto\""));
        assert!(xml.contains("Item:Length=\"1234\""));
        assert!(xml.contains("MicroVideoOffset=\"1234\""));
    }

    #[test]
    fn inspects_heif_motion_photo() {
        let mut data = heif_header(b"heic");
        data.extend_from_slice(&8u32.to_be_bytes());
        data.extend_from_slice(b"free");
        let video_start = data.len();
        data.extend_from_slice(&20u32.to_be_bytes());
        data.extend_from_slice(b"ftyp");
        data.extend_from_slice(b"isom");
        data.extend_from_slice(&0u32.to_be_bytes());
        data.extend_from_slice(b"isom");
        data.extend_from_slice(&8u32.to_be_bytes());
        data.extend_from_slice(b"free");

        let path = temp_path("heif-live");
        fs::write(&path, &data).unwrap();
        let info = inspect(&path, data.len() as u64)
            .unwrap()
            .expect("HEIF + 追加 MP4 应识别为动态照片");
        assert_eq!(info.kind, "motionphoto");
        assert_eq!(info.image_size, video_start as u64);
        assert_eq!(info.video_offset, video_start as u64);
        assert_eq!(info.video_size, (data.len() - video_start) as u64);
    }

    #[test]
    fn plain_heif_is_not_motion_photo() {
        let mut data = heif_header(b"mif1");
        data.extend_from_slice(&8u32.to_be_bytes());
        data.extend_from_slice(b"free");
        let path = temp_path("heif-plain");
        fs::write(&path, &data).unwrap();
        assert!(inspect(&path, data.len() as u64).unwrap().is_none());
    }
}
