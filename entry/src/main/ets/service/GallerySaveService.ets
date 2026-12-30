// GallerySaveService：封装 photoAccessHelper 相册保存逻辑
// 使用 SaveButton 安全控件获取临时授权后，通过 MediaAssetChangeRequest 保存媒体文件

import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { MediaFileInfo, GallerySaveResult } from '../model/Types';
import { NativeLivePhotoInfo, NativeLivePhotoSplitResult } from '../model/NativeTypes';
import { inspectLivePhoto, splitLivePhoto } from './livephoto/LivePhotoService';
import { getLogger } from '../utils/Logger';
import { LogDomains } from '../common/LogDomains';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:GallerySaveService', '相册');

// 动态照片拆分临时目录序号：避免同一毫秒内多次拆分共用目录互相覆盖
let livePhotoSplitSequence: number = 0;

// 相册媒体库的历史版本标题校验拒绝这些字符（点号在列），且显示名不能以点号开头。
// 网页发送的文件名常带点号（如 Android 截图的 Screenshot_..._com.huawei.android.launcher.jpg），
// 此类名称走 createImageAssetRequest 会报 Invalid fileName。
const FORBIDDEN_TITLE_CHARS: string = '.\\/:*?"\'`<>|{}[]';

/** 取路径末段文件名。 */
function fileNameOf(path: string): string {
  let slash: number = path.lastIndexOf('/');
  return slash >= 0 ? path.substring(slash + 1) : path;
}

/** 显示名是否会被媒体库的标题校验拒绝。 */
export function galleryDisplayNameNeedsSanitize(displayName: string): boolean {
  if (displayName.length === 0 || displayName.charAt(0) === '.') {
    return true;
  }
  let dot: number = displayName.lastIndexOf('.');
  // 无扩展名时媒体库取不到标题，同样按拒绝处理
  if (dot <= 0) {
    return true;
  }
  let title: string = displayName.substring(0, dot);
  for (let i = 0; i < title.length; i++) {
    if (FORBIDDEN_TITLE_CHARS.indexOf(title.charAt(i)) >= 0) {
      return true;
    }
  }
  return false;
}

/** 把媒体库不接受的标题字符替换为下划线，保留其余可读部分。 */
export function gallerySanitizedTitle(title: string): string {
  let result: string = '';
  for (let i = 0; i < title.length; i++) {
    let ch: string = title.charAt(i);
    result += FORBIDDEN_TITLE_CHARS.indexOf(ch) >= 0 ? '_' : ch;
  }
  return result.length > 0 ? result : 'media_' + Date.now();
}

/** MIME → 媒体库扩展名（动态照片主图使用）。 */
function mimeExtension(fileType: string): string {
  let slash: number = fileType.indexOf('/');
  let sub: string = slash >= 0 ? fileType.substring(slash + 1) : '';
  if (sub === 'jpeg') {
    return 'jpg';
  }
  if (sub === 'quicktime') {
    return 'mov';
  }
  return sub;
}

/** 取扩展名（不含点）；无扩展名时按声明类型回退。 */
function extensionOf(file: MediaFileInfo): string {
  let name: string = fileNameOf(file.filePath);
  let dot: number = name.lastIndexOf('.');
  if (dot > 0 && dot < name.length - 1) {
    return name.substring(dot + 1).toLowerCase();
  }
  let slash: number = file.fileType.indexOf('/');
  let sub: string = slash >= 0 ? file.fileType.substring(slash + 1) : '';
  if (sub === 'jpeg') {
    return 'jpg';
  }
  if (sub === 'quicktime') {
    return 'mov';
  }
  return sub;
}

/**
 * 为单文件「保存到相册」准备媒体项：图片若是单文件实况照片，先拆出图片与视频，
 * 并携带 liveVideoPath / liveStillTimeMs，随后由 saveMediaToGallery 按 MOVING_PHOTO 写入。
 * 拆分失败或非实况图时保留原媒体项，不阻断普通保存。
 */
export async function prepareMediaFileForGallery(context: common.Context, path: string,
  fileName: string, fileType: string, imageFile: boolean,
  createdSplitDirs?: Array<string>): Promise<MediaFileInfo> {
  let original: MediaFileInfo = {
    filePath: path,
    fileName: fileName,
    fileType: fileType,
    isImage: imageFile
  };
  if (!imageFile || path.length === 0) {
    return original;
  }
  let splitDir: string = '';
  try {
    let info: NativeLivePhotoInfo | undefined = inspectLivePhoto(path);
    if (info === undefined) {
      return original;
    }
    splitDir = context.cacheDir + '/live_photo_save/' + Date.now().toString() + '_' +
      (++livePhotoSplitSequence).toString();
    if (createdSplitDirs !== undefined) {
      createdSplitDirs.push(splitDir);
    }
    let split: NativeLivePhotoSplitResult | undefined =
      await splitLivePhoto(path, splitDir);
    if (split === undefined) {
      return original;
    }
    let imageName: string = fileNameOf(split.imagePath);
    let imageType: string = split.imagePath.toLowerCase().endsWith('.heic') ? 'image/heic' : 'image/jpeg';
    let live: MediaFileInfo = {
      filePath: split.imagePath,
      fileName: imageName,
      fileType: imageType,
      isImage: true,
      liveVideoPath: split.videoPath,
      liveStillTimeMs: info.stillTimeMs
    };
    return live;
  } catch (_error) {
    return original;
  }
}

/** 删除本次保存新建的动态照片拆分临时目录（best-effort，不影响保存结果） */
function cleanupLivePhotoSplitDirs(dirs: Array<string>): void {
  for (let i = 0; i < dirs.length; i++) {
    try {
      if (fs.accessSync(dirs[i])) {
        fs.rmdirSync(dirs[i]);
      }
    } catch (e) {
      logger.warn('清理动态照片临时目录失败：' + String(e));
    }
  }
}

export async function saveMediaToGallery(
  context: common.UIAbilityContext,
  mediaFiles: Array<MediaFileInfo>
): Promise<GallerySaveResult> {
  let successCount: number = 0;
  let failCount: number = 0;
  let errors: Array<string> = [];

  let phAccessHelper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(context);

  // 保存前统一预处理：未拆分的单文件动态照片在此拆成图片 + 视频，
  // 保证 MTA、LocalSend、网页上传与历史单条保存都按鸿蒙 MOVING_PHOTO 写入。
  let preparedFiles: Array<MediaFileInfo> = [];
  let createdSplitDirs: Array<string> = [];
  try {
    for (let i = 0; i < mediaFiles.length; i++) {
      let source: MediaFileInfo = mediaFiles[i];
      let needDetect: boolean = source.isImage &&
        (source.liveVideoPath === undefined || source.liveVideoPath.length === 0);
      if (!needDetect) {
        preparedFiles.push(source);
        continue;
      }
      preparedFiles.push(await prepareMediaFileForGallery(context, source.filePath,
        source.fileName, source.fileType, source.isImage, createdSplitDirs));
    }

    for (let i = 0; i < preparedFiles.length; i++) {
      let file: MediaFileInfo = preparedFiles[i];
      try {
        // 将沙箱路径转为 file URI 格式
        let fileUriStr: string = fileUri.getUriFromPath(file.filePath);
        let request: photoAccessHelper.MediaAssetChangeRequest;
        let displayName: string = fileNameOf(file.filePath);
        // 动态照片：主图 + 视频作为同一 MOVING_PHOTO 资产写入（参考 Petrelgram livePhotoSave）
        if (file.liveVideoPath !== undefined && file.liveVideoPath.length > 0) {
          let extension: string = mimeExtension(file.fileType);
          let dot: number = displayName.lastIndexOf('.');
          let baseName: string = dot > 0 ? displayName.substring(0, dot) : displayName;
          let title: string = gallerySanitizedTitle(baseName.length > 0 ? baseName : 'live_photo');
          request = photoAccessHelper.MediaAssetChangeRequest.createAssetRequest(context,
            photoAccessHelper.PhotoType.IMAGE, extension.length > 0 ? extension : 'jpg', {
              title: title,
              subtype: photoAccessHelper.PhotoSubtype.MOVING_PHOTO
            });
          request.addResource(photoAccessHelper.ResourceType.IMAGE_RESOURCE, fileUriStr);
          request.addResource(photoAccessHelper.ResourceType.VIDEO_RESOURCE,
            fileUri.getUriFromPath(file.liveVideoPath));
        } else if (galleryDisplayNameNeedsSanitize(displayName)) {
          // 标题含媒体库不接受的字符：走「按扩展名建资产 + 直接引用原文件」分支，
          // 资产名用替换后的标题，文件内容不复制。
          let title: string = gallerySanitizedTitle(displayName.substring(0, displayName.lastIndexOf('.')));
          let extension: string = extensionOf(file);
          request = photoAccessHelper.MediaAssetChangeRequest.createAssetRequest(context,
            file.isImage ? photoAccessHelper.PhotoType.IMAGE : photoAccessHelper.PhotoType.VIDEO,
            extension.length > 0 ? extension : (file.isImage ? 'jpg' : 'mp4'),
            { title: title });
          request.addResource(file.isImage ? photoAccessHelper.ResourceType.IMAGE_RESOURCE :
            photoAccessHelper.ResourceType.VIDEO_RESOURCE, fileUriStr);
        } else if (file.isImage) {
          request = photoAccessHelper.MediaAssetChangeRequest.createImageAssetRequest(context, fileUriStr);
        } else {
          request = photoAccessHelper.MediaAssetChangeRequest.createVideoAssetRequest(context, fileUriStr);
        }
        await phAccessHelper.applyChanges(request);
        successCount = successCount + 1;
        logger.debug('已保存：' + file.fileName);
      } catch (e) {
        failCount = failCount + 1;
        let errMsg: string = file.fileName + ': ' + String(e);
        errors.push(errMsg);
        logger.error('保存失败：' + errMsg);
      }
    }
  } finally {
    cleanupLivePhotoSplitDirs(createdSplitDirs);
  }

  let result: GallerySaveResult = {
    successCount: successCount,
    failCount: failCount,
    errors: errors
  };
  return result;
}
