//! OPPO O-Live Photo 写入。
//!
//! 参考 `AnimPhoto` 的 `target_writer.dart` / `vendor_metadata.dart`：
//! - Motion Photo XMP + OpCamera 扩展
//! - EXIF UserComment `ASCII\0\0\0oplus_8388608`
//! - JPEG + 追加 MP4

use std::fs::{self, File};
use std::io::Write;
use std::path::Path;

use crate::bridge::livephoto::jpeg;
use crate::bridge::livephoto::types::WriteResult;
use crate::bridge::livephoto::{path_to_string, LivePhotoError};

type Result<T> = std::result::Result<T, LivePhotoError>;

const OPPO_USER_COMMENT: &[u8] = b"ASCII\0\0\0oplus_8388608";

/// 写入 OPPO O-Live Photo。
pub fn write(
    image_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still_time_ms: u64,
) -> Result<WriteResult> {
    let image = fs::read(image_path)?;
    if !jpeg::is_jpeg(&image) {
        return Err(LivePhotoError::Invalid(
            "OPPO 动态照片的目标主图必须是 JPEG".to_string(),
        ));
    }
    let video_size = fs::metadata(video_path)?.len();
    if video_size == 0 {
        return Err(LivePhotoError::Invalid("视频为空".to_string()));
    }
    let still_us = still_time_ms.saturating_mul(1000);
    let xml = build_xmp(video_size, still_us);
    let exif = jpeg::user_comment_exif_app1(OPPO_USER_COMMENT)?;
    let with_meta = jpeg::inject_xmp_and_exif(&image, &xml, &exif)?;

    let mut output = File::create(output_path)?;
    output.write_all(&with_meta)?;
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
        kind: "oppo".to_string(),
    })
}

fn build_xmp(video_size: u64, still_us: u64) -> String {
    let mut xml = String::new();
    xml.push_str("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"HandySend\">\n");
    xml.push_str("  <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n");
    xml.push_str("    <rdf:Description rdf:about=\"\"\n");
    xml.push_str("        xmlns:GCamera=\"http://ns.google.com/photos/1.0/camera/\"\n");
    xml.push_str("        xmlns:Container=\"http://ns.google.com/photos/1.0/container/\"\n");
    xml.push_str("        xmlns:Item=\"http://ns.google.com/photos/1.0/container/item/\"\n");
    xml.push_str("        xmlns:OpCamera=\"http://ns.oplus.com/photos/1.0/camera/\"\n");
    xml.push_str("        GCamera:MotionPhoto=\"1\"\n");
    xml.push_str("        GCamera:MotionPhotoVersion=\"1\"\n");
    xml.push_str(&format!(
        "        GCamera:MotionPhotoPresentationTimestampUs=\"{}\"\n",
        still_us
    ));
    xml.push_str("        OpCamera:MotionPhotoOwner=\"oplus\"\n");
    xml.push_str("        OpCamera:OLivePhotoVersion=\"2\"\n");
    xml.push_str(&format!(
        "        OpCamera:VideoLength=\"{}\"\n",
        video_size
    ));
    xml.push_str(&format!(
        "        OpCamera:MotionPhotoPrimaryPresentationTimestampUs=\"{}\"\n",
        still_us
    ));
    xml.push_str("        >\n");
    xml.push_str("      <Container:Directory>\n");
    xml.push_str("        <rdf:Seq>\n");
    xml.push_str("          <rdf:li rdf:parseType=\"Resource\">\n");
    xml.push_str(
        "            <Container:Item Item:Mime=\"image/jpeg\" Item:Semantic=\"Primary\" \
         Item:Length=\"0\" Item:Padding=\"0\"/>\n",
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
    fn oppo_roundtrip_and_metadata() {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("handysend-oppo-{stamp}"));
        fs::create_dir_all(&dir).unwrap();
        let image = dir.join("image.jpg");
        let video = dir.join("video.mp4");
        let output = dir.join("live.jpg");
        fs::write(&image, test_jpeg()).unwrap();
        fs::write(&video, test_mp4()).unwrap();

        let written = write(&image, &video, &output, 500).unwrap();
        assert_eq!(written.kind, "oppo");
        let data = fs::read(&output).unwrap();
        assert!(
            crate::bridge::livephoto::find_bytes(&data, b"OpCamera:MotionPhotoOwner").is_some()
        );
        assert!(crate::bridge::livephoto::find_bytes(&data, b"oplus_8388608").is_some());
        let info = livephoto::inspect(&output)
            .unwrap()
            .expect("应识别为动态照片");
        assert_eq!(info.kind, "motionphoto");
        assert_eq!(info.video_size, test_mp4().len() as u64);
    }
}
