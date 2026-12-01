/**
 * LivePhotoPreparer.ets — 发送前的动态照片统一预处理。
 *
 * 单文件动态照片导出/拆分后按目标写入单文件；双文件动态照片（同名图片 + 视频）
 * 不合并，只保留静态主图。
 */

import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { NativeLivePhotoInfo, NativeLivePhotoSplitResult } from '../../model/NativeTypes';
import { SendFileItem } from '../../model/Types';
import { normalizeFileLocation } from '../../utils/FileLocationUtil';
import { forEachConcurrentlyWithLimit } from '../../utils/AsyncBatch';
import { getMimeForFileName } from '../../utils/MimeUtils';
import { getLogger } from '../../utils/Logger';
import { LogDomains } from '../../common/LogDomains';
import {
  LIVE_PHOTO_TARGET_GOOGLE,
  LivePhotoPairEntry,
  dualFileCompanionVideoIndexes,
  isLivePhotoImageFile,
  isLivePhotoVideoFile
} from '../../model/livephoto/LivePhotoTypes';
import {
  exportMovingPhoto,
  inspectLivePhoto,
  splitLivePhoto,
  writeLivePhoto
} from './LivePhotoService';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:LivePhotoPrep', '动态照片准备');

/** 动态照片导出/转码的内存峰值较高，发送前预处理限制为低并发。 */
const LIVE_PHOTO_PREPARE_CONCURRENCY: number = 3;

export class PreparedLivePhoto {
  filePath: string = '';
  fileName: string = '';
  fileType: string = '';
  size: number = 0;
  // 本次结果是否来自缓存（仅用于日志区分，不参与发送）
  fromCache: boolean = false;
}

function buildPrepared(path: string): PreparedLivePhoto {
  let slash: number = path.lastIndexOf('/');
  let name: string = slash >= 0 ? path.substring(slash + 1) : path;
  let prepared = new PreparedLivePhoto();
  prepared.filePath = path;
  prepared.fileName = name;
  prepared.fileType = getMimeForFileName(name);
  prepared.size = fs.statSync(path).size;
  return prepared;
}

// 动态照片目标文件缓存：同一源文件 + 同一目标格式在连续发送/分享时复用，
// 避免多设备重复导出、转码。缓存只保存路径/名称/大小，文件本身仍在缓存目录。
const LIVE_PHOTO_PREPARE_CACHE_LIMIT: number = 64;
const preparedCache: Map<string, PreparedLivePhoto> = new Map<string, PreparedLivePhoto>();
// 实际生成时追加进程内序号，避免连续批次在相同毫秒、相同下标时复用同一工作目录，
// 覆盖已被缓存引用的目标文件。
let prepareSequence: number = 0;

function prepareCacheKey(target: string, uri: string, sourceName: string, sourceSize: number): string {
  // 用控制字符分隔，避免文件名中的普通分隔符导致键冲突
  return target + '\u0001' + uri + '\u0001' + sourceName + '\u0001' + sourceSize;
}

function getCachedPrepared(key: string): PreparedLivePhoto | undefined {
  let cached: PreparedLivePhoto | undefined = preparedCache.get(key);
  if (cached === undefined) {
    return undefined;
  }
  try {
    if (fs.accessSync(cached.filePath, fs.AccessModeType.EXIST)) {
      cached.fromCache = true;
      return cached;
    }
  } catch (_e) {
  }
  preparedCache.delete(key);
  return undefined;
}

function rememberPrepared(key: string, prepared: PreparedLivePhoto): void {
  if (preparedCache.size >= LIVE_PHOTO_PREPARE_CACHE_LIMIT) {
    preparedCache.clear();
  }
  preparedCache.set(key, prepared);
}

function removeFileQuietly(path: string): void {
  try {
    fs.unlinkSync(path);
  } catch (_e) {
  }
}

/** 清空暂存后清理发送目标缓存（调用方确认无在途发送/网页分享）。 */
export function cleanLivePhotoSendCache(context: common.Context): void {
  // 同进程内缓存非空时可能仍有发送在使用目标文件，跳过
  if (preparedCache.size > 0) {
    return;
  }
  try {
    fs.rmdirSync(context.cacheDir + '/live_photo_send');
  } catch (_e) {
  }
}

/** 应用启动时清理所有动态照片临时目录，避免跨会话累积。 */
export function cleanLivePhotoCaches(context: common.Context): void {
  // 同进程内缓存非空时可能仍有发送/保存/接收在使用目标文件，跳过
  if (preparedCache.size > 0) {
    return;
  }
  let dirs: Array<string> = ['live_photo_send', 'live_photo_save', 'live_photo_inbox'];
  for (let i = 0; i < dirs.length; i++) {
    try {
      fs.rmdirSync(context.cacheDir + '/' + dirs[i]);
    } catch (_e) {
    }
  }
}

/** 暂存内容清空时丢弃生成结果缓存；deleteFiles 仅在确认无在途发送时使用。 */
export function clearLivePhotoPrepareCache(deleteFiles: boolean = false): void {
  if (deleteFiles) {
    preparedCache.forEach((prepared: PreparedLivePhoto): void => {
      removeFileQuietly(prepared.filePath);
    });
  }
  preparedCache.clear();
}

/** 条目是否按图片处理：类型或扩展名命中图片。 */
function isImageItem(item: SendFileItem): boolean {
  return item.fileType.startsWith('image/') || isLivePhotoImageFile(item.fileName);
}

/** 双文件动态照片只发送静态主图：同目录同名图片与 MP4/MOV 同时存在时移除视频。 */
function dropDualFileLivePhotoVideos(items: Array<SendFileItem>): Array<SendFileItem> {
  let entries: Array<LivePhotoPairEntry> = [];
  for (let i = 0; i < items.length; i++) {
    let item: SendFileItem = items[i];
    entries.push({
      location: item.filePath,
      fileName: item.fileName,
      isImage: isImageItem(item),
      isVideo: item.fileType.startsWith('video/') || isLivePhotoVideoFile(item.fileName)
    });
  }
  let dropped: Array<number> = dualFileCompanionVideoIndexes(entries);
  if (dropped.length === 0) {
    return items;
  }
  let result: Array<SendFileItem> = [];
  for (let i = 0; i < items.length; i++) {
    if (dropped.indexOf(i) >= 0) {
      continue;
    }
    result.push(items[i]);
  }
  logger.info('双文件动态照片仅发送静态主图 数量=' + dropped.length);
  return result;
}

/**
 * 将单个 URI 准备成目标动态照片；非动态照片返回 undefined。
 *
 * 先处理磁盘上的单文件动态照片（文件夹、接收历史、文件选择器来源），
 * 再回退到图库 MovingPhoto 导出：图库资源的 URI 是媒体库虚拟标识，
 * 没有可用于普通文件读取的本机路径。
 */
export async function prepareLivePhotoFile(context: common.Context, uri: string, target: string,
  cacheDir: string, unique: string, sourceName: string = '',
  sourceSize: number = 0): Promise<PreparedLivePhoto | undefined> {
  let cacheKey: string = prepareCacheKey(target, uri, sourceName, sourceSize);
  let cached: PreparedLivePhoto | undefined = getCachedPrepared(cacheKey);
  if (cached !== undefined) {
    return cached;
  }
  let localPath: string = normalizeFileLocation(uri).localPath;
  let workUnique: string = unique + '_' + (++prepareSequence).toString();
  if (localPath.length > 0) {
    let info: NativeLivePhotoInfo | undefined = inspectLivePhoto(localPath);
    if (info !== undefined) {
      let splitDir: string = cacheDir + '/split_' + workUnique;
      try {
        let split: NativeLivePhotoSplitResult | undefined =
          await splitLivePhoto(localPath, splitDir);
        if (split !== undefined) {
          let path: string = await writeLivePhoto(split.imagePath, split.videoPath, cacheDir,
            workUnique, target, 0, 0, info.stillTimeMs, sourceName);
          let prepared: PreparedLivePhoto = buildPrepared(path);
          rememberPrepared(cacheKey, prepared);
          return prepared;
        }
      } finally {
        // 拆分出的图片/视频仅用于中间转换，目标文件写入后即可删除
        try {
          fs.rmdirSync(splitDir);
        } catch (_e) {
        }
      }
    }
    // 本机路径不是图库媒体标识，未命中动态照片时无需再查询媒体库。
    return undefined;
  }
  let exported = await exportMovingPhoto(context, uri, cacheDir, workUnique);
  if (exported === undefined) {
    return undefined;
  }
  try {
    let path: string = await writeLivePhoto(exported.imagePath, exported.videoPath, cacheDir,
      workUnique, target, exported.width, exported.height, exported.stillTimeMs, sourceName);
    let prepared: PreparedLivePhoto = buildPrepared(path);
    rememberPrepared(cacheKey, prepared);
    return prepared;
  } finally {
    // 导出的图片/视频只是中间产物，目标单文件生成后释放缓存空间
    removeFileQuietly(exported.imagePath);
    removeFileQuietly(exported.videoPath);
  }
}

/**
 * LocalSend / 网页发送清单预处理：单文件动态照片生成 Google 单文件，
 * 双文件动态照片只保留静态主图，其余条目原样保留。
 */
export async function prepareLocalSendItems(context: common.Context | undefined,
  items: Array<SendFileItem>): Promise<Array<SendFileItem>> {
  if (context === undefined) {
    return items;
  }
  let candidates: Array<SendFileItem> = dropDualFileLivePhotoVideos(items);
  let cacheDir: string = context.cacheDir + '/live_photo_send';
  // 预填原条目：未命中的图片、失败项保持原样
  let result: Array<SendFileItem> = candidates.slice();
  let generated: number = 0;
  let reused: number = 0;
  let failed: number = 0;
  await forEachConcurrentlyWithLimit(candidates.length, LIVE_PHOTO_PREPARE_CONCURRENCY,
    async (i: number): Promise<void> => {
      let item: SendFileItem = candidates[i];
      // 图库来源已标记普通图片：无需再查媒体库 subtype。
      // undefined 表示文件选择器/文件夹等来源，仍需按内容探测。
      if (!isImageItem(item) || item.isLivePhoto === false) {
        return;
      }
      let unique: string = Date.now().toString() + '_' + i;
      try {
        let prepared: PreparedLivePhoto | undefined = await prepareLivePhotoFile(context,
          item.filePath, LIVE_PHOTO_TARGET_GOOGLE, cacheDir, unique, item.fileName, item.size ?? 0);
        if (prepared === undefined) {
          // 普通图片未命中动态照片时不记录，避免每张图片产生日志
          return;
        }
        if (prepared.fromCache) {
          reused++;
        } else {
          generated++;
        }
        result[i] = {
          fileId: item.fileId,
          filePath: prepared.filePath,
          fileName: prepared.fileName,
          fileType: prepared.fileType,
          size: prepared.size,
          lastModified: Date.now(),
          isLivePhoto: true,
          // 保留预处理前的定位：缓存文件被清理后，会话详情仍可按原始图库 URI / 磁盘路径定位
          originalPath: item.originalPath ?? item.filePath
        };
      } catch (error) {
        failed++;
        logger.warn('动态照片目标生成失败，保留原文件：' + String(error));
      }
    });
  let liveTotal: number = generated + reused;
  if (liveTotal > 0 || failed > 0) {
    logger.info('动态照片预处理完成 target=' + LIVE_PHOTO_TARGET_GOOGLE +
      ' 文件数=' + candidates.length + ' 动态照片=' + liveTotal +
      ' 生成=' + generated + ' 复用=' + reused + ' 失败=' + failed);
  }
  return result;
}
