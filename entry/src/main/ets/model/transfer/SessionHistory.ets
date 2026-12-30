/**
 * SessionHistory.ets — 任务历史模型与存储接口契约
 *
 * 会话级历史台账（方向、来源协议、对端设备、逐文件清单、时间与耗时、性能、
 * 结果与错误、时间线、本机标识），有界 FIFO 保留、按会话标识幂等归档；
 * 与文件级接收历史相互独立。存储后端抽象为接口，本期由应用偏好存储实现。
 *
 * 读取时清洗契约：文本消息统一落在应用私有文本目录，单文件、文本类且路径命中对应私有目录的
 * 历史条目必为文本消息；条目缺失或误标 `textMessage`/`isMessage` 时按此归一（幂等，仅内存修正）。
 */

import { SESSION_HISTORY_CAPACITY } from '../HistoryCapacity';
import {
  SessionContentKind,
  SessionDataFlow,
  SessionFileStage,
  SessionFolderInfo,
  SessionHistoryOutcome,
  SessionInitiator,
  SessionTimelineEvent
} from './TransferSession';

/**
 * 当前任务历史 schema 版本（单一当前版本，读写均按此版本；读取不校验版本、不实现迁移）。
 * 可选字段读取兼容契约：
 * - `peerMtaBrandId` 缺省按「非 MTA / 无品牌」降级；
 * - `textMessage` 缺省按非文本消息降级（文本消息标记清洗见文件头）；
 * - 文件夹/大批次摘要字段（`contentKind`/`folder`/`counts`/`failedFiles`）缺省按普通文件批次处理，
 *   `files` 仍保留全量；
 * - 持久化时间线剥离逐事件的会话标识与 detail（见 persistedTimelineOf），旧条目携带的这两个字段直接忽略。
 */
export const SESSION_HISTORY_SCHEMA_VERSION: number = 6;

/** 单条历史的时间线保留上限（有界，避免长时传输时间线无界增长）。 */
export const SESSION_HISTORY_TIMELINE_CAPACITY: number = 50;

/** 任务历史摘要中的失败文件（仅保留失败项，成功项不入库）。 */
export interface SessionHistoryFailure {
  fileName: string
  reason: string
}

/** 任务历史中的逐文件条目（终态快照）。 */
export interface SessionHistoryFileEntry {
  fileId: string
  fileName: string
  fileType: string
  size: number
  // 终态文件阶段（完成/失败等）
  stage: SessionFileStage
  // 校验和/哈希（可选，未提供为空串）
  checksum: string
  // 该文件在磁盘上的位置（归档时透传；旧条目缺省为空，预览按不可用降级）
  path?: string
}

/** 任务历史记录（v3：完整传输信息快照）。 */
export interface SessionHistoryEntry {
  sessionId: string
  protocolKey: string
  // 协议侧会话标识（诊断用）
  protocolSessionId: string
  dataFlow: SessionDataFlow
  initiatedBy: SessionInitiator
  // ── 对端设备信息 ──
  peerName: string
  peerFingerprint: string
  peerIp: string
  peerDeviceType: string
  peerDeviceModel: string
  // MTA 来源品牌标识（可选）：存在即表示对端为互传（MTA）来源，驱动历史态设备卡品牌图标；
  // 旧条目缺省为 undefined，按非 MTA 降级
  peerMtaBrandId?: number
  // ── 逐文件清单与聚合 ──
  // 文件夹或 >100 文件批次只存摘要，files 为空；旧条目仍有全量明细
  files: Array<SessionHistoryFileEntry>
  fileCount: number
  totalBytes: number
  // ── 摘要（v6，可选） ──
  contentKind?: SessionContentKind
  folder?: SessionFolderInfo
  completedCount?: number
  failedCount?: number
  failedFiles?: Array<SessionHistoryFailure>
  // 是否因摘要策略省略了逐文件明细
  detailOmitted?: boolean
  // 是否为手动输入的文本消息会话（可选：旧条目缺省按非文本消息降级）
  textMessage?: boolean
  // ── 结果与错误 ──
  outcome: SessionHistoryOutcome
  errorMessage: string
  errorCode: string
  // ── 时间与耗时 ──
  // 会话开始时刻（创建时刻）：任务耗时 = finishedAt − startedAt
  startedAt: number
  finishedAt: number
  // 传输耗时（首个字节进度 → finishedAt；从未传输过字节时为 0）
  durationMs: number
  // ── 传输性能 ──
  averageSpeedBps: number
  peakSpeedBps: number
  // ── 完整时间线（有界） ──
  timeline: Array<SessionTimelineEvent>
  // ── 本地设备与标识 ──
  localAlias: string
  localIp: string
  localInterfaceName: string
  schemaVersion: number
}

/** 持久化容器（每段一个 JSON，键布局见 HistorySegments）。 */
export interface SessionHistoryFile {
  schemaVersion: number
  entries: Array<SessionHistoryEntry>
}

/** 任务历史查询条件（字段缺省表示不筛）。 */
export interface SessionHistoryQuery {
  protocolKey?: string
  dataFlow?: SessionDataFlow
}

/**
 * 任务历史存储抽象接口。
 * 调用方只依赖本接口，未来可平滑替换存储后端（如关系型数据库）。
 */
export interface SessionHistoryStore {
  load(): Array<SessionHistoryEntry>

  persist(entries: Array<SessionHistoryEntry>): void

  clear(): void
}

// ── 纯逻辑辅助（可独立测试） ──

/** FIFO 裁剪：超出容量时丢弃最旧条目（按 finishedAt 升序为最旧）。 */
export function trimHistory(entries: Array<SessionHistoryEntry>,
  capacity: number = SESSION_HISTORY_CAPACITY): Array<SessionHistoryEntry> {
  if (capacity <= 0 || entries.length <= capacity) {
    return entries;
  }
  return entries.slice(entries.length - capacity);
}

/** 时间线有界保留：超出上限时丢弃最早的事件。 */
export function boundTimeline(timeline: Array<SessionTimelineEvent>): Array<SessionTimelineEvent> {
  if (timeline.length <= SESSION_HISTORY_TIMELINE_CAPACITY) {
    return timeline.slice();
  }
  return timeline.slice(timeline.length - SESSION_HISTORY_TIMELINE_CAPACITY);
}

/**
 * 持久化形态的时间线：只保留展示与读侧真正读取的字段。
 *
 * 会话标识在所属历史条目上已有一份，逐事件重复存储纯属冗余；detail 目前
 * 无任何展示或读侧消费者。二者按事件数成倍放大持久化体积（每条约数十字节，
 * 单条历史可达数十 KB），故写入前剥离——保留在内存中的活跃会话时间线不受影响。
 */
export function persistedTimelineOf(timeline: Array<SessionTimelineEvent>): Array<SessionTimelineEvent> {
  let result: Array<SessionTimelineEvent> = [];
  for (let i = 0; i < timeline.length; i++) {
    let event: SessionTimelineEvent = {
      kind: timeline[i].kind,
      timestamp: timeline[i].timestamp,
      // 会话标识与所属条目一致，持久化形态以空串占位保持字段形状稳定
      sessionId: ''
    };
    result.push(event);
  }
  return result;
}

/**
 * 按会话标识幂等 upsert：同会话重复终结不产生重复记录。
 * 已存在时以新记录替换（保留原位置），不存在时追加到末尾。
 */
export function upsertHistory(entries: Array<SessionHistoryEntry>,
  entry: SessionHistoryEntry): Array<SessionHistoryEntry> {
  let result: Array<SessionHistoryEntry> = [];
  let replaced: boolean = false;
  for (let i = 0; i < entries.length; i++) {
    if (entries[i].sessionId === entry.sessionId) {
      result.push(entry);
      replaced = true;
    } else {
      result.push(entries[i]);
    }
  }
  if (!replaced) {
    result.push(entry);
  }
  return result;
}

/**
 * 判定历史条目中的某个文件路径是否为应用自建文本产物。
 *
 * 以**路径前缀**而非传输方向为判据：`sendTextDir`（filesDir/text_send/）与可选的 `recvTextDir`
 * （filesDir/text_recv/）是应用为发送/接收文本持久化的目录（文件名仅为内部实现细节，UI 不向用户展示）。
 * 方向不可靠——发送方向既可能是自建文本也可能是 picker 选中的用户原始文件。
 *
 * 判据天然排除两类不可删文件：picker 原始文件（用户数据）与接收目录写入文件
 * （其删除权归文件接收历史页，与本页不重合）。清理策略由调用方按目录选择：
 * 任务历史删除只清理发送文本目录（调用方不传 `recvTextDir`），接收文本目录由接收历史管理，不在此处删除。
 *
 * @param path 文件路径（可缺省 / 空串）
 * @param sendTextDir 应用自建发送文本目录（含尾斜杠；空串表示应用上下文不可得）
 * @param recvTextDir 应用自建接收文本目录（含尾斜杠；缺省或空串表示不判定该目录）
 * @returns 该文件是否命中自建文本目录前缀
 */
export function isSelfBuiltFilePath(path: string | undefined, sendTextDir: string,
  recvTextDir: string = ''): boolean {
  if (path === undefined || path.length === 0) {
    return false;
  }
  if (sendTextDir.length > 0 && path.startsWith(sendTextDir)) {
    return true;
  }
  return recvTextDir.length > 0 && path.startsWith(recvTextDir);
}

/**
 * 汇集一组历史条目中命中自建文本目录前缀的路径（纯函数，无副作用）：按出现顺序去重。
 * 调用方按清理策略选择是否传入 `recvTextDir`：任务历史删除只传入 `sendTextDir`（则仅返回发送文本目录内的路径），
 * 接收文本目录由接收历史管理。
 * @param entries 待删除的历史条目集合
 * @param sendTextDir 应用自建发送文本目录（含尾斜杠）
 * @param recvTextDir 应用自建接收文本目录（含尾斜杠；缺省表示不判定该目录）
 */
export function collectSelfBuiltFilePaths(entries: Array<SessionHistoryEntry>,
  sendTextDir: string, recvTextDir: string = ''): Array<string> {
  let result: Array<string> = [];
  for (let i = 0; i < entries.length; i++) {
    let files: Array<SessionHistoryFileEntry> = entries[i].files;
    for (let k = 0; k < files.length; k++) {
      let path: string | undefined = files[k].path;
      if (isSelfBuiltFilePath(path, sendTextDir, recvTextDir) && result.indexOf(path ?? '') < 0) {
        result.push(path ?? '');
      }
    }
  }
  return result;
}

/**
 * 按会话标识集合移除历史条目（纯函数，无副作用）：命中即剔除，保留其余条目的原有相对顺序；
 * 集合为空或无命中时原样返回，便于调用方免判空直接写入。
 */
export function removeHistoryByIds(entries: Array<SessionHistoryEntry>,
  ids: Array<string>): Array<SessionHistoryEntry> {
  if (ids.length === 0) {
    return entries;
  }
  let result: Array<SessionHistoryEntry> = [];
  for (let i = 0; i < entries.length; i++) {
    if (ids.indexOf(entries[i].sessionId) < 0) {
      result.push(entries[i]);
    }
  }
  return result;
}

/** 按条件筛选历史（时间倒序：最近终结在前）。 */
export function queryHistory(entries: Array<SessionHistoryEntry>,
  query?: SessionHistoryQuery): Array<SessionHistoryEntry> {
  let filtered: Array<SessionHistoryEntry> = [];
  for (let i = 0; i < entries.length; i++) {
    let e = entries[i];
    if (query !== undefined) {
      if (query.protocolKey !== undefined && e.protocolKey !== query.protocolKey) {
        continue;
      }
      if (query.dataFlow !== undefined && e.dataFlow !== query.dataFlow) {
        continue;
      }
    }
    filtered.push(e);
  }
  filtered.sort((a: SessionHistoryEntry, b: SessionHistoryEntry): number => b.finishedAt - a.finishedAt);
  return filtered;
}

/**
 * 清洗历史列表（读取时清洗）：按会话标识去重（同标识保留 finishedAt 最新一条），
 * 逐条以逐文件清单为准重建聚合字段（fileCount = files.length、totalBytes = Σ files.size），
 * files 为空但 fileCount>0 的脏条目不参与展示。纯函数，可独立测试。
 */
export function sanitizeHistory(entries: Array<SessionHistoryEntry>): Array<SessionHistoryEntry> {
  // 每个 sessionId 保留 finishedAt 最新的一条（最新度相等时保留后出现者），
  // 记录其在原数组中的下标，第二轮按下标过滤以保持原相对顺序
  let bestIndex: Map<string, number> = new Map();
  for (let i = 0; i < entries.length; i++) {
    let e = entries[i];
    let current: number | undefined = bestIndex.get(e.sessionId);
    if (current === undefined) {
      bestIndex.set(e.sessionId, i);
    } else {
      let currentEntry: SessionHistoryEntry = entries[current];
      if (e.finishedAt > currentEntry.finishedAt ||
        (e.finishedAt === currentEntry.finishedAt && i > current)) {
        bestIndex.set(e.sessionId, i);
      }
    }
  }
  let result: Array<SessionHistoryEntry> = [];
  for (let i = 0; i < entries.length; i++) {
    if (bestIndex.get(entries[i].sessionId) !== i) {
      continue;
    }
    let e = entries[i];
    // 摘要条目（文件夹/大批次）允许 files 为空；普通条目 files 为空但 fileCount>0 视为脏数据
    if (e.detailOmitted === true) {
      result.push(e);
      continue;
    }
    if (e.files.length === 0 && e.fileCount > 0) {
      continue;
    }
    let totalBytes: number = 0;
    for (let k = 0; k < e.files.length; k++) {
      totalBytes += e.files[k].size;
    }
    // 聚合字段与逐文件清单不一致：以清单为准重建
    if (e.fileCount !== e.files.length || e.totalBytes !== totalBytes) {
      result.push(rebuildAggregatesFromFiles(e, totalBytes));
    } else {
      result.push(e);
    }
  }
  return result;
}

/** 以逐文件清单为准重建聚合字段（fileCount/totalBytes），其余字段原样保留。 */
function rebuildAggregatesFromFiles(e: SessionHistoryEntry, totalBytes: number): SessionHistoryEntry {
  return {
    sessionId: e.sessionId,
    protocolKey: e.protocolKey,
    protocolSessionId: e.protocolSessionId,
    dataFlow: e.dataFlow,
    initiatedBy: e.initiatedBy,
    peerName: e.peerName,
    peerFingerprint: e.peerFingerprint,
    peerIp: e.peerIp,
    peerDeviceType: e.peerDeviceType,
    peerDeviceModel: e.peerDeviceModel,
    // 原样保留可选品牌标识（重建聚合字段时不得丢失）
    peerMtaBrandId: e.peerMtaBrandId,
    files: e.files,
    fileCount: e.files.length,
    totalBytes: totalBytes,
    // 摘要字段必须随条目透传，否则 sanitize 会把文件夹/大批次信息清空
    contentKind: e.contentKind,
    folder: e.folder,
    completedCount: e.completedCount,
    failedCount: e.failedCount,
    failedFiles: e.failedFiles,
    detailOmitted: e.detailOmitted,
    textMessage: e.textMessage,
    outcome: e.outcome,
    errorMessage: e.errorMessage,
    errorCode: e.errorCode,
    startedAt: e.startedAt,
    finishedAt: e.finishedAt,
    durationMs: e.durationMs,
    averageSpeedBps: e.averageSpeedBps,
    peakSpeedBps: e.peakSpeedBps,
    timeline: e.timeline,
    localAlias: e.localAlias,
    localIp: e.localIp,
    localInterfaceName: e.localInterfaceName,
    schemaVersion: e.schemaVersion
  };
}

/** 空容器工厂（避免调用方手写对象字面量）。 */
export function emptyHistoryFile(): SessionHistoryFile {
  return { schemaVersion: SESSION_HISTORY_SCHEMA_VERSION, entries: [] };
}
