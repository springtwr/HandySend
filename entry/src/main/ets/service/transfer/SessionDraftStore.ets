/**
 * SessionDraftStore.ets — 会话草稿持久化
 *
 * 强杀后恢复任务与接收历史所需的会话草稿，每个会话一个 JSON 文件，
 * 位于应用私有持久目录 `<filesDir>/session_drafts/`。
 *
 * 只记录状态变化（创建、文件完成、终结），不记录字节进度；写入使用
 * 临时文件 + rename 原子替换，避免强杀留下半个 JSON。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { getAppContext } from '../repository/AppCore';
import { getLogger } from '../../utils/Logger';
import { LogDomains } from '../../common/LogDomains';
import {
  SessionCapabilities,
  SessionDataFlow,
  SessionFileStage,
  SessionInitiator,
  SessionPeer,
  SessionStage
} from '../../model/transfer/TransferSession';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SessionDraft', '会话草稿');

export const SESSION_DRAFT_SCHEMA_VERSION: number = 1;
export const SESSION_DRAFT_DIR_NAME: string = 'session_drafts';
const DRAFT_SUFFIX: string = '.json';
const DRAFT_TMP_SUFFIX: string = '.json.tmp';
const DRAFT_LOG_SUFFIX: string = '.log';

/** 完成日志：每个文件完成/失败时追加一条，不再全量重写会话头。 */
export interface SessionDraftRecord {
  fileId: string
  stage: SessionFileStage
  bytes: number
  at: number
  path?: string
}

/** 草稿中的单个文件。 */
export interface SessionDraftFile {
  fileId: string
  fileName: string
  fileType: string
  totalBytes: number
  occurrence: number
  checksum: string
  finalPath: string
  tempPath: string
  stage: SessionFileStage
  bytesSent: number
  completedAt: number
  isTextMessage: boolean
}

/** 一个会话的草稿快照。 */
export interface SessionDraft {
  schemaVersion: number
  sessionId: string
  protocolKey: string
  protocolSessionId: string
  dataFlow: SessionDataFlow
  initiatedBy: SessionInitiator
  stage: SessionStage
  textMessage: boolean
  peer: SessionPeer
  localAlias: string
  localIp: string
  localInterfaceName: string
  startedAt: number
  transferStartedAt: number
  updatedAt: number
  files: Array<SessionDraftFile>
  // 任务目标目录（MTA 占位草稿用于强杀后清理该协议临时区；其他协议可缺省）
  targetDir?: string
  capabilities?: SessionCapabilities
  // 发送方向终态快照（可选）：强杀窗口内用于原样归档，避免把已成功任务降级。
  errorMessage?: string
  errorCode?: string
}

/**
 * 已完成文件继承首次记录的完成时刻，避免后续写草稿时把时间刷新。
 * 旧草稿中该文件已记录完成时刻时沿用，否则取当前时刻。
 */
export function completedAtForDraft(previous: SessionDraft | undefined, fileId: string,
  completed: boolean, now: number = Date.now()): number {
  if (!completed) {
    return 0;
  }
  if (previous !== undefined) {
    for (let i = 0; i < previous.files.length; i++) {
      let file: SessionDraftFile = previous.files[i];
      if (file.fileId === fileId && file.completedAt > 0) {
        return file.completedAt;
      }
    }
  }
  return now;
}

/** 返回草稿根目录；上下文缺失时返回空串。 */
export function sessionDraftDir(): string {
  let context = getAppContext();
  if (context === undefined) {
    return '';
  }
  return context.filesDir + '/' + SESSION_DRAFT_DIR_NAME;
}

/** 目录不存在时创建；成功返回目录，失败返回空串。 */
function ensureSessionDraftDir(): string {
  let dir: string = sessionDraftDir();
  if (dir.length === 0) {
    logger.warn('会话草稿目录不可用：应用上下文缺失');
    return '';
  }
  try {
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    return dir;
  } catch (e) {
    logger.warn('创建会话草稿目录失败：' + String(e));
    return '';
  }
}

/** 会话标识转安全文件名：只保留字母、数字、点、下划线和连字符。 */
export function sanitizeDraftId(sessionId: string): string {
  let result: string = '';
  for (let i = 0; i < sessionId.length; i++) {
    let code: number = sessionId.charCodeAt(i);
    let allowed: boolean = (code >= 48 && code <= 57) || (code >= 65 && code <= 90) ||
      (code >= 97 && code <= 122) || code === 46 || code === 95 || code === 45;
    result += allowed ? sessionId.charAt(i) : '_';
  }
  return result.length > 0 ? result : 'session';
}

/** 草稿文件路径。 */
export function sessionDraftPath(sessionId: string): string {
  let dir: string = sessionDraftDir();
  if (dir.length === 0) {
    return '';
  }
  return dir + '/' + sanitizeDraftId(sessionId) + DRAFT_SUFFIX;
}

/** 会话完成日志路径。 */
export function sessionDraftLogPath(sessionId: string): string {
  let dir: string = sessionDraftDir();
  if (dir.length === 0) {
    return '';
  }
  return dir + '/' + sanitizeDraftId(sessionId) + DRAFT_LOG_SUFFIX;
}

/**
 * 完成记录先写内存，再按 50 条或 1 秒批量持久化：
 * 上千文件逐条 open/write/close 会长时间占用主线程；批量写保持 append-only，
 * 最坏只丢最后约 1 秒的完成记录，恢复时按最终路径回退。
 */
let draftAppendCount: number = 0;
let draftFlushTimer: number = -1;
const pendingDraftLines: Map<string, Array<string>> = new Map<string, Array<string>>();

/** 把某会话暂存的完成记录一次性追加到日志文件（不 fsync）。 */
function writePendingDraftLines(sessionId: string): void {
  let lines: Array<string> | undefined = pendingDraftLines.get(sessionId);
  if (lines === undefined || lines.length === 0) {
    pendingDraftLines.delete(sessionId);
    return;
  }
  pendingDraftLines.delete(sessionId);
  let path: string = sessionDraftLogPath(sessionId);
  if (path.length === 0) {
    return;
  }
  let file: fs.File | undefined = undefined;
  try {
    file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.APPEND | fs.OpenMode.WRITE_ONLY);
    fs.writeSync(file.fd, lines.join(''));
  } catch (e) {
    logger.warn('追加会话完成日志失败 session=' + sanitizeDraftId(sessionId) + '：' + String(e));
  } finally {
    if (file !== undefined) {
      try {
        fs.closeSync(file);
      } catch (_closeErr) {
      }
    }
  }
}

/** 刷单会话完成日志：先落暂存记录，再 fsync（周期/退至后台使用）。 */
export function flushSessionDraftLog(sessionId: string): void {
  writePendingDraftLines(sessionId);
  let path: string = sessionDraftLogPath(sessionId);
  if (path.length === 0) {
    return;
  }
  let file: fs.File | undefined = undefined;
  try {
    if (!fs.accessSync(path)) {
      return;
    }
    file = fs.openSync(path, fs.OpenMode.READ_WRITE);
    fs.fsyncSync(file.fd);
  } catch (_e) {
  } finally {
    if (file !== undefined) {
      try {
        fs.closeSync(file);
      } catch (_closeErr) {
      }
    }
  }
}

export function appendSessionDraftRecord(sessionId: string, record: SessionDraftRecord): void {
  let dir: string = ensureSessionDraftDir();
  if (dir.length === 0) {
    return;
  }
  let lines: Array<string> | undefined = pendingDraftLines.get(sessionId);
  if (lines === undefined) {
    lines = [];
    pendingDraftLines.set(sessionId, lines);
  }
  lines.push(JSON.stringify(record) + '\n');
  // 每 50 条持久化并 fsync，兼顾掉电窗口与写入放大；进程强杀不依赖此调用。
  draftAppendCount++;
  if (draftAppendCount >= 50) {
    draftAppendCount = 0;
    flushSessionDraftLog(sessionId);
  }
  // 1 秒合并刷盘：连续完成大量小文件时不逐条 open/fsync。
  if (draftFlushTimer < 0) {
    draftFlushTimer = setTimeout((): void => {
      draftFlushTimer = -1;
      flushAllSessionDraftLogs();
    }, 1000);
  }
}

/** 退至后台/退出前把全部完成日志刷到磁盘；进程强杀不依赖此调用。 */
export function flushAllSessionDraftLogs(): void {
  let pendingIds: Array<string> = Array.from(pendingDraftLines.keys());
  for (let i = 0; i < pendingIds.length; i++) {
    writePendingDraftLines(pendingIds[i]);
  }
  draftAppendCount = 0;
  let dir: string = sessionDraftDir();
  if (dir.length === 0) {
    return;
  }
  try {
    // 目录尚未创建时没有完成日志可刷新，按无操作处理
    if (!fs.accessSync(dir)) {
      return;
    }
    let names: Array<string> = fs.listFileSync(dir);
    for (let i = 0; i < names.length; i++) {
      if (!names[i].endsWith(DRAFT_LOG_SUFFIX)) {
        continue;
      }
      let file: fs.File | undefined = undefined;
      try {
        file = fs.openSync(dir + '/' + names[i], fs.OpenMode.READ_WRITE);
        fs.fsyncSync(file.fd);
      } catch (_e) {
      } finally {
        if (file !== undefined) {
          try {
            fs.closeSync(file);
          } catch (_closeErr) {
          }
        }
      }
    }
  } catch (e) {
    logger.debug('刷新会话完成日志失败：' + String(e));
  }
}

/** 读取并解析完成日志；坏行跳过，不影响会话头恢复。 */
export function loadSessionDraftRecords(sessionId: string): Array<SessionDraftRecord> {
  // 内存暂存记录先持久化，读取结果才与最近一次 append 一致
  writePendingDraftLines(sessionId);
  let path: string = sessionDraftLogPath(sessionId);
  if (path.length === 0) {
    return [];
  }
  let records: Array<SessionDraftRecord> = [];
  try {
    if (!fs.accessSync(path)) {
      return records;
    }
    let text: string = fs.readTextSync(path);
    let lines: Array<string> = text.split('\n');
    for (let i = 0; i < lines.length; i++) {
      let line: string = lines[i].trim();
      if (line.length === 0) {
        continue;
      }
      try {
        let record: SessionDraftRecord = JSON.parse(line) as SessionDraftRecord;
        if (record.fileId !== undefined && record.stage !== undefined && record.at !== undefined) {
          records.push(record);
        }
      } catch (_e) {
        // 半行/损坏行跳过
      }
    }
  } catch (e) {
    logger.debug('读取会话完成日志失败 session=' + sanitizeDraftId(sessionId) + '：' + String(e));
  }
  return records;
}

/** 把完成日志应用到会话头（同文件后写覆盖先写）。 */
export function applySessionDraftRecords(draft: SessionDraft, records: Array<SessionDraftRecord>): void {
  for (let i = 0; i < records.length; i++) {
    let record: SessionDraftRecord = records[i];
    for (let k = 0; k < draft.files.length; k++) {
      let file: SessionDraftFile = draft.files[k];
      if (file.fileId !== record.fileId) {
        continue;
      }
      file.stage = record.stage;
      file.bytesSent = record.bytes;
      if (record.path !== undefined && record.path.length > 0) {
        file.finalPath = record.path;
      }
      if (record.stage === SessionFileStage.completed && file.completedAt === 0) {
        file.completedAt = record.at;
      }
      draft.updatedAt = record.at;
      break;
    }
  }
}

/** 保存草稿：写临时文件后原子 rename；失败返回 false。 */
export function saveSessionDraft(draft: SessionDraft): boolean {
  let dir: string = ensureSessionDraftDir();
  if (dir.length === 0) {
    return false;
  }
  let path: string = dir + '/' + sanitizeDraftId(draft.sessionId) + DRAFT_SUFFIX;
  let tmp: string = path + '.tmp';
  try {
    let json: string = JSON.stringify(draft);
    let file: fs.File = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY |
      fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, json);
      // 立即持久化：强杀可能发生在保存调用后的极短窗口内，不能依赖后续 flush。
      fs.fsyncSync(file.fd);
    } finally {
      fs.closeSync(file);
    }
    fs.renameSync(tmp, path);
    // rename 只保证目录项在内存中更新；掉电/异常重启可能丢失。同步目录项后才算持久化。
    fsyncDirectory(dir);
    logger.debug('保存会话草稿 session=' + sanitizeDraftId(draft.sessionId) +
      ' files=' + draft.files.length + ' stage=' + draft.stage);
    return true;
  } catch (e) {
    logger.warn('保存会话草稿失败 session=' + sanitizeDraftId(draft.sessionId) + '：' + String(e));
    try {
      if (fs.accessSync(tmp)) {
        fs.unlinkSync(tmp);
      }
    } catch (_cleanupError) {
    }
    return false;
  }
}

/** 读取单个草稿；文件不存在、解析失败或版本不匹配时返回 undefined。 */
export function loadSessionDraft(sessionId: string): SessionDraft | undefined {
  let path: string = sessionDraftPath(sessionId);
  if (path.length === 0) {
    return undefined;
  }
  return loadDraftFile(path);
}

function loadDraftFile(path: string): SessionDraft | undefined {
  try {
    if (!fs.accessSync(path)) {
      return undefined;
    }
    let text: string = fs.readTextSync(path);
    let draft: SessionDraft = JSON.parse(text) as SessionDraft;
    if (draft.schemaVersion !== SESSION_DRAFT_SCHEMA_VERSION) {
      // 版本不匹配可能是升级/降级后的旧草稿，保留文件交由后续版本处理。
      logger.debug('忽略版本不匹配的会话草稿：' + path);
      return undefined;
    }
    if (!isValidSessionDraft(draft)) {
      logger.warn('会话草稿字段不完整，已清理：' + path);
      removeFileIfExists(path);
      return undefined;
    }
    // 会话头是创建时的快照；逐文件完成状态从追加日志回放。
    applySessionDraftRecords(draft, loadSessionDraftRecords(draft.sessionId));
    return draft;
  } catch (e) {
    logger.warn('读取会话草稿失败，已清理：' + path + '：' + String(e));
    removeFileIfExists(path);
    return undefined;
  }
}

/** 校验草稿必填字段，避免损坏草稿在下游恢复时反复抛异常且永不清理。 */
function isValidSessionDraft(draft: SessionDraft): boolean {
  if (typeof draft.sessionId !== 'string' || draft.sessionId.length === 0 ||
    typeof draft.protocolKey !== 'string' || typeof draft.protocolSessionId !== 'string' ||
    typeof draft.textMessage !== 'boolean' ||
    typeof draft.startedAt !== 'number' || typeof draft.transferStartedAt !== 'number' ||
    typeof draft.updatedAt !== 'number' ||
    typeof draft.localAlias !== 'string' || typeof draft.localIp !== 'string' ||
    typeof draft.localInterfaceName !== 'string' || !Array.isArray(draft.files)) {
    return false;
  }
  if (!isValidDataFlow(draft.dataFlow) || !isValidInitiator(draft.initiatedBy) ||
    !isValidStage(draft.stage)) {
    return false;
  }
  if (draft.peer === undefined || draft.peer === null ||
    typeof draft.peer.displayName !== 'string' || !Array.isArray(draft.peer.badges)) {
    return false;
  }
  if (draft.targetDir !== undefined && typeof draft.targetDir !== 'string') {
    return false;
  }
  if (draft.errorMessage !== undefined && typeof draft.errorMessage !== 'string') {
    return false;
  }
  if (draft.errorCode !== undefined && typeof draft.errorCode !== 'string') {
    return false;
  }
  for (let i = 0; i < draft.files.length; i++) {
    let file: SessionDraftFile = draft.files[i];
    if (file === undefined || file === null ||
      typeof file.fileId !== 'string' || typeof file.fileName !== 'string' ||
      typeof file.fileType !== 'string' || typeof file.checksum !== 'string' ||
      typeof file.finalPath !== 'string' || typeof file.tempPath !== 'string' ||
      typeof file.totalBytes !== 'number' || typeof file.occurrence !== 'number' ||
      typeof file.bytesSent !== 'number' || typeof file.completedAt !== 'number' ||
      typeof file.isTextMessage !== 'boolean' || !isValidFileStage(file.stage)) {
      return false;
    }
  }
  return true;
}

function isValidDataFlow(value: SessionDataFlow): boolean {
  return value === SessionDataFlow.inbound || value === SessionDataFlow.outbound;
}

function isValidInitiator(value: SessionInitiator): boolean {
  return value === SessionInitiator.local || value === SessionInitiator.remote;
}

function isValidStage(value: SessionStage): boolean {
  return value === SessionStage.awaitingConfirmation || value === SessionStage.active ||
    value === SessionStage.succeeded || value === SessionStage.partiallyFailed ||
    value === SessionStage.failed || value === SessionStage.cancelled ||
    value === SessionStage.declined;
}

function isValidFileStage(value: SessionFileStage): boolean {
  return value === SessionFileStage.waiting || value === SessionFileStage.transferring ||
    value === SessionFileStage.completed || value === SessionFileStage.failed ||
    value === SessionFileStage.cancelled;
}

/** 读取目录中全部有效草稿。 */
export function loadAllSessionDrafts(): Array<SessionDraft> {
  let dir: string = sessionDraftDir();
  if (dir.length === 0) {
    return [];
  }
  let drafts: Array<SessionDraft> = [];
  try {
    // 草稿目录只在首次写草稿时创建：从未写过草稿时目录不存在，按“没有草稿”处理
    if (fs.accessSync(dir)) {
      let names: Array<string> = fs.listFileSync(dir);
      for (let i = 0; i < names.length; i++) {
        let name: string = names[i];
        if (!name.endsWith(DRAFT_SUFFIX)) {
          continue;
        }
        let draft: SessionDraft | undefined = loadDraftFile(dir + '/' + name);
        if (draft !== undefined) {
          drafts.push(draft);
        }
      }
    }
  } catch (e) {
    logger.warn('枚举会话草稿失败：' + String(e));
  }
  logger.debug('读取会话草稿 count=' + drafts.length);
  return drafts;
}

/** 删除指定会话的草稿与临时文件。 */
export function removeSessionDraft(sessionId: string): void {
  pendingDraftLines.delete(sessionId);
  let path: string = sessionDraftPath(sessionId);
  if (path.length === 0) {
    return;
  }
  removeFileIfExists(path);
  removeFileIfExists(path + '.tmp');
  removeFileIfExists(sessionDraftLogPath(sessionId));
}

/** 清理原子写遗留的临时文件。 */
export function cleanupSessionDraftTmp(): void {
  let dir: string = sessionDraftDir();
  if (dir.length === 0) {
    return;
  }
  try {
    // 目录尚未创建时没有遗留临时文件，按无操作处理
    if (!fs.accessSync(dir)) {
      return;
    }
    let names: Array<string> = fs.listFileSync(dir);
    for (let i = 0; i < names.length; i++) {
      if (names[i].endsWith(DRAFT_TMP_SUFFIX)) {
        removeFileIfExists(dir + '/' + names[i]);
      }
    }
  } catch (e) {
    logger.debug('清理会话草稿临时文件失败：' + String(e));
  }
}

function removeFileIfExists(path: string): void {
  try {
    if (fs.accessSync(path)) {
      fs.unlinkSync(path);
    }
  } catch (e) {
    logger.debug('删除会话草稿文件失败：' + path + '：' + String(e));
  }
}

/**
 * 同步目录项：rename 后不 fsync 目录时，掉电/异常重启可能丢失新建/改名的目录项，
 * 出现“保存日志已打印、重启后 count=0”。进程强杀不会丢页缓存，同步目录项主要是
 * 掉电保护；文件系统不支持目录 fsync 时静默忽略。
 */
function fsyncDirectory(dir: string): void {
  let directory: fs.File | undefined = undefined;
  try {
    directory = fs.openSync(dir, fs.OpenMode.READ_ONLY);
    fs.fsyncSync(directory.fd);
  } catch (e) {
    // 部分文件系统不支持对目录 fsync；记录诊断，文件内容已在 rename 前 fsync。
    logger.debug('目录 fsync 跳过：' + String(e));
  } finally {
    if (directory !== undefined) {
      try {
        fs.closeSync(directory);
      } catch (_e) {
      }
    }
  }
}
