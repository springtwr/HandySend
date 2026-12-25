//! JPEG 段解析与 XMP APP1 写入。
//!
//! 只处理动态照片需要的 APP1 段与 SOS/EOI 边界；不解析图像压缩数据。

use crate::bridge::livephoto::{find_bytes, LivePhotoError};

type Result<T> = std::result::Result<T, LivePhotoError>;

const XMP_PREFIX: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";

/// 是否为 JPEG 文件头。
pub fn is_jpeg(data: &[u8]) -> bool {
    data.len() >= 2 && data[0] == 0xFF && data[1] == 0xD8
}

/// 找到 JPEG 图像结束位置（EOI 之后的下标，左闭右开）。
///
/// JPEG 熵编码数据中可能出现 0xFFD9，但 EOI 是第一个出现在 SOS 之后的
/// 0xFFD9 标记；动态照片的追加 MP4 从 EOI 之后开始，这里按此约定扫描。
pub fn find_image_end(data: &[u8]) -> Result<usize> {
    if !is_jpeg(data) {
        return Err(LivePhotoError::Invalid("不是 JPEG 文件".to_string()));
    }
    let mut pos = 2usize;
    while pos < data.len() {
        if data[pos] != 0xFF {
            return Err(LivePhotoError::Invalid("JPEG 段标记缺失".to_string()));
        }
        let marker_start = pos;
        while pos < data.len() && data[pos] == 0xFF {
            pos += 1;
        }
        if pos >= data.len() {
            return Err(LivePhotoError::Invalid("JPEG 段标记截断".to_string()));
        }
        let marker = data[pos];
        pos += 1;
        if marker == 0xD9 {
            return Ok(pos);
        }
        if marker == 0xDA {
            // SOS：后接熵编码数据，直到 EOI。
            let mut index = pos;
            while index + 1 < data.len() {
                if data[index] == 0xFF && data[index + 1] == 0xD9 {
                    return Ok(index + 2);
                }
                index += 1;
            }
            return Err(LivePhotoError::Invalid("JPEG 缺少 EOI".to_string()));
        }
        if marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            continue;
        }
        if pos + 2 > data.len() {
            return Err(LivePhotoError::Invalid("JPEG 段长度截断".to_string()));
        }
        let length = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
        if length < 2 || pos + length > data.len() {
            return Err(LivePhotoError::Invalid("JPEG 段长度无效".to_string()));
        }
        pos += length;
        let _ = marker_start;
    }
    Err(LivePhotoError::Invalid("JPEG 缺少 EOI".to_string()))
}

/// 判断 APP1 载荷是否为 XMP。
fn is_xmp(payload: &[u8]) -> bool {
    payload.starts_with(XMP_PREFIX)
}

/// 判断 XMP 是否携带动态照片字段。
fn is_motion_xmp(payload: &[u8]) -> bool {
    is_xmp(payload)
        && (find_bytes(payload, b"GCamera:MotionPhoto").is_some()
            || find_bytes(payload, b"Container:Directory").is_some()
            || find_bytes(payload, b"MicroVideoOffset").is_some())
}

/// 构造 XMP APP1 段。
pub fn xmp_app1(xml: &str) -> Result<Vec<u8>> {
    let mut payload = Vec::with_capacity(XMP_PREFIX.len() + xml.len());
    payload.extend_from_slice(XMP_PREFIX);
    payload.extend_from_slice(xml.as_bytes());
    let length = payload.len() + 2;
    if length > u16::MAX as usize {
        return Err(LivePhotoError::Invalid(
            "XMP 超过 APP1 长度上限".to_string(),
        ));
    }
    let mut segment = Vec::with_capacity(payload.len() + 4);
    segment.push(0xFF);
    segment.push(0xE1);
    segment.extend_from_slice(&(length as u16).to_be_bytes());
    segment.extend_from_slice(&payload);
    Ok(segment)
}

/// 构造 APP1 EXIF 段（含 OPPO 所需的 UserComment）。
///
/// 当前实现生成最小 TIFF 结构（IFD0 → ExifIFD → UserComment），不复制源图
/// 原有 EXIF；目标机器识别优先，画质/元数据保留后续再增强。
pub fn user_comment_exif_app1(comment: &[u8]) -> Result<Vec<u8>> {
    if comment.len() > 0xFFFF {
        return Err(LivePhotoError::Invalid("EXIF UserComment 过长".to_string()));
    }
    let comment_len = comment.len();
    let exif_ifd_offset = 26usize;
    let comment_offset = 44usize;
    let tiff_len = comment_offset + comment_len;
    let mut tiff = vec![0u8; tiff_len];
    // II + 42 + IFD0 offset = 8
    tiff[0] = 0x49;
    tiff[1] = 0x49;
    tiff[2] = 0x2A;
    tiff[3] = 0x00;
    tiff[4..8].copy_from_slice(&8u32.to_le_bytes());
    // IFD0：1 个条目，ExifIFD 指针
    tiff[8..10].copy_from_slice(&1u16.to_le_bytes());
    write_le_entry(&mut tiff[10..22], 0x8769, 4, 1, exif_ifd_offset as u32);
    tiff[22..26].copy_from_slice(&0u32.to_le_bytes());
    // ExifIFD：1 个条目，UserComment
    tiff[26..28].copy_from_slice(&1u16.to_le_bytes());
    write_le_entry(
        &mut tiff[28..40],
        0x9286,
        7,
        comment_len as u32,
        comment_offset as u32,
    );
    tiff[40..44].copy_from_slice(&0u32.to_le_bytes());
    tiff[comment_offset..].copy_from_slice(comment);

    let payload_len = 6 + tiff.len();
    if payload_len + 2 > u16::MAX as usize {
        return Err(LivePhotoError::Invalid(
            "EXIF 超过 APP1 长度上限".to_string(),
        ));
    }
    let mut segment = Vec::with_capacity(payload_len + 4);
    segment.push(0xFF);
    segment.push(0xE1);
    segment.extend_from_slice(&((payload_len + 2) as u16).to_be_bytes());
    segment.extend_from_slice(b"Exif\0\0");
    segment.extend_from_slice(&tiff);
    Ok(segment)
}

fn write_le_entry(target: &mut [u8], tag: u16, kind: u16, count: u32, value: u32) {
    target[0..2].copy_from_slice(&tag.to_le_bytes());
    target[2..4].copy_from_slice(&kind.to_le_bytes());
    target[4..8].copy_from_slice(&count.to_le_bytes());
    target[8..12].copy_from_slice(&value.to_le_bytes());
}

/// 在 JPEG 中插入 XMP APP1，并移除已有的动态照片 XMP。
///
/// 插入位置优先在 APP0（JFIF）之后；没有 APP0 时紧跟 SOI。
pub fn inject_xmp(data: &[u8], xml: &str) -> Result<Vec<u8>> {
    let segment = xmp_app1(xml)?;
    inject_segments(data, &[], &segment)
}

/// 同时替换 EXIF 与动态照片 XMP；保留 APP0 与其他非动态 APP1。
pub fn inject_xmp_and_exif(data: &[u8], xml: &str, exif: &[u8]) -> Result<Vec<u8>> {
    let segment = xmp_app1(xml)?;
    inject_segments(data, exif, &segment)
}

/// 移除 JPEG 中已有的动态照片 XMP，保留其他段与图像数据，并截断 EOI 之后的尾随数据。
pub fn strip_motion_xmp(data: &[u8]) -> Result<Vec<u8>> {
    inject_segments(data, &[], &[])
}

fn inject_segments(data: &[u8], exif: &[u8], xmp: &[u8]) -> Result<Vec<u8>> {
    if !is_jpeg(data) {
        return Err(LivePhotoError::Invalid("不是 JPEG 文件".to_string()));
    }

    let mut pos = 2usize;
    let mut output = Vec::with_capacity(data.len() + exif.len() + xmp.len());
    output.extend_from_slice(&data[..2]);

    // APP0 优先保留在最前。
    if pos + 4 <= data.len() && data[pos] == 0xFF && data[pos + 1] == 0xE0 {
        let length = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
        let end = pos + 2 + length;
        if length >= 2 && end <= data.len() {
            output.extend_from_slice(&data[pos..end]);
            pos = end;
        }
    }
    if !exif.is_empty() {
        output.extend_from_slice(exif);
    }
    if !xmp.is_empty() {
        output.extend_from_slice(xmp);
    }

    while pos < data.len() {
        if data[pos] != 0xFF {
            return Err(LivePhotoError::Invalid("JPEG 段标记缺失".to_string()));
        }
        let marker_start = pos;
        while pos < data.len() && data[pos] == 0xFF {
            pos += 1;
        }
        if pos >= data.len() {
            return Err(LivePhotoError::Invalid("JPEG 段标记截断".to_string()));
        }
        let marker = data[pos];
        pos += 1;
        if marker == 0xD9 {
            output.extend_from_slice(&data[marker_start..pos]);
            return Ok(output);
        }
        if marker == 0xDA {
            // SOS 之后是熵编码数据，只保留到图像 EOI；丢弃 EOI 之后可能存在的旧追加视频等尾随数据。
            let image_end = find_image_end(data)?;
            output.extend_from_slice(&data[marker_start..image_end]);
            return Ok(output);
        }
        if marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            output.extend_from_slice(&data[marker_start..pos]);
            continue;
        }
        if pos + 2 > data.len() {
            return Err(LivePhotoError::Invalid("JPEG 段长度截断".to_string()));
        }
        let length = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
        if length < 2 || pos + length > data.len() {
            return Err(LivePhotoError::Invalid("JPEG 段长度无效".to_string()));
        }
        let end = pos + length;
        let payload = &data[pos + 2..end];
        let replace_exif = !exif.is_empty();
        let is_exif = payload.starts_with(b"Exif\0\0");
        if !(marker == 0xE1 && (is_motion_xmp(payload) || (replace_exif && is_exif))) {
            output.extend_from_slice(&data[marker_start..end]);
        }
        pos = end;
    }
    Err(LivePhotoError::Invalid("JPEG 缺少 EOI".to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn simple_jpeg() -> Vec<u8> {
        let mut data = Vec::new();
        data.extend_from_slice(&[0xFF, 0xD8]);
        data.extend_from_slice(&[0xFF, 0xE0, 0x00, 0x10]);
        data.extend_from_slice(b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0");
        data.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00]);
        data.extend_from_slice(&[0x11, 0x22, 0x33, 0x44]);
        data.extend_from_slice(&[0xFF, 0xD9]);
        data
    }

    #[test]
    fn image_end_is_after_eoi() {
        let data = simple_jpeg();
        assert_eq!(find_image_end(&data).unwrap(), data.len());
    }

    #[test]
    fn injects_xmp_and_preserves_image() {
        let data = simple_jpeg();
        let output = inject_xmp(&data, "<x:xmpmeta>test</x:xmpmeta>").unwrap();
        assert!(output.len() > data.len());
        assert!(find_bytes(&output, b"http://ns.adobe.com/xap/1.0/").is_some());
        assert_eq!(&output[output.len() - 2..], &[0xFF, 0xD9]);
    }

    #[test]
    fn rewrite_drops_bytes_after_eoi() {
        let mut data = simple_jpeg();
        let trailing = b"old-appended-video-bytes";
        data.extend_from_slice(trailing);
        let xml = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:Description \
                   GCamera:MotionPhoto=\"1\"/></x:xmpmeta>";
        let with_xmp = inject_xmp(&data, xml).unwrap();
        assert!(with_xmp.ends_with(&[0xFF, 0xD9]));
        assert!(find_bytes(&with_xmp, trailing).is_none());
        let stripped = strip_motion_xmp(&with_xmp).unwrap();
        assert_eq!(stripped, simple_jpeg());
    }

    #[test]
    fn strips_motion_xmp_only() {
        let data = simple_jpeg();
        let xml = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:Description \
                   GCamera:MotionPhoto=\"1\"/></x:xmpmeta>";
        let with_xmp = inject_xmp(&data, xml).unwrap();
        assert!(find_bytes(&with_xmp, b"GCamera:MotionPhoto").is_some());
        let stripped = strip_motion_xmp(&with_xmp).unwrap();
        assert_eq!(stripped, data);
        assert!(find_bytes(&stripped, b"GCamera:MotionPhoto").is_none());
    }
}
