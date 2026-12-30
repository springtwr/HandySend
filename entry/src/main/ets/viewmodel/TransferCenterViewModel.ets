/**
 * TransferCenterViewModel.ets — 任务视图模型
 *
 * 从统一注册表读取全部会话与任务历史，合并为**单一「会话」列表**：
 * - 进行中 / 待确认 / 终态可见窗口内会话与持久化历史同处一个列表；
 * - 按会话创建时间倒序（历史条目无创建时间时回退完成时间）；
 * - 同一会话在终态可见窗口内与持久化历史按统一会话标识去重，只渲染一次。
 *
 * 行模型在数据变更时一次性构建并缓存于 @Trace 字段（build 直接引用，不在渲染中重算），
 * 行内文案为预计算字符串或 ResourceStr，渲染期不做同步资源读取。
 * 分组、去重、合并排序均为纯函数，可独立测试。
 * 列表标题与页面级入口由外层标题栏承载，行序列不含标题行。
 */

import {
  SessionActionAvailability,
  SessionDataFlow,
  SessionFile,
  SessionFileStage,
  SessionHistoryOutcome,
  SessionStage,
  TransferSession,
  displayFileCount,
  displayStageOf,
  isPreparing,
  isTerminalStage,
  resolveSessionActions
} from '../model/transfer/TransferSession';
import { SessionHistoryEntry } from '../model/transfer/SessionHistory';
import {
  cancel,
  clearHistory as clearSessionHistoryFromRegistry,
  confirmSession,
  declineSession,
  getAllSessions,
  getClearableCount,
  getHistory,
  getHistoryRevision,
  removeEntriesByIds,
  subscribeSessions,
  unsubscribeSessions
} from '../service/transfer/TransferSessionRegistry';
import { getSource } from '../service/transfer/DeviceSourceRegistry';
import { getAdapter, isTextSessionDescriptor } from '../service/transfer/adapters/SessionAdapter';
import { formatDuration, formatSizeDetailed, formatSpeed, formatTime } from '../utils/FormatUtil';
import { isLargeTransfer } from '../utils/LargeTransferUtil';
import { SPEED_STALE_MS, SpeedEstimator } from '../utils/SpeedEstimator';
import { getLogger } from '../utils/Logger';
import { LogDomains } from '../common/LogDomains';
import { getAppContext } from '../service/repository/AppCore';
import { announceForAccessibility } from '../utils/AccessibilityUtil';
import { getStringSyncFromContext } from '../utils/ResourceUtil';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:TransferCenter', '任务');

// 实时速度/剩余时间的走时刷新节拍（毫秒）：会话无进度事件时也按秒重算展示值（与详情页显示节奏一致）
const LIVE_CLOCK_TICK_MS: number = 1000;

// ── 纯逻辑辅助（可独立测试） ──

/** 由协议键派生来源键（协议键形如 localsend-send / mta-receive / web-download）。 */
export function sessionSourceKey(protocolKey: string): string {
  let idx: number = protocolKey.indexOf('-');
  return idx > 0 ? protocolKey.substring(0, idx) : protocolKey;
}

export interface TransferCenterGroups {
  active: Array<TransferSession>
  pending: Array<TransferSession>
  terminal: Array<TransferSession>
}

/** 按统一状态分组（进行中 / 待确认 / 终态可见窗口）。 */
export function groupSessions(sessions: Array<TransferSession>): TransferCenterGroups {
  let active: Array<TransferSession> = [];
  let pending: Array<TransferSession> = [];
  let terminal: Array<TransferSession> = [];
  for (let i = 0; i < sessions.length; i++) {
    let s = sessions[i];
    if (s.stage === SessionStage.awaitingConfirmation) {
      pending.push(s);
    } else if (isTerminalStage(s.stage)) {
      terminal.push(s);
    } else {
      active.push(s);
    }
  }
  return { active: active, pending: pending, terminal: terminal };
}

/** 批量取消目标集合：全部非终态会话的标识（终态与本任务历史不受影响）。 */
export function collectActiveSessionIds(sessions: Array<TransferSession>): Array<string> {
  let result: Array<string> = [];
  for (let i = 0; i < sessions.length; i++) {
    if (!isTerminalStage(sessions[i].stage)) {
      result.push(sessions[i].id);
    }
  }
  return result;
}

/** 历史结果 → 统一状态（供状态徽标复用同一套文案/配色）。 */
export function stageForOutcome(outcome: SessionHistoryOutcome): SessionStage {
  if (outcome === SessionHistoryOutcome.partiallyFailed) {
    return SessionStage.partiallyFailed;
  }
  if (outcome === SessionHistoryOutcome.failed) {
    return SessionStage.failed;
  }
  if (outcome === SessionHistoryOutcome.cancelled) {
    return SessionStage.cancelled;
  }
  if (outcome === SessionHistoryOutcome.declined) {
    return SessionStage.declined;
  }
  return SessionStage.succeeded;
}

/**
 * 传输方向文案：inbound=来自（接收）；outbound=发给（含本机主动发送与被对端拉取的网页下载）。
 */
export function directionLabelFor(dataFlow: SessionDataFlow): ResourceStr {
  if (dataFlow === SessionDataFlow.inbound) {
    return $r('app.string.session_direction_receive');
  }
  return $r('app.string.session_direction_send');
}

/** 传输方向图标：inbound=接收（download）；outbound=发送（upload）。 */
export function directionIconFor(dataFlow: SessionDataFlow): Resource {
  if (dataFlow === SessionDataFlow.inbound) {
    return $r('sys.symbol.download');
  }
  return $r('sys.symbol.upload');
}

/** 来源键 → 展示标签（无描述符时回退来源键）。 */
export function sourceLabelForProtocol(protocolKey: string): ResourceStr {
  let key: string = sessionSourceKey(protocolKey);
  let descriptor = getSource(key);
  if (descriptor !== undefined) {
    return descriptor.label;
  }
  return key;
}

/** 网页来源键：对端设备类型为 web 的会话统一归入该来源（浏览器上传/下载）。 */
export const WEB_SOURCE_KEY: string = 'web';

/**
 * 会话感知的来源标签解析：对端设备类型为 web 时解析为 web 来源标签，
 * 否则沿用既有的按协议键解析。
 *
 * 浏览器上传产生的入站会话走局域网接收协议（协议键形如 localsend-receive），
 * 仅按协议键解析会得到 LocalSend；引入「对端设备类型」维度后，网页接收与网页发送
 * 规则一致，普通 LocalSend / MTA 来源不受影响。
 */
export function sourceLabelForSession(protocolKey: string, peerDeviceType: string): ResourceStr {
  if (peerDeviceType === WEB_SOURCE_KEY) {
    return sourceLabelForProtocol(WEB_SOURCE_KEY);
  }
  return sourceLabelForProtocol(protocolKey);
}

/** 会话时间戳：优先创建时间，缺失时回退完成时间。 */
function sessionTimestamp(startedAt: number, finishedAt: number): number {
  return startedAt > 0 ? startedAt : finishedAt;
}

/** 会话百分比（分母为 0 时返回 0）。 */
function percentOfBytes(bytesSent: number, totalBytes: number): number {
  if (totalBytes <= 0) {
    return 0;
  }
  let pct: number = (bytesSent * 100) / totalBytes;
  return pct > 100 ? 100 : pct;
}

/**
 * 行模型文件数量文案（纯函数，无副作用）：只有文本消息会话使用本地化「文本」标签，
 * 普通文本类文件（如用户选择发送或接收的 .txt）仍按文件数量展示；实时行与历史行共用同一规则。
 */
function fileCountTextOf(fileCount: number, isTextMessage: boolean): ResourceStr {
  if (isTextMessage) {
    return $r('app.string.transfer_center_text_label');
  }
  return $r('app.string.transfer_center_file_count', fileCount);
}

// ── 行模型 ──

/** 会话行无障碍摘要输入：各字段已解析为字符串，空串字段不参与拼接。 */
export interface SessionRowAccessibilityParts {
  direction: string
  peerName: string
  stage: string
  currentFile: string
  progress: string
  fileCount: string
  totalSize: string
  time: string
}

/** 拼装任务中心会话行的无障碍摘要（纯函数，过滤空字段与重复片段，便于单测）。 */
export function composeSessionRowAccessibilityText(parts: SessionRowAccessibilityParts): string {
  let values: Array<string> = [parts.direction, parts.peerName, parts.stage, parts.currentFile, parts.progress,
    parts.fileCount, parts.totalSize, parts.time];
  let segments: Array<string> = [];
  for (let i = 0; i < values.length; i++) {
    if (values[i].length > 0 && segments.indexOf(values[i]) < 0) {
      segments.push(values[i]);
    }
  }
  return segments.join(', ');
}

/**
 * 统一会话行：注册表内可见会话（进行中/待确认/终态窗口）与持久化历史条目同构。
 * 稳定展示值（时间戳/方向/来源/昵称/排序键）在构建时预计算；
 * 实时会话行持有统一会话对象引用，状态/进度/阶段文案直接读其 @Trace 字段，
 * 与详情页同源同规则，不缓存易变快照，消除「条目传输中而详情已完成」的分叉。
 * 历史条目行无实时对象，保留终态快照用于状态徽标。
 */
export interface SessionRowModel {
  // 条目渲染键：即会话标识，与会话一一对应且与会话生命周期同寿命。
  // 键中不携带「来源」（实时/历史），故同一会话由实时条目转为历史条目时身份不变。
  key: string
  sessionId: string
  peerName: string
  // 已格式化的会话时间文案（精确到秒）
  timeText: string
  directionLabel: ResourceStr
  // 传输方向（inbound=接收 / outbound=发送），供条目方向图标判定
  dataFlow: SessionDataFlow
  sourceLabel: ResourceStr
  // 文件数量文案（复用统一资源规则）
  fileCountText: ResourceStr
  // 排序用时间戳（创建时间，缺失回退完成时间）
  timestamp: number
  // 会话总大小快照（字节）：历史行保存归档值；实时行占位，由 rowTotalBytes 直接读会话 @Trace 值
  totalBytes: number
  // 是否文本消息（实时行含描述符文本预览判定，历史行取归档标记）：总大小展示排除文本消息
  textMessage: boolean
  // 实时会话对象引用（历史条目行为 undefined，走 historyStage 快照）
  session?: TransferSession
  // 历史条目行的终态快照（仅历史行使用）
  historyStage?: SessionStage
  // 是否文本消息会话：构建期由展示描述符预计算（历史行恒为假，不提供文本动作）
  isTextSession: boolean
  // 文本消息内容：仅文本会话的实时行非空（供列表「复制」写剪贴板，渲染期零适配器访问）
  textPreview: string
}

/** 由注册表内会话构建行模型（持有会话对象引用，状态/进度实时绑定）。 */
export function liveSessionRow(session: TransferSession): SessionRowModel {
  let ts: number = sessionTimestamp(session.startedAt, session.finishedAt);
  let adapter = getAdapter(session.protocolKey);
  let descriptor = adapter !== undefined ? adapter.getDisplayDescriptor(session.id) : undefined;
  let isText: boolean = descriptor !== undefined && isTextSessionDescriptor(descriptor);
  let preview: string = '';
  if (isText && descriptor !== undefined && descriptor.textPreview !== undefined) {
    preview = descriptor.textPreview;
  }
  // 文件数量文案：文本消息用「文本」标签；普通文本类文件仍按文件数量展示（与历史行同规则）。
  // 逐文件清单不可用时取协议声明值（如 MTA 接收下载前只有占位条目），不按占位条目数展示
  let isTextMessage: boolean = session.textMessage || isText;
  return {
    key: session.id,
    sessionId: session.id,
    peerName: session.peer.displayName,
    timeText: formatTime(ts),
    directionLabel: directionLabelFor(session.dataFlow),
    dataFlow: session.dataFlow,
    sourceLabel: sourceLabelForSession(session.protocolKey, session.peer.deviceType ?? ''),
    fileCountText: fileCountTextOf(displayFileCount(session), isTextMessage),
    timestamp: ts,
    totalBytes: session.totalBytes,
    textMessage: isTextMessage,
    session: session,
    isTextSession: isText,
    textPreview: preview
  };
}

/** 由持久化历史条目构建行模型（无实时对象，保留终态快照）。 */
export function historyEntryRow(entry: SessionHistoryEntry): SessionRowModel {
  let ts: number = sessionTimestamp(entry.startedAt, entry.finishedAt);
  // 文件数量文案与实时行同规则：历史条目的文本消息标记决定是否使用「文本」标签
  return {
    key: entry.sessionId,
    sessionId: entry.sessionId,
    peerName: entry.peerName,
    timeText: formatTime(ts),
    directionLabel: directionLabelFor(entry.dataFlow),
    dataFlow: entry.dataFlow,
    sourceLabel: sourceLabelForSession(entry.protocolKey, entry.peerDeviceType),
    fileCountText: fileCountTextOf(entry.fileCount, entry.textMessage === true),
    timestamp: ts,
    totalBytes: entry.totalBytes,
    textMessage: entry.textMessage === true,
    historyStage: stageForOutcome(entry.outcome),
    isTextSession: false,
    textPreview: ''
  };
}

// ── 行状态读取（实时行读会话对象，历史行走快照） ──

/** 行统一状态。 */
export function rowStage(row: SessionRowModel): SessionStage {
  return row.session !== undefined ? row.session.stage : (row.historyStage ?? SessionStage.succeeded);
}

/** 行是否终态。 */
export function rowIsTerminal(row: SessionRowModel): boolean {
  return isTerminalStage(rowStage(row));
}

/**
 * 行是否使用放大卡片（纯函数）：实时行处于非终态（进行中 / 待确认）。
 * 这两类是当前需要关注的任务（进行中展示实时进度，待确认等待用户操作），
 * 终态与持久化历史保持紧凑卡片。
 */
export function rowIsExpanded(row: SessionRowModel): boolean {
  return row.session !== undefined && !isTerminalStage(rowStage(row));
}

/** 行是否进行中（纯函数）：实时会话实际 stage 为 active（展示为待确认的本地外发仍为真）。 */
export function rowIsActive(row: SessionRowModel): boolean {
  return row.session !== undefined && row.session.stage === SessionStage.active;
}

/**
 * 行展示用状态（纯函数）：实时行取会话展示状态（本地发起的外发文件在对方确认前
 * 按待确认展示，见 `displayStageOf`）；历史行取终态快照映射。
 */
export function rowDisplayStage(row: SessionRowModel): SessionStage {
  return row.session !== undefined ? displayStageOf(row.session) : rowStage(row);
}

/** 行展示状态是否为待确认（真实待确认，或外发文件尚未获得对端确认且无传输进度）。 */
export function rowIsAwaitingDisplay(row: SessionRowModel): boolean {
  return rowDisplayStage(row) === SessionStage.awaitingConfirmation;
}

/** 放大卡片当前文件信息（文件会话）。 */
export interface CurrentFileInfo {
  fileName: string
  fileType: string
  // 当前文件序号（从 1 起）与文件总数（真实清单条数）
  index: number
  total: number
  // 已完成传输的文件数量（stage 为 completed 的文件数），供右侧计数文案使用
  completed: number
  // 右侧计数文案：进行中清单完整且多于 1 个文件时为「已完成数 / 总数」；
  // 真实待确认（stage=awaitingConfirmation）与占位阶段为文件总数文案；单文件不展示
  countLabel?: ResourceStr
}

/**
 * 放大卡片当前文件信息（纯函数，覆盖进行中与待确认两类放大卡片）：
 * 文件选取顺序为「首个传输中文件 → 首个等待中文件 → 末尾文件（文件均已结束但会话尚未收尾）」；
 * 真实待确认（stage=awaitingConfirmation）尚未开始传输时自然落到首个文件；
 * 右侧计数只统计已完成文件数（与当前文件选取无关，不随传输切换跳动）；
 * 文本消息会话由当前文件行的文本分支展示，不在此返回；终态行与无文件清单的会话不返回。
 * 清单未回填的占位阶段（展示总数与逐文件清单不一致）仍展示占位文件，右侧以文件总数文案替代完成计数。
 */
export function rowCurrentFileInfo(row: SessionRowModel): CurrentFileInfo | undefined {
  let session: TransferSession | undefined = row.session;
  if (session === undefined || isTerminalStage(session.stage)) {
    return undefined;
  }
  if (row.isTextSession || session.textMessage) {
    return undefined;
  }
  let files: Array<SessionFile> = session.files;
  if (files.length === 0) {
    return undefined;
  }
  let current: number = -1;
  for (let i = 0; i < files.length; i++) {
    if (files[i].stage === SessionFileStage.transferring) {
      current = i;
      break;
    }
  }
  if (current < 0) {
    for (let i = 0; i < files.length; i++) {
      if (files[i].stage === SessionFileStage.waiting) {
        current = i;
        break;
      }
    }
  }
  if (current < 0) {
    // 文件均已进入完成/失败等阶段但会话尚未终结：保留最后一个文件，避免闪烁回首个文件
    current = files.length - 1;
  }
  let file: SessionFile = files[current];
  if (file.fileName.length === 0) {
    return undefined;
  }
  let completed: number = 0;
  for (let i = 0; i < files.length; i++) {
    if (files[i].stage === SessionFileStage.completed) {
      completed++;
    }
  }
  let shownTotal: number = displayFileCount(session);
  let countLabel: ResourceStr | undefined = undefined;
  if (session.stage === SessionStage.awaitingConfirmation) {
    // 真实待确认（入站请求尚未接受）以文件总数表达；单文件无需额外计数
    if (shownTotal > 1) {
      countLabel = fileCountTextOf(shownTotal, false);
    }
  } else if (shownTotal !== files.length) {
    // 清单未回填的占位阶段：总数取协议声明值，不展示误导性的完成计数
    countLabel = fileCountTextOf(shownTotal, false);
  } else if (files.length > 1) {
    countLabel = $r('app.string.transfer_center_file_progress', completed, files.length);
  }
  return {
    fileName: file.fileName,
    fileType: file.fileType,
    index: current + 1,
    total: files.length,
    completed: completed,
    countLabel: countLabel
  };
}

/** 行是否为文本消息会话（实时行兼容会话标记与描述符文本预览；历史行恒为假）。 */
export function rowIsTextMessage(row: SessionRowModel): boolean {
  if (row.session === undefined) {
    return false;
  }
  return row.isTextSession || row.session.textMessage;
}

/**
 * 文本消息在当前文件行的展示文案（纯函数）：
 * 优先取文本内容单行预览（换行折叠为空格），无预览时回退本地化「文本」标签。
 */
export function rowTextCurrentLine(row: SessionRowModel): ResourceStr {
  let preview: string = row.textPreview.split('\r').join(' ').split('\n').join(' ').trim();
  return preview.length > 0 ? preview : $r('app.string.transfer_center_text_label');
}

/** 行总大小（字节，纯函数）：实时行读会话当前总字节（随进度/文件回填更新），历史行取归档快照。 */
export function rowTotalBytes(row: SessionRowModel): number {
  return row.session !== undefined ? row.session.totalBytes : row.totalBytes;
}

/**
 * 行总大小文案（纯函数）：文本消息会话不展示大小，未知（<=0）返回空串；
 * 其余按 formatSizeDetailed 统一规则格式化（1000 进制，B/KB/MB/GB）。
 */
export function rowTotalSizeText(row: SessionRowModel): string {
  if (row.textMessage) {
    return '';
  }
  let total: number = rowTotalBytes(row);
  return total > 0 ? formatSizeDetailed(total) : '';
}

/** 行是否待确认（仅实时行可能为真）。 */
export function rowAwaitingConfirm(row: SessionRowModel): boolean {
  return row.session !== undefined && row.session.stage === SessionStage.awaitingConfirmation;
}

/**
 * 行动作可用性：与详情页共用统一动作规则；该规则以单一事实源（SSOT，Single Source of Truth）为准。
 * 历史行无实时会话，恒不可用；文本会话仅影响按钮标签，不影响可用性判定。
 */
export function rowActions(row: SessionRowModel): SessionActionAvailability {
  if (row.session === undefined) {
    return { canConfirm: false, canDecline: false, canCancel: false };
  }
  return resolveSessionActions(row.session.stage, row.session.capabilities);
}

/** 行是否文本消息会话（构建期预计算的标志；历史行恒为假）。 */
export function rowIsTextSession(row: SessionRowModel): boolean {
  return row.isTextSession;
}

/** 行是否需大文件提示（纯函数）：非终态实时行且会话总量达阈值（行内确认绕过详情页，故行内同样提示）。 */
export function rowNeedsLargeHint(row: SessionRowModel): boolean {
  if (row.session === undefined || isTerminalStage(row.session.stage)) {
    return false;
  }
  return isLargeTransfer(row.session.totalBytes);
}

/**
 * 行是否可勾选删除（纯函数，无副作用）。
 * 可勾选范围与「清空任务历史」的清空规则同源：持久化历史行（终态）与已终态可见会话行可勾选，
 * 进行中与待确认会话不可勾选——这两类会话尚在运行，「删除」对其无意义（对应动作是取消 / 拒绝）。
 * 入参为可选：行缺失（如虚拟滚动期间行数据不可得）时按不可勾选处理。
 */
export function rowDeletable(row?: SessionRowModel): boolean {
  if (row === undefined) {
    return false;
  }
  return row.session === undefined || isTerminalStage(rowStage(row));
}

/** 行离散阶段文案（仅实时行有值）。 */
export function rowStageText(row: SessionRowModel): ResourceStr {
  return row.session !== undefined ? row.session.stageText : '';
}

/** 行是否具备字节级进度且可直接展示百分比（无字节进度或分母为 0 时为假）。 */
export function rowHasByteProgress(row: SessionRowModel): boolean {
  if (row.session === undefined || !row.session.capabilities.hasByteProgress) {
    return false;
  }
  // 准备态以准备进度判定（分母为 prepTotalBytes）
  if (isPreparing(row.session)) {
    return true;
  }
  // 还没产生任何字节时不给 0% 进度条：此时「进度」无从度量，
  // 由阶段文案表达当前状态（如网页下载已确认、等待对方开始下载）
  return row.session.totalBytes > 0 && row.session.bytesSent > 0;
}

/** 行整体进度百分比（实时行按会话对象实时计算，历史行恒为 0）；准备态取准备进度规则。 */
export function rowPercent(row: SessionRowModel): number {
  if (row.session === undefined) {
    return 0;
  }
  if (isPreparing(row.session)) {
    return percentOfBytes(row.session.prepBytes, row.session.prepTotalBytes);
  }
  return percentOfBytes(row.session.bytesSent, row.session.totalBytes);
}

/**
 * 合并可见会话行与历史行：按统一会话标识去重（同一会话在终态可见窗口内只保留可见行）。
 * 实时条目数组先于历史条目数组遍历，故去重保留实时条目，维持「实时条目优先」的既有语义。
 * 本函数只做合并与去重，顺序由后续的确定性排序步骤决定。
 *
 * 已出现过的会话标识以集合承载：逐行线性回扫累积结果会使开销随时长成平方，
 * 而历史条目数可接近保留上限、且列表在传输中被高频刷新。
 */
export function mergeSessionRows(live: Array<SessionRowModel>,
  history: Array<SessionRowModel>): Array<SessionRowModel> {
  let rows: Array<SessionRowModel> = [];
  let seen: Set<string> = new Set();
  for (let i = 0; i < live.length; i++) {
    rows.push(live[i]);
    seen.add(live[i].sessionId);
  }
  for (let i = 0; i < history.length; i++) {
    if (!seen.has(history[i].sessionId)) {
      seen.add(history[i].sessionId);
      rows.push(history[i]);
    }
  }
  return rows;
}

/**
 * 按会话标识二次去重（纯函数，无副作用）：同一会话标识只保留首次出现者。
 * 输入为「合并去重」后的行序列（实时条目在前），保留首现即保留实时条目，
 * 与合并阶段同规则维持「实时条目优先」；作为行序列构建期的第二道防重复保障，
 * 从结构上保证「同一会话最多一行」。
 */
export function dedupeSessionRows(rows: Array<SessionRowModel>): Array<SessionRowModel> {
  let seen: Set<string> = new Set();
  let result: Array<SessionRowModel> = [];
  for (let i = 0; i < rows.length; i++) {
    let row = rows[i];
    if (!seen.has(row.sessionId)) {
      seen.add(row.sessionId);
      result.push(row);
    }
  }
  return result;
}

/**
 * 确定性排序（纯函数，无副作用）：主键为会话时间倒序；主键相等时以会话标识字典序升序为
 * 次级键，使同一秒内创建的多条会话顺序完全确定、可断言，不因来源遍历顺序而抖动。
 */
export function sortSessionRows(rows: Array<SessionRowModel>): Array<SessionRowModel> {
  let result: Array<SessionRowModel> = [];
  for (let i = 0; i < rows.length; i++) {
    result.push(rows[i]);
  }
  result.sort((a: SessionRowModel, b: SessionRowModel): number => {
    if (a.timestamp !== b.timestamp) {
      return b.timestamp - a.timestamp;
    }
    if (a.sessionId < b.sessionId) {
      return -1;
    }
    if (a.sessionId > b.sessionId) {
      return 1;
    }
    return 0;
  });
  return result;
}

/** 可解析性校验结果：可保留行与被剔除行。 */
export interface RowValidationResult {
  kept: Array<SessionRowModel>
  dropped: Array<SessionRowModel>
}

/**
 * 条目可解析性校验（纯函数，无副作用）：
 * 以「实时会话标识集合 / 历史记录标识集合」为基准，凡不能解析为
 * 「实时会话（行持有会话对象）或历史记录（行标识命中历史集合）」的行一律剔除，
 * 保证列表中的每一条目都可进入详情（实时状态或历史只读摘要）。
 *
 * 基准标识以集合承载：逐行线性查找会使开销随时长成平方，同上。
 */
export function validateSessionRows(rows: Array<SessionRowModel>,
  liveIds: Array<string>, historyIds: Array<string>): RowValidationResult {
  let kept: Array<SessionRowModel> = [];
  let dropped: Array<SessionRowModel> = [];
  let liveSet: Set<string> = new Set(liveIds);
  let historySet: Set<string> = new Set(historyIds);
  for (let i = 0; i < rows.length; i++) {
    let row = rows[i];
    let resolvable: boolean = row.session !== undefined || liveSet.has(row.sessionId) ||
      historySet.has(row.sessionId);
    if (resolvable) {
      kept.push(row);
    } else {
      dropped.push(row);
    }
  }
  return { kept: kept, dropped: dropped };
}

// 扁平列表行类别：会话条目行与空态行由单一 Repeat 承载
// （列表标题与入口由外层标题栏承载，行序列不包含标题行）
export const ROW_SESSION: string = 'session';

export const ROW_EMPTY: string = 'empty';

/** 扁平列表行：空态与条目同构，保证整个列表只由一个 Repeat 生成。 */
export interface CenterRow {
  key: string
  kind: string
  session?: SessionRowModel
}

/**
 * 行序列描述（纯函数，无副作用）：输出「行数 + 每行摘要」字符串，
 * 每行含 索引 / 会话标识 / 时间文案 / 阶段 / 来源标记（实时或历史）。
 * 条目身份即会话标识（二者同值），不重复输出「键」字段。
 * 把数据变更后实际构建出的行序列固化为可检索证据：若摘要各行互不相同而界面仍相同，
 * 即为渲染侧错位；若摘要本身相同，则问题回到数据侧。
 * 本函数输出完整序列，仅供异常信号触发时使用。
 */
export function describeCenterRows(rows: Array<CenterRow>): string {
  let parts: Array<string> = [];
  parts.push('行数=' + rows.length);
  for (let i = 0; i < rows.length; i++) {
    let row = rows[i];
    let session = row.session;
    if (session === undefined) {
      parts.push(`[${i}] 键=${row.key} 类别=${row.kind}`);
      continue;
    }
    // 来源标记：持有实时会话对象的为实时条目，否则为历史条目
    let source: string = session.session !== undefined ? '实时' : '历史';
    parts.push(`[${i}] 会话标识=${session.sessionId} 时间=${session.timeText}` +
      ` 阶段=${rowStage(session)} 来源=${source}`);
  }
  return parts.join(' ');
}

/**
 * 行序列常态摘要（纯函数，无副作用）：仅输出行数、被剔除条数与首尾条目标识，
 * 体积不随记录数线性增长。异常信号触发时才改用 describeCenterRows 输出完整序列。
 */
export function describeCenterRowsSummary(rows: Array<CenterRow>, droppedCount: number): string {
  let head: string = rows.length > 0 ? rows[0].key : '-';
  let tail: string = rows.length > 0 ? rows[rows.length - 1].key : '-';
  return '行序列摘要 行数=' + rows.length + ' 剔除=' + droppedCount +
    ' 首=' + head + ' 尾=' + tail;
}

/** 行序列是否存在重复标识（同键多行）——命中即为异常信号，需输出完整序列 */
export function hasDuplicateRowKeys(rows: Array<CenterRow>): boolean {
  let seen: Set<string> = new Set<string>();
  for (let i = 0; i < rows.length; i++) {
    let rowKey: string = rows[i].key;
    if (seen.has(rowKey)) {
      return true;
    }
    seen.add(rowKey);
  }
  return false;
}

@ObservedV2
export class TransferCenterViewModel {
  // 合并后的完整行序列（条目/空态）：数据变更时整体重建
  @Trace public rows: Array<CenterRow> = []
  // 可清除计数（历史条数 + 已终态可见会话数）：标题栏「清空任务历史」入口的置灰判定依据
  @Trace public clearableCount: number = 0
  // 多选模式：长按条目进入，退出时清空全部勾选
  @Trace public selectionMode: boolean = false
  // 已勾选的会话标识集合：行模型在每次 refresh 时整体重建，勾选状态因此独立于行模型保存，
  // 以会话标识为键，天然跨实时/历史来源切换保持稳定
  @Trace public selectedIds: Array<string> = []
  private subscribed: boolean = false
  // 领域变更总线回调需保持同一引用以便退订
  private changeCallback: () => void = (): void => {
  }
  // 上一次输出的行序列转储：内容未变时不再重复输出（进度刷新会高频触发 refresh）
  private lastRowDump: string = ''
  // 持久化历史行及其标识：内容版本号未变时复用，避免高频刷新重建全量历史行
  private cachedHistoryRows: Array<SessionRowModel> = []
  private cachedHistoryIds: Array<string> = []
  private lastHistoryRevision: number = -1
  // 上一次构建的行序列行数：用于检测「行数相比上次减少」异常信号
  private lastRowCount: number = 0
  // 实时展示时钟（毫秒）：进度刷新与走时定时器写入；UI 读取它触发速度/剩余时间重新求值
  @Trace public liveClockMs: number = 0
  // 各进行中会话的实时速度估算器（与详情页同款 SpeedEstimator，按会话独立采样；条件不再满足即清理）
  private speedEstimators: Map<string, SpeedEstimator> = new Map<string, SpeedEstimator>()
  // 走时定时器句柄（-1 表示未运行）：仅订阅期间且存在已有字节进度的进行中会话时运行
  private liveClockTimer: number = -1
  // 屏幕朗读阶段播报镜像：仅在阶段变化到待确认/终态时播报一次，进度刷新不触发
  private announcedStages: Map<string, SessionStage> = new Map<string, SessionStage>()
  private stageMonitorReady: boolean = false

  /** 订阅注册表变化并首次加载。 */
  start(): void {
    if (!this.subscribed) {
      this.changeCallback = (): void => {
        this.refresh();
      };
      subscribeSessions(this.changeCallback);
      this.subscribed = true;
    }
    this.refresh();
  }

  stop(): void {
    if (this.subscribed) {
      unsubscribeSessions(this.changeCallback);
      this.subscribed = false;
    }
    this.stopLiveClockTimer();
  }

  /** 终态文案资源（用于阶段变化播报）。 */
  private stageAnnouncementLabel(stage: SessionStage): Resource {
    if (stage === SessionStage.succeeded) {
      return $r('app.string.session_stage_succeeded');
    }
    if (stage === SessionStage.failed) {
      return $r('app.string.session_stage_failed');
    }
    if (stage === SessionStage.partiallyFailed) {
      return $r('app.string.session_stage_partial');
    }
    if (stage === SessionStage.cancelled) {
      return $r('app.string.session_stage_cancelled');
    }
    if (stage === SessionStage.declined) {
      return $r('app.string.session_stage_declined');
    }
    return $r('app.string.session_stage_active');
  }

  /**
   * 关键阶段变化播报：首次刷新只建立基线；之后仅在会话进入待确认或进入终态时播报一次。
   * 进度/速度刷新保持同一 stage，不触发播报。
   */
  private announceStageTransitions(sessions: Array<TransferSession>): void {
    let context = getAppContext();
    let nextStages: Map<string, SessionStage> = new Map<string, SessionStage>();
    for (let i = 0; i < sessions.length; i++) {
      let session: TransferSession = sessions[i];
      nextStages.set(session.id, session.stage);
      if (!this.stageMonitorReady || context === undefined) {
        continue;
      }
      let previous: SessionStage | undefined = this.announcedStages.get(session.id);
      if (previous === session.stage) {
        continue;
      }
      let peerName: string = session.peer.displayName.length > 0 ? session.peer.displayName :
        getStringSyncFromContext(context, $r('app.string.session_peer_unknown_device'));
      if (session.stage === SessionStage.awaitingConfirmation) {
        let message: string = getStringSyncFromContext(context,
          $r('app.string.a11y_transfer_awaiting', peerName));
        if (message.length > 0) {
          announceForAccessibility(message);
        }
      } else if (isTerminalStage(session.stage) && (previous === undefined || !isTerminalStage(previous))) {
        let label: string = getStringSyncFromContext(context, this.stageAnnouncementLabel(session.stage));
        if (label.length > 0) {
          let template: string = getStringSyncFromContext(context, $r('app.string.a11y_transfer_terminal'));
          let message: string = template.replace('%s', peerName).replace('%s', label);
          announceForAccessibility(message);
        }
      }
    }
    this.announcedStages = nextStages;
    this.stageMonitorReady = true;
  }

  /** 从注册表重新读取并重建合并列表（数据变更时调用一次，不在渲染中重算）。 */
  refresh(): void {
    let allSessions: Array<TransferSession> = getAllSessions();
    this.announceStageTransitions(allSessions);
    let now: number = Date.now();
    // 实时速度按进度事件采样，走时定时器按秒推进展示时钟；两者共同驱动速度/剩余时间展示
    this.syncLiveSpeeds(allSessions, now);
    this.syncLiveClockTimer(this.hasLiveSpeedCandidate(allSessions));
    this.liveClockMs = now;

    let liveRows: Array<SessionRowModel> = [];
    let liveIds: Array<string> = [];
    for (let i = 0; i < allSessions.length; i++) {
      liveRows.push(liveSessionRow(allSessions[i]));
      liveIds.push(allSessions[i].id);
    }
    // 历史行与历史标识按内容版本号复用：传输中进度事件会高频触发本方法，
    // 而历史条目在这些刷新之间完全不变，无需逐次重建全量历史行。
    // 版本号未变即复用同一数组——行序列构建流水线全程不修改入参（合并、去重、
    // 排序、校验均产出新数组），故复用安全。
    let historyRows: Array<SessionRowModel>;
    let historyIds: Array<string>;
    let revision: number = getHistoryRevision();
    if (revision === this.lastHistoryRevision) {
      historyRows = this.cachedHistoryRows;
      historyIds = this.cachedHistoryIds;
    } else {
      let allHistory: Array<SessionHistoryEntry> = getHistory();
      historyRows = [];
      historyIds = [];
      for (let i = 0; i < allHistory.length; i++) {
        historyRows.push(historyEntryRow(allHistory[i]));
        historyIds.push(allHistory[i].sessionId);
      }
      this.cachedHistoryRows = historyRows;
      this.cachedHistoryIds = historyIds;
      this.lastHistoryRevision = revision;
    }
    // 行序列构建流水线（固定顺序）：合并去重 → 二次去重 → 确定性排序 → 可进入性校验 → 组装。
    // 去重与排序先于校验，使「同一会话最多一行」与「不可解析条目零展示」两条不变式同时成立。
    let merged: Array<SessionRowModel> = mergeSessionRows(liveRows, historyRows);
    let deduped: Array<SessionRowModel> = dedupeSessionRows(merged);
    let sorted: Array<SessionRowModel> = sortSessionRows(deduped);
    // 硬性不变式：列表每一条目都必须可解析为实时会话或历史记录，
    // 不可解析的条目一律剔除并留痕（不做静默渲染）
    let validated: RowValidationResult = validateSessionRows(sorted, liveIds, historyIds);
    this.logDroppedRows(validated.dropped);
    this.rows = this.composeRows(validated.kept);
    // 行序列转储：常态仅一行摘要（体积有界，不随记录数增长）；命中「条目被剔除 /
    // 存在重复标识 / 行数相比上次减少」任一异常信号时改输出完整序列，保留排障证据
    let droppedCount: number = validated.dropped.length;
    let shrunk: boolean = this.rows.length < this.lastRowCount;
    let duplicated: boolean = hasDuplicateRowKeys(this.rows);
    let rowDump: string = droppedCount > 0 || duplicated || shrunk ?
      '行序列转储 ' + describeCenterRows(this.rows) :
      describeCenterRowsSummary(this.rows, droppedCount);
    this.lastRowCount = this.rows.length;
    // 内容未变不重复输出（进度刷新会高频触发本方法）
    if (rowDump !== this.lastRowDump) {
      this.lastRowDump = rowDump;
      logger.debug(rowDump);
    }
    // 置灰规则与清除动作同源：可清除计数为零 ⇔ 入口置灰
    this.clearableCount = getClearableCount();
    this.pruneSelection();
  }

  // ── 实时速度 / 剩余时间 ──

  /**
   * 同步实时速度估算器：为阶段 active 且声明字节进度的会话输入本次进度采样，
   * 其余会话（待确认 / 终态 / 离开注册表 / 无字节进度）不保留估算器。
   */
  private syncLiveSpeeds(sessions: Array<TransferSession>, now: number): void {
    let next: Map<string, SpeedEstimator> = new Map<string, SpeedEstimator>();
    for (let i = 0; i < sessions.length; i++) {
      let session: TransferSession = sessions[i];
      if (session.stage !== SessionStage.active || !session.capabilities.hasByteProgress) {
        continue;
      }
      let estimator: SpeedEstimator | undefined = this.speedEstimators.get(session.id);
      if (estimator === undefined) {
        estimator = new SpeedEstimator();
      }
      estimator.update(session.bytesSent, now);
      next.set(session.id, estimator);
    }
    this.speedEstimators = next;
  }

  /** 是否存在已有字节进度的进行中会话（供走时定时器判断是否需要每秒重算速度/剩余时间）。 */
  private hasLiveSpeedCandidate(sessions: Array<TransferSession>): boolean {
    for (let i = 0; i < sessions.length; i++) {
      let session: TransferSession = sessions[i];
      if (session.stage === SessionStage.active && session.capabilities.hasByteProgress &&
        !isPreparing(session) && session.totalBytes > 0 && session.bytesSent > 0) {
        return true;
      }
    }
    return false;
  }

  /** 同步走时定时器：存在已有字节进度的进行中会话时每秒推进 liveClockMs，否则停表。 */
  private syncLiveClockTimer(needed: boolean): void {
    let activeNeeded: boolean = this.subscribed && needed;
    if (activeNeeded && this.liveClockTimer < 0) {
      this.liveClockTimer = setInterval((): void => {
        this.liveClockMs = Date.now();
      }, LIVE_CLOCK_TICK_MS);
    } else if (!activeNeeded && this.liveClockTimer >= 0) {
      this.stopLiveClockTimer();
    }
  }

  private stopLiveClockTimer(): void {
    if (this.liveClockTimer >= 0) {
      clearInterval(this.liveClockTimer);
      this.liveClockTimer = -1;
    }
  }

  /**
   * 行实时速度文案（空串表示不展示）：仅进行中且具备字节进度的行，
   * 取 SpeedEstimator 的 2 秒窗口速度；停滞达到统一过期阈值时不展示陈旧值。
   * 读取 liveClockMs 以随走时定时器刷新。
   */
  liveSpeedText(row: SessionRowModel): string {
    let session: TransferSession | undefined = row.session;
    if (session === undefined || session.stage !== SessionStage.active || !rowHasByteProgress(row)) {
      return '';
    }
    let now: number = this.liveClockMs;
    let estimator: SpeedEstimator | undefined = this.speedEstimators.get(session.id);
    if (estimator === undefined || estimator.isStale(now, SPEED_STALE_MS)) {
      return '';
    }
    let speed: number = estimator.getSpeed();
    return speed > 0 ? formatSpeed(speed) : '';
  }

  /**
   * 行剩余时间文案（mm:ss；空串表示不展示）：与实时速度同规则，速度不可用时同样不展示。
   * 读取 liveClockMs 以随走时定时器刷新。
   */
  liveEtaText(row: SessionRowModel): string {
    let session: TransferSession | undefined = row.session;
    if (session === undefined || session.stage !== SessionStage.active || !rowHasByteProgress(row)) {
      return '';
    }
    let now: number = this.liveClockMs;
    let estimator: SpeedEstimator | undefined = this.speedEstimators.get(session.id);
    if (estimator === undefined || estimator.isStale(now, SPEED_STALE_MS)) {
      return '';
    }
    let eta: number = estimator.etaSeconds(session.totalBytes, session.bytesSent);
    return eta >= 0 ? formatDuration(eta) : '';
  }

  // ── 多选状态 ──

  /** 可勾选行数量（纯函数）：仅终态与持久化历史行计入，进行中 / 待确认会话不可勾选。 */
  private deletableCount(): number {
    let count: number = 0;
    for (let i = 0; i < this.rows.length; i++) {
      let row: CenterRow = this.rows[i];
      if (row.kind === ROW_SESSION && row.session !== undefined && rowDeletable(row.session)) {
        count++;
      }
    }
    return count;
  }

  /** 已勾选数量。 */
  get selectedCount(): number {
    return this.selectedIds.length;
  }

  /** 是否全选可勾选行（无可勾选行时为假）。 */
  get allSelected(): boolean {
    let total: number = this.deletableCount();
    return total > 0 && this.selectedIds.length === total;
  }

  /** 指定会话标识是否已勾选（供行渲染读取）。 */
  isSelected(sessionId: string): boolean {
    return this.selectedIds.indexOf(sessionId) >= 0;
  }

  /**
   * 剔除已不可勾选的勾选项：会话被回收或转为非终态后其勾选不再有删除意义。
   * 在每次 refresh 末尾执行，使勾选集合恒为当前可勾选行的子集。
   */
  private pruneSelection(): void {
    let kept: Array<string> = [];
    for (let i = 0; i < this.selectedIds.length; i++) {
      let id: string = this.selectedIds[i];
      let stillDeletable: boolean = false;
      for (let k = 0; k < this.rows.length; k++) {
        let row: CenterRow = this.rows[k];
        if (row.kind === ROW_SESSION && row.session !== undefined && row.session.sessionId === id &&
          rowDeletable(row.session)) {
          stillDeletable = true;
          break;
        }
      }
      if (stillDeletable) {
        kept.push(id);
      }
    }
    if (kept.length !== this.selectedIds.length) {
      this.selectedIds = kept;
    }
    // 列表中不再有会话行时退出多选：此时只剩空态行，无任何条目可操作。
    // 不变式：不能以 rows.length 判定——空态本身也占一行（见 composeRows）。
    // 仅剩进行中 / 待确认会话时保留多选：行仍在，只是全部不可勾选，
    // 用户可借此进入多选后勾选后续转为可删的会话。
    if (!this.hasSessionRow()) {
      this.selectionMode = false;
    }
  }

  /** 行序列中是否存在会话条目行（空态行不计入）。 */
  private hasSessionRow(): boolean {
    for (let i = 0; i < this.rows.length; i++) {
      if (this.rows[i].kind === ROW_SESSION) {
        return true;
      }
    }
    return false;
  }

  // ── 多选命令 ──

  /**
   * 进入多选模式：可勾选行同时勾选自身，不可勾选行（进行中 / 待确认）仅进入多选。
   * 长按不可勾选行进入多选是刻意保留的入口——用户可借此时机勾选同列表中其他可删除的行，
   * 无需先找到一条可勾选行。
   */
  enterSelection(sessionId: string): void {
    this.selectionMode = true;
    this.selectedIds = this.isDeletable(sessionId) ? [sessionId] : [];
  }

  /** 退出多选模式并清空全部勾选。 */
  exitSelection(): void {
    this.selectionMode = false;
    this.selectedIds = [];
  }

  /** 切换单行勾选状态（不可勾选的行不响应）。 */
  toggleSelect(sessionId: string): void {
    if (!this.isDeletable(sessionId)) {
      return;
    }
    let next: Array<string> = [];
    for (let i = 0; i < this.selectedIds.length; i++) {
      if (this.selectedIds[i] !== sessionId) {
        next.push(this.selectedIds[i]);
      }
    }
    if (next.length === this.selectedIds.length) {
      next.push(sessionId);
    }
    this.selectedIds = next;
  }

  /** 全选 / 取消全选切换（只作用于可勾选行）。 */
  toggleSelectAll(): void {
    if (this.allSelected) {
      this.selectedIds = [];
      return;
    }
    let next: Array<string> = [];
    for (let i = 0; i < this.rows.length; i++) {
      let row: CenterRow = this.rows[i];
      if (row.kind === ROW_SESSION && row.session !== undefined && rowDeletable(row.session)) {
        next.push(row.session.sessionId);
      }
    }
    this.selectedIds = next;
  }

  /** 指定会话标识当前是否可勾选（行渲染与长按判定的唯一依据）。 */
  private isDeletable(sessionId: string): boolean {
    for (let i = 0; i < this.rows.length; i++) {
      let row: CenterRow = this.rows[i];
      if (row.kind === ROW_SESSION && row.session !== undefined &&
        row.session.sessionId === sessionId) {
        return rowDeletable(row.session);
      }
    }
    return false;
  }

  /** 输出被剔除条目的结构化诊断（会话标识〔即条目身份〕/ 是否仍持有实时会话对象）。 */
  private logDroppedRows(dropped: Array<SessionRowModel>): void {
    for (let i = 0; i < dropped.length; i++) {
      let row = dropped[i];
      // 条目身份即会话标识（二者同值），诊断输出一次会话标识即可
      logger.warn(`剔除不可解析条目 会话标识=${row.sessionId}` +
        ` 持有实时会话=${row.session !== undefined} 历史阶段快照=${row.historyStage !== undefined}`);
    }
  }

  /**
   * 组装完整行序列：会话条目（或空态）。
   * 条目同处一个序列，由列表的单一虚拟滚动 Repeat 统一承载。
   */
  private composeRows(sessionRows: Array<SessionRowModel>): Array<CenterRow> {
    let rows: Array<CenterRow> = [];
    if (sessionRows.length === 0) {
      rows.push({ key: 'empty', kind: ROW_EMPTY });
    } else {
      for (let i = 0; i < sessionRows.length; i++) {
        rows.push({ key: sessionRows[i].key, kind: ROW_SESSION, session: sessionRows[i] });
      }
    }
    return rows;
  }

  // ── 交互动作 ──

  confirm(sessionId: string): void {
    logger.debug('确认任务 ' + sessionId);
    confirmSession(sessionId);
  }

  decline(sessionId: string): void {
    logger.debug('拒绝任务 ' + sessionId);
    declineSession(sessionId);
  }

  cancelSession(sessionId: string): void {
    cancel(sessionId);
  }

  /**
   * 清空任务历史：清空持久化历史 + 移除已终态可见会话条目；不触碰进行中与待确认会话。
   * 清空同时删除这些记录对应的应用自建文件（发送文本写入副本），使其不残留为孤儿；
   * 用户 picker 选中的原始文件与接收写入文件均不在此列（后者删除权归文件接收历史页）。
   * 清空动作自身会发布领域变更总线通知，列表与标题栏入口的置灰状态随通知自动重算。
   */
  clearHistory(): void {
    clearSessionHistoryFromRegistry();
  }

  /**
   * 删除已勾选的任务记录（批量），完成后退出多选模式。
   * 与「清空任务历史」同一语义规则：移除持久化历史条目 + 移除已终态可见会话条目，
   * 并删除这些记录对应的应用自建文件；进行中与待确认会话既不可勾选、
   * 也在领域动作层被跳过，故不受影响。
   * 列表与标题栏入口的置灰状态随变更通知自动重算。
   */
  deleteSelected(): void {
    if (this.selectedIds.length === 0) {
      return;
    }
    logger.debug('删除所选任务：count=' + this.selectedIds.length);
    removeEntriesByIds(this.selectedIds);
    this.exitSelection();
  }
}
