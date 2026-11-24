// 文件夹摘要：每个根文件夹独立一条记录（任务详情、接收历史共用）。
import { ReceiveHistoryEntry, SendFileItem } from '../Types';
import { SessionFileDescriptor, SessionFolderInfo, SessionFolderRoot } from './TransferSession';

/**
 * 按根汇总文件夹信息：根顺序按首次出现，同名根合并（现有聚合口径）。
 * paths 与 names 平行；路径为空时对应根路径留空（接收确认前）。
 * 没有相对路径时返回 undefined（普通文件批次）。
 */
export function summarizeFolder(names: Array<string>, sizes: Array<number>,
  paths: Array<string> = []): SessionFolderInfo | undefined {
  let rootIndexes: Map<string, number> = new Map<string, number>();
  let roots: Array<SessionFolderRoot> = [];
  let folderBytes: number = 0;
  let folderCount: number = 0;
  let looseBytes: number = 0;
  let looseCount: number = 0;
  let hasRelative: boolean = false;
  for (let i = 0; i < names.length; i++) {
    let fileName: string = names[i];
    let size: number = i < sizes.length ? sizes[i] : 0;
    let slash: number = fileName.indexOf('/');
    if (slash > 0) {
      hasRelative = true;
      let rootName: string = fileName.substring(0, slash);
      let index: number | undefined = rootIndexes.get(rootName);
      if (index === undefined) {
        index = roots.length;
        rootIndexes.set(rootName, index);
        roots.push({ name: rootName, path: '', fileCount: 0, totalBytes: 0 });
      }
      let root: SessionFolderRoot = roots[index];
      root.fileCount += 1;
      root.totalBytes += size;
      folderCount++;
      folderBytes += size;
      // 首个可得路径用于反推根目录；后续文件只在仍为空时补
      if (root.path.length === 0 && i < paths.length && paths[i].length > 0) {
        let rootPath: string = folderRootPathOf(paths[i], fileName);
        if (rootPath.length > 0) {
          root.path = rootPath;
        }
      }
    } else if (slash === 0) {
      // 绝对路径/空首段由接收目标解析拒绝；摘要只标记为相对批次
      hasRelative = true;
      folderCount++;
      folderBytes += size;
    } else {
      looseCount++;
      looseBytes += size;
    }
  }
  if (!hasRelative) {
    return undefined;
  }
  let single: SessionFolderRoot | undefined = roots.length === 1 ? roots[0] : undefined;
  let info: SessionFolderInfo = {
    name: single !== undefined ? single.name : '',
    path: single !== undefined ? single.path : '',
    rootCount: roots.length,
    fileCount: folderCount,
    totalBytes: folderBytes,
    looseFileCount: looseCount,
    looseBytes: looseBytes,
    roots: roots
  };
  return info;
}

/** 由入站文件描述汇总文件夹信息；没有相对路径时返回 undefined（普通文件批次）。 */
export function summarizeInboundFolder(files: Array<SessionFileDescriptor>): SessionFolderInfo | undefined {
  let names: Array<string> = [];
  let sizes: Array<number> = [];
  for (let i = 0; i < files.length; i++) {
    names.push(files[i].fileName);
    sizes.push(files[i].totalBytes);
  }
  return summarizeFolder(names, sizes);
}

/** 由出站发送条目汇总文件夹信息；文件名为相对路径即视为文件夹批次。 */
export function summarizeOutboundFolder(files: Array<SendFileItem>): SessionFolderInfo | undefined {
  let names: Array<string> = [];
  let sizes: Array<number> = [];
  let paths: Array<string> = [];
  for (let i = 0; i < files.length; i++) {
    names.push(files[i].fileName);
    sizes.push(files[i].size);
    paths.push(files[i].filePath);
  }
  return summarizeFolder(names, sizes, paths);
}

/**
 * 构造文件夹接收历史摘要条目：每个根一条，路径为该根目录。
 * 根路径缺失（如尚无落盘路径）的根不生成不可操作的记录。
 */
export function buildFolderReceiveHistoryEntries(sessionId: string, names: Array<string>,
  sizes: Array<number>, paths: Array<string>, senderAlias: string,
  timestamp: number = Date.now()): Array<ReceiveHistoryEntry> {
  let folder: SessionFolderInfo | undefined = summarizeFolder(names, sizes, paths);
  if (folder === undefined || folder.roots === undefined) {
    return [];
  }
  let entries: Array<ReceiveHistoryEntry> = [];
  for (let i = 0; i < folder.roots.length; i++) {
    let root: SessionFolderRoot = folder.roots[i];
    if (root.path.length === 0) {
      continue;
    }
    entries.push({
      id: sessionId + '_folder_' + root.name,
      fileName: root.name,
      fileType: 'folder',
      path: root.path,
      savedToGallery: false,
      isMessage: false,
      fileSize: root.totalBytes,
      senderAlias: senderAlias,
      timestamp: timestamp,
      isFolder: true,
      fileCount: root.fileCount,
      failedCount: 0
    });
  }
  return entries;
}

/**
 * 由最终路径与相对名还原文件夹根路径：
 * `Photos/2024/a.jpg` + `/.../Download/Photos/2024/a.jpg` → `/.../Download/Photos`。
 * 相对名含 N 个目录段时，从最终路径末尾去掉 N 段。
 */
export function folderRootPathOf(finalPath: string, relativeName: string): string {
  if (finalPath.length === 0 || relativeName.length === 0) {
    return '';
  }
  let dirs: number = 0;
  for (let i = 0; i < relativeName.length; i++) {
    if (relativeName.charAt(i) === '/') {
      dirs++;
    }
  }
  let path: string = finalPath;
  for (let i = 0; i < dirs; i++) {
    let slash: number = path.lastIndexOf('/');
    if (slash <= 0) {
      return '';
    }
    path = path.substring(0, slash);
  }
  return path;
}
