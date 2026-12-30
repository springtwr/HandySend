/**
 * TransferSessionRegistry.ets — 统一会话注册表，单一事实源（SSOT，Single Source of Truth）
 *
 * 职责：会话创建/进度/状态/终结/取消/查询、终态可见窗口与有界回收、
 * 生命周期事件发布、协议无关聚合快照、任务历史归档触发。
 *
 * 关键约束：
 * - 终态判定权归适配器（协议可能无结束信号），注册表只负责终态之后的
 * 可见窗口、归档与回收；
 * - 终态收敛不变式：首次到达的终态胜出（取消/完成竞态给出唯一确定结果）；
 * - 回收带代次守卫，同标识重建不被旧定时器误删；
 * - 状态变化经既有领域变更总线（AppCore.subscribe/notifyChange）对外发布，
 * 不使用按协议分散的一次性事件队列。
 */

import { getLocalInterfaces, notifyChange, subscribe, unsubscribe } from '../repository/AppCore';
import { getDeviceAlias, getLocalDeviceInfo } from '../repository/DeviceRepository';
import { LocalDeviceInfo, NetworkInterface } from '../../model/Types';
import {
  isIpv4Address,
  selectDefaultRouteInterface,
  selectInterfaceForPeer
} from '../../utils/NetworkInterfaceSelection';
import { getLogger } from '../../utils/Logger';
import { LogDomains } from '../../common/LogDomains';
import { SpeedEstimator } from '../../utils/SpeedEstimator';
import {
  OverallSnapshot,
  SessionCapabilities,
  SessionContentKind,
  SessionCreateInput,
  SessionDataFlow,
  SessionEventKind,
  SessionFile,
  SessionFileDescriptor,
  SessionFileStage,
  SessionFilter,
  SessionFolderInfo,
  SessionFolderRoot,
  SessionPeer,
  SessionStage,
  SessionTimelineEvent,
  TransferSession,
  isPreparing,
  isSuccessStage,
  isTerminalStage
} from '../../model/transfer/TransferSession';
import {
  SessionHistoryEntry, SessionHistoryQuery
} from '../../model/transfer/SessionHistory';
import { hasPreviewableTextPath } from '../../model/transfer/SessionArchiveRules';
import { summarizeFolder } from '../../model/transfer/FolderSummary';
import {
  archiveSession,
  getSessionHistory as loadSessionHistory,
  getHistoryRevision as loadSessionHistoryRevision,
  clearSessionHistory,
  removeSessionHistoryByIds
} from './SessionHistoryStore';
import { getAdapter } from './adapters/SessionAdapter';
import {
  removeOutboundDraft,
  saveOutboundDraft,
  updateOutboundDraftFile
} from './OutboundDraftService';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:TransferRegistry', '会话注册表');

// 终态可见窗口（毫秒）：成功类较短、失败/取消类较长（对齐现状量级）
export const SUCCESS_VISIBLE_MS: number = 3000;

export const FAILURE_VISIBLE_MS: number = 5000;

// 发送侧无进展超时阈值（毫秒）：固定阈值、不自适应；判定依据是「连续无进展」而非会话总存活时长
export const NO_PROGRESS_TIMEOUT_MS: number = 60000;

// 无进展看门狗轮询间隔（毫秒）：单一节流轮询，仅在存在发送方向非终态会话时运行
export const WATCHDOG_INTERVAL_MS: number = 10000;

// 无进展超时终结的记录错误码
export const NO_PROGRESS_ERROR_CODE: string = 'no_progress';

// ── 模块状态 ──

const sessions: Map<string, TransferSession> = new Map();
// 会话内文件标识 → 数组下标：文件数上千时逐条进度事件按标识线性查找代价过高
const fileIndexes: Map<string, Map<string, number>> = new Map();
// 会话回收定时器（会话标识 → timer id）；代次守卫见 scheduleReclaim
const reclaimTimers: Map<string, number> = new Map();
// 峰值速度估算器（会话标识 → 2 秒滑动窗口速率估算；含起点保护与中位数离群剔除）
const speedEstimators: Map<string, SpeedEstimator> = new Map();
// 峰值速度上次取窗口速率的时刻（会话标识 → 毫秒）
const peakUpdateTimes: Map<string, number> = new Map();
// 发送会话最近活动时刻（会话标识 → 毫秒）：仅发送方向会话参与无进展看门狗
const activityTimes: Map<string, number> = new Map();
// 无进展看门狗定时器（-1 表示未运行）
let watchdogTimer: number = -1;
let idSeq: number = 0;

// 峰值速度更新最小间隔（毫秒）：窗口估算每个进度事件都更新，但窗口速率按此间隔取一次，
// 避免同一批多文件进度反复排序；2 秒窗口本身已平滑在途缓冲与调度抖动
const PEAK_UPDATE_MIN_MS: number = 200;

// 进度事件合并通知间隔（毫秒）：上千文件逐条通知会让主线程反复重建界面
const PROGRESS_NOTIFY_INTERVAL_MS: number = 120;
let progressNotifyTimer: number = -1;
let progressNotifyPending: boolean = false;

/** 重建会话的文件标识索引（创建、追加、整体替换后调用）。 */
function indexSessionFiles(session: TransferSession): void {
  let indexes: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < session.files.length; i++) {
    indexes.set(session.files[i].fileId, i);
  }
  fileIndexes.set(session.id, indexes);
}

/** 按文件标识取数组下标；索引缺失或失配时回退线性查找并修复索引。 */
function fileIndexOf(session: TransferSession, fileId: string): number {
  let indexes: Map<string, number> | undefined = fileIndexes.get(session.id);
  if (indexes !== undefined) {
    let index: number | undefined = indexes.get(fileId);
    if (index !== undefined && index >= 0 && index < session.files.length &&
      session.files[index].fileId === fileId) {
      return index;
    }
  }
  for (let i = 0; i < session.files.length; i++) {
    if (session.files[i].fileId === fileId) {
      if (indexes === undefined) {
        indexes = new Map<string, number>();
        fileIndexes.set(session.id, indexes);
      }
      indexes.set(fileId, i);
      return i;
    }
  }
  return -1;
}

/**
 * 合并进度变更通知：传输期间按 PROGRESS_NOTIFY_INTERVAL_MS 节流刷新界面。
 * 终态、文件清单与阶段变化仍走即时通知，保证关键状态不延迟。
 */
export function notifyProgressChange(): void {
  progressNotifyPending = true;
  if (progressNotifyTimer !== -1) {
    return;
  }
  progressNotifyTimer = setTimeout(() => {
    progressNotifyTimer = -1;
    if (!progressNotifyPending) {
      return;
    }
    progressNotifyPending = false;
    notifyChange();
  }, PROGRESS_NOTIFY_INTERVAL_MS);
}

/** 回退用的本机主接口：有对端 IP 但无法推断承载接口时使用；取自启停过滤后的接口列表。 */
function defaultLocalInterface(): NetworkInterface | undefined {
  let info: LocalDeviceInfo = getLocalDeviceInfo();
  let list: Array<NetworkInterface> = info.interfaces;
  for (let i = 0; i < list.length; i++) {
    if (list[i].ip === info.ip) {
      return list[i];
    }
  }
  // 主 IP 为 0.0.0.0（无启用接口）时退回首个有 IP 的接口
  for (let i = 0; i < list.length; i++) {
    if (list[i].ip.length > 0) {
      return list[i];
    }
  }
  return undefined;
}

/**
 * 会话记录用的本机网卡：
 * - 对端 IP 落在某个本机接口网段时取该接口（本次传输实际经过的网卡）。匹配使用全部
 * 本机接口（按实际路由证据，不受发现/接收的启停过滤限制）；
 * - 发送方向的对端在跨网段/虚拟组网中时，按默认网络接口取本机地址（发送源地址由
 * 默认路由决定）。默认接口取启停过滤后的列表，避免把用户已关闭的接口记成来源；
 * - 对端 IP 缺失/非法（如 MTA 等无 IP 协议）时留空，不用主接口冒充；
 * - 接收方向无法从对端 IP 反推被连接的本机地址（如端口映射），与有对端 IP 但
 * 无法推断时一样，回退到本机主接口。
 */
function localInterfaceForPeer(peerIp: string, dataFlow: SessionDataFlow): NetworkInterface | undefined {
  // 无对端 IP 无法判定本机承载端点：留空（详情页显示占位符）
  if (!isIpv4Address(peerIp)) {
    return undefined;
  }
  let matched: NetworkInterface | undefined = selectInterfaceForPeer(getLocalInterfaces(), peerIp);
  if (matched !== undefined) {
    return matched;
  }
  if (dataFlow === SessionDataFlow.outbound) {
    let viaDefault: NetworkInterface | undefined =
      selectDefaultRouteInterface(getLocalDeviceInfo().interfaces);
    if (viaDefault !== undefined) {
      return viaDefault;
    }
  }
  return defaultLocalInterface();
}

/**
 * 采样并维护会话峰值速度：按 2 秒滑动窗口速率估算（含起点保护与中位数离群剔除），
 * 窗口速度高于历史峰值时更新。窗口历史不足时不出速度，避免管线灌充尖峰计入峰值。
 */
function sampleSpeed(session: TransferSession): void {
  let now: number = Date.now();
  let estimator: SpeedEstimator | undefined = speedEstimators.get(session.id);
  if (estimator === undefined) {
    estimator = new SpeedEstimator();
    speedEstimators.set(session.id, estimator);
  }
  // 每次进度事件都进入窗口：窗口差分依赖两端点样本，稀疏采样会让窗口覆盖不足
  estimator.update(session.bytesSent, now);
  let lastUpdateMs: number | undefined = peakUpdateTimes.get(session.id);
  if (lastUpdateMs !== undefined && now - lastUpdateMs < PEAK_UPDATE_MIN_MS) {
    return;
  }
  peakUpdateTimes.set(session.id, now);
  let bps: number = estimator.getSpeed();
  if (bps > session.peakSpeedBps) {
    session.peakSpeedBps = bps;
  }
}

/**
 * 会话终结时按总字节/传输耗时推导平均速度：仅当真正传输过字节时可得，
 * 窗口为「首个字节进度 → 终结」，不含等待确认、校验和计算与建链时间（不可得时保持 0）。
 * 同时释放该会话的峰值估算器与更新时刻。
 */
function finalizeSpeed(session: TransferSession): void {
  let durationMs: number = session.finishedAt - session.transferStartedAt;
  if (session.transferStartedAt > 0 && durationMs > 0 && session.bytesSent > 0) {
    session.averageSpeedBps = (session.bytesSent * 1000) / durationMs;
  }
  speedEstimators.delete(session.id);
  peakUpdateTimes.delete(session.id);
}

// ── 纯逻辑辅助（可独立测试） ──

/** 终态可见窗口长度（毫秒）。 */
export function reclaimDelayMs(stage: SessionStage): number {
  return isSuccessStage(stage) ? SUCCESS_VISIBLE_MS : FAILURE_VISIBLE_MS;
}

/**
 * 对端身份声明（同设备判定用）：跨协议时 IP 可能不可得（如 MTA 不携带对端 IP），
 * 此时回退昵称；两者都缺失即视为不同对端，不做任何移除。
 */
export interface PeerIdentity {
  ip: string
  name: string
  /** 协议级稳定标识（缺省为空串；局域网=LocalSend 指纹，互传=对端发送者 ID） */
  id?: string
}

/** 由会话对端派生身份声明（缺省字段归空串，避免可选字段参与比较）。 */
export function peerIdentityOf(peer: SessionPeer): PeerIdentity {
  return { ip: peer.ip ?? '', name: peer.displayName, id: peer.fingerprint ?? '' };
}

/**
 * 对端身份匹配（纯函数，无副作用），按精度从高到低：
 * - 双方 IP 均非空时按 IP 相等匹配（局域网发送携带 IP，精度最高，判定规则保持不变）；
 * - 否则双方稳定标识 `id` 均非空时按 `id` 相等匹配（互传无 IP：对端发送者 ID 比昵称可靠，
 * 修掉「同名不同机互相取代」「同机改名/重连后残留旧条目」）；
 * - 否则双方昵称均非空时按昵称相等匹配（最后回退）；
 * - 否则不匹配（匿名或身份缺失的对端不参与同设备判定，杜绝误判）。
 */
export function isSamePeer(a: PeerIdentity, b: PeerIdentity): boolean {
  if (a.ip.length > 0 && b.ip.length > 0) {
    return a.ip === b.ip;
  }
  let aId = a.id ?? '';
  let bId = b.id ?? '';
  if (aId.length > 0 && bId.length > 0) {
    return aId === bId;
  }
  if (a.name.length > 0 && b.name.length > 0) {
    return a.name === b.name;
  }
  return false;
}

/**
 * 无进展判定（纯函数，无副作用）：当前时刻 − 最近活动时刻超过阈值即应终结。
 * 仅累计「真正无进展」的时间——只要活动时刻持续刷新，任何耗时都不构成终结条件，
 * 因此不存在「会话总存活上限」语义。
 */
export function isNoProgressTimeout(nowMs: number, lastActivityMs: number,
  thresholdMs: number): boolean {
  return nowMs - lastActivityMs > thresholdMs;
}

/** 由文件集重算总字节与已传字节（容忍分母增长；单文件字节单调不回跳）。 */
export function recomputeTotals(session: TransferSession): void {
  let total: number = 0;
  let sent: number = 0;
  for (let i = 0; i < session.files.length; i++) {
    let f = session.files[i];
    total = total + f.totalBytes;
    sent = sent + f.bytesSent;
  }
  session.totalBytes = total;
  // 已传字节保持单调不回跳（分母增长后重算值可能变小，不采用）
  if (sent > session.bytesSent) {
    session.bytesSent = sent;
  }
}

/**
 * 协议无关聚合（纯函数）：
 * - 有进行中会话时，进度/字节/设备数只统计进行中会话；
 * - 无进行中会话时按终态会话汇总字节与进度（收尾展示 100%）；
 * - 待确认会话不计入活跃标志/会话数/设备数/进度与字节汇总；
 * - allFinished 表示「全部会话均已终态」（待确认不算完成，避免提前发布终态通知）；
 * - hasFailure 统计全部输入；prevPercent 传入时整体进度单调不减。
 */
export function deriveOverall(sessionList: Array<TransferSession>, prevPercent: number = 0): OverallSnapshot {
  let activeSessions: Array<TransferSession> = [];
  let terminalSessions: Array<TransferSession> = [];
  let allTerminal: boolean = sessionList.length > 0;
  for (let i = 0; i < sessionList.length; i++) {
    let stage: SessionStage = sessionList[i].stage;
    // 任一非终态（进行中或待确认）都不算「全部完成」
    if (!isTerminalStage(stage)) {
      allTerminal = false;
    }
    if (stage === SessionStage.active) {
      activeSessions.push(sessionList[i]);
    } else if (isTerminalStage(stage)) {
      terminalSessions.push(sessionList[i]);
    }
  }
  let bytesSent: number = 0;
  let totalBytes: number = 0;
  let deviceNames: Array<string> = [];
  for (let i = 0; i < activeSessions.length; i++) {
    let active = activeSessions[i];
    // 准备态活跃会话以准备进度计入字节汇总（后台通知展示真实推进而非 0%）
    if (isPreparing(active)) {
      bytesSent = bytesSent + active.prepBytes;
      totalBytes = totalBytes + active.prepTotalBytes;
    } else {
      bytesSent = bytesSent + active.bytesSent;
      totalBytes = totalBytes + active.totalBytes;
    }
    let name: string = active.peer.displayName;
    if (name.length > 0 && deviceNames.indexOf(name) < 0) {
      deviceNames.push(name);
    }
  }
  let percent: number = 0;
  if (activeSessions.length > 0) {
    if (totalBytes > 0) {
      percent = (bytesSent * 100) / totalBytes;
      if (percent > 100) {
        percent = 100;
      }
    }
  } else if (terminalSessions.length > 0) {
    for (let i = 0; i < terminalSessions.length; i++) {
      bytesSent = bytesSent + terminalSessions[i].bytesSent;
      totalBytes = totalBytes + terminalSessions[i].totalBytes;
    }
    if (totalBytes > 0) {
      percent = (bytesSent * 100) / totalBytes;
      if (percent > 100) {
        percent = 100;
      }
    }
  }
  if (percent < prevPercent) {
    percent = prevPercent;
  }
  let hasFailure: boolean = false;
  for (let i = 0; i < sessionList.length; i++) {
    if (isTerminalStage(sessionList[i].stage) && !isSuccessStage(sessionList[i].stage)) {
      hasFailure = true;
      break;
    }
  }
  return {
    active: activeSessions.length > 0,
    percent: percent,
    bytesSent: bytesSent,
    totalBytes: totalBytes,
    sessionCount: activeSessions.length,
    deviceCount: deviceNames.length,
    allFinished: allTerminal,
    hasFailure: hasFailure
  };
}

// ── 内部工具 ──

function pushTimeline(session: TransferSession, kind: SessionEventKind, detail?: string): void {
  let event: SessionTimelineEvent = {
    kind: kind,
    timestamp: Date.now(),
    detail: detail,
    sessionId: session.id
  };
  let timeline: Array<SessionTimelineEvent> = session.timeline.slice();
  timeline.push(event);
  session.timeline = timeline;
}

function toSessionFile(descriptor: SessionFileDescriptor): SessionFile {
  let file = new SessionFile();
  file.fileId = descriptor.fileId;
  file.fileName = descriptor.fileName;
  file.fileType = descriptor.fileType;
  file.totalBytes = descriptor.totalBytes;
  file.occurrence = descriptor.occurrence ?? 1;
  file.checksum = descriptor.checksum ?? '';
  file.path = descriptor.path ?? '';
  file.bytesSent = 0;
  file.stage = SessionFileStage.waiting;
  return file;
}

/** 生成统一会话标识（含来源前缀，全局唯一且稳定）。 */
export function nextSessionId(protocolKey: string): string {
  idSeq++;
  return protocolKey + '_' + Date.now() + '_' + idSeq;
}

// ── 创建与更新 ──

/**
 * 刷新发送会话的最近活动时刻（无进展计时基准）。
 * 仅发送方向、非终态会话参与：接收方向不写活动表，避免影响接收侧行为。
 */
function touchActivity(session: TransferSession, nowMs: number = Date.now()): void {
  if (session.dataFlow !== SessionDataFlow.outbound || isTerminalStage(session.stage)) {
    return;
  }
  activityTimes.set(session.id, nowMs);
}

export function createSession(input: SessionCreateInput): TransferSession {
  let session = new TransferSession();
  session.id = nextSessionId(input.protocolKey);
  session.protocolKey = input.protocolKey;
  session.protocolSessionId = input.protocolSessionId;
  session.dataFlow = input.dataFlow;
  session.initiatedBy = input.initiatedBy;
  session.peer = input.peer;
  session.capabilities = input.capabilities;
  session.stageText = input.stageText ?? '';
  session.textMessage = input.textMessage === true;
  session.contentKind = input.contentKind !== undefined ? input.contentKind : SessionContentKind.files;
  session.folder = input.folder;
  // 协议在逐文件清单可用前声明的文件总数（0 表示未知）：仅用于实时展示
  session.declaredFileCount = input.declaredFileCount !== undefined ? input.declaredFileCount : 0;
  session.startedAt = Date.now();
  // 采集本机标识（昵称 / 承载 IP 与网卡接口名，无法推断时留空），随历史持久化以支撑详情展示
  session.localAlias = getDeviceAlias();
  let localInterface = localInterfaceForPeer(input.peer.ip ?? '', input.dataFlow);
  session.localIp = localInterface !== undefined ? localInterface.ip : '';
  session.localInterfaceName = localInterface !== undefined ? localInterface.name : '';
  let files: Array<SessionFile> = [];
  for (let i = 0; i < input.files.length; i++) {
    files.push(toSessionFile(input.files[i]));
  }
  session.files = files;
  indexSessionFiles(session);
  session.stage = input.stage ?? SessionStage.active;
  recomputeTotals(session);
  sessions.set(session.id, session);
  saveOutboundDraft(session);
  // 发送方向会话纳入无进展看门狗：活动基准自创建时刻起算，
  // 后续字节进度、阶段/文案更新与文件集追加均会刷新（见各自入口）
  touchActivity(session);
  ensureWatchdog();
  pushTimeline(session, SessionEventKind.created, input.protocolKey);
  logger.debug(`会话创建 id=${session.id} 协议=${session.protocolKey} 方向=${session.dataFlow}` +
    ` 阶段=${session.stage} 文件数=${session.files.length}`);
  notifyChange();
  return session;
}

/**
 * 标记外发会话已获对端确认（发送侧 prepare-upload 成功返回 / 协议阶段进入传输）：
 * 幂等、仅非终态生效，写入后发布变更通知以驱动展示状态立即切换。
 */
export function markPeerAccepted(sessionId: string): void {
  let session = sessions.get(sessionId);
  if (session === undefined || isTerminalStage(session.stage) || session.peerAccepted) {
    return;
  }
  session.peerAccepted = true;
  touchActivity(session);
  notifyChange();
}

/**
 * 创建后回填协议会话标识：仅当会话存在、当前为空、参数非空且会话非终态时写入，
 * 写入后发布变更通知以驱动展示刷新；其余情形一律空操作（不覆盖已有非空值、终态不改写）。
 * 用途：局域网发送在 prepare-upload 握手完成后才由协议返回接收方标识，创建时物理上不可知，
 * 故须在拿到标识后回填；终结后不再回填可保证归档值等于终态时刻的实际值。
 * @returns 是否实际写入（供用例断言空操作）
 */
export function updateProtocolSessionId(sessionId: string, protocolSessionId: string): boolean {
  if (sessionId.length === 0 || protocolSessionId.length === 0) {
    return false;
  }
  let session = sessions.get(sessionId);
  if (session === undefined || isTerminalStage(session.stage) || session.protocolSessionId.length > 0) {
    return false;
  }
  session.protocolSessionId = protocolSessionId;
  notifyChange();
  return true;
}

/**
 * 运行期写入/更新会话文件路径：把某文件的最终磁盘位置写入对应文件条目。
 * 会话不存在、已终态、路径为空或文件标识未命中时为空操作。
 * 用途：接收侧在导出文本、发送侧在文本写入后补写真实路径，供详情页按路径读取内容。
 * @returns 是否实际写入
 */
export function updateSessionFilePath(sessionId: string, fileId: string, path: string): boolean {
  if (sessionId.length === 0 || fileId.length === 0 || path.length === 0) {
    return false;
  }
  let session = sessions.get(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return false;
  }
  for (let i = 0; i < session.files.length; i++) {
    if (session.files[i].fileId === fileId) {
      session.files[i].path = path;
      notifyChange();
      return true;
    }
  }
  return false;
}

/**
 * 运行期回写会话文件显示名：接收目标确定最终相对路径（含 ` (N)` 后缀）后调用，
 * 使任务详情/任务历史的文件名与磁盘实际持久化一致。
 * 会话不存在、已终态、名称为空或文件标识未命中时为空操作。
 */
export function updateSessionFileName(sessionId: string, fileId: string, fileName: string): boolean {
  if (sessionId.length === 0 || fileId.length === 0 || fileName.length === 0) {
    return false;
  }
  let session = sessions.get(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return false;
  }
  for (let i = 0; i < session.files.length; i++) {
    if (session.files[i].fileId === fileId) {
      session.files[i].fileName = fileName;
      // SessionFile.fileName 非 @Trace：替换数组引用，驱动详情清单重建行并读取新名称
      session.files = session.files.slice();
      notifyChange();
      return true;
    }
  }
  return false;
}

/**
 * 两个根列表的路径顺序是否一致（文件夹摘要重建的变更判定）。
 * 任一侧没有 roots 且另一侧也为空视为一致，避免旧对象反复触发通知。
 */
function sameFolderRootPaths(a: SessionFolderInfo, b: SessionFolderInfo): boolean {
  let aRoots: Array<SessionFolderRoot> | undefined = a.roots;
  let bRoots: Array<SessionFolderRoot> | undefined = b.roots;
  let aLen: number = aRoots !== undefined ? aRoots.length : 0;
  let bLen: number = bRoots !== undefined ? bRoots.length : 0;
  if (aLen !== bLen) {
    return false;
  }
  if (aRoots === undefined || bRoots === undefined) {
    return true;
  }
  for (let i = 0; i < aLen; i++) {
    if (aRoots[i].path !== bRoots[i].path) {
      return false;
    }
  }
  return true;
}

/**
 * 批量回写接收目标的最终路径与显示名（一次数组替换 + 一次变更通知）。
 * 大文件夹逐文件调用单条更新会产生 N 次全数组复制与 N 次 UI 通知，故 accept 阶段使用本入口。
 */
export function updateSessionFileTargets(sessionId: string, paths: Record<string, string>,
  names: Record<string, string>): boolean {
  if (sessionId.length === 0) {
    return false;
  }
  let session = sessions.get(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return false;
  }
  let changed: boolean = false;
  for (let i = 0; i < session.files.length; i++) {
    let file = session.files[i];
    let path: string | undefined = paths[file.fileId];
    if (path !== undefined && path.length > 0 && file.path !== path) {
      file.path = path;
      changed = true;
    }
    let name: string | undefined = names[file.fileId];
    if (name !== undefined && name.length > 0 && file.fileName !== name) {
      file.fileName = name;
      changed = true;
    }
  }
  // 接收侧摘要创建时还不知道最终写入根路径：accept 回填文件目标后按根重建摘要，
  // 使每个根的路径/名称与磁盘一致（多根同样处理）。
  if (session.folder !== undefined) {
    let names: Array<string> = [];
    let sizes: Array<number> = [];
    let paths: Array<string> = [];
    for (let i = 0; i < session.files.length; i++) {
      names.push(session.files[i].fileName);
      sizes.push(session.files[i].totalBytes);
      paths.push(session.files[i].path);
    }
    let nextFolder: SessionFolderInfo | undefined = summarizeFolder(names, sizes, paths);
    if (nextFolder !== undefined &&
      (session.folder.name !== nextFolder.name || session.folder.path !== nextFolder.path ||
        session.folder.rootCount !== nextFolder.rootCount ||
        !sameFolderRootPaths(session.folder, nextFolder))) {
      session.folder = nextFolder;
      changed = true;
    }
  }
  if (changed) {
    // path/fileName 均非 @Trace：替换数组引用，驱动详情清单重建行
    session.files = session.files.slice();
    notifyChange();
  }
  return changed;
}

/** 回填接收确认阶段的对端预览图路径（目前仅 MTA 缩略图使用）。
 *
 * 会话已终结、路径为空或与现有值相同时为空操作，返回是否写入。
 */
export function updateSessionPeerPreview(sessionId: string, path: string): boolean {
  if (sessionId.length === 0 || path.length === 0) {
    return false;
  }
  let session = sessions.get(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return false;
  }
  if (session.peer.previewImagePath === path) {
    return false;
  }
  session.peer.previewImagePath = path;
  notifyChange();
  return true;
}

/** 增量追加文件（分母随之增长，进度不回跳、不据此误判完成）。 */export function appendFiles(sessionId: string, files: Array<SessionFileDescriptor>): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  let next: Array<SessionFile> = session.files.slice();
  for (let i = 0; i < files.length; i++) {
    next.push(toSessionFile(files[i]));
  }
  session.files = next;
  indexSessionFiles(session);
  recomputeTotals(session);
  saveOutboundDraft(session);
  // 文件集追加亦视为进展：刷新发送会话活动基准
  touchActivity(session);
  notifyChange();
}

/**
 * 整体替换会话文件清单：以真实结果取代创建期的占位条目。
 * 会话不存在、已终态或清单为空时为空操作（与 appendFiles / updateSessionFilePath 的
 * 「终态不改写」约定一致）；否则按描述符整体重建逐文件条目（保留描述符携带的 path）、
 * 重算会话总字节并发布一次变更通知。调用方随后终结会话时按成功语义补齐字节与文件状态。
 * 用途：接收类协议在下载写入完成后以真实逐文件清单（文件名/大小/类型/路径）回填，
 * 使详情与任务列表按同一规则展示，不再残留单一「主文件名」占位条目。
 * @returns 是否实际替换（供用例断言空操作）
 */
export function setSessionFiles(sessionId: string, files: Array<SessionFileDescriptor>): boolean {
  if (sessionId.length === 0 || files.length === 0) {
    return false;
  }
  let session = sessions.get(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return false;
  }
  let next: Array<SessionFile> = [];
  for (let i = 0; i < files.length; i++) {
    next.push(toSessionFile(files[i]));
  }
  session.files = next;
  indexSessionFiles(session);
  // 真实清单已取代创建期占位：声明文件数不再参与展示（部分完成时以已写入磁盘数量为准）
  session.declaredFileCount = 0;
  recomputeTotals(session);
  saveOutboundDraft(session);
  notifyChange();
  return true;
}

/** 把文件标记为完成并按已知总大小补齐字节（进度事件缺大小时回退）。 */
export function markFileCompleted(sessionId: string, fileId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  let index: number = fileIndexOf(session, fileId);
  if (index < 0) {
    return;
  }
  let total: number = session.files[index].totalBytes;
  if (total > 0) {
    updateFileProgress(sessionId, fileId, total, total);
    return;
  }
  markFileStage(sessionId, fileId, SessionFileStage.completed);
}

/**
 * 标记单个文件阶段（会话已终态时不改写）。
 *
 * 供适配器在终结会话前收尾个别文件：例如挂载清单里从未开始下载的条目
 * 按「已取消」记录，使随后的成功终态不会把它们误标为已完成。
 */
export function markFileStage(sessionId: string, fileId: string,
  stage: SessionFileStage): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  let index: number = fileIndexOf(session, fileId);
  if (index >= 0) {
    let file: SessionFile = session.files[index];
    let wasCompleted: boolean = file.stage === SessionFileStage.completed;
    file.stage = stage;
    // 发送方向：完成状态持久化到草稿，强杀恢复不会把已发送文件降级。
    if (!wasCompleted && stage === SessionFileStage.completed &&
      session.dataFlow === SessionDataFlow.outbound) {
      updateOutboundDraftFile(session.id, fileId, stage, file.bytesSent);
    }
  }
  // 批量文件逐个完成时合并刷新，避免逐条重建界面
  notifyProgressChange();
}

/**
 * 字节级进度更新（单文件单调不回跳）。
 * 首个字节进度同时记录为「开始传输时刻」并写入时间线「已开始」事件，
 * 耗时与平均速度自此起点计时。
 */
export function updateFileProgress(sessionId: string, fileId: string,
  bytesSent: number, totalBytes?: number): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  let index: number = fileIndexOf(session, fileId);
  if (index < 0) {
    return;
  }
  let f: SessionFile = session.files[index];
  let previousBytes: number = f.bytesSent;
  let previousTotal: number = f.totalBytes;
  if (totalBytes !== undefined && totalBytes > 0) {
    f.totalBytes = totalBytes;
  }
  let wasCompleted: boolean = f.stage === SessionFileStage.completed;
  if (bytesSent > f.bytesSent) {
    f.bytesSent = bytesSent;
    // 首个字节进度即实际开始传输：耗时与平均速度自此起点计时（不把等待确认、
    // 校验和计算与建链时间计入传输耗时），时间线的「已开始」也在同一时刻记录
    if (session.transferStartedAt === 0) {
      session.transferStartedAt = Date.now();
      pushTimeline(session, SessionEventKind.started);
    }
  }
  if (f.totalBytes > 0 && f.bytesSent >= f.totalBytes) {
    f.stage = SessionFileStage.completed;
  } else if (f.bytesSent > 0) {
    f.stage = SessionFileStage.transferring;
  }
  if (!wasCompleted && f.stage === SessionFileStage.completed &&
    session.dataFlow === SessionDataFlow.outbound) {
    // 发送方向：只在完成点写草稿，避免高频进度写盘；入站会话不读草稿。
    updateOutboundDraftFile(session.id, fileId, f.stage, f.bytesSent);
  }
  // 增量维护汇总，避免每条进度事件都遍历上千文件（大文件数时会导致主线程阻塞）
  if (f.bytesSent > previousBytes) {
    session.bytesSent = session.bytesSent + (f.bytesSent - previousBytes);
  }
  if (f.totalBytes !== previousTotal) {
    session.totalBytes = session.totalBytes + (f.totalBytes - previousTotal);
  }
  sampleSpeed(session);
  // 字节进度即进展：刷新发送会话活动基准
  touchActivity(session);
  // 上千文件的逐条进度合并为周期通知，避免反复触发全界面刷新
  notifyProgressChange();
}

/** 离散阶段进度（无字节进度的协议：仅更新阶段文案）。 */
export function setStageProgress(sessionId: string, stageText: ResourceStr): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  session.stageText = stageText;
  // 阶段/文案更新即进展：刷新发送会话活动基准
  touchActivity(session);
  notifyChange();
}

/**
 * 准备（校验和计算）进度写入：终态会话空操作；置入准备分母（prepTotalBytes > 0），
 * 已哈希字节单调不回跳（迟到的小值不采用）；刷新发送会话活动基准并发布变更通知。
 * 准备进度只经 prepBytes/prepTotalBytes 承载，绝不写入 bytesSent/totalBytes。
 */
export function setPrepProgress(sessionId: string, prepBytes: number, prepTotalBytes: number): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  if (prepTotalBytes > 0) {
    session.prepTotalBytes = prepTotalBytes;
  }
  if (prepBytes > session.prepBytes) {
    session.prepBytes = prepBytes;
  }
  // 准备进度即进展：刷新活动基准，准备期不被无进展看门狗误判
  touchActivity(session);
  notifyChange();
}

/**
 * 结束准备（校验和计算）显示态（准备完成、转入传输前调用）：清零准备进度
 * （prepBytes/prepTotalBytes）并**同一步清除准备阶段文案**（stageText 置空），
 * 使状态徽标与详情页阶段文案回落到统一状态映射（active → 「传输中」），
 * 不再残留「正在计算校验和」。终态会话空操作；未处于准备态（无准备进度）的会话
 * 提前返回、不受影响。
 */
export function clearPrep(sessionId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  if (session.prepBytes === 0 && session.prepTotalBytes === 0) {
    return;
  }
  session.prepBytes = 0;
  session.prepTotalBytes = 0;
  // 结束准备显示态：清除准备阶段文案，避免徽标/详情页残留「正在计算校验和」
  session.stageText = '';
  notifyChange();
}

/** 状态变更（协议阶段 → 统一状态）。终态后不可再改（首次终态为准）。 */
export function setStage(sessionId: string, stage: SessionStage, errorMessage?: string,
  errorCode?: string): void {
  let session = getSession(sessionId);
  if (session === undefined) {
    return;
  }
  if (isTerminalStage(session.stage)) {
    return;
  }
  if (isTerminalStage(stage)) {
    finish(sessionId, stage, errorMessage, errorCode);
    return;
  }
  if (session.stage === SessionStage.awaitingConfirmation && stage === SessionStage.active) {
    pushTimeline(session, SessionEventKind.confirmed);
  }
  // 生命周期诊断只记录阶段跃迁（进度与文案更新属高频事件，不记录）
  if (session.stage !== stage) {
    logger.debug(`阶段推进 id=${session.id} 协议=${session.protocolKey} 阶段=${session.stage}→${stage}`);
  }
  session.stage = stage;
  // 阶段推进即进展：刷新发送会话活动基准
  touchActivity(session);
  if (errorMessage !== undefined) {
    session.errorMessage = errorMessage;
  }
  if (errorCode !== undefined) {
    session.errorCode = errorCode;
  }
  notifyChange();
}

/** 确认待确认会话（动作由适配器实现，注册表负责状态迁移）。 */
export function confirmSession(sessionId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || session.stage !== SessionStage.awaitingConfirmation) {
    return;
  }
  let adapter = getAdapter(session.protocolKey);
  // 按能力声明分发：适配器声明无需确认时，确认动作不可执行
  if (adapter !== undefined && !adapter.getCapabilities().needsConfirm) {
    return;
  }
  logger.debug(`阶段推进 id=${session.id} 协议=${session.protocolKey}` +
    ` 阶段=${session.stage}→${SessionStage.active}`);
  session.stage = SessionStage.active;
  touchActivity(session);
  pushTimeline(session, SessionEventKind.confirmed);
  notifyChange();
  if (adapter !== undefined) {
    adapter.confirm(sessionId);
  }
}

/** 拒绝待确认会话（终态：已拒绝）。 */
export function declineSession(sessionId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || session.stage !== SessionStage.awaitingConfirmation) {
    return;
  }
  let adapter = getAdapter(session.protocolKey);
  // 按能力声明分发：适配器声明无需确认时，拒绝动作不可执行
  if (adapter !== undefined && !adapter.getCapabilities().needsConfirm) {
    return;
  }
  if (adapter !== undefined) {
    adapter.decline(sessionId);
  }
  finish(sessionId, SessionStage.declined);
}

/** 终态结果的中文短标签（用于 info 级日志，避免把枚举 token 写入对外日志）。 */
function outcomeText(outcome: SessionStage): string {
  switch (outcome) {
    case SessionStage.succeeded:
      return '成功';
    case SessionStage.partiallyFailed:
      return '部分完成';
    case SessionStage.failed:
      return '失败';
    case SessionStage.cancelled:
      return '已取消';
    case SessionStage.declined:
      return '已拒绝';
    default:
      return '已结束';
  }
}

/**
 * 终结会话（首次终态为准）：记录时间线、归档历史、发布生命周期事件、
 * 安排可见窗口后的回收。
 */
export function finish(sessionId: string, outcome: SessionStage, errorMessage?: string,
  errorCode?: string): void {
  let session = getSession(sessionId);
  if (session === undefined) {
    return;
  }
  if (isTerminalStage(session.stage)) {
    return;
  }
  session.stage = outcome;
  // 终态文案一律由统一状态映射决定：清空进行中阶段残留的离散文案，
  // 避免列表/详情在终态仍展示陈旧的阶段文案（如「传输中」）。
  session.stageText = '';
  // 终态清零准备进度：避免终态行残留准备态判定与准备进度
  session.prepBytes = 0;
  session.prepTotalBytes = 0;
  session.finishedAt = Date.now();
  if (errorMessage !== undefined) {
    session.errorMessage = errorMessage;
  }
  // 错误码与错误信息并列记录（无法取得时保持空串）
  if (errorCode !== undefined) {
    session.errorCode = errorCode;
  }
  // 终态按类别补齐逐文件状态，使会话结果与文件清单语义一致：
  // - 成功类：全部置成功并补齐已传字节（文本消息等无进度事件场景）；
  // - 失败类：已完成保持成功，其余（等待中/传输中）置失败；
  // - 取消类：已完成/已失败保持，其余（等待中/传输中）置已取消；
  // - 拒绝类：逐文件状态保持终态前的原状。
  if (isSuccessStage(outcome)) {
    for (let i = 0; i < session.files.length; i++) {
      let file = session.files[i];
      // 已定型（失败/已取消）的文件保持原状：成功语义只补齐未定型的条目，
      // 不把根本未发生的文件改写成「已完成」
      if (file.stage === SessionFileStage.failed || file.stage === SessionFileStage.cancelled) {
        continue;
      }
      file.stage = SessionFileStage.completed;
      if (file.totalBytes > 0) {
        file.bytesSent = file.totalBytes;
      }
    }
    recomputeTotals(session);
  } else if (outcome === SessionStage.failed || outcome === SessionStage.partiallyFailed) {
    for (let i = 0; i < session.files.length; i++) {
      if (session.files[i].stage !== SessionFileStage.completed) {
        session.files[i].stage = SessionFileStage.failed;
      }
    }
  } else if (outcome === SessionStage.cancelled) {
    for (let i = 0; i < session.files.length; i++) {
      let fileStage: SessionFileStage = session.files[i].stage;
      // 取消不改写已完成/已失败文件：仅把等待中/传输中的未完成文件置为已取消
      if (fileStage === SessionFileStage.waiting || fileStage === SessionFileStage.transferring) {
        session.files[i].stage = SessionFileStage.cancelled;
      }
    }
  }
  // 终结时定格性能指标：平均速度按总字节/耗时推导；峰值速度由会话期间的 2 秒窗口估算维护
  finalizeSpeed(session);
  let kind: SessionEventKind = SessionEventKind.completed;
  if (outcome === SessionStage.failed || outcome === SessionStage.partiallyFailed) {
    kind = SessionEventKind.failed;
  } else if (outcome === SessionStage.cancelled) {
    kind = SessionEventKind.cancelled;
  } else if (outcome === SessionStage.declined) {
    kind = SessionEventKind.declined;
  }
  pushTimeline(session, kind, errorMessage);
  // 成功归档不变量：文本消息必须已有可预览路径。缺失只记录诊断，不改变终态语义；
  // 硬性回归约束由设备端用例断言，避免归档后历史条目只剩「内容不可用」。
  if (isSuccessStage(outcome) && !hasPreviewableTextPath(session)) {
    logger.error(`文本消息成功会话缺少可预览路径 id=${session.id} 协议=${session.protocolKey}` +
      ` 方向=${session.dataFlow} 文件数=${session.files.length}`);
  }
  if (session.dataFlow === SessionDataFlow.outbound) {
    // 先落终态草稿：若强杀发生在历史持久化与草稿删除之间，恢复时可按终态原样归档。
    saveOutboundDraft(session);
  }
  archiveSession(session);
  if (session.dataFlow === SessionDataFlow.outbound) {
    // 发送方向草稿由注册表统一维护；接收方向草稿由各协议在历史写入后删除。
    removeOutboundDraft(session.id);
  }
  logger.info('会话终结：' + outcomeText(outcome));
  logger.debug(`会话终结 id=${sessionId} 协议=${session.protocolKey} 结果=${outcome}` +
    ` 错误码=${session.errorCode} 文件数=${session.files.length}`);
  scheduleReclaim(sessionId);
  notifyChange();
}

/**
 * 取消会话（幂等）：注册表置终态并归档，动作经适配器执行。
 * 按能力声明分发：适配器声明不可取消（canCancel=false）时为空操作，
 * 不改状态也不调用适配器；Web 下载/上传均支持取消，取消时同时终结协议侧会话。
 * 重复/并发取消安全（终态后直接返回）。
 */
export function cancel(sessionId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || isTerminalStage(session.stage)) {
    return;
  }
  let adapter = getAdapter(session.protocolKey);
  if (adapter !== undefined && !adapter.getCapabilities().canCancel) {
    logger.debug('已忽略取消（canCancel=false）会话=' + sessionId);
    return;
  }
  finish(sessionId, SessionStage.cancelled);
  if (adapter !== undefined) {
    try {
      adapter.cancel(sessionId);
    } catch (e) {
      logger.warn('适配器取消失败：' + String(e));
    }
  }
}

/** 重试失败会话（发送方向）：经适配器创建新会话，旧会话保留在历史。 */
export function retry(sessionId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || !isTerminalStage(session.stage)) {
    return;
  }
  if (!session.capabilities.canRetry) {
    return;
  }
  let adapter = getAdapter(session.protocolKey);
  if (adapter !== undefined) {
    adapter.retry(sessionId);
  }
}

// ── 回收 ──

function cancelReclaim(sessionId: string): void {
  let timer = reclaimTimers.get(sessionId);
  if (timer !== undefined) {
    clearTimeout(timer);
    reclaimTimers.delete(sessionId);
  }
}

/** 安排终态会话的回收（代次守卫：同标识重建不被旧定时器误删）。 */
function scheduleReclaim(sessionId: string): void {
  let session = sessions.get(sessionId);
  if (session === undefined) {
    return;
  }
  cancelReclaim(sessionId);
  let delay: number = reclaimDelayMs(session.stage);
  let timer: number = setTimeout(() => {
    reclaimTimers.delete(sessionId);
    let current = sessions.get(sessionId);
    if (current === undefined) {
      return;
    }
    // 期间被同标识重建（新会话会另起定时器）或回到非终态则不回收
    if (!isTerminalStage(current.stage)) {
      return;
    }
    releaseSession(current);
  }, delay);
  reclaimTimers.set(sessionId, timer);
}

/** 释放会话：通知适配器释放协议资源并从注册表移除（不发布变更通知，供批量移除统一收尾）。 */
function removeSession(session: TransferSession): void {
  let adapter = getAdapter(session.protocolKey);
  if (adapter !== undefined) {
    try {
      adapter.dispose(session.id);
    } catch (e) {
      logger.warn('适配器释放失败：' + String(e));
    }
  }
  sessions.delete(session.id);
  fileIndexes.delete(session.id);
  speedEstimators.delete(session.id);
  peakUpdateTimes.delete(session.id);
  activityTimes.delete(session.id);
}

/** 回收会话：从注册表移除并发布变更通知（终态可见窗口到期路径）。 */
function releaseSession(session: TransferSession): void {
  removeSession(session);
  logger.debug(`会话回收 id=${session.id} 结果=${session.stage} 已归档=${isTerminalStage(session.stage)}`);
  notifyChange();
}

/**
 * 同设备取代：移除指定对端全部**已终态**会话的可见条目（取消其回收定时器并按回收路径释放），
 * 不触碰任何非终态会话与其它对端；返回被移除数量。变更通知在一次内发布。
 * 调用点必须在**新会话创建之前**，保证不会误删本次会话。
 */
export function replaceTerminalSessionsForPeer(identity: PeerIdentity): number {
  let matched: Array<string> = [];
  sessions.forEach((session: TransferSession, sessionId: string) => {
    if (!isTerminalStage(session.stage)) {
      return;
    }
    if (!isSamePeer(identity, peerIdentityOf(session.peer))) {
      return;
    }
    matched.push(sessionId);
  });
  return removeTerminalByIds(matched, '同设备取代');
}

/**
 * 批量移除已终态会话（取消其回收定时器 → 按回收路径释放）；
 * 非终态与不存在的标识一律跳过；一次变更通知内完成。
 */
function removeTerminalByIds(ids: Array<string>, reason: string): number {
  let removed: Array<string> = [];
  for (let i = 0; i < ids.length; i++) {
    let session = sessions.get(ids[i]);
    if (session === undefined || !isTerminalStage(session.stage)) {
      continue;
    }
    cancelReclaim(ids[i]);
    removeSession(session);
    removed.push(ids[i]);
  }
  if (removed.length > 0) {
    logger.debug(`${reason} 移除已终态会话=${removed.length} 标识=[${removed.join(',')}]`);
    notifyChange();
  }
  return removed.length;
}

// ── 无进展看门狗（发送方向超时终结） ──

/**
 * 无进展检查入口（可注入当前时刻，供用例确定性驱动）：
 * 对全部发送方向的非终态会话按纯函数逐一体检，超阈值者按失败终结并记录可诊断的错误信息与错误码。
 * 与既有入口收尾路径幂等：已终态会话由 finish 直接跳过，首次到达的终态为唯一最终结果。
 * @returns 被终结的会话数
 */
export function checkNoProgress(nowMs: number): number {
  let expired: Array<string> = [];
  sessions.forEach((session: TransferSession, sessionId: string) => {
    if (session.dataFlow !== SessionDataFlow.outbound || isTerminalStage(session.stage)) {
      return;
    }
    // 网页下载批次由服务端下载事件收尾，不参与通用无进展看门狗
    if (session.protocolKey === 'web-download') {
      return;
    }
    let last: number = activityTimes.get(sessionId) ?? session.startedAt;
    if (isNoProgressTimeout(nowMs, last, NO_PROGRESS_TIMEOUT_MS)) {
      expired.push(sessionId);
    }
  });
  let count: number = 0;
  for (let i = 0; i < expired.length; i++) {
    let session = sessions.get(expired[i]);
    if (session === undefined || isTerminalStage(session.stage)) {
      continue;
    }
    let last: number = activityTimes.get(expired[i]) ?? session.startedAt;
    let idleMs: number = nowMs - last;
    logger.warn(`无进展兜底终结 id=${expired[i]} 协议=${session.protocolKey}` +
      ` 无活动时长=${idleMs}ms 阈值=${NO_PROGRESS_TIMEOUT_MS}ms`);
    activityTimes.delete(expired[i]);
    finish(expired[i], SessionStage.failed, `长时间无进展（${idleMs}ms）`, NO_PROGRESS_ERROR_CODE);
    count++;
  }
  return count;
}

/** 是否存在发送方向的非终态会话（看门狗的存续条件）。 */
function hasActiveOutboundSession(): boolean {
  let found: boolean = false;
  sessions.forEach((session: TransferSession) => {
    if (!found && session.dataFlow === SessionDataFlow.outbound && !isTerminalStage(session.stage)) {
      found = true;
    }
  });
  return found;
}

/** 启动看门狗（幂等）：仅在存在发送方向非终态会话时运行，避免空转。 */
function ensureWatchdog(): void {
  if (watchdogTimer >= 0 || !hasActiveOutboundSession()) {
    return;
  }
  watchdogTimer = setInterval(() => {
    checkNoProgress(Date.now());
    // 无活跃发送会话时停止定时器
    if (!hasActiveOutboundSession()) {
      stopWatchdog();
    }
  }, WATCHDOG_INTERVAL_MS);
}

/** 停止看门狗并复位定时器句柄。 */
function stopWatchdog(): void {
  if (watchdogTimer >= 0) {
    clearInterval(watchdogTimer);
    watchdogTimer = -1;
  }
}

// ── 查询 ──

export function getSession(sessionId: string): TransferSession | undefined {
  return sessions.get(sessionId);
}

/** 按协议标识查找统一会话（进度/事件归属不依赖文件标识回退匹配）。 */
export function findByProtocol(protocolKey: string, protocolSessionId: string): TransferSession | undefined {
  let result: TransferSession | undefined = undefined;
  sessions.forEach((session: TransferSession) => {
    if (result === undefined && session.protocolKey === protocolKey &&
      session.protocolSessionId === protocolSessionId) {
      result = session;
    }
  });
  return result;
}

/** 查询会话（可选筛选）。 */
export function querySessions(filter?: SessionFilter): Array<TransferSession> {
  let result: Array<TransferSession> = [];
  sessions.forEach((session: TransferSession) => {
    if (filter !== undefined) {
      if (filter.stage !== undefined && session.stage !== filter.stage) {
        return;
      }
      if (filter.protocolKey !== undefined && session.protocolKey !== filter.protocolKey) {
        return;
      }
      if (filter.dataFlow !== undefined && session.dataFlow !== filter.dataFlow) {
        return;
      }
    }
    result.push(session);
  });
  return result;
}

/** 全部会话（UI 按状态分组展示）。 */
export function getAllSessions(): Array<TransferSession> {
  let result: Array<TransferSession> = [];
  sessions.forEach((session: TransferSession) => {
    result.push(session);
  });
  return result;
}

/**
 * 按协议键集合查询未终结会话（含待确认，排除终态）。
 * 供协议总开关关闭前的二次确认：列出将被中断的活跃传输明细。
 * 协议键由调用方按开关范围传入：LocalSend = localsend-send / localsend-receive；
 * MTA = mta-send / mta-receive；网页传输 = web-download / web-upload。
 */
export function listActiveSessionsByProtocolKeys(protocolKeys: Array<string>): Array<TransferSession> {
  let result: Array<TransferSession> = [];
  sessions.forEach((session: TransferSession) => {
    if (isTerminalStage(session.stage)) {
      return;
    }
    if (protocolKeys.indexOf(session.protocolKey) < 0) {
      return;
    }
    result.push(session);
  });
  return result;
}

/** 活跃（进行中）会话数：仅统计已进入传输的会话，排除待确认与终态。 */
export function getActiveCount(): number {
  let count: number = 0;
  sessions.forEach((session: TransferSession) => {
    if (session.stage === SessionStage.active) {
      count++;
    }
  });
  return count;
}

/**
 * 未完成（非终态）会话数：进行中 + 待确认，作为任务入口数量的统一规则。
 * 会话进入终态后不再计入。
 */
export function getUnfinishedCount(): number {
  let count: number = 0;
  sessions.forEach((session: TransferSession) => {
    if (!isTerminalStage(session.stage)) {
      count++;
    }
  });
  return count;
}

/** 待确认会话数（活跃角标/待确认区使用）。 */
export function getPendingCount(): number {
  let count: number = 0;
  sessions.forEach((session: TransferSession) => {
    if (session.stage === SessionStage.awaitingConfirmation) {
      count++;
    }
  });
  return count;
}

/** 待确认会话标识（后台关注通知判定单条/多条与详情跳转目标）。 */
export function getPendingSessionIds(): Array<string> {
  let ids: Array<string> = [];
  sessions.forEach((session: TransferSession) => {
    if (session.stage === SessionStage.awaitingConfirmation) {
      ids.push(session.id);
    }
  });
  return ids;
}

export function getOverallSnapshot(prevPercent: number = 0): OverallSnapshot {
  return deriveOverall(getAllSessions(), prevPercent);
}

// ── 订阅 ──

/** 订阅会话变化（复用既有领域变更总线，作为唯一 UI 通知入口）。 */
export function subscribeSessions(callback: () => void): void {
  subscribe(callback);
}

export function unsubscribeSessions(callback: () => void): void {
  unsubscribe(callback);
}

// ── 历史 ──

export function getHistory(filter?: SessionHistoryQuery): Array<SessionHistoryEntry> {
  return loadSessionHistory(filter);
}

/**
 * 任务历史内容版本号：内容可能已变化则较上次取值不同。
 * 供展示层跳过「历史行无需重建」的重复刷新，与 getHistory 同源。
 */
export function getHistoryRevision(): number {
  return loadSessionHistoryRevision();
}

/** 实时会话或持久化历史中是否存在该标识（通知深链落点有效性校验）。 */
export function hasSessionOrHistory(sessionId: string): boolean {
  if (sessions.has(sessionId)) {
    return true;
  }
  let history: Array<SessionHistoryEntry> = getHistory();
  for (let i = 0; i < history.length; i++) {
    if (history[i].sessionId === sessionId) {
      return true;
    }
  }
  return false;
}

/**
 * 清空任务历史：清空持久化历史 + 移除全部已终态的可见会话条目；
 * 不触碰进行中与待确认会话。变更通知在一次内发布，订阅者自动重算。
 */
export function clearHistory(): void {
  clearSessionHistory();
  let terminalIds: Array<string> = [];
  sessions.forEach((session: TransferSession, sessionId: string) => {
    if (isTerminalStage(session.stage)) {
      terminalIds.push(sessionId);
    }
  });
  let removed: number = removeTerminalByIds(terminalIds, '清空任务历史');
  // removeTerminalByIds 在被移除数大于 0 时已发布通知；此处补齐「仅有历史、无终态可见会话」的通知
  if (removed === 0) {
    notifyChange();
  }
}

/**
 * 按会话标识集合移除任务记录（多选删除）：
 * 移除持久化历史条目 + 移除对应的已终态可见会话条目。
 * 与「清空任务历史」同一语义规则（只动终态内容、不触碰进行中与待确认会话），
 * 非终态会话在 removeTerminalByIds 中一律跳过，历史侧也无对应记录，故行为与全量清除一致。
 * 变更通知在一次内发布，列表随通知自动重算。
 * @param ids 待移除的会话标识集合
 * @returns 实际移除的可见会话条目数（历史侧命中数见 removeSessionHistoryByIds 返回值）
 */
export function removeEntriesByIds(ids: Array<string>): number {
  if (ids.length === 0) {
    return 0;
  }
  let historyRemoved: number = removeSessionHistoryByIds(ids);
  let sessionRemoved: number = removeTerminalByIds(ids, '删除所选任务记录');
  // removeTerminalByIds 在被移除数大于 0 时已发布通知；此处补齐「仅有历史、无终态可见会话」的通知
  if (historyRemoved > 0 && sessionRemoved === 0) {
    notifyChange();
  }
  return sessionRemoved;
}

/**
 * 可清除计数 = 持久化历史条数 + 已终态可见会话数。
 * 与「清空任务历史」的实际可清除内容同源，作为入口可用性判定的唯一依据。
 */
export function getClearableCount(): number {
  let count: number = loadSessionHistory().length;
  sessions.forEach((session: TransferSession) => {
    if (isTerminalStage(session.stage)) {
      count++;
    }
  });
  return count;
}

// ── 适配器上下文查询（供中心/详情页避免直接依赖适配器） ──

/**
 * 会话能力声明（会话级）。
 *
 * 能力由适配器在创建会话时按该会话的实际路径声明（如单条文本消息发送
 * 无字节进度、Web 下载不可取消）；详情页动作区与能力相关展示一律以此为准，
 * 不使用适配器的静态能力，避免同一协议的不同会话被张冠李戴。
 */
export function getSessionCapabilities(session: TransferSession): SessionCapabilities {
  return session.capabilities;
}

// ── 测试/重置支持 ──

/** 清空注册表、回收定时器与看门狗状态（仅测试与进程重置使用）。 */
export function resetRegistry(): void {
  reclaimTimers.forEach((timer: number) => {
    clearTimeout(timer);
  });
  reclaimTimers.clear();
  stopWatchdog();
  sessions.clear();
  fileIndexes.clear();
  speedEstimators.clear();
  peakUpdateTimes.clear();
  activityTimes.clear();
  if (progressNotifyTimer !== -1) {
    clearTimeout(progressNotifyTimer);
    progressNotifyTimer = -1;
  }
  progressNotifyPending = false;
  idSeq = 0;
}
