import { describe, it, expect } from '@ohos/hypium'
import {
  isImage,
  isVideo,
  isMediaMime,
  getMimeForExt,
  getMimeForFileName,
  isImageExtension,
  isThumbnailDecodableImage,
  aggregateMtaMimeType
} from '../../../../main/ets/utils/MimeUtils'

export default function MimeUtilsTest() {
  describe('MimeUtilsTest', () => {
    // ── isImage / isVideo ──

    it('isImage_typical_true', 0, () => {
      expect(isImage('image/png')).assertTrue()
    })

    it('isImage_text_false', 0, () => {
      expect(isImage('text/plain')).assertFalse()
    })

    it('isImage_empty_false', 0, () => {
      expect(isImage('')).assertFalse()
    })

    it('isImage_uppercase_false', 0, () => {
      // startsWith 区分大小写：大写 MIME 不被识别
      expect(isImage('IMAGE/PNG')).assertFalse()
    })

    it('isVideo_typical_true', 0, () => {
      expect(isVideo('video/mp4')).assertTrue()
    })

    it('isVideo_non_video_false', 0, () => {
      expect(isVideo('image/png')).assertFalse()
    })

    // ── isMediaMime：媒体判定（图片/视频为真，其余为假） ──

    it('isMediaMime_image_true', 0, () => {
      expect(isMediaMime('image/jpeg')).assertTrue()
    })

    it('isMediaMime_video_true', 0, () => {
      expect(isMediaMime('video/mp4')).assertTrue()
    })

    it('isMediaMime_non_media_false', 0, () => {
      expect(isMediaMime('audio/mpeg')).assertFalse()
      expect(isMediaMime('application/pdf')).assertFalse()
      expect(isMediaMime('application/octet-stream')).assertFalse()
    })

    it('isMediaMime_unknown_ext_fallback_false', 0, () => {
      // 未知扩展名回退通用二进制类型，不应被判为媒体
      expect(isMediaMime(getMimeForFileName('unknown.xyz'))).assertFalse()
    })

    it('isMediaMime_from_file_name_true', 0, () => {
      expect(isMediaMime(getMimeForFileName('a.JPG'))).assertTrue()
      expect(isMediaMime(getMimeForFileName('b.mp4'))).assertTrue()
      expect(isMediaMime(getMimeForFileName('c.pdf'))).assertFalse()
    })

    // ── getMimeForExt：各类别抽样 + fallback ──

    it('getMimeForExt_image_category', 0, () => {
      expect(getMimeForExt('jpg')).assertEqual('image/jpeg')
      expect(getMimeForExt('jpeg')).assertEqual('image/jpeg')
      expect(getMimeForExt('gif')).assertEqual('image/gif')
      expect(getMimeForExt('svg')).assertEqual('image/svg+xml')
    })

    it('getMimeForExt_video_category', 0, () => {
      expect(getMimeForExt('mp4')).assertEqual('video/mp4')
      expect(getMimeForExt('mkv')).assertEqual('video/x-matroska')
    })

    it('getMimeForExt_audio_category', 0, () => {
      expect(getMimeForExt('mp3')).assertEqual('audio/mpeg')
      expect(getMimeForExt('flac')).assertEqual('audio/flac')
      expect(getMimeForExt('alac')).assertEqual('audio/x-alac')
      expect(getMimeForExt('aiff')).assertEqual('audio/aiff')
      expect(getMimeForExt('dsf')).assertEqual('audio/x-dsf')
      expect(getMimeForExt('dff')).assertEqual('audio/x-dff')
    })

    it('getMimeForExt_archive_category', 0, () => {
      expect(getMimeForExt('zip')).assertEqual('application/zip')
      expect(getMimeForExt('7z')).assertEqual('application/x-7z-compressed')
    })

    it('getMimeForExt_document_category', 0, () => {
      expect(getMimeForExt('pdf')).assertEqual('application/pdf')
      expect(getMimeForExt('docx'))
        .assertEqual('application/vnd.openxmlformats-officedocument.wordprocessingml.document')
    })

    it('getMimeForExt_flow_category', 0, () => {
      expect(getMimeForExt('pom')).assertEqual('application/x-pom')
      expect(getMimeForExt('vsd')).assertEqual('application/vnd.visio')
      expect(getMimeForExt('vsdx')).assertEqual('application/vnd.ms-visio.drawing')
      expect(getMimeForExt('drawio')).assertEqual('application/x-drawio')
      expect(getMimeForExt('eddx')).assertEqual('application/x-eddx')
      expect(getMimeForExt('pos')).assertEqual('application/x-pos')
    })

    it('getMimeForExt_text_category', 0, () => {
      expect(getMimeForExt('txt')).assertEqual('text/plain')
      expect(getMimeForExt('html')).assertEqual('text/html')
      expect(getMimeForExt('json')).assertEqual('application/json')
    })

    it('getMimeForExt_unknown_default', 0, () => {
      expect(getMimeForExt('xyz')).assertEqual('application/octet-stream')
    })

    // ── getMimeForFileName ──

    it('getMimeForFileName_normal', 0, () => {
      expect(getMimeForFileName('a.png')).assertEqual('image/png')
    })

    it('getMimeForFileName_noext_default', 0, () => {
      expect(getMimeForFileName('noext')).assertEqual('application/octet-stream')
    })

    it('getMimeForFileName_uppercase_ext', 0, () => {
      expect(getMimeForFileName('A.JPG')).assertEqual('image/jpeg')
    })

    it('getMimeForFileName_trailing_dot_default', 0, () => {
      expect(getMimeForFileName('file.')).assertEqual('application/octet-stream')
    })

    // ── aggregateMtaMimeType：sendRequest 顶层 MIME 三档分类规则 ──

    it('aggregateMtaMimeType_empty_default', 0, () => {
      expect(aggregateMtaMimeType([])).assertEqual('application/octet-stream')
    })

    it('aggregateMtaMimeType_single_keeps_real_mime', 0, () => {
      // 单文件：保留真实 MIME（对端据此判定预览能力）
      expect(aggregateMtaMimeType(['image/jpeg'])).assertEqual('image/jpeg')
      expect(aggregateMtaMimeType(['video/mp4'])).assertEqual('video/mp4')
      expect(aggregateMtaMimeType(['application/pdf'])).assertEqual('application/pdf')
    })

    it('aggregateMtaMimeType_same_category_wildcard', 0, () => {
      // 多文件同大类：大类通配（含同值重复）
      expect(aggregateMtaMimeType(['image/jpeg', 'image/png'])).assertEqual('image/*')
      expect(aggregateMtaMimeType(['image/jpeg', 'image/jpeg'])).assertEqual('image/*')
      expect(aggregateMtaMimeType(['video/mp4', 'video/quicktime', 'video/webm'])).assertEqual('video/*')
      expect(aggregateMtaMimeType(['application/pdf', 'application/zip'])).assertEqual('application/*')
    })

    it('aggregateMtaMimeType_cross_category_all_wildcard', 0, () => {
      // 跨大类：全通配（对端据此判定「不提供预览」）
      expect(aggregateMtaMimeType(['image/jpeg', 'audio/mp4'])).assertEqual('*/*')
      expect(aggregateMtaMimeType(['image/jpeg', 'video/mp4'])).assertEqual('*/*')
      expect(aggregateMtaMimeType(['image/jpeg', 'text/plain'])).assertEqual('*/*')
      expect(aggregateMtaMimeType(['image/jpeg', 'application/pdf', 'image/png'])).assertEqual('*/*')
    })

    it('aggregateMtaMimeType_non_media_same_category', 0, () => {
      // 非媒体同大类同样按大类通配，不特判媒体
      expect(aggregateMtaMimeType(['text/plain', 'text/html'])).assertEqual('text/*')
    })

    // ── isImageExtension ──

    it('isImageExtension_lowercase_true', 0, () => {
      expect(isImageExtension('png')).assertTrue()
    })

    it('isImageExtension_uppercase_true', 0, () => {
      expect(isImageExtension('PNG')).assertTrue()
    })

    it('isImageExtension_unknown_false', 0, () => {
      expect(isImageExtension('xyz')).assertFalse()
    })

    it('isImageExtension_more_values', 0, () => {
      expect(isImageExtension('jpeg')).assertTrue()
      expect(isImageExtension('svg')).assertTrue()
      expect(isImageExtension('heic')).assertTrue()
      expect(isImageExtension('zip')).assertFalse()
      expect(isImageExtension('')).assertFalse()
    })

    // ── isThumbnailDecodableImage：是否值得发起缩略图解码 ──

    it('isThumbnailDecodableImage_supported_mime_true', 0, () => {
      expect(isThumbnailDecodableImage('image/jpeg', 'a.jpg')).assertTrue()
      expect(isThumbnailDecodableImage('image/png', 'a.png')).assertTrue()
      expect(isThumbnailDecodableImage('image/heic', 'a.heic')).assertTrue()
      expect(isThumbnailDecodableImage('image/tiff', 'a.tiff')).assertTrue()
      // 带参数的 MIME 按分号前的主类型判断
      expect(isThumbnailDecodableImage('image/jpeg; charset=utf-8', 'a')).assertTrue()
    })

    it('isThumbnailDecodableImage_unsupported_image_mime_false', 0, () => {
      // Image Kit 不支持 XCF：属 image/* 但不应发起解码
      expect(isThumbnailDecodableImage('image/x-xcf', 'video_cover.xcf')).assertFalse()
      expect(isThumbnailDecodableImage('image/vnd.adobe.photoshop', 'a.psd')).assertFalse()
    })

    it('isThumbnailDecodableImage_extension_fallback', 0, () => {
      // MIME 缺失或为通用二进制时按扩展名回退（对端元数据不准的图片仍能出缩略图）
      expect(isThumbnailDecodableImage('application/octet-stream', 'a.PNG')).assertTrue()
      expect(isThumbnailDecodableImage('', 'a.webp')).assertTrue()
      expect(isThumbnailDecodableImage('application/octet-stream', 'a.zip')).assertFalse()
    })

    it('isThumbnailDecodableImage_non_image_false', 0, () => {
      expect(isThumbnailDecodableImage('text/plain', 'a.txt')).assertFalse()
      expect(isThumbnailDecodableImage('application/pdf', 'a.pdf')).assertFalse()
      expect(isThumbnailDecodableImage('', '')).assertFalse()
    })
  })
}
