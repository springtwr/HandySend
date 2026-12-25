//! Google Motion Photo v2（JPEG + 追加 MP4 + XMP）写入与读取。
//!
//! 参考：
//! - Android Motion Photo 1.0：GCamera + Container:Directory
//! - 小米旧格式：MicroVideo / MicroVideoOffset（与 MotionPhoto 字段并存）

use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

use crate::bridge::livephoto::jpeg;
use crate::bridge::livephoto::types::{LivePhotoInfo, WriteResult};
use crate::bridge::livephoto::{find_bytes, path_to_string, LivePhotoError};

type Result<T> = std::result::Result<T, LivePhotoError>;

const STREAM_CHUNK_SIZE: usize = 64 * 1024;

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
/// 通过按块读取文件完成解析，避免把整个动态照片（含追加视频）读入内存。
pub fn inspect(path: &Path, total: u64) -> Result<Option<LivePhotoInfo>> {
    if total < 16 {
        return Ok(None);
    }
    let mut file = File::open(path)?;
    let actual_total = file.metadata()?.len();
    if actual_total < 16 {
        return Ok(None);
    }
    let (image_size, video_offset) = if is_jpeg_file(&mut file, actual_total)? {
        let Some(image_end) = find_image_end_in_file(&mut file, actual_total)? else {
            return Ok(None);
        };
        let Some(video_offset) = find_ftyp_in_file(&mut file, image_end, actual_total)? else {
            return Ok(None);
        };
        (image_end, video_offset)
    } else if is_heif_file(&mut file, actual_total)? {
        // HEIF 没有 JPEG EOI 可依，第二个顶层 ftyp 盒即追加视频起点。
        let Some(video_offset) = heif_video_start(&mut file, actual_total)? else {
            return Ok(None);
        };
        (video_offset, video_offset)
    } else {
        return Ok(None);
    };
    if video_offset >= actual_total {
        return Ok(None);
    }
    let video_size = actual_total - video_offset;
    if video_size < 8 {
        return Ok(None);
    }
    let still_time_ms = read_still_time_ms(&mut file, actual_total)?.unwrap_or(0);
    Ok(Some(LivePhotoInfo {
        kind: "motionphoto".to_string(),
        image_size,
        video_offset,
        video_size,
        total_size: total,
        still_time_ms,
    }))
}

/// 读取指定偏移处的精确字节数；不足返回 false。
fn read_exact_at(file: &mut File, offset: u64, buf: &mut [u8]) -> Result<bool> {
    file.seek(SeekFrom::Start(offset))?;
    let mut filled = 0usize;
    while filled < buf.len() {
        let n = file.read(&mut buf[filled..])?;
        if n == 0 {
            return Ok(false);
        }
        filled += n;
    }
    Ok(true)
}

fn is_jpeg_file(file: &mut File, total: u64) -> Result<bool> {
    if total < 2 {
        return Ok(false);
    }
    let mut sig = [0u8; 2];
    if !read_exact_at(file, 0, &mut sig)? {
        return Ok(false);
    }
    Ok(sig == [0xFF, 0xD8])
}

/// 流式定位 JPEG EOI（EOI 之后的下标），语义与 `jpeg::find_image_end` 一致。
fn find_image_end_in_file(file: &mut File, total: u64) -> Result<Option<u64>> {
    if total < 2 {
        return Ok(None);
    }
    let mut sig = [0u8; 2];
    if !read_exact_at(file, 0, &mut sig)? || sig != [0xFF, 0xD8] {
        return Ok(None);
    }
    let mut pos = 2u64;
    let mut byte = [0u8; 1];
    while pos < total {
        if !read_exact_at(file, pos, &mut byte)? || byte[0] != 0xFF {
            return Ok(None);
        }
        pos += 1;
        let marker;
        loop {
            if pos >= total || !read_exact_at(file, pos, &mut byte)? {
                return Ok(None);
            }
            pos += 1;
            if byte[0] != 0xFF {
                marker = byte[0];
                break;
            }
        }
        if marker == 0xD9 {
            return Ok(Some(pos));
        }
        if marker == 0xDA {
            return scan_for_eoi_in_file(file, pos, total);
        }
        if marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            continue;
        }
        if pos.checked_add(2).is_none_or(|end| end > total) {
            return Ok(None);
        }
        let mut len_bytes = [0u8; 2];
        if !read_exact_at(file, pos, &mut len_bytes)? {
            return Ok(None);
        }
        let length = u16::from_be_bytes(len_bytes) as u64;
        if length < 2 || pos.checked_add(length).is_none_or(|end| end > total) {
            return Ok(None);
        }
        pos += length;
    }
    Ok(None)
}

fn scan_for_eoi_in_file(file: &mut File, start: u64, total: u64) -> Result<Option<u64>> {
    file.seek(SeekFrom::Start(start))?;
    let mut buf = vec![0u8; STREAM_CHUNK_SIZE];
    let mut pos = start;
    let mut prev_ff = false;
    while pos < total {
        let want = (total - pos).min(buf.len() as u64) as usize;
        let n = file.read(&mut buf[..want])?;
        if n == 0 {
            break;
        }
        for &b in &buf[..n] {
            if prev_ff && b == 0xD9 {
                return Ok(Some(pos + 1));
            }
            prev_ff = b == 0xFF;
            pos += 1;
        }
    }
    Ok(None)
}

/// 在文件中从 `start` 起查找顶层 ftyp 盒，返回盒起始偏移；语义与 `mp4::find_ftyp` 一致。
fn find_ftyp_in_file(file: &mut File, start: u64, total: u64) -> Result<Option<u64>> {
    const CARRY_LEN: usize = 7;
    let min_pattern = start.max(4);
    if total < min_pattern.saturating_add(4) {
        return Ok(None);
    }
    let read_start = start.saturating_sub(4);
    file.seek(SeekFrom::Start(read_start))?;
    let mut carry: Vec<u8> = Vec::new();
    let mut file_pos = read_start;
    let mut buf = vec![0u8; STREAM_CHUNK_SIZE];
    while file_pos < total {
        let want = (total - file_pos).min(buf.len() as u64) as usize;
        let n = file.read(&mut buf[..want])?;
        if n == 0 {
            break;
        }
        let mut combined = Vec::with_capacity(carry.len() + n);
        combined.extend_from_slice(&carry);
        combined.extend_from_slice(&buf[..n]);
        let combined_base = file_pos - carry.len() as u64;
        let mut search = 0usize;
        while search + 4 <= combined.len() {
            let Some(rel) = find_bytes(&combined[search..], b"ftyp") else {
                break;
            };
            let local = search + rel;
            let pattern_abs = combined_base + local as u64;
            if local >= 4 && pattern_abs >= min_pattern {
                let box_start = pattern_abs - 4;
                let size = u32::from_be_bytes([
                    combined[local - 4],
                    combined[local - 3],
                    combined[local - 2],
                    combined[local - 1],
                ]) as u64;
                if size >= 8 && box_start.checked_add(size).is_some_and(|end| end <= total) {
                    return Ok(Some(box_start));
                }
            }
            search = local + 1;
        }
        file_pos += n as u64;
        let keep = CARRY_LEN.min(combined.len());
        carry.clear();
        carry.extend_from_slice(&combined[combined.len() - keep..]);
    }
    Ok(None)
}

/// 是否为 HEIF/HEIC/AVIF 容器（首盒 ftyp 的品牌）。
fn is_heif_file(file: &mut File, total: u64) -> Result<bool> {
    if total < 12 {
        return Ok(false);
    }
    let mut head = [0u8; 12];
    if !read_exact_at(file, 0, &mut head)? || &head[4..8] != b"ftyp" {
        return Ok(false);
    }
    let brand = &head[8..12];
    Ok(brand == b"heic"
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
        || brand == b"avis")
}

/// 在 HEIF 顶层盒之后查找第二个 ftyp（追加 MP4 的起点）。
fn heif_video_start(file: &mut File, total: u64) -> Result<Option<u64>> {
    let mut offset = 0u64;
    while offset.saturating_add(8) <= total {
        let mut head = [0u8; 8];
        if !read_exact_at(file, offset, &mut head)? {
            break;
        }
        let size32 = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as u64;
        if &head[4..8] == b"ftyp" && offset > 0 {
            return Ok(Some(offset));
        }
        let header = if size32 == 1 { 16u64 } else { 8u64 };
        let size = if size32 == 0 {
            total - offset
        } else if size32 == 1 {
            if offset.checked_add(16).is_none_or(|end| end > total) {
                break;
            }
            let mut bytes = [0u8; 8];
            if !read_exact_at(file, offset + 8, &mut bytes)? {
                break;
            }
            u64::from_be_bytes(bytes)
        } else {
            size32
        };
        if size < header || offset.checked_add(size).is_none_or(|end| end > total) {
            break;
        }
        offset += size;
    }
    // 顶层盒解析失败（例如 mdat 大小覆盖到文件尾）时，退化为扫描第二个 ftyp 盒。
    find_ftyp_in_file(file, 8, total)
}

fn parse_number_at(file: &mut File, start: u64, total: u64) -> Result<Option<u64>> {
    if start >= total {
        return Ok(None);
    }
    file.seek(SeekFrom::Start(start))?;
    let mut buf = [0u8; 64];
    let mut value = 0u64;
    let mut found = false;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        for &b in &buf[..n] {
            if !found {
                if matches!(b, b'=' | b'"' | b'\'' | b' ' | b'>' | b':') {
                    continue;
                }
                if b.is_ascii_digit() {
                    found = true;
                    value = (b - b'0') as u64;
                } else {
                    return Ok(None);
                }
            } else if b.is_ascii_digit() {
                value = value.saturating_mul(10).saturating_add((b - b'0') as u64);
            } else {
                return Ok(Some(value));
            }
        }
    }
    Ok(if found { Some(value) } else { None })
}

fn read_still_time_ms(file: &mut File, total: u64) -> Result<Option<u64>> {
    let keys: [&[u8]; 2] = [
        b"MotionPhotoPresentationTimestampUs",
        b"MicroVideoPresentationTimestampUs",
    ];
    if total == 0 {
        return Ok(None);
    }
    let max_key_len = keys.iter().map(|key| key.len()).max().unwrap_or(0);
    if max_key_len == 0 {
        return Ok(None);
    }
    let carry_len = max_key_len - 1;
    let mut found = [false; 2];
    let mut parsed = [None::<u64>; 2];
    let mut carry: Vec<u8> = Vec::new();
    let mut file_pos = 0u64;
    let mut buf = vec![0u8; STREAM_CHUNK_SIZE];
    while file_pos < total {
        // parse_number_at 会移动文件游标，读取下一块前显式定位回顺序扫描位置
        file.seek(SeekFrom::Start(file_pos))?;
        let want = (total - file_pos).min(buf.len() as u64) as usize;
        let n = file.read(&mut buf[..want])?;
        if n == 0 {
            break;
        }
        let mut combined = Vec::with_capacity(carry.len() + n);
        combined.extend_from_slice(&carry);
        combined.extend_from_slice(&buf[..n]);
        let base = file_pos - carry.len() as u64;
        for (index, key) in keys.iter().enumerate() {
            if found[index] {
                continue;
            }
            if let Some(pos) = find_bytes(&combined, key) {
                let key_start = base + pos as u64;
                found[index] = true;
                parsed[index] = parse_number_at(file, key_start + key.len() as u64, total)?;
            }
        }
        // 最高优先级键首次出现且解析有效时立即早退，不再扫描追加视频
        if found[0] {
            if let Some(us) = parsed[0] {
                return Ok(Some(us / 1000));
            }
            if found[1] {
                return Ok(parsed[1].map(|us| us / 1000));
            }
        }
        file_pos += n as u64;
        let keep = carry_len.min(combined.len());
        carry.clear();
        carry.extend_from_slice(&combined[combined.len() - keep..]);
    }
    if found[0] {
        return Ok(parsed[0].map(|us| us / 1000));
    }
    Ok(parsed[1].map(|us| us / 1000))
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
        data.extend_from_slice(&20u32.to_be_bytes());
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
    fn streaming_helpers_handle_chunk_boundaries() {
        // JPEG EOI 跨越 64 KiB 读取块边界
        let dir = temp_path("stream-jpeg").parent().unwrap().to_path_buf();
        let jpeg_path = dir.join("boundary.jpg");
        let mut jpeg = vec![0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00];
        jpeg.extend(std::iter::repeat_n(0x11u8, STREAM_CHUNK_SIZE));
        jpeg.extend_from_slice(&[0xFF, 0xD9]);
        std::fs::write(&jpeg_path, &jpeg).unwrap();
        let mut file = File::open(&jpeg_path).unwrap();
        let total = file.metadata().unwrap().len();
        assert_eq!(
            find_image_end_in_file(&mut file, total).unwrap(),
            Some(total)
        );

        // ftyp 模式跨越 64 KiB 读取块边界
        let ftyp_path = dir.join("boundary.ftyp");
        let mut ftyp = vec![0u8; 65535];
        ftyp.extend_from_slice(&8u32.to_be_bytes());
        ftyp.extend_from_slice(b"ftyp");
        std::fs::write(&ftyp_path, &ftyp).unwrap();
        let mut file = File::open(&ftyp_path).unwrap();
        let total = file.metadata().unwrap().len();
        assert_eq!(find_ftyp_in_file(&mut file, 8, total).unwrap(), Some(65535));

        // XMP 时间戳键跨越 64 KiB 读取块边界
        let time_path = dir.join("boundary.time");
        let mut timestamp = vec![b'x'; 65530];
        timestamp.extend_from_slice(b"MotionPhotoPresentationTimestampUs=\"1234567\"");
        std::fs::write(&time_path, &timestamp).unwrap();
        let mut file = File::open(&time_path).unwrap();
        let total = file.metadata().unwrap().len();
        assert_eq!(read_still_time_ms(&mut file, total).unwrap(), Some(1234));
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

    fn read_still_time_from_bytes(name: &str, data: &[u8]) -> Option<u64> {
        let path = temp_path(name);
        fs::write(&path, data).unwrap();
        let mut file = File::open(&path).unwrap();
        let total = file.metadata().unwrap().len();
        read_still_time_ms(&mut file, total).unwrap()
    }

    #[test]
    fn still_time_respects_key_priority_and_first_occurrence() {
        // Micro 在前、Motion 在后且值不同：仍取 Motion（优先级优先，与旧实现一致）
        let data =
            b"MicroVideoPresentationTimestampUs=\"2222\" pad MotionPhotoPresentationTimestampUs=\"1111\"";
        assert_eq!(read_still_time_from_bytes("priority", data), Some(1));

        // Motion 首次出现非法、Micro 首次有效：回退 Micro
        let data = b"MotionPhotoPresentationTimestampUs=\"bad\" pad MicroVideoPresentationTimestampUs=\"5000\"";
        assert_eq!(read_still_time_from_bytes("fallback", data), Some(5));

        // Motion 有效、Micro 非法：取 Motion
        let data =
            b"MotionPhotoPresentationTimestampUs=\"1500\" MicroVideoPresentationTimestampUs=\"x\"";
        assert_eq!(read_still_time_from_bytes("motion-only", data), Some(1));

        // Motion 首次非法、后续再次出现有效：不取同键后续出现，返回 None
        let data = b"MotionPhotoPresentationTimestampUs=\"bad\" pad MotionPhotoPresentationTimestampUs=\"9999\"";
        assert_eq!(read_still_time_from_bytes("repeat", data), None);

        // 两键均不存在：返回 None
        assert_eq!(
            read_still_time_from_bytes("absent", b"no timestamp keys here"),
            None
        );
    }

    #[test]
    fn still_time_restores_cursor_after_invalid_motion_key() {
        // Motion 首次出现非法触发 parse_number_at 定位读；随后 Micro 键跨 64 KiB
        // 读取块边界且有效，验证扫描游标在下一块读取前恢复，仍能回退到 Micro。
        let mut data = b"MotionPhotoPresentationTimestampUs=\"bad\"".to_vec();
        data.resize(STREAM_CHUNK_SIZE - 8, b'x');
        data.extend_from_slice(b"MicroVideoPresentationTimestampUs=\"7777\"");
        data.extend_from_slice(&vec![b'y'; STREAM_CHUNK_SIZE]);
        assert_eq!(read_still_time_from_bytes("cursor", &data), Some(7));
    }
}
