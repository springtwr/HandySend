import { deviceInfo } from '@kit.BasicServicesKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';

/** 高分辨率资产能力声明的起始 API：低版本不访问该字段。 */
export const ASSET_COMPATIBLE_CAPABILITY_MIN_API: number = 24;
/** preferredCompatibleMode 与 supportedMimeType 的起始 API。 */
export const PREFERRED_COMPATIBLE_MODE_MIN_API: number = 26;

/** API 26 的官方字符串版本号：API 26 及以上版本号在 apiAvailable 中使用字符串格式。 */
const PREFERRED_COMPATIBLE_MODE_API_VERSION: string = '26.0.0';

/** 图库选择器原图策略配置。 */
export interface GalleryCompatibleOptionsInput {
  /** 当前设备 sdkApiVersion。 */
  sdkApiVersion: number;
  /** 是否开启「发送原图」。 */
  sendOriginal: boolean;
}

/**
 * 按「发送原图」开关与设备 API 版本设置图库选择器：
 * - 开启：API 24+ 声明支持高分辨率；API 26+ 声明支持 HEIF 并指定 CURRENT，
 *   不转码，保留原始格式与分辨率，图库格式选项随之为「当前格式」；
 * - 关闭：关闭高分辨率声明；API 26+ 声明仅支持 JPEG 并指定 DEFAULT，
 *   由系统按资产兼容性按需转码（如 HEIC 转 JPEG）并使用标准分辨率，
 *   不强制把所有已兼容格式统一转成 JPEG（不采用 COMPATIBLE）。
 * 图库选择器底部的「原图」勾选框只控制按钮显示、不改变返回内容：API 24+ 已由开关
 * 与能力声明决定结果，统一不显示；API 23 及以下无能力声明，保留开关控制按钮显示。
 * 能力判断遵循官方运行时兼容方式：先用 sdkApiVersion 前置短路，再调用 apiAvailable 确认；
 * API 26 以下传整数版本号，API 26 及以上传字符串版本号（如 '26.0.0'）。
 */
export function applyGalleryCompatibleOptions(options: photoAccessHelper.PhotoSelectOptions,
  input: GalleryCompatibleOptionsInput): void {
  if (input.sdkApiVersion < ASSET_COMPATIBLE_CAPABILITY_MIN_API) {
    options.isOriginalSupported = input.sendOriginal;
    return;
  }
  options.isOriginalSupported = false;
  if (!deviceInfo.apiAvailable(ASSET_COMPATIBLE_CAPABILITY_MIN_API)) {
    return;
  }
  let capability: photoAccessHelper.AssetCompatibleCapability = {
    supportedHighResolution: input.sendOriginal
  };
  if (input.sdkApiVersion >= PREFERRED_COMPATIBLE_MODE_MIN_API &&
    deviceInfo.apiAvailable(PREFERRED_COMPATIBLE_MODE_API_VERSION)) {
    if (input.sendOriginal) {
      capability.supportedMimeType = ['image/heic'];
      options.preferredCompatibleMode = photoAccessHelper.PreferredCompatibleMode.CURRENT;
    } else {
      capability.supportedMimeType = ['image/jpeg'];
      options.preferredCompatibleMode = photoAccessHelper.PreferredCompatibleMode.DEFAULT;
    }
  }
  options.assetCompatibleCapability = capability;
}
