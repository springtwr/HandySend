/**
 * LivePhotoTypes.ets — 动态照片发送目标与文件名解析。
 *
 * 目标值只由发送路径决定，不依赖系统 API，便于单元测试。
 */

import { mtaBrandEntryOf } from '../mta/MtaBrandRegistry';

export const LIVE_PHOTO_TARGET_GOOGLE: string = 'google';
export const LIVE_PHOTO_TARGET_OPENHARMONY: string = 'openharmony';
export const LIVE_PHOTO_TARGET_OPPO: string = 'oppo';
export const LIVE_PHOTO_TARGET_VIVO: string = 'vivo';

/**
 * MTA 发送目标：按对端品牌自动选择。
 *
 * 已接入 Google、OpenHarmony、OPPO 与 vivo 新单文件；荣耀使用 OpenHarmony 尾标，
 * OPPO/一加/realme 走 ColorOS 系，vivo 走新单文件；小米/三星/未知走 Google。
 */
export function resolveMtaLivePhotoTarget(brandId: number): string {
  let entry = mtaBrandEntryOf(brandId);
  let brand: string = entry !== undefined ? entry.name : '';
  if (brand === 'Honor') {
    return LIVE_PHOTO_TARGET_OPENHARMONY;
  }
  if (brand === 'OPPO' || brand === 'OnePlus' || brand === 'Realme') {
    return LIVE_PHOTO_TARGET_OPPO;
  }
  if (brand === 'vivo') {
    return LIVE_PHOTO_TARGET_VIVO;
  }
  return LIVE_PHOTO_TARGET_GOOGLE;
}

/** 图片扩展名是否可能作为双文件动态照片的主图。 */
export function isLivePhotoImageFile(fileName: string): boolean {
  let dot: number = fileName.lastIndexOf('.');
  if (dot < 0 || dot >= fileName.length - 1) {
    return false;
  }
  let ext: string = fileName.substring(dot + 1).toLowerCase();
  return ext === 'jpg' || ext === 'jpeg' || ext === 'heic' || ext === 'heif';
}

/** 视频扩展名是否可能作为双文件动态照片的配套视频。 */
export function isLivePhotoVideoFile(fileName: string): boolean {
  let dot: number = fileName.lastIndexOf('.');
  if (dot < 0 || dot >= fileName.length - 1) {
    return false;
  }
  let ext: string = fileName.substring(dot + 1).toLowerCase();
  return ext === 'mp4' || ext === 'mov';
}

/**
 * 双文件动态照片的配对键：同一目录 + 去扩展名的主干。
 *
 * 目录取本机路径或 URI 的父级；图库 URI 没有可拆分的真实目录，按原 URI 父级处理。
 */
export function livePhotoPairKey(location: string, fileName: string): string {
  let path: string = location;
  let query: number = path.indexOf('?');
  if (query >= 0) {
    path = path.substring(0, query);
  }
  let hash: number = path.indexOf('#');
  if (hash >= 0) {
    path = path.substring(0, hash);
  }
  let slash: number = path.lastIndexOf('/');
  let directory: string = slash >= 0 ? path.substring(0, slash) : '';
  let dot: number = fileName.lastIndexOf('.');
  let stem: string = dot > 0 ? fileName.substring(0, dot) : fileName;
  if (stem.length === 0) {
    return '';
  }
  return directory + '/' + stem.toLowerCase();
}

/** 双文件配对的单个条目（仅供 `dualFileCompanionVideoIndexes` 使用）。 */
export interface LivePhotoPairEntry {
  /** 本机路径或 URI，用于取同目录 */
  location: string
  fileName: string
  isImage: boolean
  isVideo: boolean
}

/**
 * 找出应丢弃的双文件动态照片配套视频下标。
 *
 * 同目录同名图片与 MP4/MOV 同时存在时，视频视为动态照片的配套视频；
 * 当前只支持单文件动态照片，不能把两个文件合并成对端可识别的动态照片。
 */
export function dualFileCompanionVideoIndexes(entries: Array<LivePhotoPairEntry>): Array<number> {
  let imageKeys: Set<string> = new Set<string>();
  for (let i = 0; i < entries.length; i++) {
    let entry: LivePhotoPairEntry = entries[i];
    if (!entry.isImage || !isLivePhotoImageFile(entry.fileName)) {
      continue;
    }
    let key: string = livePhotoPairKey(entry.location, entry.fileName);
    if (key.length > 0) {
      imageKeys.add(key);
    }
  }
  let indexes: Array<number> = [];
  if (imageKeys.size === 0) {
    return indexes;
  }
  for (let i = 0; i < entries.length; i++) {
    let entry: LivePhotoPairEntry = entries[i];
    if (!entry.isVideo || !isLivePhotoVideoFile(entry.fileName)) {
      continue;
    }
    let key: string = livePhotoPairKey(entry.location, entry.fileName);
    if (key.length > 0 && imageKeys.has(key)) {
      indexes.push(i);
    }
  }
  return indexes;
}
