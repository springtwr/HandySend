/**
 * LivePhotoService.ets — 鸿蒙动态照片的读取、导出与目标格式写入。
 *
 * 参考：
 * - Petrelgram `movingPhotoPick.ets`：PHOTO_SUBTYPE 判定、HIGH_QUALITY_MODE、
 *   requestContent(image, video)
 * - 本地 `NativeBridge`：Rust 侧格式检测/拆分/写入
 */

import { common } from '@kit.AbilityKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { dataSharePredicates } from '@kit.ArkData';
import { image } from '@kit.ImageKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import {
  nativeLivePhotoInspect,
  nativeLivePhotoSplit,
  nativeLivePhotoSplitSync,
  nativeLivePhotoWriteGoogle,
  nativeLivePhotoWriteOpenHarmony,
  nativeLivePhotoWriteOppo,
  nativeLivePhotoWriteVivo
} from '../NativeBridge';
import {
  NativeLivePhotoInspectResult,
  NativeLivePhotoInfo,
  NativeLivePhotoSplitResult,
  NativeLivePhotoWriteResult
} from '../../model/NativeTypes';
import {
  LIVE_PHOTO_TARGET_OPENHARMONY,
  LIVE_PHOTO_TARGET_OPPO,
  LIVE_PHOTO_TARGET_VIVO
} from '../../model/livephoto/LivePhotoTypes';
import { getLogger } from '../../utils/Logger';
import { LogDomains } from '../../common/LogDomains';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:LivePhoto', '动态照片');

export interface LivePhotoExport {
  imagePath: string
  videoPath: string
  stillTimeMs: number
  width: number
  height: number
}

interface LivePhotoSize {
  width: number
  height: number
}

/** 探测头长度：常见厂商的 Motion Photo XMP 都在文件很靠前的位置。 */
const LIVE_PHOTO_PROBE_HEAD: number = 64 * 1024;
/** OpenHarmony 动态照片的 60 字节尾标。 */
const OPENHARMONY_TRAILER_LEN: number = 60;
/** 尾标中 LIVE_ 字段的起始偏移（版本 20B + 播放区间 20B）。 */
const OPENHARMONY_LIVE_OFFSET: number = 40;
/** LIVE_ 的 ASCII 字节。 */
const LIVE_TAG_BYTES: Array<number> = [0x4C, 0x49, 0x56, 0x45, 0x5F];
/** 单文件动态照片的 XMP 标记；命中任意一个才进入完整检测。 */
const LIVE_PHOTO_MARKERS: Array<string> = [
  'GCamera:MotionPhoto',
  'MicroVideoOffset',
  'OpCamera:',
  'VCamera:',
  'Container:Directory'
];

/** 读取文件头若干字节（文件不存在/读取失败返回空）。 */
function readHead(path: string, length: number): ArrayBuffer {
  let file: fs.File | null = null;
  try {
    file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let buffer: ArrayBuffer = new ArrayBuffer(length);
    let read: number = fs.readSync(file.fd, buffer);
    if (read <= 0) {
      return new ArrayBuffer(0);
    }
    return buffer.slice(0, read);
  } catch (_error) {
    return new ArrayBuffer(0);
  } finally {
    if (file !== null) {
      fs.closeSync(file);
    }
  }
}

function readTail(path: string, length: number): ArrayBuffer {
  let file: fs.File | null = null;
  try {
    let size: number = fs.statSync(path).size;
    if (size <= 0) {
      return new ArrayBuffer(0);
    }
    file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let want: number = Math.min(length, size);
    fs.lseek(file.fd, size - want, fs.WhenceType.SEEK_SET);
    let buffer: ArrayBuffer = new ArrayBuffer(want);
    let read: number = fs.readSync(file.fd, buffer);
    if (read <= 0) {
      return new ArrayBuffer(0);
    }
    return buffer.slice(0, read);
  } catch (_error) {
    return new ArrayBuffer(0);
  } finally {
    if (file !== null) {
      fs.closeSync(file);
    }
  }
}

function bytesStartWith(buffer: ArrayBuffer, bytes: Array<number>): boolean {
  if (buffer.byteLength < bytes.length) {
    return false;
  }
  let view: Uint8Array = new Uint8Array(buffer);
  for (let i = 0; i < bytes.length; i++) {
    if (view[i] !== bytes[i]) {
      return false;
    }
  }
  return true;
}

function bytesStartWithAt(buffer: ArrayBuffer, offset: number, bytes: Array<number>): boolean {
  if (offset < 0 || buffer.byteLength < offset + bytes.length) {
    return false;
  }
  let view: Uint8Array = new Uint8Array(buffer);
  for (let i = 0; i < bytes.length; i++) {
    if (view[offset + i] !== bytes[i]) {
      return false;
    }
  }
  return true;
}

/** 在字节缓冲区中查找 ASCII 文本。 */
function containsAscii(buffer: ArrayBuffer, text: string): boolean {
  if (buffer.byteLength < text.length || text.length === 0) {
    return false;
  }
  let view: Uint8Array = new Uint8Array(buffer);
  let last: number = view.length - text.length;
  for (let i = 0; i <= last; i++) {
    let matched: boolean = true;
    for (let j = 0; j < text.length; j++) {
      if (view[i + j] !== text.charCodeAt(j)) {
        matched = false;
        break;
      }
    }
    if (matched) {
      return true;
    }
  }
  return false;
}

/**
 * 快速探测是否为单文件动态照片：只看文件头 XMP 标记与尾部 OPENHARMONY 尾标。
 *
 * 普通图片在文件夹/接收历史中数量可能很大，先探测可避免对每张图做整文件解析。
 * 探测命中后仍由 Rust `inspect` 做完整校验。
 */
function hasLivePhotoMarker(path: string): boolean {
  let head: ArrayBuffer = readHead(path, LIVE_PHOTO_PROBE_HEAD);
  for (let i = 0; i < LIVE_PHOTO_MARKERS.length; i++) {
    if (containsAscii(head, LIVE_PHOTO_MARKERS[i])) {
      return true;
    }
  }
  let tail: ArrayBuffer = readTail(path, OPENHARMONY_TRAILER_LEN);
  return tail.byteLength === OPENHARMONY_TRAILER_LEN &&
    bytesStartWithAt(tail, OPENHARMONY_LIVE_OFFSET, LIVE_TAG_BYTES);
}

function isJpeg(path: string): boolean {
  return bytesStartWith(readHead(path, 2), [0xFF, 0xD8]);
}

/** 按内容识别图片扩展名；未知格式返回空串。 */
function detectImageExtension(path: string): string {
  if (isJpeg(path)) {
    return 'jpg';
  }
  if (isHeif(path)) {
    return 'heic';
  }
  return '';
}

/** 是否为 HEIF/HEIC/AVIF 容器：XMP 可能位于 mdat，需直接交给 Rust 完整检测。 */
function isHeif(path: string): boolean {
  let head: ArrayBuffer = readHead(path, 12);
  if (!bytesStartWithAt(head, 4, [0x66, 0x74, 0x79, 0x70])) {
    return false;
  }
  return bytesStartWithAt(head, 8, [0x68, 0x65, 0x69, 0x63]) || // heic
    bytesStartWithAt(head, 8, [0x68, 0x65, 0x69, 0x78]) || // heix
    bytesStartWithAt(head, 8, [0x68, 0x65, 0x69, 0x6D]) || // heim
    bytesStartWithAt(head, 8, [0x68, 0x65, 0x69, 0x73]) || // heis
    bytesStartWithAt(head, 8, [0x68, 0x65, 0x76, 0x63]) || // hevc
    bytesStartWithAt(head, 8, [0x68, 0x65, 0x76, 0x78]) || // hevx
    bytesStartWithAt(head, 8, [0x68, 0x65, 0x76, 0x6D]) || // hevm
    bytesStartWithAt(head, 8, [0x68, 0x65, 0x76, 0x73]) || // hevs
    bytesStartWithAt(head, 8, [0x6D, 0x69, 0x66, 0x31]) || // mif1
    bytesStartWithAt(head, 8, [0x6D, 0x73, 0x66, 0x31]) || // msf1
    bytesStartWithAt(head, 8, [0x61, 0x76, 0x69, 0x66]) || // avif
    bytesStartWithAt(head, 8, [0x61, 0x76, 0x69, 0x73]); // avis
}

/** 确保目录存在；目录已存在时不能把 EEXIST 当成导出失败。 */
function ensureDirectory(path: string): void {
  try {
    if (!fs.accessSync(path, fs.AccessModeType.EXIST)) {
      fs.mkdirSync(path, true);
    }
  } catch (_error) {
    try {
      fs.mkdirSync(path, true);
    } catch (_mkdirError) {
      // 并发创建或权限问题：后续文件写入会给出更具体的错误
    }
  }
}

/** 读取图片尺寸；失败返回 0×0（仅 vivo 写入需要）。 */
async function readImageSize(imagePath: string): Promise<LivePhotoSize> {
  let source: image.ImageSource | null = null;
  try {
    source = image.createImageSource(imagePath);
    let info: image.ImageInfo = source.getImageInfoSync(0);
    return {
      width: info.size.width,
      height: info.size.height
    };
  } catch (_error) {
    return {
      width: 0,
      height: 0
    };
  } finally {
    if (source !== null) {
      await source.release();
    }
  }
}

/**
 * 判断 URI 是否为系统动态照片。
 */
export async function isMovingPhoto(context: common.Context, uri: string): Promise<boolean> {
  try {
    let helper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(context);
    let predicates: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
    predicates.equalTo(photoAccessHelper.PhotoKeys.URI, uri);
    let options: photoAccessHelper.FetchOptions = {
      fetchColumns: [photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE],
      predicates: predicates
    };
    let fetched: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> = await helper.getAssets(options);
    let asset: photoAccessHelper.PhotoAsset = await fetched.getFirstObject();
    let rawSubtype: Object = asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE);
    let subtype: number = typeof rawSubtype === 'number' ? rawSubtype : -1;
    return subtype === photoAccessHelper.PhotoSubtype.MOVING_PHOTO;
  } catch (_error) {
    return false;
  }
}

/** 按指定质量模式请求 MovingPhoto 对象。 */
async function requestMovingPhotoAsset(context: common.Context,
  asset: photoAccessHelper.PhotoAsset,
  deliveryMode: photoAccessHelper.DeliveryMode): Promise<photoAccessHelper.MovingPhoto> {
  return await new Promise<photoAccessHelper.MovingPhoto>(
    (resolve: (value: photoAccessHelper.MovingPhoto) => void,
      reject: (reason: Error) => void): void => {
      photoAccessHelper.MediaAssetManager.requestMovingPhoto(context, asset, {
        deliveryMode: deliveryMode
      }, {
        onDataPrepared: (data: photoAccessHelper.MovingPhoto): void => {
          resolve(data);
        }
      }).catch((error: Error): void => {
        reject(error);
      });
    });
}

/**
 * 导出系统动态照片的静图与视频。
 *
 * 优先 HIGH_QUALITY_MODE；若该模式下视频资源不可用（部分 HEIC/HDR 资产会只返回静图），
 * 再退到 FAST_MODE 取可播放的视频。两种模式都拿不到有效视频时返回 undefined。
 */
export async function exportMovingPhoto(context: common.Context, uri: string,
  outDir: string, unique: string): Promise<LivePhotoExport | undefined> {
  try {
    ensureDirectory(outDir);
    let helper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(context);
    let predicates: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
    predicates.equalTo(photoAccessHelper.PhotoKeys.URI, uri);
    let options: photoAccessHelper.FetchOptions = {
      fetchColumns: [photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE,
        photoAccessHelper.PhotoKeys.COVER_POSITION],
      predicates: predicates
    };
    let fetched: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> = await helper.getAssets(options);
    let asset: photoAccessHelper.PhotoAsset = await fetched.getFirstObject();
    let rawSubtype: Object = asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE);
    let subtype: number = typeof rawSubtype === 'number' ? rawSubtype : -1;
    if (subtype !== photoAccessHelper.PhotoSubtype.MOVING_PHOTO) {
      logger.debug('图库项不是动态照片 uri=' + uri + ' subtype=' + subtype);
      return undefined;
    }
    logger.debug('动态照片导出开始 uri=' + uri + ' subtype=' + subtype);
    // 封面时间单位为微秒；写入目标格式时换算为毫秒。
    let rawCover: Object = asset.get(photoAccessHelper.PhotoKeys.COVER_POSITION);
    let coverUs: number = typeof rawCover === 'number' ? rawCover : 0;
    let stillTimeMs: number = coverUs > 0 ? Math.floor(coverUs / 1000) : 0;

    let modes: Array<photoAccessHelper.DeliveryMode> = [
      photoAccessHelper.DeliveryMode.HIGH_QUALITY_MODE,
      photoAccessHelper.DeliveryMode.FAST_MODE
    ];
    for (let i = 0; i < modes.length; i++) {
      let imagePath: string = `${outDir}/live_${unique}_${i}_image.bin`;
      let videoPath: string = `${outDir}/live_${unique}_${i}_video.mp4`;
      try {
        let movingPhoto: photoAccessHelper.MovingPhoto =
          await requestMovingPhotoAsset(context, asset, modes[i]);
        // requestContent 要求 file:// URI，而不是裸沙箱路径。
        await movingPhoto.requestContent(fileUri.getUriFromPath(imagePath),
          fileUri.getUriFromPath(videoPath));
        // requestContent 输出到 .bin；按实际内容补上扩展名，便于 Image Kit 按格式解码。
        let extension: string = detectImageExtension(imagePath);
        if (extension.length > 0) {
          let renamedPath: string = `${outDir}/live_${unique}_${i}_image.${extension}`;
          fs.renameSync(imagePath, renamedPath);
          imagePath = renamedPath;
        }
        let imageSize: number = fs.statSync(imagePath).size;
        let videoSize: number = fs.statSync(videoPath).size;
        if (imageSize <= 0 || videoSize <= 0) {
          logger.warn('动态照片导出缺少有效资源，尝试下一质量模式 模式=' + modes[i] +
            ' 图片=' + imageSize + ' 视频=' + videoSize);
          continue;
        }
        let size: LivePhotoSize = await readImageSize(imagePath);
        logger.info('动态照片导出成功 图片=' + imageSize + ' 视频=' + videoSize +
          ' 模式=' + modes[i]);
        return {
          imagePath: imagePath,
          videoPath: videoPath,
          stillTimeMs: stillTimeMs,
          width: size.width,
          height: size.height
        };
      } catch (error) {
        logger.warn('动态照片导出失败，尝试下一质量模式 模式=' + modes[i] + '：' + String(error));
      }
    }
    logger.warn('动态照片导出失败：两种质量模式均未得到图片与视频');
    return undefined;
  } catch (error) {
    logger.warn('动态照片导出失败 uri=' + uri + '：' + String(error));
    return undefined;
  }
}

/**
 * 确保主图为 JPEG；HEIC/其他格式通过 Image Kit 解码后重编码。
 *
 * 说明：重编码会丢失部分 EXIF/HDR 信息，但 Google Motion Photo 在 Android/Windows
 * 的兼容性明显优于 HEIC；画质优先路径后续再补充。
 */
async function ensureJpeg(imagePath: string, outDir: string, unique: string): Promise<string> {
  if (isJpeg(imagePath)) {
    return imagePath;
  }
  let outputPath: string = `${outDir}/live_${unique}_still.jpg`;
  let file: fs.File | null = null;
  let source: image.ImageSource | null = null;
  let pixelMap: image.PixelMap | null = null;
  let packer: image.ImagePacker | null = null;
  try {
    file = fs.openSync(imagePath, fs.OpenMode.READ_ONLY);
    source = image.createImageSource(file.fd);
    pixelMap = await source.createPixelMap();
    packer = image.createImagePacker();
    let options: image.PackingOption = {
      format: 'image/jpeg',
      quality: 95
    };
    let data: ArrayBuffer = await packer.packToData(pixelMap, options);
    let output: fs.File = fs.openSync(outputPath,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(output.fd, data);
    } finally {
      fs.closeSync(output);
    }
    return outputPath;
  } finally {
    if (packer !== null) {
      await packer.release();
    }
    if (pixelMap !== null) {
      pixelMap.release();
    }
    if (source !== null) {
      await source.release();
    }
    if (file !== null) {
      fs.closeSync(file);
    }
  }
}

/** 从源名称取主干；空名时退回 unique 占位。 */
function sourceBaseName(sourceName: string, unique: string): string {
  let slash: number = sourceName.lastIndexOf('/');
  let name: string = slash >= 0 ? sourceName.substring(slash + 1) : sourceName;
  let dot: number = name.lastIndexOf('.');
  let base: string = dot > 0 ? name.substring(0, dot) : name;
  return base.length > 0 ? base : 'live_' + unique;
}

/** 按目标格式构造输出名：保留源文件名主干，只追加目标后缀/扩展名。 */
function livePhotoOutputName(base: string, target: string, imageExt: string): string {
  if (target === LIVE_PHOTO_TARGET_OPENHARMONY) {
    return imageExt === 'heic' ? base + '.live.heic' : base + '.live.jpg';
  }
  if (target === LIVE_PHOTO_TARGET_OPPO) {
    return base + '_oppo.jpg';
  }
  if (target === LIVE_PHOTO_TARGET_VIVO) {
    return base + '_vivo.jpg';
  }
  return base + 'MP.jpg';
}

/**
 * 按目标格式写入动态照片，返回生成文件路径。
 *
 * - Google：JPEG + 追加 MP4 + XMP（含 MicroVideo 兼容字段）
 * - OpenHarmony：图片 + 追加 MP4 + 60 字节尾标；HEIC 主图保持 HEIC
 * - OPPO：JPEG + O-Live XMP + EXIF + 追加 MP4
 * - vivo：JPEG + VCamera XMP + 边界 + MP4 + vivo UUID 盒
 *
 * `stillTimeMs` 为源动态照片的封面时间；`sourceName` 用于保留原始文件名主干。
 */
export async function writeLivePhoto(imagePath: string, videoPath: string,
  outDir: string, unique: string, target: string, width: number = 0,
  height: number = 0, stillTimeMs: number = 0, sourceName: string = ''): Promise<string> {
  ensureDirectory(outDir);
  let workDir: string = `${outDir}/live_${unique}`;
  ensureDirectory(workDir);
  let base: string = sourceBaseName(sourceName, unique);

  // HEIC 主图仅在 OpenHarmony 目标保留；Google/OPPO/vivo 的单文件格式要求 JPEG。
  let imageExt: string = detectImageExtension(imagePath);
  let imageForWrite: string = imagePath;
  if (target !== LIVE_PHOTO_TARGET_OPENHARMONY || (imageExt !== 'jpg' && imageExt !== 'heic')) {
    imageForWrite = await ensureJpeg(imagePath, workDir, unique);
    imageExt = 'jpg';
  }
  if (target === LIVE_PHOTO_TARGET_OPENHARMONY) {
    let outputPath: string = `${workDir}/${livePhotoOutputName(base, target, imageExt)}`;
    let result: NativeLivePhotoWriteResult = await nativeLivePhotoWriteOpenHarmony(
      imageForWrite, videoPath, outputPath, stillTimeMs);
    return result.outputPath;
  }
  if (target === LIVE_PHOTO_TARGET_OPPO) {
    let outputPath: string = `${workDir}/${livePhotoOutputName(base, target, imageExt)}`;
    let result: NativeLivePhotoWriteResult = await nativeLivePhotoWriteOppo(
      imageForWrite, videoPath, outputPath, stillTimeMs);
    return result.outputPath;
  }
  if (target === LIVE_PHOTO_TARGET_VIVO) {
    let liveWidth: number = width;
    let liveHeight: number = height;
    if (liveWidth <= 0 || liveHeight <= 0) {
      let size: LivePhotoSize = await readImageSize(imageForWrite);
      liveWidth = size.width;
      liveHeight = size.height;
    }
    let outputPath: string = `${workDir}/${livePhotoOutputName(base, target, imageExt)}`;
    let result: NativeLivePhotoWriteResult = await nativeLivePhotoWriteVivo(
      imageForWrite, videoPath, outputPath, stillTimeMs, liveWidth, liveHeight);
    return result.outputPath;
  }

  let outputPath: string = `${workDir}/${livePhotoOutputName(base, target, imageExt)}`;
  let result: NativeLivePhotoWriteResult = await nativeLivePhotoWriteGoogle(
    imageForWrite, videoPath, outputPath, stillTimeMs, true);
  return result.outputPath;
}

/** 检测单文件动态照片；非动态返回 undefined。 */
export function inspectLivePhoto(path: string): NativeLivePhotoInfo | undefined {
  // 先做廉价探测，避免对普通图片做整文件解析；HEIF 的 XMP 可能在 mdat，
  // 头部探测不可靠，直接交给 Rust 按容器结构检测。
  if (!hasLivePhotoMarker(path) && !isHeif(path)) {
    return undefined;
  }
  let result: NativeLivePhotoInspectResult = nativeLivePhotoInspect(path);
  return result.live ? result.info : undefined;
}

/** 拆分动态照片为图片与视频。 */
export async function splitLivePhoto(path: string,
  outDir: string): Promise<NativeLivePhotoSplitResult | undefined> {
  try {
    return await nativeLivePhotoSplit(path, outDir);
  } catch (_error) {
    return undefined;
  }
}

/** 同步拆分（接收链路已在同步上下文中）；失败返回 undefined。 */
export function splitLivePhotoSync(path: string,
  outDir: string): NativeLivePhotoSplitResult | undefined {
  try {
    return nativeLivePhotoSplitSync(path, outDir);
  } catch (_error) {
    return undefined;
  }
}
