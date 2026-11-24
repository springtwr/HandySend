// GallerySaveLivePhotoTest：单文件保存到相册时识别并拆分实况照片
// 覆盖 prepareMediaFileForGallery：实况图返回 liveVideoPath，普通图片保持原样
import { describe, it, expect } from '@ohos/hypium'
import { fileIo as fs } from '@kit.CoreFileKit'
import { getTestAppContext } from '../helper/TestContext'
import { nativeLivePhotoWriteGoogle } from '../../../../main/ets/service/NativeBridge'
import { prepareMediaFileForGallery } from '../../../../main/ets/service/GallerySaveService'
import { MediaFileInfo } from '../../../../main/ets/model/Types'

function writeBytes(path: string, bytes: Uint8Array): void {
  let file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
  try {
    fs.writeSync(file.fd, bytes.buffer)
  } finally {
    fs.closeSync(file)
  }
}

// 最小 JPEG：APP0 + SOS + 假熵数据 + EOI，足够让 JPEG 段解析与追加 MP4 工作
function minimalJpeg(): Uint8Array {
  return new Uint8Array([
    0xFF, 0xD8,
    0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00,
    0x01, 0x00, 0x00,
    0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00,
    0x11, 0x22, 0x33, 0x44,
    0xFF, 0xD9
  ])
}

// 最小 MP4：ftyp + free，足够让实况照片检测定位视频起点
function minimalMp4(): Uint8Array {
  return new Uint8Array([
    0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D,
    0x00, 0x00, 0x00, 0x00, 0x69, 0x73, 0x6F, 0x6D,
    0x00, 0x00, 0x00, 0x08, 0x66, 0x72, 0x65, 0x65
  ])
}

export default function gallerySaveLivePhotoTest(): void {
  describe('GallerySaveLivePhoto', () => {
    it('prepare_single_file_live_photo_as_moving_photo', 0, async (done: Function) => {
      let ctx = getTestAppContext()
      if (ctx === undefined) {
        // 非设备运行环境：跳过文件系统与 NAPI 断言
        expect(true).assertTrue()
        done()
        return
      }
      let dir = ctx.cacheDir + '/gallery_save_live_test_' + Date.now()
      fs.mkdirSync(dir, true)
      let imagePath = dir + '/image.jpg'
      let videoPath = dir + '/video.mp4'
      let livePath = dir + '/live.jpg'
      writeBytes(imagePath, minimalJpeg())
      writeBytes(videoPath, minimalMp4())
      await nativeLivePhotoWriteGoogle(imagePath, videoPath, livePath, 500, false)

      let prepared: MediaFileInfo = await prepareMediaFileForGallery(ctx, livePath,
        'live.jpg', 'image/jpeg', true)
      expect(prepared.liveVideoPath !== undefined).assertTrue()
      expect(prepared.isImage).assertTrue()
      expect(prepared.fileType).assertEqual('image/jpeg')
      expect(prepared.liveStillTimeMs).assertEqual(500)
      expect(fs.statSync(prepared.filePath).size > 0).assertTrue()
      let liveVideoPath: string | undefined = prepared.liveVideoPath
      if (liveVideoPath !== undefined) {
        expect(fs.statSync(liveVideoPath).size > 0).assertTrue()
      }

      // 普通图片不拆分，保持原条目
      let plain: MediaFileInfo = await prepareMediaFileForGallery(ctx, imagePath,
        'image.jpg', 'image/jpeg', true)
      expect(plain.liveVideoPath === undefined).assertTrue()
      expect(plain.filePath).assertEqual(imagePath)
      done()
    })
  })
}
