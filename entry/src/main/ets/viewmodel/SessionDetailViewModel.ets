/**
 * SessionDetailViewModel.ets — 通用会话详情页视图模型
 *
 * 页面外壳协议无关：读注册表会话 + 适配器展示描述符/能力声明 + 时间线；
 * 返回操作不取消会话，取消是独立显式操作（见 SessionDetailPage）。
 */

import {
  SessionCapabilities,
  SessionContentKind,
  SessionDataFlow,
  SessionDisplayDescriptor,
  SessionEventKind,
  SessionFile,
  SessionFileStage,
  SessionFolderInfo,
  SessionFolderRoot,
  SessionHistoryOutcome,
  SessionStage,
  SessionTimelineEvent,
  TransferSession,
  defaultCapabilities,
  displayDurationMs,
  displayFileCount,
  isPreparing,
  isTerminalStage,
  displayStageOf,
  resolveSessionActions
} from '../model/transfer/TransferSession';
import {
  SessionHistoryEntry,
  SessionHistoryFailure,
  SessionHistoryFileEntry
} from '../model/transfer/SessionHistory';
import { mtaBrandBadgeText } from '../model/mta/MtaMainModels';
import { resolveMtaBrandName } from '../model/mta/MtaBrandRegistry';
import { findMtaFavoriteBySenderId } from '../service/repository/FavoritesService';
import {
  cancel as registryCancel,
  confirmSession,
  declineSession,
  getHistory,
  getSession,
  getSessionCapabilities,
  subscribeSessions,
  unsubscribeSessions
} from '../service/transfer/TransferSessionRegistry';
import {
  emptyDisplayDescriptor,
  getAdapter,
  isTextSessionDescriptor
} from '../service/transfer/adapters/SessionAdapter';
// 来源标签、方向文案与历史结果 → 统一状态映射与任务列表同源（同一套纯函数，避免两处口径分叉）
import { directionLabelFor, sourceLabelForSession, stageForOutcome } from './TransferCenterViewModel';
import { isTextFile } from '../utils/MimeUtils';
import { isLargeTransfer } from '../utils/LargeTransferUtil';
import { sendTextDir } from '../service/repository/SendRepository';
import { recvTextDir } from '../service/repository/ReceiveTargets';
import { updateGallerySavedStatusByPath } from '../service/repository/ReceiveHistoryService';
import { isPathSavedToGallery } from '../utils/GallerySavePolicy';
import { readTextOfLocation, TEXT_READ_MAX_BYTES } from '../utils/FileTextUtil';
import {
  TextPreviewVerdict,
  TEXT_PREVIEW_READ_MAX_BYTES,
  decideTextPreview
} from '../utils/FilePreviewPolicy';
import { MediaFileInfo } from '../model/Types';
import { SPEED_STALE_MS, SpeedEstimator } from '../utils/SpeedEstimator';
import { getLogger } from '../utils/Logger';
import { LogDomains } from '../common/LogDomains';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SessionDetail', '会话详情');

/** 详情页路由参数（按统一会话标识进入）。 */
export interface SessionDetailParams {
  sessionId: string
}

/** 可复制的会话文本：内容与是否被读取上限截断。 */
export interface CopyableTextMessage {
  text: string
  truncated: boolean
}

/** 详情页文件区块的预览模式（仅由「文件数量 + 文本类判定」决定）。 */
export enum SessionPreviewMode {
  /** 会话仅一个文本类文件：内联展示文本内容 */
  inline = 'inline',
  /** 其余情形：展示文件清单（文本类条目提供点击预览） */
  list = 'list'
}

/**
 * 预览模式判定（纯函数，无副作用）：会话只有 1 个文件且为文本类 → 内联预览；
 * 其余（多文件、单非文本、空）→ 文件清单。实时态与历史态同规则。
 */
export function decidePreviewMode(files: Array<SessionFile>): SessionPreviewMode {
  if (files.length === 1 && isTextFile(files[0].fileType, files[0].fileName)) {
    return SessionPreviewMode.inline;
  }
  return SessionPreviewMode.list;
}

/**
 * 详情页完整信息（对实时会话与历史条目统一取数）。
 * 缺省字段以空串/0 表示，由展示层统一降级。
 *
 * 改为可观测类：详情展示子组件直接读取本实例上的 `@Trace` 字段（依赖由 ArkUI 追踪），
 * 刷新时**原地更新同一实例**（不替换对象），使「传输详情」区块的耗时/速度随进度与墙钟变化，
 * 并避免切换会话或实时退化为历史时子组件残留上一会话数据。
 */
@ObservedV2
export class SessionDetailMeta {
  // 对端设备信息（会话内基本不变）
  peerName: string = ''
  peerFingerprint: string = ''
  peerIp: string = ''
  peerDeviceType: string = ''
  peerDeviceModel: string = ''
  // 时间信息
  createdAt: number = 0
  startedAt: number = 0
  @Trace finishedAt: number = 0
  // 耗时：任务耗时（创建 → 结束）与传输耗时（首个字节进度 → 结束），终态回落归档口径
  @Trace taskDurationMs: number = 0
  @Trace transferDurationMs: number = 0
  // 传输性能
  @Trace totalBytes: number = 0
  // 平均速度：进行中为「已传字节 ÷ 传输耗时」（实时口径），终态回落归档平均速度
  @Trace averageSpeedBps: number = 0
  @Trace peakSpeedBps: number = 0
  // 结果与错误
  @Trace errorMessage: string = ''
  @Trace errorCode: string = ''
  // 本地设备与标识（会话内不变）
  localAlias: string = ''
  localIp: string = ''
  localInterfaceName: string = ''
  // 协议层会话标识：可被回填
  @Trace protocolSessionId: string = ''
  sessionId: string = ''
}

/** 空详情信息（缺省降级基线）。 */
export function emptySessionDetailMeta(): SessionDetailMeta {
  return new SessionDetailMeta();
}

/**
 * 会话是否为「接收成功后自动提示保存到相册」的候选（纯判定、无副作用）：
 * 已达成功完成态、会话能力声明可保存到相册、且非文本消息会话。
 * 是否真的存在可保存媒体由调用方另行判定（协议适配器的媒体能力，或接收侧一次性媒体信号）。
 */
export function isGallerySaveCandidate(session: TransferSession): boolean {
  if (session.stage !== SessionStage.succeeded) {
    return false;
  }
  if (!session.capabilities.canSaveToGallery) {
    return false;
  }
  let adapter = getAdapter(session.protocolKey);
  if (adapter === undefined) {
    return false;
  }
  // 文本消息会话不提示：其内容是可复制的文本，不属于相册媒体
  let descriptor: SessionDisplayDescriptor = adapter.getDisplayDescriptor(session.id);
  return !isTextSessionDescriptor(descriptor);
}

/** 取某会话可保存到相册的媒体文件（由协议适配器提供；适配器未声明该能力时为空数组）。 */
export function galleryMediaFilesOf(sessionId: string, protocolKey: string): Array<MediaFileInfo> {
  let adapter = getAdapter(protocolKey);
  if (adapter !== undefined && adapter.getGalleryMediaFiles !== undefined) {
    return adapter.getGalleryMediaFiles(sessionId);
  }
  return [];
}

/** 解析接收侧媒体信号的 JSON 内容（空串、解析失败或结构不符时返回空数组）。 */
export function parseMediaFilesJson(json: string): Array<MediaFileInfo> {
  if (json.length === 0) {
    return [];
  }
  try {
    let parsed: Object = JSON.parse(json);
    if (!Array.isArray(parsed)) {
      return [];
    }
    return parsed as Array<MediaFileInfo>;
  } catch (e) {
    logger.warn('解析媒体文件列表失败：' + String(e));
    return [];
  }
}

/** 取时间线中指定类别事件的首次时间戳（不存在返回 0）。 */
function timelineTimeOf(events: Array<SessionTimelineEvent>, kind: SessionEventKind): number {
  for (let i = 0; i < events.length; i++) {
    if (events[i].kind === kind) {
      return events[i].timestamp;
    }
  }
  return 0;
}

/**
 * 进行中实时耗时（毫秒）：当前时刻 − 起点（秒级截断口径）。
 * 起点缺失或窗口不足 1 秒时返回 0，由展示层降级为统一占位符——
 * 实时口径不补足 1 秒，避免用被抬高的时长低估实时速度。
 */
function liveElapsedMs(start: number, now: number): number {
  if (start <= 0 || now <= start) {
    return 0;
  }
  return (Math.floor(now / 1000) - Math.floor(start / 1000)) * 1000;
}

/**
 * 按实时会话原地更新详情信息（不替换实例）：
 * 任务耗时取「会话创建 → 当前/终结」、传输耗时取「首个字节进度 → 当前/终结」、
 * 平均速度取「已传字节 ÷ 传输耗时」、峰值速度取会话实时维护的 2 秒窗口峰值；
 * 未开始传输时传输耗时与平均速度保持占位（0）；会话进入终态后耗时与平均速度切换为归档口径，
 * 与随后从历史条目进入时看到的结果一致。
 *
 * `syncAverageSpeed` 控制实时平均速度是否写入：该值随每个进度事件变化，逐事件刷新会持续跳动，
 * 故由调用方按显示节流（与瞬时速度同为 1 秒节奏）决定是否写入；终态一律写入归档值。
 */
function applyLiveMeta(target: SessionDetailMeta, session: TransferSession,
  syncAverageSpeed: boolean): void {
  let createdAt: number = timelineTimeOf(session.timeline, SessionEventKind.created);
  if (createdAt <= 0) {
    createdAt = session.startedAt;
  }
  let startedAt: number = timelineTimeOf(session.timeline, SessionEventKind.started);
  if (startedAt <= 0) {
    startedAt = session.startedAt;
  }
  let terminal: boolean = isTerminalStage(session.stage);
  let taskDurationMs: number = 0;
  let transferDurationMs: number = 0;
  let averageSpeedBps: number = 0;
  if (terminal) {
    // 终态回落归档口径：任务耗时为创建 → 终结，传输耗时为首个字节进度 → 终结
    taskDurationMs = displayDurationMs(session.startedAt, session.finishedAt);
    transferDurationMs = displayDurationMs(session.transferStartedAt, session.finishedAt);
    averageSpeedBps = session.averageSpeedBps;
  } else {
    let now: number = Date.now();
    taskDurationMs = liveElapsedMs(session.startedAt, now);
    transferDurationMs = liveElapsedMs(session.transferStartedAt, now);
    if (transferDurationMs > 0 && session.bytesSent > 0) {
      averageSpeedBps = (session.bytesSent * 1000) / transferDurationMs;
    }
  }

  target.peerName = session.peer.displayName;
  target.peerFingerprint = session.peer.fingerprint ?? '';
  target.peerIp = session.peer.ip ?? '';
  target.peerDeviceType = session.peer.deviceType ?? '';
  target.peerDeviceModel = session.peer.badges.length > 0 ? session.peer.badges[0] : '';
  target.createdAt = createdAt;
  target.startedAt = startedAt;
  target.finishedAt = session.finishedAt;
  target.taskDurationMs = taskDurationMs;
  target.transferDurationMs = transferDurationMs;
  target.totalBytes = session.totalBytes;
  // 实时平均速度按显示节流写入（终态一律写归档值），避免随每个进度事件跳动
  if (terminal || syncAverageSpeed) {
    target.averageSpeedBps = averageSpeedBps;
  }
  target.peakSpeedBps = session.peakSpeedBps;
  target.errorMessage = session.errorMessage;
  target.errorCode = session.errorCode;
  target.localAlias = session.localAlias;
  target.localIp = session.localIp;
  target.localInterfaceName = session.localInterfaceName;
  target.protocolSessionId = session.protocolSessionId;
  target.sessionId = session.id;
}

/**
 * 按持久化历史条目原地更新详情信息（不替换实例），字段面与实时入口完全一致，
 * 保证实时态与历史态同口径：任务耗时按创建 → 终结推导，传输耗时与平均/峰值速度取归档值。
 */
function applyHistoryMeta(target: SessionDetailMeta, entry: SessionHistoryEntry): void {
  let createdAt: number = timelineTimeOf(entry.timeline, SessionEventKind.created);
  if (createdAt <= 0) {
    createdAt = entry.startedAt;
  }
  let startedAt: number = timelineTimeOf(entry.timeline, SessionEventKind.started);
  if (startedAt <= 0) {
    startedAt = entry.startedAt;
  }
  target.peerName = entry.peerName;
  target.peerFingerprint = entry.peerFingerprint;
  target.peerIp = entry.peerIp;
  target.peerDeviceType = entry.peerDeviceType;
  target.peerDeviceModel = entry.peerDeviceModel;
  target.createdAt = createdAt;
  target.startedAt = startedAt;
  target.finishedAt = entry.finishedAt;
  target.taskDurationMs = displayDurationMs(entry.startedAt, entry.finishedAt);
  target.transferDurationMs = entry.durationMs;
  target.totalBytes = entry.totalBytes;
  target.averageSpeedBps = entry.averageSpeedBps;
  target.peakSpeedBps = entry.peakSpeedBps;
  target.errorMessage = entry.errorMessage;
  target.errorCode = entry.errorCode;
  target.localAlias = entry.localAlias;
  target.localIp = entry.localIp;
  target.localInterfaceName = entry.localInterfaceName;
  target.protocolSessionId = entry.protocolSessionId;
  target.sessionId = entry.sessionId;
}

/** 历史逐文件条目 → 展示用会话文件（无实时字节进度）。 */
function historyFileToSessionFile(entry: SessionHistoryFileEntry): SessionFile {
  let file = new SessionFile();
  file.fileId = entry.fileId;
  file.fileName = entry.fileName;
  file.fileType = entry.fileType;
  file.totalBytes = entry.size;
  file.checksum = entry.checksum;
  // 透传归档时的磁盘路径：历史态内联预览按该路径读取内容，缺省为空串（按不可用降级）
  file.path = entry.path ?? '';
  file.stage = entry.stage;
  if (entry.stage === SessionFileStage.completed) {
    file.bytesSent = entry.size;
  }
  return file;
}

// 速度显示同步间隔（毫秒）
const DISPLAY_SYNC_INTERVAL: number = 1000;
// 详情页走时刷新间隔（毫秒）：任务/传输耗时随墙钟增长，等待确认等无事件阶段也须自行走时
const LIVE_TIMING_TICK_MS: number = 1000;

// 详情页文件清单的分页展示：首屏只建前若干行，用户点击「加载更多」再追加一批。
// 会话文件数量可达数百，全量建行会在进入页面时集中阻塞。
const DETAIL_FILES_INITIAL: number = 40;
const DETAIL_FILES_BATCH: number = 60;

/** 实时态每根聚合统计：一次遍历文件清单后供各行复用。 */
interface FolderRootStats {
  completed: number
  failed: number
  sent: number
}

@ObservedV2
export class SessionDetailViewModel {
  @Trace public session: TransferSession | undefined = undefined
  // 注册表内已无该会话时回退加载的持久化历史条目（只读摘要，无逐文件进度与时间线）
  @Trace public historyEntry: SessionHistoryEntry | undefined = undefined
  // 曾加载实时会话、该会话已离开注册表且无历史可回退时置位：确认/拒绝/取消等会话动作恒不可用
  // （指纹验证为对端安全信息动作，不随会话释放而禁用）
  @Trace public liveReleased: boolean = false
  @Trace public display: SessionDisplayDescriptor = emptyDisplayDescriptor()
  // 来源/发送方式标签（LocalSend / 互传 / 网页等），详情页设备卡徽标展示
  @Trace public sourceLabel: ResourceStr = ''
  @Trace public capabilities: SessionCapabilities = defaultCapabilities()
  @Trace public files: Array<SessionFile> = []
  // 文件夹聚合行：按根一条；刷新阶段整体替换，禁止在 build 中创建/修改可观察对象
  @Trace public folderRows: Array<SessionFile> = []
  // 每根失败数缓存：避免菜单构建时逐行遍历大清单；随 folderRows 在刷新阶段重建
  private folderFailedCounts: Map<string, number> = new Map<string, number>()
  @Trace public timeline: Array<SessionTimelineEvent> = []
  // 详情完整信息（实时会话与历史条目统一取数）
  @Trace public meta: SessionDetailMeta = emptySessionDetailMeta()
  // 历史条目的逐文件清单与时间线（会话回收后仍可读）
  @Trace public historyFiles: Array<SessionFile> = []
  @Trace public historyTimeline: Array<SessionTimelineEvent> = []
  // 内联预览文本（单文本文件时于刷新中按路径读取；渲染期不读盘）与「内容不可用」标记
  @Trace public previewText: string = ''
  @Trace public previewUnavailable: boolean = false
  // 内联预览文件超过预览阈值：截断预览前 128KB（与「内容不可用」区分，展示层挂截断说明）
  @Trace public previewOverLimit: boolean = false
  // 实时速度（B/s，0 表示不可用）与预计剩余秒数（-1 表示不可用）
  @Trace public speed: number = 0
  @Trace public etaSeconds: number = -1
  // 文件清单已渲染的行数：首屏只建前若干行，其余由用户点击「加载更多」继续追加，
  // 避免数百行一次性建树并同时发起图片解码（会长时间卡顿并触发内存压力）
  @Trace public visibleFileCount: number = DETAIL_FILES_INITIAL
  private sessionId: string = ''
  private subscribed: boolean = false
  private speedEstimator: SpeedEstimator = new SpeedEstimator()
  private lastSyncMs: number = 0
  // 实时平均速度的最近一次显示刷新时刻（与瞬时速度同为 1 秒显示节奏）
  private lastAverageSpeedSyncMs: number = 0
  // 走时刷新定时器（页面打开且会话未终结时运行；-1 表示未运行）
  private timingTimer: number = -1
  private changeCallback: () => void = (): void => {
  }

  /** 载入会话并订阅注册表变化。 */
  load(sessionId: string): void {
    this.sessionId = sessionId;
    // 载入新会话时复位「实时会话已释放」标记
    this.liveReleased = false;
    // 切换会话时复位速度采样与展示，避免残留前一会话的速度/剩余时间
    this.speedEstimator.reset();
    this.speed = 0;
    this.etaSeconds = -1;
    this.lastSyncMs = 0;
    this.lastAverageSpeedSyncMs = 0;
    // 切换会话时复位完整信息与历史快照，避免残留上一会话数据
    this.meta = emptySessionDetailMeta();
    this.historyFiles = [];
    this.historyTimeline = [];
    this.folderRows = [];
    this.folderFailedCounts = new Map<string, number>();
    this.previewText = '';
    this.previewUnavailable = false;
    this.previewOverLimit = false;
    this.sourceLabel = '';
    this.visibleFileCount = DETAIL_FILES_INITIAL;
    if (!this.subscribed) {
      this.changeCallback = (): void => {
        this.refresh();
      };
      subscribeSessions(this.changeCallback);
      this.subscribed = true;
    }
    this.refresh();
    // 任务/传输耗时随墙钟增长：页面打开期间自行走时，不依赖进度事件
    this.startTimingTicker();
  }

  /** 卸载清理：停止走时刷新并退订会话变化通知。 */
  unload(): void {
    this.stopTimingTicker();
    if (this.subscribed) {
      unsubscribeSessions(this.changeCallback);
      this.subscribed = false;
    }
  }

  /**
   * 启动走时刷新：任务耗时/传输耗时是「当前时刻 − 起点」的实时值，
   * 而其余字段只在会话变更通知时刷新——等待确认、建链等无事件阶段会让耗时不走。
   * 故页面打开期间按固定间隔只重算这两个展示值；会话终结或离开注册表即停止。
   */
  private startTimingTicker(): void {
    this.stopTimingTicker();
    let session = this.session;
    if (session === undefined || isTerminalStage(session.stage)) {
      return;
    }
    this.timingTimer = setInterval((): void => {
      this.tickTiming();
    }, LIVE_TIMING_TICK_MS);
  }

  private stopTimingTicker(): void {
    if (this.timingTimer >= 0) {
      clearInterval(this.timingTimer);
      this.timingTimer = -1;
    }
  }

  /** 走时刷新：只重算随墙钟变化的展示值（耗时与实时平均速度），不重读历史/预览内容。 */
  private tickTiming(): void {
    let session = this.session;
    if (session === undefined || this.liveReleased || isTerminalStage(session.stage)) {
      this.stopTimingTicker();
      return;
    }
    // 走时刷新固定 1 秒一次，与平均速度的显示节奏一致，同时推进该节奏的时间基准
    let now: number = Date.now();
    this.lastAverageSpeedSyncMs = now;
    applyLiveMeta(this.meta, session, true);
    // 进度停滞超过过期阈值时清空瞬时速度与预计剩余时间，避免沿用陈旧值
    if (this.speedEstimator.isStale(now, SPEED_STALE_MS)) {
      this.speed = 0;
      this.etaSeconds = -1;
    }
  }

  /** 会话（实时或历史摘要）是否已加载。 */
  isLoaded(): boolean {
    return this.session !== undefined || this.historyEntry !== undefined;
  }

  /** 是否为历史台账只读摘要（注册表内已无该会话，无逐文件进度与时间线）。 */
  isReadOnly(): boolean {
    return this.historyEntry !== undefined;
  }

  /** 当前统一状态（实时会话取展示口径，历史条目取结果映射）。 */
  currentStage(): SessionStage {
    return this.session !== undefined ? displayStageOf(this.session) : this.historyStage();
  }

  /** 是否为发送方向（实时会话取数据流向；历史条目取归档的数据流向）。 */
  isOutbound(): boolean {
    if (this.session !== undefined) {
      return this.session.dataFlow === SessionDataFlow.outbound;
    }
    return this.historyEntry !== undefined && this.historyEntry.dataFlow === SessionDataFlow.outbound;
  }

  /** 当前展示的逐文件清单（实时会话或历史条目）。 */
  detailFiles(): Array<SessionFile> {
    return this.session !== undefined ? this.files : this.historyFiles;
  }

  /** 统计逐文件清单中位于指定文件夹前缀下、处于指定阶段的文件数。 */
  private countFilesByStageUnderPrefix(prefix: string, stage: SessionFileStage): number {
    let files: Array<SessionFile> = this.detailFiles();
    let count: number = 0;
    for (let i = 0; i < files.length; i++) {
      if (files[i].fileName.startsWith(prefix) && files[i].stage === stage) {
        count++;
      }
    }
    return count;
  }

  /** 构建逐文件清单中位于指定文件夹前缀下的失败文件名单。 */
  private failedFilesUnderPrefix(prefix: string, reason: string): Array<SessionHistoryFailure> {
    let result: Array<SessionHistoryFailure> = [];
    let files: Array<SessionFile> = this.detailFiles();
    for (let i = 0; i < files.length; i++) {
      if (files[i].fileName.startsWith(prefix) && files[i].stage === SessionFileStage.failed) {
        result.push({ fileName: files[i].fileName, reason: reason });
      }
    }
    return result;
  }

  /** 当前展示的文件数：历史摘要条目以归档的 fileCount 为准（files 可能为空）。 */
  fileCount(): number {
    if (this.session !== undefined) {
      return displayFileCount(this.session);
    }
    if (this.historyEntry !== undefined) {
      return this.historyEntry.fileCount;
    }
    return this.historyFiles.length;
  }

  /**
   * 历史摘要条目是否省略了逐文件明细，且文件区块当前无行可展示。
   * 文件数超过摘要阈值的普通批次不保留逐文件清单，详情页据此给出说明，避免文件区块空白。
   */
  isFileDetailOmitted(): boolean {
    return this.historyEntry !== undefined && this.historyEntry.detailOmitted === true &&
      this.detailFilesForDisplay().length === 0;
  }

  /** 是否为文件夹摘要会话（实时或历史）。 */
  isFolderSession(): boolean {
    if (this.session !== undefined) {
      return this.session.contentKind === SessionContentKind.folder;
    }
    return this.historyEntry !== undefined &&
      this.historyEntry.contentKind === SessionContentKind.folder;
  }

  /** 文件夹摘要（实时或历史）；非文件夹返回 undefined。 */
  folderInfo(): SessionFolderInfo | undefined {
    if (this.session !== undefined) {
      return this.session.folder;
    }
    return this.historyEntry !== undefined ? this.historyEntry.folder : undefined;
  }

  /** 同批次是否还包含不属于文件夹的独立文件。 */
  folderHasLooseFiles(): boolean {
    let info: SessionFolderInfo | undefined = this.folderInfo();
    return info !== undefined && info.looseFileCount !== undefined && info.looseFileCount > 0;
  }

  /** 文件夹批次中的独立文件（文件名不含 '/'）；普通批次返回空数组。 */
  private looseFolderFiles(): Array<SessionFile> {
    let result: Array<SessionFile> = [];
    if (!this.folderHasLooseFiles()) {
      return result;
    }
    let files: Array<SessionFile> = this.detailFiles();
    for (let i = 0; i < files.length; i++) {
      if (files[i].fileName.indexOf('/') < 0) {
        result.push(files[i]);
      }
    }
    return result;
  }

  /**
   * 刷新文件夹聚合行：每个根一条，与普通文件行同一视觉结构。
   * 只在刷新阶段构建并整体替换，不能在 build 中调用（会写 @Trace 字段并触发渲染重入）。
   */
  private updateFolderDisplayRows(): void {
    this.folderFailedCounts = new Map<string, number>();
    let info: SessionFolderInfo | undefined = this.folderInfo();
    if (info === undefined) {
      this.folderRows = [];
      return;
    }
    // 复用同 fileId 的行对象：进度更新只改 @Trace 字段，避免 Repeat 同键换对象后仍显示旧状态
    let previous: Map<string, SessionFile> = new Map<string, SessionFile>();
    for (let i = 0; i < this.folderRows.length; i++) {
      previous.set(this.folderRows[i].fileId, this.folderRows[i]);
    }
    let roots: Array<SessionFolderRoot> | undefined = info.roots;
    let rows: Array<SessionFile> = [];
    // 实时态一次遍历文件清单，按根名聚合，避免每个根各扫一遍全部文件
    let stats: Map<string, FolderRootStats> = new Map<string, FolderRootStats>();
    if (this.session !== undefined) {
      for (let i = 0; i < this.files.length; i++) {
        let item: SessionFile = this.files[i];
        let slash: number = item.fileName.indexOf('/');
        if (slash <= 0) {
          continue;
        }
        let rootName: string = item.fileName.substring(0, slash);
        let rootStats: FolderRootStats | undefined = stats.get(rootName);
        if (rootStats === undefined) {
          rootStats = { completed: 0, failed: 0, sent: 0 };
          stats.set(rootName, rootStats);
        }
        rootStats.sent += item.bytesSent;
        if (item.stage === SessionFileStage.completed) {
          rootStats.completed += 1;
        } else if (item.stage === SessionFileStage.failed) {
          rootStats.failed += 1;
        }
      }
    }
    if (roots === undefined || roots.length === 0) {
      // 旧摘要没有根列表：保留单行只读展示，不做每根补算
      let legacyId: string = 'folder:legacy:' + info.name + ':' + info.rootCount;
      rows.push(this.buildLegacyFolderRow(info, legacyId, previous.get(legacyId)));
    } else {
      for (let i = 0; i < roots.length; i++) {
        let rowId: string = 'folder:' + roots[i].name;
        rows.push(this.buildRootFolderRow(roots[i], rowId, previous.get(rowId), stats.get(roots[i].name)));
      }
    }
    this.folderRows = rows;
  }

  /** 旧摘要单行：按整体摘要与归档计数汇总，不区分根。 */
  private buildLegacyFolderRow(info: SessionFolderInfo, rowId: string,
    cached?: SessionFile): SessionFile {
    let file: SessionFile = cached !== undefined ? cached : new SessionFile();
    file.fileId = rowId;
    file.fileName = info.name;
    file.fileType = 'folder';
    file.totalBytes = info.totalBytes;
    file.folderFileCount = info.fileCount;
    file.path = info.path;
    let completed: number = 0;
    let sent: number = 0;
    let folderFiles: number = 0;
    let source: Array<SessionFile> = this.detailFiles();
    for (let i = 0; i < source.length; i++) {
      let item: SessionFile = source[i];
      if (item.fileName.indexOf('/') < 0) {
        continue;
      }
      folderFiles++;
      sent += item.bytesSent;
      if (item.stage === SessionFileStage.completed) {
        completed++;
      }
    }
    if (folderFiles === 0) {
      // 历史摘要不保留文件夹内逐文件：按归档计数与文件数折算
      completed = Math.min(this.completedCount(), info.fileCount);
      sent = info.fileCount > 0 ? (info.totalBytes * completed) / info.fileCount : 0;
      if (this.historyEntry !== undefined && this.historyEntry.outcome === SessionHistoryOutcome.succeeded) {
        sent = info.totalBytes;
      }
    }
    file.bytesSent = Math.min(sent, info.totalBytes);
    file.stage = this.resolveFolderStage(this.currentStage(), completed, info.fileCount, file.bytesSent);
    return file;
  }

  /** 单个根文件夹行：实时读一次遍历的聚合结果，历史读归档计数。 */
  private buildRootFolderRow(root: SessionFolderRoot, rowId: string,
    cached?: SessionFile, rootStats?: FolderRootStats): SessionFile {
    let file: SessionFile = cached !== undefined ? cached : new SessionFile();
    file.fileId = rowId;
    file.fileName = root.name;
    file.fileType = 'folder';
    file.totalBytes = root.totalBytes;
    file.folderFileCount = root.fileCount;
    file.path = root.path;
    let completed: number = 0;
    let failed: number = 0;
    let sent: number = 0;
    if (this.session !== undefined) {
      if (rootStats !== undefined) {
        completed = rootStats.completed;
        failed = rootStats.failed;
        sent = rootStats.sent;
      }
    } else if (this.historyEntry !== undefined) {
      // 旧条目缺根级 v6 归档计数时回退逐文件清单；显式存在的 0 仍优先
      let prefix: string = root.name + '/';
      completed = root.completedCount ??
        this.countFilesByStageUnderPrefix(prefix, SessionFileStage.completed);
      if (root.failedCount !== undefined) {
        failed = root.failedCount;
      } else if (this.historyEntry.failedFiles !== undefined) {
        let archivedFailed: Array<SessionHistoryFailure> = this.historyEntry.failedFiles;
        let archivedCount: number = 0;
        for (let i = 0; i < archivedFailed.length; i++) {
          if (archivedFailed[i].fileName.startsWith(prefix)) {
            archivedCount++;
          }
        }
        failed = archivedCount;
      } else {
        failed = this.countFilesByStageUnderPrefix(prefix, SessionFileStage.failed);
      }
      sent = root.fileCount > 0 ? (root.totalBytes * completed) / root.fileCount : 0;
      if (this.historyEntry.outcome === SessionHistoryOutcome.succeeded) {
        sent = root.totalBytes;
      }
    }
    file.bytesSent = Math.min(sent, root.totalBytes);
    file.stage = this.resolveFolderStage(this.currentStage(), completed, root.fileCount, file.bytesSent);
    this.folderFailedCounts.set(file.fileId, failed);
    return file;
  }

  /** 文件夹行状态：整体结果优先，部分完成按部分失败展示。 */
  private resolveFolderStage(overall: SessionStage, completed: number, total: number,
    sent: number): SessionFileStage {
    if (overall === SessionStage.succeeded) {
      return SessionFileStage.completed;
    }
    if (overall === SessionStage.cancelled || overall === SessionStage.declined) {
      return SessionFileStage.cancelled;
    }
    if (overall === SessionStage.partiallyFailed || overall === SessionStage.failed) {
      if (total > 0 && completed >= total) {
        return SessionFileStage.completed;
      }
      if (completed > 0) {
        return SessionFileStage.partiallyFailed;
      }
      return SessionFileStage.failed;
    }
    if (total > 0 && completed >= total) {
      return SessionFileStage.completed;
    }
    if (sent > 0) {
      return SessionFileStage.transferring;
    }
    return SessionFileStage.waiting;
  }

  /** 文件清单实际展示的完整集合：每根文件夹行 + 混合批次中的独立文件。 */
  private displaySourceFiles(): Array<SessionFile> {
    if (this.folderRows.length > 0) {
      let result: Array<SessionFile> = this.folderRows.slice();
      if (!this.folderHasLooseFiles()) {
        return result;
      }
      let looseFiles: Array<SessionFile> = this.looseFolderFiles();
      for (let i = 0; i < looseFiles.length; i++) {
        result.push(looseFiles[i]);
      }
      return result;
    }
    return this.detailFiles();
  }

  /** 摘要完成/失败数：历史优先读取归档值，实时从逐文件状态统计。 */
  completedCount(): number {
    if (this.historyEntry !== undefined && this.historyEntry.completedCount !== undefined) {
      return this.historyEntry.completedCount;
    }
    let count: number = 0;
    let files: Array<SessionFile> = this.detailFiles();
    for (let i = 0; i < files.length; i++) {
      if (files[i].stage === SessionFileStage.completed) {
        count++;
      }
    }
    return count;
  }

  failedCount(): number {
    if (this.historyEntry !== undefined && this.historyEntry.failedCount !== undefined) {
      return this.historyEntry.failedCount;
    }
    let count: number = 0;
    let files: Array<SessionFile> = this.detailFiles();
    for (let i = 0; i < files.length; i++) {
      if (files[i].stage === SessionFileStage.failed) {
        count++;
      }
    }
    return count;
  }

  failedFiles(): Array<SessionHistoryFailure> {
    if (this.historyEntry !== undefined && this.historyEntry.failedFiles !== undefined) {
      return this.historyEntry.failedFiles;
    }
    // 按逐文件失败状态构建，原因取当前会话或历史条目的错误信息
    let result: Array<SessionHistoryFailure> = [];
    let reason: string = '';
    if (this.session !== undefined) {
      reason = this.session.errorMessage;
    } else if (this.historyEntry !== undefined) {
      reason = this.historyEntry.errorMessage;
    }
    let files: Array<SessionFile> = this.detailFiles();
    for (let i = 0; i < files.length; i++) {
      if (files[i].stage === SessionFileStage.failed) {
        result.push({ fileName: files[i].fileName, reason: reason });
      }
    }
    return result;
  }

  /** 某根文件夹行的失败数：历史优先读该根归档计数，旧摘要回退全量。 */
  failedCountForFolder(file: SessionFile): number {
    let info: SessionFolderInfo | undefined = this.folderInfo();
    if (info === undefined || info.roots === undefined || file.fileName.length === 0) {
      return this.failedCount();
    }
    let cached: number | undefined = this.folderFailedCounts.get(file.fileId);
    if (cached !== undefined) {
      return cached;
    }
    if (this.session !== undefined) {
      let prefix: string = file.fileName + '/';
      return this.countFilesByStageUnderPrefix(prefix, SessionFileStage.failed);
    }
    if (this.historyEntry !== undefined) {
      for (let i = 0; i < info.roots.length; i++) {
        if (info.roots[i].name === file.fileName &&
          info.roots[i].failedCount !== undefined) {
          return info.roots[i].failedCount ?? 0;
        }
      }
      let prefix: string = file.fileName + '/';
      if (this.historyEntry.failedFiles !== undefined) {
        let failed: Array<SessionHistoryFailure> = this.historyEntry.failedFiles;
        let count: number = 0;
        for (let i = 0; i < failed.length; i++) {
          if (failed[i].fileName.startsWith(prefix)) {
            count++;
          }
        }
        return count;
      }
      return this.countFilesByStageUnderPrefix(prefix, SessionFileStage.failed);
    }
    return 0;
  }

  /** 某根文件夹行的失败名单；历史名单可能截断，展示时以 failedCountForFolder 为准。 */
  failedFilesForFolder(file: SessionFile): Array<SessionHistoryFailure> {
    let info: SessionFolderInfo | undefined = this.folderInfo();
    if (info === undefined || info.roots === undefined || file.fileName.length === 0) {
      return this.failedFiles();
    }
    let result: Array<SessionHistoryFailure> = [];
    let prefix: string = file.fileName + '/';
    if (this.session !== undefined) {
      let reason: string = this.session.errorMessage;
      let files: Array<SessionFile> = this.detailFiles();
      for (let i = 0; i < files.length; i++) {
        if (files[i].fileName.startsWith(prefix) &&
          files[i].stage === SessionFileStage.failed) {
          result.push({ fileName: files[i].fileName, reason: reason });
        }
      }
      return result;
    }
    if (this.historyEntry !== undefined) {
      if (this.historyEntry.failedFiles !== undefined) {
        let failed: Array<SessionHistoryFailure> = this.historyEntry.failedFiles;
        for (let i = 0; i < failed.length; i++) {
          if (failed[i].fileName.startsWith(prefix)) {
            result.push(failed[i]);
          }
        }
        return result;
      }
      // 旧条目缺顶层失败名单时回退逐文件清单，原因取历史条目错误信息
      return this.failedFilesUnderPrefix(prefix, this.historyEntry.errorMessage);
    }
    return result;
  }

  /**
   * 文件清单的当前展示切片：只返回前 visibleFileCount 行（分页展示）。
   * 完整清单仍由 detailFiles() 提供（预览判定、总数统计等口径不受影响）。
   */
  detailFilesForDisplay(): Array<SessionFile> {
    let files: Array<SessionFile> = this.displaySourceFiles();
    if (files.length <= this.visibleFileCount) {
      return files;
    }
    return files.slice(0, this.visibleFileCount);
  }

  /** 是否还有未展示的文件行（供文件清单底部「加载更多」入口判定）。 */
  hasMoreDetailFiles(): boolean {
    return this.visibleFileCount < this.displaySourceFiles().length;
  }

  /** 未展示的文件行数。 */
  remainingDetailFiles(): number {
    let remaining: number = this.displaySourceFiles().length - this.visibleFileCount;
    return remaining > 0 ? remaining : 0;
  }

  /** 追加一批文件行（用户点击「加载更多」触发；一次只加一屏左右，控制建行与解码开销）。 */
  loadMoreDetailFiles(): void {
    let total: number = this.displaySourceFiles().length;
    let next: number = this.visibleFileCount + DETAIL_FILES_BATCH;
    this.visibleFileCount = next > total ? total : next;
  }

  /** 当前展示的时间线（实时会话或历史条目）。 */
  detailTimeline(): Array<SessionTimelineEvent> {
    return this.session !== undefined ? this.timeline : this.historyTimeline;
  }

  /** 从注册表重新读取会话/文件/时间线/描述符，并同步速度显示。 */
  refresh(): void {
    let session = getSession(this.sessionId);
    if (session === undefined) {
      if (this.session !== undefined) {
        // 会话已离开注册表（可见窗口结束被回收）：优先回退历史只读摘要；
        // 历史也不可得（如用户清空历史）时保留最后快照并禁用全部动作，避免「可点但无响应」
        this.loadHistoryEntry();
        if (this.historyEntry !== undefined) {
          this.session = undefined;
          this.files = [];
          this.liveReleased = false;
          // 历史条目加载时 this.session 仍指向实时会话，需切换后重建每根文件夹行
          this.updateFolderDisplayRows();
        } else {
          this.liveReleased = true;
        }
        return;
      }
      if (this.historyEntry === undefined) {
        // 从未加载到会话：按历史条目标识加载只读摘要（终态可见窗口结束后的入口）
        this.loadHistoryEntry();
      }
      return;
    }
    this.liveReleased = false;
    this.historyEntry = undefined;
    this.session = session;
    // 文件夹聚合行由逐文件状态即时汇总，必须让清单数据源随进度产生新引用；
    // 普通会话沿用同一数组，由条目自身的 @Trace 字段驱动刷新。
    this.files = session.contentKind === SessionContentKind.folder ?
      session.files.slice() : session.files;
    this.timeline = session.timeline;
    this.updateFolderDisplayRows();
    // 原地更新同一详情信息实例：子组件持有的对象不变，`@Trace` 字段变化即驱动界面刷新。
    // 实时平均速度与瞬时速度同为 1 秒显示节奏，避免进度事件密集时数值持续跳动
    let now: number = Date.now();
    let syncAverageSpeed: boolean = now - this.lastAverageSpeedSyncMs >= DISPLAY_SYNC_INTERVAL;
    if (syncAverageSpeed) {
      this.lastAverageSpeedSyncMs = now;
    }
    applyLiveMeta(this.meta, session, syncAverageSpeed);
    this.capabilities = getSessionCapabilities(session);
    let adapter = getAdapter(session.protocolKey);
    this.display = adapter !== undefined ? adapter.getDisplayDescriptor(session.id) : emptyDisplayDescriptor();
    this.sourceLabel = sourceLabelForSession(session.protocolKey, session.peer.deviceType ?? '');
    this.syncSpeed(session);
    this.refreshPreviewContent();
  }

  /** 从持久化历史条目加载只读摘要（对端/方向/来源协议/结果/时间等由条目提供）。 */
  private loadHistoryEntry(): void {
    let entries: Array<SessionHistoryEntry> = getHistory();
    let entry: SessionHistoryEntry | undefined = undefined;
    for (let i = 0; i < entries.length; i++) {
      if (entries[i].sessionId === this.sessionId) {
        entry = entries[i];
        break;
      }
    }
    if (entry === undefined) {
      // 结构化诊断：该标识在历史台账中解析不到（条目已被清除，或从未归档）。
      // 不改动既有展示降级逻辑（保留最后快照并禁用动作）。
      logger.warn(`历史条目解析失败 会话标识=${this.sessionId} 历史条数=${entries.length}`);
      return;
    }
    this.historyEntry = entry;
    // 与会话被回收前的实时口径共用同一实例：切换为归档口径时不出现「先有值又退回占位符」的跳变
    applyHistoryMeta(this.meta, entry);
    let historyFiles: Array<SessionFile> = [];
    for (let i = 0; i < entry.files.length; i++) {
      historyFiles.push(historyFileToSessionFile(entry.files[i]));
    }
    this.historyFiles = historyFiles;
    this.historyTimeline = entry.timeline;
    this.updateFolderDisplayRows();
    let display: SessionDisplayDescriptor = emptyDisplayDescriptor();
    display.peerTitle = entry.peerName;
    display.peerSubtitle = '';
    // 设备类型取归档值（不再硬编码 'mobile'）：保证历史态设备图标与进行中一致
    display.deviceType = entry.peerDeviceType;
    let archivedBrandId: number = entry.peerMtaBrandId !== undefined ? entry.peerMtaBrandId : -1;
    let archivedBrandName: string = '';
    if (entry.protocolKey.startsWith('mta-')) {
      // 旧归档记录缺品牌（-1/undefined）时按收藏记录回填，避免历史任务详情一直显示第三方图标；
      // 收藏记录含完整/短发送者 ID 匹配能力，找不到则保持未知
      if (archivedBrandId < 0) {
        let favorite = findMtaFavoriteBySenderId(entry.peerFingerprint);
        if (favorite !== undefined && favorite.mtaBrandId !== undefined && favorite.mtaBrandId >= 0) {
          archivedBrandId = favorite.mtaBrandId;
        }
      }
      if (archivedBrandId >= 0) {
        archivedBrandName = mtaBrandBadgeText(resolveMtaBrandName(archivedBrandId));
      }
    }
    // 设备型号/品牌徽标与实时态同源：MTA 用品牌名，LocalSend 用型号；空串时不加空徽标
    display.badges = entry.peerDeviceModel.length > 0 ? [entry.peerDeviceModel] :
      (archivedBrandName.length > 0 ? [archivedBrandName] : []);
    // 透传归档的 MTA 品牌标识（旧记录由收藏回填），保证 MTA 设备图标结束后不变
    display.mtaBrandId = archivedBrandId >= 0 ? archivedBrandId : entry.peerMtaBrandId;
    display.directionLabel = directionLabelFor(entry.dataFlow);
    display.supportsTextPreview = false;
    this.display = display;
    this.sourceLabel = sourceLabelForSession(entry.protocolKey, entry.peerDeviceType);
    this.capabilities = defaultCapabilities();
    this.speed = 0;
    this.etaSeconds = -1;
    // 历史态预览按逐文件路径读取（与实时态同规则）
    this.refreshPreviewContent();
  }

  /** 历史条目的统一状态（供详情状态徽标复用同一套文案/配色）。 */
  historyStage(): SessionStage {
    return this.historyEntry !== undefined ? stageForOutcome(this.historyEntry.outcome) : SessionStage.succeeded;
  }

  private syncSpeed(session: TransferSession): void {
    if (isTerminalStage(session.stage) || !session.capabilities.hasByteProgress) {
      this.speed = 0;
      this.etaSeconds = -1;
      return;
    }
    let now: number = Date.now();
    this.speedEstimator.update(session.bytesSent, now);
    if (now - this.lastSyncMs < DISPLAY_SYNC_INTERVAL) {
      return;
    }
    this.lastSyncMs = now;
    let speed: number = this.speedEstimator.getSpeed();
    if (speed <= 0 || this.speedEstimator.isStale(now, SPEED_STALE_MS)) {
      this.speed = 0;
      this.etaSeconds = -1;
    } else {
      this.speed = speed;
      this.etaSeconds = this.speedEstimator.etaSeconds(session.totalBytes, session.bytesSent);
    }
  }

  // ── 动作可用性（与任务列表行共用统一动作规则；不可用动作不展示为可执行） ──

  canConfirm(): boolean {
    if (this.liveReleased || this.session === undefined) {
      return false;
    }
    return resolveSessionActions(this.session.stage, this.capabilities).canConfirm;
  }

  canDecline(): boolean {
    if (this.liveReleased || this.session === undefined) {
      return false;
    }
    // 与确认动作同源：仅当适配器声明需要确认且处于待确认态时可拒绝
    return resolveSessionActions(this.session.stage, this.capabilities).canDecline;
  }

  canCancel(): boolean {
    if (this.liveReleased || this.session === undefined) {
      return false;
    }
    return resolveSessionActions(this.session.stage, this.capabilities).canCancel;
  }

  canVerify(): boolean {
    return this.session !== undefined && this.capabilities.hasVerify &&
      this.session.peer.fingerprint !== undefined && (this.session.peer.fingerprint ?? '').length > 0;
  }

  /**
   * 对端在接收确认阶段提供的预览图路径（目前仅 MTA 缩略图；空串表示无预览）。
   * 历史条目不含该信息，按无预览处理。
   */
  peerPreviewPath(): string {
    let session = this.session;
    if (session === undefined) {
      return '';
    }
    return session.peer.previewImagePath ?? '';
  }

  hasByteProgress(): boolean {
    if (!this.capabilities.hasByteProgress || this.session === undefined) {
      return false;
    }
    // 准备态以准备进度判定（分母为 prepTotalBytes），其余维持传输口径
    return this.session.totalBytes > 0 || isPreparing(this.session);
  }

  /** 是否处于准备态（校验和计算中）。 */
  isPreparingState(): boolean {
    return this.session !== undefined && isPreparing(this.session);
  }

  /** 是否为文本消息会话（展示描述符携带可复制的文本内容）。 */
  hasTextPreview(): boolean {
    return isTextSessionDescriptor(this.display);
  }

  /**
   * 会话是否应按「文本消息」呈现（区别于文件选择器选中的 .txt 等文本文件）。
   * 实时态取会话显式标记（适配器创建时声明）并兼容描述符携带的文本内容；
   * 历史态取归档标记；旧历史条目无标记时回退到应用私有文本目录路径判据。
   */
  isTextMessageContent(): boolean {
    if (this.session !== undefined) {
      return this.session.textMessage || this.hasTextPreview();
    }
    if (this.historyEntry !== undefined) {
      if (this.historyEntry.textMessage === true) {
        return true;
      }
      // 兼容旧版本误写的 false：应用私有文本目录只存文本消息，按路径兜底识别；
      // 普通 .txt 文件位于 Download 或用户选择器路径，不会命中该目录。
      let files = this.detailFiles();
      return files.length === 1 && isTextFile(files[0].fileType, files[0].fileName) &&
        this.isSandboxTextFile(files[0]);
    }
    return this.hasTextPreview();
  }

  /**
   * 是否为「对端发来的文本消息」会话。
   *
   * 关闭/复制两个动作的语义是「收到一条文本」：关闭＝直接接受、复制＝复制后接受。
   * 本机外发方向（如浏览器下载本机分享的文本）复用同一份文本预览时，不适用该动作组合，
   * 否则待确认阶段没有可用的确认入口，且「关闭」会被误当成收起页面而实际放行传输。
   */
  isTextMessageSession(): boolean {
    return this.hasTextPreview() && this.session !== undefined &&
      this.session.dataFlow === SessionDataFlow.inbound;
  }

  /**
   * 当前预览模式（实时态与历史态同规则）。
   * 「恰好一个文本类文件」只说明具备内联预览的形状；只有会话本身是手动输入的文本消息时
   * 才内联展示正文。文件选择器选中的 .txt 等文本文件按普通文件清单呈现（仍可点击预览），
   * 避免被误标为「来自某设备的文本」。
   */
  previewMode(): SessionPreviewMode {
    if (this.isFolderSession()) {
      return SessionPreviewMode.list;
    }
    let files = this.detailFiles();
    if (decidePreviewMode(files) !== SessionPreviewMode.inline) {
      return SessionPreviewMode.list;
    }
    return this.isTextMessageContent() ? SessionPreviewMode.inline : SessionPreviewMode.list;
  }

  /** 是否为内联文本预览（会话仅一个文本类文件且为文本消息）。 */
  isInlinePreview(): boolean {
    return this.previewMode() === SessionPreviewMode.inline;
  }

  /** 某条目是否为文本类文件（多文件时提供点击预览入口）。 */
  isTextFileEntry(file: SessionFile): boolean {
    return isTextFile(file.fileType, file.fileName);
  }

  /** 待确认且达到大文件阈值时提示风险（纯展示，不拦截确认；覆盖各协议接收路径）。 */
  needsLargeFileHint(): boolean {
    if (!this.canConfirm() || this.session === undefined) {
      return false;
    }
    return isLargeTransfer(this.session.totalBytes);
  }

  /**
   * 某条目是否为应用私有文本（收发文本落盘目录内的文件）：私有目录无文件管理器可导航位置，
   * 故「打开所在位置」无合理语义，由菜单层置灰；「用其他应用打开」走应用文件分享机制（隐式 Want +
   * 只读 URI 授权，沙箱自有文件属可分享目录），不受影响。
   */
  isSandboxTextFile(file: SessionFile): boolean {
    if (file.path.length === 0) {
      return false;
    }
    let sendDir: string = sendTextDir();
    if (sendDir.length > 0 && file.path.startsWith(sendDir)) {
      return true;
    }
    let recvDir: string = recvTextDir();
    return recvDir.length > 0 && file.path.startsWith(recvDir);
  }

  /** 文件是否已保存到相册（同一路径取接收历史最新状态；不做相册副本存在性检测）。 */
  isSavedToGallery(file: SessionFile): boolean {
    return isPathSavedToGallery(file.path);
  }

  /** 标记文件已保存到相册：按路径回写接收历史，使任务详情与接收历史两处状态同源。 */
  markSavedToGallery(file: SessionFile): void {
    updateGallerySavedStatusByPath(file.path, true);
  }

  /** 按需读取某文件的文本内容（多文件时的点击预览）；失败返回 undefined 表示不可用。 */
  readFileText(file: SessionFile): string | undefined {
    // 预览场景传入阈值作为读取上限，与可预览性判定同源，避免多读
    return readTextOfLocation(file.path, TEXT_PREVIEW_READ_MAX_BYTES);
  }

  /**
   * 刷新内联预览内容：仅内联模式时按路径读取（数据变更时执行一次，渲染期不读盘）；
   * 超过预览阈值时读取前 128KB 截断预览并置位截断标记（读取失败不回退描述符全文，
   * 其体积不受限，会击穿阈值的性能意图）；未超阈值但读取失败时回退展示描述符携带的文本，
   * 仍不可用则标记为不可用。
   */
  private refreshPreviewContent(): void {
    this.previewText = '';
    this.previewUnavailable = false;
    this.previewOverLimit = false;
    if (!this.isInlinePreview()) {
      return;
    }
    let file = this.detailFiles()[0];
    let verdict: TextPreviewVerdict =
      decideTextPreview(isTextFile(file.fileType, file.fileName), file.path, file.totalBytes);
    if (verdict === TextPreviewVerdict.overLimit) {
      // 超阈值截断预览：读取量与渲染量均不超过阈值，不引入新的性能风险
      let content = readTextOfLocation(file.path, TEXT_PREVIEW_READ_MAX_BYTES);
      if (content !== undefined) {
        this.previewText = content;
        this.previewOverLimit = true;
        return;
      }
      this.previewUnavailable = true;
      return;
    }
    if (verdict === TextPreviewVerdict.previewable) {
      let content = readTextOfLocation(file.path, TEXT_PREVIEW_READ_MAX_BYTES);
      if (content !== undefined) {
        this.previewText = content;
        return;
      }
    }
    let fallback = this.display.textPreview;
    if (fallback !== undefined && fallback.length > 0) {
      this.previewText = fallback;
      return;
    }
    this.previewUnavailable = true;
  }

  /** 会话文本内容：优先内联预览读到的内容，其次展示描述符携带的文本（无文本时为空串）。 */
  textPreview(): string {
    if (this.previewText.length > 0) {
      return this.previewText;
    }
    let text = this.display.textPreview;
    return text !== undefined ? text : '';
  }

  /**
   * 可复制的会话文本（文件优先、描述符兜底）与是否截断：
   * 落盘路径可得时读文件本身（缺省 200KB 上限，与多文件清单/接收历史同口径），超限截断并置位；
   * 无路径（待确认预预览等）时回退描述符携带的文本。显示仍以 128KB 内联预览为准，两档分工不变。
   */
  copyableTextMessage(): CopyableTextMessage {
    let files = this.detailFiles();
    if (files.length > 0 && files[0].path.length > 0) {
      let content = readTextOfLocation(files[0].path);
      if (content !== undefined) {
        let result: CopyableTextMessage = {
          text: content, truncated: files[0].totalBytes > TEXT_READ_MAX_BYTES
        };
        return result;
      }
    }
    let fallback = this.display.textPreview;
    let result: CopyableTextMessage = { text: fallback ?? '', truncated: false };
    return result;
  }

  /** 会话整体进度百分比（准备态取准备进度口径）。 */
  percent(): number {
    if (this.session === undefined) {
      return 0;
    }
    if (isPreparing(this.session)) {
      if (this.session.prepTotalBytes <= 0) {
        return 0;
      }
      let prepPct: number = (this.session.prepBytes * 100) / this.session.prepTotalBytes;
      return prepPct > 100 ? 100 : prepPct;
    }
    if (this.session.totalBytes <= 0) {
      return 0;
    }
    let pct: number = (this.session.bytesSent * 100) / this.session.totalBytes;
    return pct > 100 ? 100 : pct;
  }

  peerFingerprint(): string {
    return this.session !== undefined ? (this.session.peer.fingerprint ?? '') : '';
  }

  // ── 动作 ──

  confirm(): void {
    confirmSession(this.sessionId);
  }

  decline(): void {
    declineSession(this.sessionId);
  }

  /** 取消（独立显式操作；页面返回不触发）。 */
  cancelTransfer(): void {
    logger.debug('取消任务 ' + this.sessionId);
    registryCancel(this.sessionId);
  }
}
