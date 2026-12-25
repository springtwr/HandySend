import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import {
  DiscoveredDevice,
  TransferProgress,
  SendFileItem,
  SourceFileMeta,
  StagedFile,
  SendSessionStatus,
  SendSessionState
} from '../../model/Types';
import { isSingleTextMessageSend } from '../../model/SendTextPreparation';
import { isSameDeviceFingerprint } from '../../model/DeviceIdentity';
import {
  NativeTargetDevice,
  NativeFileToSend,
  NativeHttpError,
  NativeSendResult,
  NativeCancelTarget,
  NativeSendPrepareAcceptedEvent
} from '../../model/NativeTypes';
import {
  nativeSendFiles,
  nativeClientInfo,
  nativeSanitizeFileName,
  nativeFlushRustLogs,
  nativeCancelTransfer,
  nativeCancelHash
} from '../NativeBridge';
import {
  getMimeForExt as mimeGetMimeForExt,
  getMimeForFileName as mimeGetMimeForFileName
} from '../../utils/MimeUtils';
import { getAppContext, notifyChange } from './AppCore';
import { DialogService } from '../DialogService';
import { getHttpsEnabled } from './SettingsRepository';
import { getDeviceAlias } from './DeviceRepository';
import { getLogger } from '../../utils/Logger';
import { forEachConcurrently } from '../../utils/AsyncBatch';
import { progressLogThrottle } from '../../utils/ProgressLogThrottle';
import { LogContext } from '../../common/LogFormat';
import { LogDomains } from '../../common/LogDomains';
import {
  beginLocalSendPrep,
  beginLocalSendSession,
  endLocalSendPrep,
  finishLocalSend,
  getLocalSendNativeKey,
  updateLocalSendProgress,
  setLocalSendRetryInvoker
} from '../transfer/adapters/LocalSendSendAdapter';
import {
  PeerIdentity,
  clearPrep,
  getSession as getRegistrySession,
  markPeerAccepted,
  replaceTerminalSessionsForPeer,
  setPrepProgress,
  setSessionFiles,
  setStageProgress,
  updateProtocolSessionId
} from '../transfer/TransferSessionRegistry';
import { isTerminalStage, SessionFileDescriptor, SessionStage } from '../../model/transfer/TransferSession';
import {
  calculateChecksumsForFiles,
  ChecksumRunOptions
} from './ChecksumRepository';
import { isCreateChecksums } from './SettingsRepository';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SendRepository', '发送');

export interface SendResult {
  success: boolean;
  error?: NativeHttpError;

  // 接收方返回的会话 id（UUID），供多目标会话记录 receiverSessionId 以清除残留进度。
  sessionId?: string;
}

/** 发送前 /info 探活结果：区分网络不可达与目标身份不一致。 */
interface LocalSendProbeResult {
  /** 错误文本；undefined 表示探活成功。 */
  error?: string;
  /** 身份不一致：错误文本是可直接展示的操作提示，不再包装为“连接失败”。 */
  identityMismatch: boolean;
}

// ── 发送状态 ──

let sendSessions: Map<string, SendSessionState> = new Map();
// 终态会话的延迟清理定时器（会话 id → timer id）：可取消，
// 防止终态反复更新叠加定时器、会话重建后被旧定时器误删
let pendingSessionCleanups: Map<string, number> = new Map();
// 逻辑会话标识与文件标识的单调计数：同一毫秒内连续发送（连点设备、连续发文本消息）
// 不再产生重复标识（重复标识会让多个统一会话互相覆盖进度与终态归属）
let sendSessionSeq: number = 0;
let sendFileSeq: number = 0;
let activeProgress: Array<TransferProgress> = [];
// 共享 URI 收件箱：
// EntryAbility 在此写入共享 URI；SendViewModel 消费它们。
let pendingSharedUrisJson: string = '';
// 共享文件夹收件箱：系统分享的 general.folder 单独存放，避免被当成普通文件。
let pendingSharedFoldersJson: string = '';
// 共享文本收件箱：EntryAbility 在此写入分享的文本/链接内容；SendViewModel 消费它们。
let pendingSharedTextsJson: string = '';
// 外部分享被代码上限截断的数量：仅用于发送页防御性提示
let pendingSharedTruncatedCount: number = 0;

// ── 发送文件信息映射（fileId → 大小/路径）──
// 供发送方向进度事件补齐 totalBytes/filePath（新事件仅携带 progress）。

export interface SendFileInfo {
  fileId: string
  size: number
  filePath: string
}

let sendFileInfos: Record<string, SendFileInfo> = {};

export function registerSendFileInfo(info: SendFileInfo): void {
  sendFileInfos[info.fileId] = info;
}

export function getSendFileInfo(fileId: string): SendFileInfo | undefined {
  return sendFileInfos[fileId];
}

export function clearSendFileInfos(): void {
  sendFileInfos = {};
}

// 移除指定文件的元数据（ArkTS 禁止 delete，重建 Record）；会话回收时调用，避免无界累积
function removeSendFileInfos(files: Array<SendFileItem>): void {
  if (files.length === 0) {
    return;
  }
  let drop: Record<string, boolean> = {};
  for (let i = 0; i < files.length; i++) {
    drop[files[i].fileId] = true;
  }
  let next: Record<string, SendFileInfo> = {};
  let keys: Array<string> = Object.keys(sendFileInfos);
  for (let i = 0; i < keys.length; i++) {
    if (drop[keys[i]] === undefined) {
      next[keys[i]] = sendFileInfos[keys[i]];
    }
  }
  sendFileInfos = next;
}

// 预准备的发送文件缓存：当主页面提前调用 prepareSendFiles + calculateChecksums 时，
// 将结果暂存于此，发送页与发送链路可直接复用而无需重复准备。
let prePreparedItems: Array<SendFileItem> | undefined = undefined;

export function setPrePreparedItems(items: Array<SendFileItem> | undefined): void {
  prePreparedItems = items;
}

// 查看缓存但不消费（连续向多台设备发送时复用）
export function peekPrePreparedItems(): Array<SendFileItem> | undefined {
  return prePreparedItems;
}

// 清空缓存（文件列表变化时调用）
export function invalidatePrePreparedItems(): void {
  prePreparedItems = undefined;
}

export function setPendingSharedUris(json: string): void {
  pendingSharedUrisJson = json;
}

export function consumePendingSharedUris(): string {
  let json: string = pendingSharedUrisJson;
  pendingSharedUrisJson = '';
  return json;
}

export function setPendingSharedFolders(json: string): void {
  pendingSharedFoldersJson = json;
}

export function consumePendingSharedFolders(): string {
  let json: string = pendingSharedFoldersJson;
  pendingSharedFoldersJson = '';
  return json;
}

/** 记录外部分享被截断的数量；多次分享累计。 */
export function addPendingSharedTruncatedCount(count: number): void {
  if (count > 0) {
    pendingSharedTruncatedCount += count;
  }
}

/** 消费待展示的截断数量。 */
export function consumePendingSharedTruncatedCount(): number {
  let count: number = pendingSharedTruncatedCount;
  pendingSharedTruncatedCount = 0;
  return count;
}

export function setPendingSharedTexts(json: string): void {
  pendingSharedTextsJson = json;
}

export function consumePendingSharedTexts(): string {
  let json: string = pendingSharedTextsJson;
  pendingSharedTextsJson = '';
  return json;
}

// 外部分享的文本/链接因条数或字符上限被丢弃的条数：仅用于发送页文本截断提示
let pendingSharedTextTruncatedCount: number = 0;

/** 记录外部分享文本被截断的数量；多次分享累计。 */
export function addPendingSharedTextTruncatedCount(count: number): void {
  if (count > 0) {
    pendingSharedTextTruncatedCount += count;
  }
}

/** 消费待展示的文本截断数量。 */
export function consumePendingSharedTextTruncatedCount(): number {
  let count: number = pendingSharedTextTruncatedCount;
  pendingSharedTextTruncatedCount = 0;
  return count;
}

export function getActiveProgress(): Array<TransferProgress> {
  return activeProgress;
}

export function clearActiveProgress(): void {
  activeProgress = [];
}

// 与 ReceiveRepository 共享的进度辅助（activeProgress 定义于此
// 因为其生命周期同样归属于发送会话生命周期）。

export function upsertProgress(progress: TransferProgress): void {
  let found: boolean = false;
  for (let j = 0; j < activeProgress.length; j++) {
    if (activeProgress[j].sessionId === progress.sessionId &&
      activeProgress[j].fileId === progress.fileId) {
      activeProgress[j] = progress;
      found = true;
      break;
    }
  }
  if (!found) {
    activeProgress.push(progress);
  }
}

export function removeProgressForSession(sessionId: string): void {
  let cleaned: Array<TransferProgress> = [];
  for (let j = 0; j < activeProgress.length; j++) {
    if (activeProgress[j].sessionId !== sessionId) {
      cleaned.push(activeProgress[j]);
    }
  }
  activeProgress = cleaned;
  // 释放该会话的进度日志节流状态，避免节流表随会话数无限增长
  progressLogThrottle.clearSession(sessionId);
}

// ── 发送错误消息映射 ──

/** 本地化资源读取：应用上下文缺失或资源读取失败时回退英文文案 */
function localizedText(res: Resource, fallback: string): string {
  let appContext = getAppContext();
  if (appContext === undefined) {
    return fallback;
  }
  try {
    return appContext.resourceManager.getStringSync(res.id);
  } catch (_e) {
    return fallback;
  }
}

export function sendResultErrorMessage(err: NativeHttpError | undefined): string {
  if (err === undefined) {
    return '';
  }
  if (err.kind === 'statusCode') {
    if (err.status === 401) {
      return localizedText($r('app.string.send_error_unauthorized'), 'PIN required');
    } else if (err.status === 403) {
      return localizedText($r('app.string.send_error_declined'), 'Receiver declined');
    } else if (err.status === 429) {
      return localizedText($r('app.string.send_error_too_many'),
        'Too many wrong PIN attempts. Restart the receiving app or switch networks and try again');
    } else if (err.status === 409) {
      return localizedText($r('app.string.send_error_busy'), 'Recipient is busy, please try again later');
    }
    // 未知状态码落到现有逻辑
    if (err.message !== undefined && err.message.length > 0) {
      return err.message;
    }
    if (err.status !== undefined) {
      return 'HTTP ' + err.status;
    }
    return err.kind;
  }
  // 取消与部分失败是稳定的结局语义，不依赖底层 message 是否携带
  if (err.kind === 'cancelled') {
    return localizedText($r('app.string.send_error_cancelled'), 'Transfer cancelled by receiver');
  }
  if (err.kind === 'partialFailure') {
    return localizedText($r('app.string.session_error_reason_finished_with_errors'),
      'Some files failed to send');
  }
  // 非状态码错误（reqwest/io/其他）
  // 如果错误带有用户可读的消息（如 TLS 握手失败），直接使用。
  if (err.message !== undefined && err.message.length > 0) {
    // Reqwest 层超时 / 连接失败（例如接收方从未
    // 响应了 prepare-upload）会以原始英文消息呈现，例如
    // "error sending request for url (...)": "operation timed out"。
    // 将其映射为本地化、可操作的消息，而不是泄露
    // 向用户隐藏实现细节。
    if (err.kind === 'reqwest') {
      if (isTimeoutOrConnectionMessage(err.message)) {
        return localizedText($r('app.string.send_error_timeout'),
          'Receiver did not respond. Make sure the other device is open; if its network changed, ' +
          'refresh the device list and retry');
      }
      // 其他 reqwest 错误（TLS 握手失败等）保留其原始消息。
      return err.message;
    }
    return err.message;
  }
  return localizedText($r('app.string.send_error_connection'), 'Connection failed');
}

// 判断 reqwest 错误消息是否为超时/连接失败（接收方未响应）。
// sendResultErrorMessage 的消息映射与 isTimeoutOrConnectionError 的
// 会话状态判定共用该关键词表，避免双份维护产生口径分叉。
function isTimeoutOrConnectionMessage(message: string): boolean {
  let lower: string = message.toLowerCase();
  return lower.indexOf('timed out') >= 0 || lower.indexOf('timeout') >= 0 ||
    lower.indexOf('error sending request') >= 0 || lower.indexOf('connect') >= 0 ||
    lower.indexOf('connection') >= 0 || lower.indexOf('reset') >= 0;
}

// ── 发送 ──

/**
 * 发送协议协商的纯逻辑（可独立测试）。
 * 优先加密：
 * - 本地 HTTPS + 远程 HTTPS → https
 * - 本地 HTTP + 远程 HTTPS → https（升级）
 * - 本地 HTTPS + 远程 HTTP → http（明文，发送前需用户确认）
 * - 本地 HTTP + 远程 HTTP → http
 */
export function resolveSendProtocol(localHttps: boolean, remoteHttps: boolean): string {
  // 协议由接收端决定：对方支持 HTTPS 时升级，否则使用明文 HTTP。
  // 本机是否启用 HTTPS 只影响是否需要明文确认，不改变目标协议。
  return remoteHttps ? 'https' : 'http';
}

/**
 * 本次发送是否需要用户明确确认明文降级（可独立测试）。
 * 仅当发送端启用加密而接收端未启用时成立；其余组合要么全程加密，
 * 要么本机本就未要求加密。
 */
export function needsPlaintextConfirmation(localHttps: boolean, remoteHttps: boolean): boolean {
  return localHttps && !remoteHttps;
}

/** 该目标是否需要在发送前确认明文降级（读取当前加密设置）。 */
export function deviceNeedsPlaintextConfirmation(device: DiscoveredDevice): boolean {
  return needsPlaintextConfirmation(getHttpsEnabled(), device.protocol === 'https');
}

// 本次运行内已由用户确认过明文发送的设备（指纹优先，缺失时按 IP）。
// 仅用于详情页重试沿用上次确认，不参与点击设备时的逐次确认判定。
let plaintextApprovedDevices: Set<string> = new Set<string>();

function plaintextApprovalKey(device: DiscoveredDevice): string {
  return device.fingerprint.length > 0 ? device.fingerprint : device.ip;
}

/** 标记该设备已获明文发送授权（用户当次确认且发送真正开始时调用）。 */
function markPlaintextApproved(device: DiscoveredDevice): void {
  plaintextApprovedDevices.add(plaintextApprovalKey(device));
}

/** 该设备是否已在本次运行内获明文发送授权（供重试沿用）。 */
function isPlaintextApproved(device: DiscoveredDevice): boolean {
  return plaintextApprovedDevices.has(plaintextApprovalKey(device));
}

/**
 * 发送前发现会话已终态时的结果：用户取消映射为取消终态，
 * 其他原因（看门狗失败等）按普通失败返回，避免改写既有终态语义。
 */
function sendAbortedResult(unifiedSessionId: string): SendResult {
  let session = getRegistrySession(unifiedSessionId);
  if (session !== undefined && session.stage === SessionStage.cancelled) {
    return { success: false, error: { kind: 'cancelled', message: 'Send cancelled' } };
  }
  return { success: false, error: { kind: 'other', message: 'Send session already ended' } };
}

/**
 * 发送前轻量探活：/info 使用 5 秒超时。
 * prepare-upload 的总超时为 30 秒（包含接收方确认），对端换网/IP 后旧地址不可达时，
 * 用户会长时间看不到失败原因；先探活可把不可达场景收敛到 5 秒内。
 * 同时校验返回指纹与发现记录一致；返回结果区分网络不可达与目标身份不一致。
 */
async function probeDeviceReachable(device: DiscoveredDevice,
  protocol: string): Promise<LocalSendProbeResult> {
  try {
    let infoStr: string = await nativeClientInfo(protocol, device.ip, device.port);
    // 探活同时校验身份：发现条目按 IP 缓存，DHCP 复用或两台设备互换 IP 后，该地址
    // 可能已属于其他设备。HTTP 模式没有 TLS 证书固定，必须在这里拦住，
    // 避免 prepare-upload 把内容发给错误目标。
    if (device.fingerprint.length > 0) {
      let data: Record<string, Object> = JSON.parse(infoStr) as Record<string, Object>;
      let actualFingerprint: string = '';
      if (data['fingerprint'] !== undefined && data['fingerprint'] !== null) {
        actualFingerprint = data['fingerprint'] as string;
      }
      if (!isSameDeviceFingerprint(actualFingerprint, device.fingerprint)) {
        logger.warn('发送前探活发现设备身份不一致：期望 fp=' + device.fingerprint +
          ' 实际 fp=' + actualFingerprint + ' host=' + device.ip + ':' + device.port);
        return {
          error: localizedText($r('app.string.send_target_identity_changed'),
            'The target device has changed; refresh the device list and try again'),
          identityMismatch: true
        };
      }
    }
    return { identityMismatch: false };
  } catch (e) {
    return { error: String(e), identityMismatch: false };
  }
}

/**
 * 从本次失败的条目中挑出可回退句柄重试的路径模式文件。
 * 只回退同时命中 failedFiles 与 sourceFailedFiles 的条目：后者表示失败源于本地源文件
 * 打不开/读取失败；对端 HTTP 错误（如保存目录无权限时的 500）重试只会让对端重复
 * 收到发送请求，不参与回退。
 * 返回副本（pathSource=false，保留暂存句柄供 dup）；未命中项不返回。
 * 整批仅一条文本消息时不参与：其正文已随 prepare-upload 的 preview 送达，
 * 重发会让接收方收到重复消息。混合批次不展示预览，文本条目按普通文件处理，
 * 仍参与回退。
 */
export function buildPathFallbackItems(files: Array<SendFileItem>,
  failedFiles: Array<string>,
  sourceFailedFiles: Array<string>): Array<SendFileItem> {
  if (failedFiles.length === 0 || sourceFailedFiles.length === 0 || isSingleTextMessageSend(files)) {
    return [];
  }
  let failedSet: Set<string> = new Set<string>();
  for (let i = 0; i < failedFiles.length; i++) {
    failedSet.add(failedFiles[i]);
  }
  let sourceFailedSet: Set<string> = new Set<string>();
  for (let i = 0; i < sourceFailedFiles.length; i++) {
    sourceFailedSet.add(sourceFailedFiles[i]);
  }
  let items: Array<SendFileItem> = [];
  for (let i = 0; i < files.length; i++) {
    let f: SendFileItem = files[i];
    if (f.pathSource === true && failedSet.has(f.fileId) && sourceFailedSet.has(f.fileId)) {
      items.push({
        fileId: f.fileId,
        filePath: f.filePath,
        fileName: f.fileName,
        fileType: f.fileType,
        size: f.size,
        preview: f.preview,
        hash: f.hash,
        lastModified: f.lastModified,
        sourceFd: f.sourceFd,
        pathSource: false
      });
    }
  }
  return items;
}

export async function sendToDevice(
  device: DiscoveredDevice,
  files: Array<SendFileItem>,
  nativeSendKey: string,
  unifiedSessionId: string,
  allowPlaintext: boolean
): Promise<SendResult> {
  // 会话可能在文件打开/PIN 弹窗期间被取消：终态后不再启动发送，
  // 否则取消只落到注册表，后端仍会把文件发出去
  if (unifiedSessionId.length > 0 && isUnifiedSessionTerminal(unifiedSessionId)) {
    logger.debug('发送前会话已终态，跳过：对端=' + device.alias);
    return sendAbortedResult(unifiedSessionId);
  }
  // 待生效的 LocalSend 设置由壳层提示卡/设置页手动重启应用；发送请求读取原生运行态
  // 快照（旧端口/协议/昵称），与运行中的服务器保持一致，此处不自动重启以免静默中断其他传输。

  // 协议协商逻辑（优先加密，明文需用户确认）：
  let localHttps = getHttpsEnabled();
  let remoteHttps = device.protocol === 'https';
  let actualProtocol: string = resolveSendProtocol(localHttps, remoteHttps);
  let plaintextDowngrade: boolean = needsPlaintextConfirmation(localHttps, remoteHttps);

  // 防御纵深：本页未确认明文降级时不放行；正常入口已先弹风险确认。
  // 保留该拒绝分支，避免将来新增发送入口绕过确认。
  if (plaintextDowngrade && !allowPlaintext) {
    let errorMsg = localizedText($r('app.string.protocol_mismatch_error'),
      'Protocol mismatch: receiver does not support HTTPS').replace('%s', device.alias);
    logger.warn('未确认明文降级，已拒绝',
      { direction: 'send', targetAlias: device.alias, protocol: 'http' });
    return { success: false, error: { kind: 'other', message: errorMsg } };
  }
  let sendCtx: LogContext = {
    direction: 'send',
    targetAlias: device.alias,
    protocol: actualProtocol
  };

  logger.debug('协议协商结果：' + actualProtocol, sendCtx);
  if (plaintextDowngrade) {
    // 安全事件留痕：用户已确认本次以明文发送，便于排查「为什么发了明文」
    logger.warn('用户已确认明文发送：对端=' + device.alias + '(' + device.ip + ')', sendCtx);
  }

  // 发送前先做一次 /info 探活：对端换网后旧 IP 不可达时，prepare-upload 会等满
  // 30 秒总超时才报错；探活 5 秒超时可让失败浮卡尽快出现。探活同时校验目标指纹。
  let probe: LocalSendProbeResult = await probeDeviceReachable(device, actualProtocol);
  // 探活期间用户可能已取消：优先按取消收口，不再打开文件、不进入发送
  if (unifiedSessionId.length > 0 && isUnifiedSessionTerminal(unifiedSessionId)) {
    logger.debug('探活期间会话已终态，跳过发送', sendCtx);
    return sendAbortedResult(unifiedSessionId);
  }
  if (probe.error !== undefined) {
    if (!probe.identityMismatch) {
      logger.warn('发送前探活失败，按连接失败处理：' + probe.error, sendCtx);
    }
    return {
      success: false,
      error: probe.identityMismatch ?
        { kind: 'other', message: probe.error } :
        { kind: 'reqwest', message: 'connection failed: ' + probe.error }
    };
  }

  let target: NativeTargetDevice = {
    ip: device.ip,
    port: device.port,
    fingerprint: device.fingerprint,
    protocol: actualProtocol
  };
  // 记录发送文件信息（元数据），供发送方向进度事件补齐 totalBytes/filePath。
  // 内容 fd 不在本层长期持有：每次 nativeSendFiles 调用前取用（优先复用条目携带的暂存句柄，
  // 由 Rust 侧以 pread 从文件头读取，不依赖共享偏移；缺失/失效时按路径打开，见下方重试循环）。
  let totalBytes: number = 0;
  let hashedCount: number = 0;
  for (let i = 0; i < files.length; i++) {
    let f = files[i];
    totalBytes = totalBytes + f.size;
    if (f.hash !== undefined && f.hash.length > 0) {
      hashedCount++;
    }
    registerSendFileInfo({
      fileId: f.fileId,
      size: f.size,
      filePath: f.filePath
    });
  }
  // 只输出一行汇总：逐文件日志在数百个文件时会单独占满日志缓冲，淹没真正有用的记录
  logger.debug('发送清单 文件数=' + files.length + ' 总字节=' + totalBytes + ' 已带校验和=' + hashedCount,
    sendCtx);
  logger.debug('发送地址：' + actualProtocol + '://' + device.ip + ':' + device.port, sendCtx);
  // 接收方开启 PIN 保护时，prepare-upload 会返回 401（PIN required）。
  // 这里弹出输入框让用户输入 PIN 后带 pin 重试；用户取消则按 401 错误结束。
  const MAX_PIN_ATTEMPTS = 5;
  const MAX_BUSY_RETRIES = 2;
  let pinAttempts = 0;
  let busyRetries = 0;
  let result: NativeSendResult | undefined = undefined;
  // 本次尝试实际发送的条目：路径模式失败后只把失败条目改为句柄模式重试
  let attemptFiles: Array<SendFileItem> = files;
  // 路径模式已回退句柄重试过：只回退一次，避免反复建立接收方会话
  let pathFallbackApplied: boolean = false;
  // 未参与回退重试的失败文件：回退成功时仍需按部分失败收口
  let failedElsewhere: Array<string> = [];
  // 当前迭代已打开、尚未交由 Rust 接管的文件句柄（nativeSendFiles 正常返回后
  // Rust 对所有传入 fd 全权负责并关闭；仅当调用抛异常时才由本层关闭避免泄漏）
  let pendingFileHandles: Array<fs.File> = [];
  try {
    while (true) {
      if (unifiedSessionId.length > 0 && isUnifiedSessionTerminal(unifiedSessionId)) {
        logger.debug('发送前会话已终态，跳过本次尝试', sendCtx);
        return sendAbortedResult(unifiedSessionId);
      }
      // 每次发送前重新打开源文件 fd：上一次 nativeSendFiles（无论成功/失败/可重试错误）
      // 返回后，Rust 已关闭全部传入 fd，重试必须重新打开
      let nativeFiles: Array<NativeFileToSend> = [];
      let opened: Array<fs.File> = [];
      let handles: Array<fs.File | undefined> = [];
      // 回退重试阶段按句柄打开失败的条目：只剔除该文件，不中止其余文件
      let openFailed: Array<boolean> = [];
      let attemptFailedIds: Array<string> = [];
      for (let i = 0; i < attemptFiles.length; i++) {
        handles.push(undefined);
        openFailed.push(false);
      }
      try {
        // 受限并发打开：串行打开数百个选择器/媒体库来源的文件会让对端迟迟收不到发送请求
        let openStartMs: number = Date.now();
        let reusedCount: number = 0;
        let openedCount: number = 0;
        let dupFailedCount: number = 0;
        let noFdCount: number = 0;
        let pathSourceCount: number = 0;
        await forEachConcurrently(attemptFiles.length, async (index: number): Promise<void> => {
          let f: SendFileItem = attemptFiles[index];
          // 路径模式：不打开 fd，prepare 先发，Rust 在上传时逐文件打开。
          if (f.pathSource === true) {
            pathSourceCount++;
            return;
          }
          let sourceFd: number | undefined = f.sourceFd;
          // 优先 dup 暂存阶段已打开的句柄：同一文件不重复 open（失效时回退为普通打开）。
          // dup 副本与暂存句柄共享文件偏移，但 Rust 侧以 pread 从文件头读取、不推进偏移，
          // 因此重发与多会话并发复用同一句柄都不会读错位置。
          if (sourceFd !== undefined) {
            let duped: fs.File | undefined = undefined;
            try {
              duped = fs.dup(sourceFd);
              // 句柄可能在“暂存句柄关闭→操作系统复用该 fd 编号”后被别的文件占用：
              // 用条目已知大小校验，不一致则丢弃并回退按路径打开，避免发错文件
              if (fs.statSync(duped.fd).size === f.size) {
                handles[index] = duped;
                reusedCount++;
                return;
              }
            } catch (_dupErr) {
            }
            if (duped !== undefined) {
              try {
                fs.closeSync(duped);
              } catch (_closeErr) {
              }
            }
            dupFailedCount++;
          } else {
            noFdCount++;
          }
          try {
            handles[index] = await fs.open(f.filePath, fs.OpenMode.READ_ONLY);
            openedCount++;
          } catch (openOneErr) {
            // 首次发送沿用整体失败语义；回退重试阶段只把该文件计入失败，
            // 其余文件继续发送（单文件失败不拖垮整个会话）
            if (!pathFallbackApplied) {
              throw new Error(String(openOneErr));
            }
            openFailed[index] = true;
            logger.warn('句柄回退打开失败，按单文件失败处理：' + f.filePath);
          }
        });
        logger.debug('打开发送文件句柄耗时=' + (Date.now() - openStartMs) + 'ms 文件数=' +
          attemptFiles.length + ' 复用句柄=' + reusedCount + ' 新打开=' + openedCount +
          ' dup失败=' + dupFailedCount + ' 无句柄=' + noFdCount + ' 路径模式=' + pathSourceCount +
          ' 回退重试=' + pathFallbackApplied, sendCtx);
        for (let i = 0; i < attemptFiles.length; i++) {
          let f = attemptFiles[i];
          // 回退阶段打不开句柄的文件不进入本次协议会话，避免拖垮其余文件
          if (openFailed[i]) {
            attemptFailedIds.push(f.fileId);
            continue;
          }
          if (f.pathSource === true) {
            nativeFiles.push({
              fileId: f.fileId,
              filePath: f.filePath,
              fileName: f.fileName,
              fileType: f.fileType,
              size: f.size,
              fd: -1,
              preview: f.preview,
              sha256: f.hash,
              lastModified: f.lastModified
            });
            continue;
          }
          let file: fs.File | undefined = handles[i];
          if (file === undefined) {
            throw new Error('源文件句柄缺失：' + f.filePath);
          }
          opened.push(file);
          nativeFiles.push({
            fileId: f.fileId,
            filePath: f.filePath,
            fileName: f.fileName,
            fileType: f.fileType,
            size: f.size,
            fd: file.fd,
            preview: f.preview,
            sha256: f.hash,
            lastModified: f.lastModified
          });
        }
        for (let i = 0; i < attemptFailedIds.length; i++) {
          if (failedElsewhere.indexOf(attemptFailedIds[i]) < 0) {
            failedElsewhere.push(attemptFailedIds[i]);
          }
        }
        if (nativeFiles.length === 0) {
          // 回退重试阶段全部句柄都打不开：不再建协议会话，按整体失败收口
          for (let k = 0; k < opened.length; k++) {
            try {
              fs.closeSync(opened[k]);
            } catch (_ce) {
            }
          }
          opened = [];
          logger.error('回退重试无可用源文件句柄', sendCtx);
          result = {
            sessionId: '',
            success: false,
            failedFiles: attemptFailedIds,
            sourceFailedFiles: [],
            error: { kind: 'other', message: '源文件句柄打开失败' }
          };
          break;
        }
      } catch (openErr) {
        // 任一源文件打开失败（如授权失效）：关闭已打开句柄，按整体失败返回。
        // 并发打开时在途任务仍可能成功返回句柄，故以 handles 全量为准关闭
        for (let k = 0; k < handles.length; k++) {
          let handle: fs.File | undefined = handles[k];
          if (handle === undefined) {
            continue;
          }
          try {
            fs.closeSync(handle);
          } catch (_ce) {
          }
          handles[k] = undefined;
        }
        opened = [];
        logger.error('打开源文件失败：' + openErr, sendCtx);
        notifyChange();
        return { success: false, error: { kind: 'other', message: String(openErr) } };
      }
      // 句柄打开期间用户可能已取消：取消已落到注册表，后端尚未接管句柄，
      // 此时必须关闭本次打开的句柄并停止发送，否则对端仍会收到文件
      if (unifiedSessionId.length > 0 && isUnifiedSessionTerminal(unifiedSessionId)) {
        for (let k = 0; k < opened.length; k++) {
          try {
            fs.closeSync(opened[k]);
          } catch (_ce) {
          }
        }
        opened = [];
        logger.debug('打开文件后发现会话已终态，跳过发送', sendCtx);
        return sendAbortedResult(unifiedSessionId);
      }
      pendingFileHandles = opened;
      let roundTripStartMs: number = Date.now();
      result = await nativeSendFiles(target, getDeviceAlias(), nativeFiles, nativeSendKey);
      logger.debug('发送请求往返耗时=' + (Date.now() - roundTripStartMs) + 'ms success=' + result.success, sendCtx);
      // Rust 已接管全部 fd 并负责关闭；本层不再关闭，避免 double-close
      pendingFileHandles = [];
      if (result.success) {
        if (failedElsewhere.length === 0) {
          logger.debug('发送成功', { sessionId: result.sessionId, direction: 'send' });
          notifyChange();
          return { success: true, sessionId: result.sessionId };
        }
        // 回退重试成功，但首次尝试还有未参与回退的失败文件：按部分失败收口
        result = {
          sessionId: result.sessionId,
          success: false,
          failedFiles: failedElsewhere.slice(),
          sourceFailedFiles: [],
          error: {
            kind: 'partialFailure',
            message: failedElsewhere.length + ' of ' + files.length + ' files failed'
          }
        };
        break;
      }
      let err = result.error;
      // 路径模式条目在原生侧因本地源文件不可读失败时，该文件计入 failedFiles 与
      // sourceFailedFiles，其余文件仍会正常上传；这里只把这类失败条目改为句柄模式
      // 重发一次，避免一个文件失败拖垮整批。对端 HTTP 错误（如保存目录无权限/不存在
      // 的 500）不在 sourceFailedFiles 中，不回退——否则对端会重复收到发送请求。
      // （整批仅一条文本消息时由 buildPathFallbackItems 排除，避免重发 preview；
      // 混合批次中的文本条目按普通文件参与回退）
      if (err !== undefined && err.kind === 'partialFailure' && !pathFallbackApplied &&
        result.failedFiles.length > 0 && result.sourceFailedFiles.length > 0) {
        let retryItems: Array<SendFileItem> = buildPathFallbackItems(attemptFiles, result.failedFiles,
          result.sourceFailedFiles);
        if (retryItems.length > 0) {
          // 未参与回退的失败文件保留到最终结果
          let retriedSet: Set<string> = new Set<string>();
          for (let i = 0; i < retryItems.length; i++) {
            retriedSet.add(retryItems[i].fileId);
          }
          for (let i = 0; i < result.failedFiles.length; i++) {
            let failedId: string = result.failedFiles[i];
            if (!retriedSet.has(failedId) && failedElsewhere.indexOf(failedId) < 0) {
              failedElsewhere.push(failedId);
            }
          }
          // 首次会话仍有接收方待结束状态：先取消，避免回退重试被 409 忙拒绝。
          // 已成功上传的文件不会因取消而撤销（接收方已落盘）。
          if (result.sessionId.length > 0) {
            let retryCancelTarget: NativeCancelTarget = {
              ip: device.ip,
              port: device.port,
              fingerprint: device.fingerprint,
              protocol: actualProtocol
            };
            try {
              await nativeCancelTransfer(retryCancelTarget, result.sessionId);
              logger.debug('回退前已取消首次会话 sessionId=' + result.sessionId, sendCtx);
            } catch (_ce) {
              logger.warn('回退前取消首次会话失败（继续重试）：' + String(_ce), sendCtx);
            }
          }
          attemptFiles = retryItems;
          pathFallbackApplied = true;
          logger.warn('路径模式发送失败，回退句柄重试 文件数=' + retryItems.length, sendCtx);
          continue;
        }
      }
      if (err !== undefined && err.kind === 'statusCode' && err.status === 401 && pinAttempts < MAX_PIN_ATTEMPTS) {
        // 用户取消（askForPin 返回 undefined）时跳出循环，按 401 错误结束
        let pin: string | undefined = await askForPin(device.alias, pinAttempts > 0);
        pinAttempts++;
        if (pin === undefined || pin.length === 0) {
          break;
        }
        target.pin = pin;
        logger.debug('使用 PIN 重试发送', { targetAlias: device.alias, direction: 'send' });
        continue;
      }
      // 409 = 接收方正忙（有残留 session）：等待后重试。
      // 协议响应不携带对方的 sessionId，无法定向清理；不猜测进程级「当前发送会话」，
      // 避免并发发送时把其他会话的标识发给本接收方
      if (err !== undefined && err.kind === 'statusCode' && err.status === 409 && busyRetries < MAX_BUSY_RETRIES) {
        busyRetries++;
        logger.debug('接收方忙碌（409），等待后重试 ' + busyRetries, sendCtx);
        // 等待接收端处理上一会话并释放 session slot
        await new Promise<void>((resolve: (value: void) => void) => setTimeout(() => resolve(), 800));
        continue;
      }
      break;
    }
    if (result !== undefined) {
      // 回退重试的失败文件并回最终结果（去重），供会话历史与失败明细使用
      if (!result.success && failedElsewhere.length > 0) {
        let merged: Array<string> = failedElsewhere.slice();
        for (let i = 0; i < result.failedFiles.length; i++) {
          if (merged.indexOf(result.failedFiles[i]) < 0) {
            merged.push(result.failedFiles[i]);
          }
        }
        result.failedFiles = merged;
      }
      // 发送失败后向接收端发送 cancel，清理可能残留的 session。
      // 只用本会话发送结果携带的接收方会话标识：prepare 阶段失败时尚无该标识，
      // 不能回退到进程级「当前发送会话」（并发发送下会指向其他设备/会话）
      let cancelSessionId: string = result.sessionId.length > 0 ? result.sessionId : '';
      // 只在有 sessionId 时发送 cancel（空 sessionId 对上游无意义）
      if (cancelSessionId.length > 0) {
        let cancelTarget: NativeCancelTarget = {
          ip: device.ip,
          port: device.port,
          fingerprint: device.fingerprint,
          protocol: actualProtocol
        };
        try {
          await nativeCancelTransfer(cancelTarget, cancelSessionId);
          logger.debug('发送失败后已发送取消 sessionId=' +
            cancelSessionId + '...)', { direction: 'send' });
        } catch (_ce) {
          logger.warn('发送失败后补发取消失败（非致命）：' + String(_ce), { direction: 'send' });
        }
      } else {
        logger.debug('无可用 sessionId，跳过发送失败后的取消', { direction: 'send' });
      }
      return finishSendFailure(result, files);
    }
    return { success: false, error: { kind: 'other', message: 'Send cancelled' } };
  } catch (e) {
    // 调用抛异常（Rust 未接管 fd）：关闭本次已打开句柄，避免泄漏
    for (let k = 0; k < pendingFileHandles.length; k++) {
      try {
        fs.closeSync(pendingFileHandles[k]);
      } catch (_ce) {
      }
    }
    pendingFileHandles = [];
    logger.error('发送异常：' + e, { direction: 'send' });
    notifyChange();
    return { success: false, error: { kind: 'other', message: String(e) } };
  } finally {
    nativeFlushRustLogs();
  }
}

// 弹出 PIN 输入弹窗，等待用户输入；用户取消返回 undefined
function askForPin(deviceName: string, isRetry: boolean): Promise<string | undefined> {
  let pinErrorHint = '';
  if (isRetry) {
    pinErrorHint = localizedText($r('app.string.pin_dialog_error'), 'PIN code incorrect, please try again');
  }
  return new Promise<string | undefined>((resolve) => {
    DialogService.showPinDialog(deviceName, pinErrorHint, (pin: string) => {
      if (pin.length > 0) {
        resolve(pin);
      } else {
        resolve(undefined);
      }
    });
  });
}

// 发送失败结果处理：单条文本消息的「拒绝/仅预览送达/部分失败」结局按已送达处理。
// 文本消息判据由 model/SendTextPreparation.ets 的纯函数 isSingleTextMessageSend 唯一提供，
// 依据是条目承载的文本内容信息（preview），而非仅内容类型——用户主动选择的
// .txt 文件同为文本类型却不带 preview，必须与手动输入的文本消息区分。
function finishSendFailure(result: NativeSendResult, files: Array<SendFileItem>): SendResult {
  let sid: string = result.sessionId ?? '';
  // 204：接收端仅取走预览未接收文件，文本消息内容已随预览送达
  if (result.error !== undefined && result.error.kind === 'statusCode' && result.error.status === 204 &&
    isSingleTextMessageSend(files)) {
    logger.debug('单条文本消息已送达（HTTP 204，仅预览送达）',
      { sessionId: result.sessionId, direction: 'send' });
    notifyChange();
    return { success: true, sessionId: sid };
  }
  // 403：接收端查看了文本消息预览后拒绝接收文件，内容已送达
  if (result.error !== undefined && result.error.kind === 'statusCode' && result.error.status === 403 &&
    isSingleTextMessageSend(files)) {
    logger.debug('单条文本消息接收方已查看但拒绝（403）', { sessionId: result.sessionId, direction: 'send' });
    notifyChange();
    return { success: true, sessionId: sid };
  }
  // partialFailure：整批仅此一条文本消息时，未接收文件不构成发送失败
  if (result.error !== undefined && result.error.kind === 'partialFailure' && isSingleTextMessageSend(files)) {
    logger.debug('单条文本消息已送达（部分失败，仅预览）',
      { sessionId: result.sessionId, direction: 'send' });
    notifyChange();
    return { success: true, sessionId: sid };
  }
  let errorMsg = 'Send failed: ' + result.failedFiles.join(', ');
  if (result.error !== undefined && result.error.message !== undefined) {
    errorMsg = result.error.message;
  }
  if (result.error !== undefined && result.error.kind === 'statusCode') {
    logger.info('发送被拒绝：HTTP ' + result.error.status, { sessionId: result.sessionId, direction: 'send' });
  } else if (result.error !== undefined && result.error.kind === 'cancelled') {
    // 用户主动取消（删除通知/点击取消）是预期终态，不按错误记录
    logger.info('发送已取消', { sessionId: result.sessionId, direction: 'send' });
    if (errorMsg.length > 0) {
      logger.debug('取消原因：' + errorMsg, { sessionId: result.sessionId, direction: 'send' });
    }
  } else {
    logger.error('发送失败：' + errorMsg, { sessionId: result.sessionId, direction: 'send' });
  }
  notifyChange();
  return { success: false, error: result.error, sessionId: sid };
}

// ── 发送进度日志（由 ReceiveRepository 为发送方向事件调用） ──

export function handleSendProgress(progress: TransferProgress): void {
  let sessionId: string = progress.sessionId;
  let fileId: string = progress.fileId;
  let bytesSent: number = progress.bytesSent;
  let totalBytes: number = progress.totalBytes;
  let key: string = sessionId + ':progress';
  // 终态（完成）日志必发；进行中日志按会话聚合为每 5 秒最多一条，避免多文件放大日志量。
  let completed: boolean = bytesSent >= totalBytes && totalBytes > 0;

  if (completed) {
    // 逐文件完成日志按会话节流：上千文件逐条写日志会长时间占用主线程
    if (progressLogThrottle.shouldLog(sessionId + ':completed', Date.now())) {
      logger.debug('文件上传完成', { sessionId: sessionId, fileId: fileId, direction: 'send' });
    }
  } else if (progressLogThrottle.shouldLog(key, Date.now())) {
    logger.debug('传输进度：' + bytesSent + '/' + totalBytes + ' 字节',
      { sessionId: sessionId, fileId: fileId, direction: 'send' });
  }
}

// ── 文件暂存 / 准备 ──

/** URI 文本解码失败时回退原串，避免畸形百分号转义抛出异常。 */
function decodeUriText(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch (_e) {
    return value;
  }
}

function extractFileName(uri: string): string {
  let decoded: string = decodeUriText(uri);
  let idx = decoded.lastIndexOf('/');
  if (idx >= 0) {
    return decoded.substring(idx + 1);
  }
  return '';
}

/**
 * 构造待发送条目（全部 LocalSend 发送入口唯一的条目构造点）。
 * @param uris 待准备条目的源定位列表
 * @param manualTextUris 可选的「手动文本来源」源定位列表：命中该列表的条目
 *   读取文本内容作为 preview 候选；仅当选择批次为单条文本消息且准备结果仍为文本条目时保留，
 *   混合批次按普通文本文件发送；未传入时不补设任何 preview
 * @param knownMeta 可选的「已读到的源文件元数据」：命中者直接复用，不再为同一文件 open/stat
 * @param knownFds 可选的「已打开的源文件句柄」：命中者随条目下传，
 *   发送以 dup 复用并由 Rust 以 pread 从文件头读取；校验和 dup 后归位偏移；网页分享直接借用
 * @returns 发送条目列表（准备失败的条目被跳过）
 */
export async function prepareSendFiles(
  uris: Array<string>,
  manualTextUris?: Array<string>,
  knownMeta?: Map<string, SourceFileMeta>,
  knownFds?: Map<string, number>
): Promise<Array<SendFileItem>> {
  // 手动文本来源集合：命中者读取 preview 候选（承载文本消息内容）。
  // 最终是否保留由整批条目数决定（仅单条文本消息保留）；未传入该列表时集合为空。
  let manualTextSourceUris: Set<string> = new Set();
  if (manualTextUris !== undefined) {
    for (let m = 0; m < manualTextUris.length; m++) {
      manualTextSourceUris.add(manualTextUris[m]);
    }
  }
  let items: Array<SendFileItem> = [];
  // 受限并发读取元数据：串行打开选择器 URI 时，文件数达到数十个后整体耗时会明显拉长，
  // 而发送需要等到全部条目就绪才能发起；完成后按下标落位，顺序与入参一致
  let slots: Array<SendFileItem | undefined> = [];
  for (let i = 0; i < uris.length; i++) {
    slots.push(undefined);
  }
  let prepareStartMs: number = Date.now();
  await forEachConcurrently(uris.length, async (index: number): Promise<void> => {
    try {
      slots[index] = await buildSendFileItem(uris[index], index, manualTextSourceUris, knownMeta, knownFds);
    } catch (e) {
      // 单个文件不可用（授权失效/已删除等）时跳过该条目，不影响其余文件
      logger.warn('准备文件失败：' + e);
    }
  });
  logger.debug('准备文件元数据耗时=' + (Date.now() - prepareStartMs) + 'ms 文件数=' + uris.length);
  let withFdCount: number = 0;
  for (let i = 0; i < slots.length; i++) {
    let item: SendFileItem | undefined = slots[i];
    if (item !== undefined) {
      items.push(item);
      if (item.sourceFd !== undefined) {
        withFdCount++;
      }
    }
  }
  // 与 LocalSend 发送端一致：仅整批恰好一条文本消息时保留 preview；
  // 混合批次按普通文本文件发送，避免接收端把整个批次识别为文本消息。
  // 以入参 uris 长度判定整批，部分文件准备失败时仍按用户选择的批次语义处理。
  if (!(uris.length === 1 && isSingleTextMessageSend(items))) {
    let removedPreviewCount: number = 0;
    for (let i = 0; i < items.length; i++) {
      if (items[i].preview !== undefined) {
        items[i].preview = undefined;
        removedPreviewCount++;
      }
    }
    if (removedPreviewCount > 0) {
      logger.debug('混合批次已移除文本预览 条目=' + removedPreviewCount);
    }
  }
  logger.debug('准备条目带句柄=' + withFdCount + ' 文件数=' + items.length);
  return items;
}

/**
 * 构造单个发送文件条目：解析并净化文件名，取真实大小/修改时间，
 * 手动文本条目读取 preview 候选；是否保留由 prepareSendFiles 按整批判定。
 * knownMeta 命中时直接复用已读到的元数据，跳过为同一文件再次 open/stat。
 */
async function buildSendFileItem(uri: string, index: number,
  manualTextSourceUris: Set<string>, knownMeta?: Map<string, SourceFileMeta>,
  knownFds?: Map<string, number>): Promise<SendFileItem> {
  let known: SourceFileMeta | undefined = knownMeta !== undefined ? knownMeta.get(uri) : undefined;
  // 文件夹条目的 wireName 已由扫描阶段逐段净化；不要再对整段调用 sanitize，
  // 否则会把 '/' 替换掉。普通文件仍按 URI 末段净化。
  let rawName: string = known !== undefined && known.wireName !== undefined ?
    known.wireName : extractFileName(uri);
  if (known === undefined || known.wireName === undefined) {
    if (rawName === '' || rawName.length > 200) {
      rawName = 'file_' + Date.now();
    }
    rawName = nativeSanitizeFileName(rawName);
  }
  let filePath: string = known !== undefined && known.sourcePath !== undefined ? known.sourcePath : uri;
  let pathSource: boolean = known !== undefined && known.sourcePath !== undefined;
  // 文档 Picker 的 file://docs/... 与沙箱路径可直接交给 Rust 按路径打开；
  // 图库 file://media/... 仍用 fd，避免媒体库授权只对 URI 生效。
  if ((known === undefined || known.sourcePath === undefined) && !uri.startsWith('file://media/')) {
    if (uri.startsWith('file://docs/')) {
      try {
        let converted: string = new fileUri.FileUri(uri).path;
        if (converted.length > 0) {
          filePath = converted;
          pathSource = true;
        }
      } catch (_e) {
      }
    } else if (!uri.startsWith('file://')) {
      pathSource = true;
    }
  }
  let size: number;
  let lastModified: number;
  if (known !== undefined) {
    // 暂存阶段已按同一来源（已打开句柄）读过：直接复用，省掉一次 open/stat 往返
    size = known.size;
    lastModified = known.lastModified;
  } else {
    // filePath 直接承载源定位（picker URI 或沙箱路径），不复制文件到沙箱；
    // 发送时由 sendToDevice 复用暂存句柄（或按需打开）直读源文件；
    // 此处仅在缺少已知元数据时 open+stat 取真实大小/修改时间后立即关闭
    let file = await fs.open(filePath, fs.OpenMode.READ_ONLY);
    try {
      let stat = fs.statSync(file.fd);
      size = stat.size;
      // fs.Stat.mtime 为距 1970 的秒数，统一转为 Unix 毫秒
      lastModified = Math.floor(stat.mtime * 1000);
    } finally {
      fs.closeSync(file);
    }
  }
  // preview 候选：仅对手动输入文本条目读取，最终是否保留由 prepareSendFiles
  // 按整批判定（仅整批单条文本消息保留，混合批次按普通文本文件发送）。
  // 文件选择器选取的 txt 文件不读取；文本临时文件缺失/不可读时 preview 留空。
  let preview: string | undefined = undefined;
  if (manualTextSourceUris.has(uri)) {
    try {
      preview = fs.readTextSync(uri);
    } catch (e) {
      logger.warn('读取手动文本预览失败：' + e);
    }
  }
  let item: SendFileItem = {
    fileId: 'send_' + index + '_' + Date.now(),
    filePath: filePath,
    fileName: rawName,
    fileType: mimeGetMimeForFileName(rawName),
    size: size,
    preview: preview,
    lastModified: lastModified,
    pathSource: pathSource
  };
  // 暂存阶段已打开过的句柄：随条目下传，发送 dup 复用（Rust 以 pread 读取）、校验和归位后读、网页分享借用
  let knownFd: number | undefined = knownFds !== undefined ? knownFds.get(uri) : undefined;
  if (knownFd !== undefined) {
    item.sourceFd = knownFd;
  }
  return item;
}

// 带 context 的纯路径函数：冷启动/清除缓存清理与运行期读取共用同一口径。
function sendThumbnailDirOf(context: common.Context): string {
  return context.cacheDir + '/send/';
}

// 旧版本遗留的发送临时目录（已不再写入，由冷启动与清除缓存清理）。
function legacySendDirOf(context: common.Context): string {
  return context.filesDir + '/send/';
}

/** 旧版发送临时目录当前字节数（目录已不再写入，供设置页展示缓存大小）。 */
export function legacySendDirBytes(): number {
  let appContext = getAppContext();
  if (appContext === undefined) {
    return 0;
  }
  let dir: string = legacySendDirOf(appContext);
  let total: number = 0;
  try {
    let entries: Array<string> = fs.listFileSync(dir);
    for (let i = 0; i < entries.length; i++) {
      try {
        let stat = fs.lstatSync(dir + entries[i]);
        if (!stat.isDirectory()) {
          total += stat.size;
        }
      } catch (_e) {
      }
    }
  } catch (_e) {
  }
  return total;
}

// 带 context 的清理变体：供进程内首次冷启动清理（EntryAbility.onWindowStageCreate 延迟回调）
// 与清除缓存共用，清扫 {cacheDir}/send/（发送缩略图缓存）与旧版本遗留的
// {filesDir}/send/（旧版手动文本暂存，已不再写入，全量删除安全）。
// 显式传入 context 以服务两处调用方，不依赖 AppCore 当前上下文。返回实际释放的字节数。
export function cleanupSendDirWithContext(context: common.UIAbilityContext): number {
  return clearDirContents(sendThumbnailDirOf(context)) + clearDirContents(legacySendDirOf(context));
}

// 「发送文本」目录：发送产物（sharedText_*.txt）与手动暂存文本的统一落盘目录，
// 位于应用私有持久目录（filesDir）下，不受系统缓存回收策略影响；写入与清空共用本函数，
// 保证读 / 写 / 删除的路径口径一致。应用上下文缺失时返回空串，由调用方短路处理。
export function sendTextDir(): string {
  let appContext = getAppContext();
  if (appContext === undefined) {
    return '';
  }
  return appContext.filesDir + '/text_send/';
}

// 「发送缩略图」目录：发送侧预览缩略图的暂存目录，位于应用私有缓存目录
// （cacheDir/send/）下——仅供 Rust 起服读取一次，随发送会话释放删除；
// 冷启动与清除缓存清扫（cleanupSendDirWithContext）也会回收这里的残留文件。
// 应用上下文缺失时返回空串，由调用方跳过缩略图。
export function sendThumbnailDir(): string {
  let appContext = getAppContext();
  if (appContext === undefined) {
    return '';
  }
  return sendThumbnailDirOf(appContext);
}

// 清空目录内全部文件（目录不存在时静默跳过），best-effort：单文件删除失败不阻塞。
// 返回实际释放的字节数，供「清除缓存」提示使用。
function clearDirContents(dirPath: string): number {
  let removedBytes: number = 0;
  try {
    let entries = fs.listFileSync(dirPath);
    for (let i = 0; i < entries.length; i++) {
      let path: string = dirPath + entries[i];
      try {
        let size: number = fs.lstatSync(path).size;
        fs.unlinkSync(path);
        removedBytes += size;
      } catch (_e) {
      }
    }
  } catch (_e) {
  }
  return removedBytes;
}

/**
 * 按路径删除应用自建文本目录内的指定文件（best-effort：单个失败不中断，其余照常处理）。
 * 调用方须已按 `collectSelfBuiltFilePaths` 筛出收发文本目录内的路径——本方法不再二次校验，
 * 以免路径口径与判定口径分叉。
 * @returns 实际删除的文件数
 */
export function removeSendTextFiles(paths: Array<string>): number {
  if (paths.length === 0) {
    return 0;
  }
  let removed: number = 0;
  for (let i = 0; i < paths.length; i++) {
    try {
      fs.unlinkSync(paths[i]);
      removed++;
    } catch (_e) {
      // 文件缺失或删除失败——静默跳过，不阻断其余文件
    }
  }
  return removed;
}

/**
 * 收集发送侧仍持有的文件定位：预准备暂存项、发送会话文件与在途进度文件。
 * 供任务历史删除自建文本时判断路径是否仍被发送暂存/在途发送引用。
 */
export function getSendReferencedFilePaths(): Array<string> {
  let result: Array<string> = [];
  let seen: Set<string> = new Set<string>();
  let addPath = (path: string | undefined): void => {
    if (path === undefined || path.length === 0 || seen.has(path)) {
      return;
    }
    seen.add(path);
    result.push(path);
  };
  if (prePreparedItems !== undefined) {
    for (let i = 0; i < prePreparedItems.length; i++) {
      addPath(prePreparedItems[i].filePath);
    }
  }
  sendSessions.forEach((state: SendSessionState) => {
    for (let i = 0; i < state.files.length; i++) {
      addPath(state.files[i].filePath);
    }
  });
  let progressList: Array<TransferProgress> = getActiveProgress();
  for (let i = 0; i < progressList.length; i++) {
    addPath(progressList[i].filePath);
  }
  return result;
}

export function processSharedUris(urisJson: string): Array<StagedFile> {
  let uris: Array<string> = [];
  try {
    let parsed: Object = JSON.parse(urisJson);
    if (Array.isArray(parsed)) {
      uris = parsed as Array<string>;
    }
  } catch (_e) {
    return [];
  }

  const IMAGE_EXTS: Array<string> = ['jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp', 'heic', 'svg'];
  let result: Array<StagedFile> = [];

  for (let i = 0; i < uris.length; i++) {
    let uri: string = uris[i];
    let decoded: string = decodeUriText(uri);
    let lastSlash: number = decoded.lastIndexOf('/');
    let fileName: string = lastSlash >= 0 ? decoded.substring(lastSlash + 1) : 'file_' + Date.now();
    let dot: number = fileName.lastIndexOf('.');
    let ext: string = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
    let isImg: boolean = IMAGE_EXTS.indexOf(ext) >= 0;
    let mime: string = mimeGetMimeForExt(ext);
    result.push({
      uri: uri,
      fileName: fileName,
      fileType: mime,
      isImage: isImg
    });
  }

  return result;
}

// ── 发送会话管理 ──

export function getSendSessions(): Array<SendSessionState> {
  let result: Array<SendSessionState> = [];
  sendSessions.forEach((state: SendSessionState) => {
    result.push(state);
  });
  return result;
}

// 判断发送会话是否进行中（等待确认/传输中）
function isActiveSendStatus(status: SendSessionStatus): boolean {
  return status === SendSessionStatus.waiting ||
    status === SendSessionStatus.sending;
}

// 生成唯一逻辑会话标识（前缀 + 时间戳 + 单调计数）
function nextSendSessionId(prefix: string): string {
  sendSessionSeq++;
  return prefix + '_' + Date.now() + '_' + sendSessionSeq;
}

// 为一次发送会话派生独立的文件标识：多目标并发发送同一批暂存文件时，
// 各会话的进度事件仍可按文件标识唯一归属到本会话（不再互相覆盖）
function filesForSession(files: Array<SendFileItem>): Array<SendFileItem> {
  let result: Array<SendFileItem> = [];
  for (let i = 0; i < files.length; i++) {
    let f = files[i];
    sendFileSeq++;
    result.push({
      fileId: f.fileId + '_' + sendFileSeq,
      filePath: f.filePath,
      fileName: f.fileName,
      fileType: f.fileType,
      size: f.size,
      preview: f.preview,
      hash: f.hash,
      lastModified: f.lastModified,
      // 透传暂存阶段保留的源句柄：发送时 dup 复用，由 Rust 以 pread 从文件头读取
      sourceFd: f.sourceFd,
      // 透传路径模式：文件夹/文档条目发送时由 Rust 按 filePath 打开
      pathSource: f.pathSource,
      // 透传原始定位：动态照片会话详情绑定源位置，不随缓存生成文件变化
      originalPath: f.originalPath
    });
  }
  return result;
}

// 按文件标识定位其所属发送会话（文件标识在会话内唯一，归属无歧义）
function findSendSessionByFile(fileId: string): SendSessionState | undefined {
  let found: SendSessionState | undefined = undefined;
  sendSessions.forEach((state: SendSessionState) => {
    if (found !== undefined) {
      return;
    }
    for (let i = 0; i < state.files.length; i++) {
      if (state.files[i].fileId === fileId) {
        found = state;
        return;
      }
    }
  });
  return found;
}

/** 按会话专属发送键定位发起中的发送会话（发送键仅本进程内有效，归属唯一）。 */
function findSendSessionByNativeKey(sendKey: string): SendSessionState | undefined {
  let found: SendSessionState | undefined = undefined;
  sendSessions.forEach((state: SendSessionState) => {
    if (found !== undefined) {
      return;
    }
    if (getLocalSendNativeKey(state.unifiedSessionId) === sendKey) {
      found = state;
    }
  });
  return found;
}

/**
 * 对端确认发送（prepare-upload 成功返回会话标识）：按发送键定位发起中的发送会话，
 * 回填接收方会话标识并标记统一会话已获对端确认，使任务状态在对端确认的瞬间切为传输中。
 * 迟到或未知发送键的事件直接忽略。
 */
export function handleSendPrepareAcceptedTyped(event: NativeSendPrepareAcceptedEvent): void {
  if (event.sendKey.length === 0) {
    return;
  }
  let state: SendSessionState | undefined = findSendSessionByNativeKey(event.sendKey);
  if (state === undefined) {
    return;
  }
  if (event.sessionId.length > 0) {
    updateSendSessionReceiverId(state.sessionId, event.sessionId);
    updateProtocolSessionId(state.unifiedSessionId, event.sessionId);
  }
  markPeerAccepted(state.unifiedSessionId);
  logger.debug('对端已确认接收 统一会话=' + state.unifiedSessionId +
    ' 协议会话标识=' + event.sessionId);
}

/**
 * 发送方向进度事件归属：按文件标识定位发送会话，再按统一会话标识写入进度。
 * 进度只经统一标识更新，不再按逻辑会话标识做首匹配查找。
 * 首个发送方向进度事件同时作为「对端已开始接收（推断）」的诊断来源。
 */
export function updateSendProgressForFile(fileId: string, bytesSent: number, totalBytes: number,
  receiverSessionId: string): void {
  let state = findSendSessionByFile(fileId);
  if (state === undefined) {
    return;
  }
  // 首个进度事件携带接收方会话标识：提前回填协议标识，供取消时向对端下发 /cancel
  // （发送结果的回填要等整批上传结束，取消窗口内将不可用）
  if (receiverSessionId.length > 0 &&
    (state.receiverSessionId === undefined || state.receiverSessionId.length === 0)) {
    updateSendSessionReceiverId(state.sessionId, receiverSessionId);
    updateProtocolSessionId(state.unifiedSessionId, receiverSessionId);
    logger.debug('协议会话标识提前回填 协议标识=' + receiverSessionId +
      ' 统一会话=' + state.unifiedSessionId);
  }
  updateLocalSendProgress(state.unifiedSessionId, fileId, bytesSent, totalBytes);
  notePeerStartedReceiving(state.unifiedSessionId, bytesSent, totalBytes);
}

// 已记录「对端已开始接收」的发送会话（按统一会话标识）：每个会话最多一条诊断
let peerStartedNoted: Set<string> = new Set();

/**
 * 首个发送方向进度事件：视为「对端已开始接收」——该进度事件为可能被丢弃的非关键事件，
 * 故标注为**推断**信号；每个会话最多记录一条，不记录逐条进度。
 */
function notePeerStartedReceiving(unifiedSessionId: string, bytesSent: number, totalBytes: number): void {
  if (peerStartedNoted.has(unifiedSessionId)) {
    return;
  }
  peerStartedNoted.add(unifiedSessionId);
  logger.debug('对端已开始接收（推断） 统一会话=' + unifiedSessionId +
    ' 首个进度=' + bytesSent + '/' + totalBytes);
}

// 兜底终结：仍未进入终态的发送会话一律补终态，杜绝 active 悬挂（列表永久 0%）。
// 准备期已被注册表终结的会话按注册表终态映射，避免把已取消/已成功会话误记为失败。
function ensureTerminalSendSession(sessionId: string): void {
  let state = sendSessions.get(sessionId);
  if (state === undefined || isTerminalSendStatus(state.status)) {
    return;
  }
  let registrySession = getRegistrySession(state.unifiedSessionId);
  if (registrySession !== undefined && isTerminalStage(registrySession.stage)) {
    let status: SendSessionStatus = SendSessionStatus.finishedWithErrors;
    if (registrySession.stage === SessionStage.succeeded) {
      status = SendSessionStatus.finished;
    } else if (registrySession.stage === SessionStage.cancelled) {
      status = SendSessionStatus.cancelled;
    } else if (registrySession.stage === SessionStage.declined) {
      status = SendSessionStatus.declined;
    }
    updateSendSessionStatus(sessionId, status);
    return;
  }
  updateSendSessionStatus(sessionId, SendSessionStatus.finishedWithErrors);
}

// 统一释放发送会话及其关联元数据（不发变更通知，由调用方合并通知）。
function releaseSendSessionState(state: SendSessionState): void {
  cancelSessionCleanup(state.sessionId);
  sendSessions.delete(state.sessionId);
  peerStartedNoted.delete(state.unifiedSessionId);
  removeSendFileInfos(state.files);
  if (state.receiverSessionId !== undefined && state.receiverSessionId.length > 0) {
    removeProgressForSession(state.receiverSessionId);
  }
}

export function createSendSession(sessionId: string, targetIp: string,
  targetAlias: string, files: Array<SendFileItem>, device?: DiscoveredDevice): string {
  // 若同一目标设备已有会话（例如用户在发送成功后再次点击同一设备），
  // 先清除旧会话及其残留进度，避免新会话被 fileId 回退匹配到旧进度而直接显示 100%。
  // 仅清理已终结的旧会话：进行中的会话不受影响（同一目标并发发送、
  // 或 IP 被另一台设备接管的场景下，进行中会话不应被新会话创建波及）。
  let removed: Array<SendSessionState> = [];
  sendSessions.forEach((existing: SendSessionState) => {
    if (existing.targetIp === targetIp && !isActiveSendStatus(existing.status)) {
      removed.push(existing);
    }
  });
  for (let i = 0; i < removed.length; i++) {
    releaseSendSessionState(removed[i]);
  }
  // 同设备取代：新会话创建之前，移除该对端上一条已终态会话的可见条目，
  // 避免同一设备同时出现「旧终态条目 + 本次会话」，并把上一条结果误认为本次结果。
  // 仅移除已终态条目，且此刻本次会话尚未存在，故绝不会误删本次会话。
  let identity: PeerIdentity = { ip: targetIp, name: targetAlias };
  replaceTerminalSessionsForPeer(identity);
  // 统一会话事实源：在注册表创建对应会话（UI/后台/聚合一律从注册表读取），
  // 其返回的统一标识记入会话状态，供进度与终态按统一标识归属
  let unifiedSessionId: string = beginLocalSendSession(sessionId,
    buildAdapterDevice(device, targetIp, targetAlias), files);
  let state: SendSessionState = {
    sessionId: sessionId,
    unifiedSessionId: unifiedSessionId,
    targetIp: targetIp,
    targetAlias: targetAlias,
    status: SendSessionStatus.waiting,
    files: files,
    totalFiles: files.length
  };
  sendSessions.set(sessionId, state);
  // 该 id 若存在挂起的延迟清理（同 id 重建场景），取消以免新会话被误删
  cancelSessionCleanup(sessionId);
  // 发起发送诊断：协议会话 ID 在创建时尚未就绪（由 prepare-upload 握手后回填）
  logger.debug('发起发送 对端=' + targetAlias + '(' + targetIp + ') 文件数=' + files.length +
    ' 协议会话标识=尚未就绪 统一会话=' + unifiedSessionId);
  notifyChange();
  return unifiedSessionId;
}

// 构造适配器所需的设备视图：调用方已持有发现结果时直接使用，否则以目标 IP/别名兜底
function buildAdapterDevice(device: DiscoveredDevice | undefined, targetIp: string,
  targetAlias: string): DiscoveredDevice {
  if (device !== undefined) {
    return device;
  }
  return {
    alias: targetAlias,
    ip: targetIp,
    port: 0,
    fingerprint: '',
    version: '',
    deviceModel: '',
    deviceType: 'mobile',
    protocol: 'http',
    lastSeen: Date.now(),
    channels: []
  };
}

export function clearAllSendSessions(): void {
  // 清空暂存文件不中断已在途的传输：进行中会话仍会收到发送结果，
  // 其状态条目必须保留，否则统一会话将永久停在 active（进度 0%）
  let dropped: Array<SendSessionState> = [];
  sendSessions.forEach((state: SendSessionState) => {
    if (!isActiveSendStatus(state.status)) {
      dropped.push(state);
    }
  });
  for (let i = 0; i < dropped.length; i++) {
    releaseSendSessionState(dropped[i]);
  }
  // 清理可能残留的延迟清理定时器（活跃会话的清理定时器不应存在）
  pendingSessionCleanups.forEach((timerId: number) => {
    clearTimeout(timerId);
  });
  pendingSessionCleanups.clear();
  notifyChange();
}

// 记录某发送会话对应的接收方会话 id（UUID），供重新发送时清除该会话残留进度。
function updateSendSessionReceiverId(sessionId: string, receiverId: string): void {
  let state = sendSessions.get(sessionId);
  if (state !== undefined && receiverId.length > 0) {
    state.receiverSessionId = receiverId;
  }
}

// 判断发送会话是否处于终态（终态才会触发延迟清理）
export function isTerminalSendStatus(status: SendSessionStatus): boolean {
  return status === SendSessionStatus.finished || status === SendSessionStatus.finishedWithErrors ||
    status === SendSessionStatus.declined || status === SendSessionStatus.cancelled ||
    status === SendSessionStatus.recipientBusy || status === SendSessionStatus.tooManyAttempts ||
    status === SendSessionStatus.timeout || status === SendSessionStatus.pinRequired;
}

// 取消会话挂起的延迟清理定时器
function cancelSessionCleanup(sessionId: string): void {
  let timerId = pendingSessionCleanups.get(sessionId);
  if (timerId !== undefined) {
    clearTimeout(timerId);
    pendingSessionCleanups.delete(sessionId);
  }
}

export function updateSendSessionStatus(sessionId: string, status: SendSessionStatus,
  errorMessage?: string): void {
  let state = sendSessions.get(sessionId);
  if (state !== undefined) {
    let wasTerminal: boolean = isTerminalSendStatus(state.status);
    state.status = status;
    if (errorMessage !== undefined) {
      state.errorMessage = errorMessage;
    }
    // 延迟后自动清理终态会话，并同步清除该会话残留进度
    if (isTerminalSendStatus(status)) {
      // 同一会话可能反复更新到终态（事件竞态）：先取消旧定时器避免叠加
      cancelSessionCleanup(sessionId);
      // 统一会话事实源：按本会话的统一标识转发终态（只有 finished 为成功，其余按失败）
      // 错误码仅在非成功终态记录（成功态不产生错误码）
      let terminalErrorCode: string = status === SendSessionStatus.finished ? '' : status;
      // 发送终态诊断：结果 + 错误码（同一会话仅在首次进入终态时记录一条）
      if (!wasTerminal) {
        logger.debug('发送终态 结果=' + status + ' 错误码=' + terminalErrorCode +
          ' 统一会话=' + state.unifiedSessionId);
      }
      finishLocalSend(state.unifiedSessionId, status === SendSessionStatus.finished, errorMessage,
        terminalErrorCode);
      let timerId: number = setTimeout(() => {
        pendingSessionCleanups.delete(sessionId);
        // 等待期内会话被重建/复用时不再清理，避免误删
        let current = sendSessions.get(sessionId);
        if (current === undefined || !isTerminalSendStatus(current.status)) {
          return;
        }
        releaseSendSessionState(current);
        notifyChange();
      }, 5000);
      pendingSessionCleanups.set(sessionId, timerId);
    } else {
      // 非终态更新：取消挂起的清理，防止终态→非终态竞态误删
      cancelSessionCleanup(sessionId);
    }
    notifyChange();
  }
}

// ── 多设备发送：并行发送到多台设备 ──

/**
 * 登记发送会话的单目标（含文本）发送，供详情页重试入口使用；首次发送请走 sendToDeviceMulti。
 * 创建发送会话并复用多目标发送的会话状态映射，使后台聚合可经 getSendSessions()
 * 将单目标发送识别为进行中传输；成功后置成功终态（复用既有终态延迟清理）。
 * allowPlaintext 由重试入口按设备记录显式传入；其他调用方默认 false，未确认会被发送链路拒绝。
 * @returns 既有发送结果类型
 */
export async function sendToDeviceWithNewSession(
  device: DiscoveredDevice,
  files: Array<SendFileItem>,
  allowPlaintext: boolean = false
): Promise<SendResult> {
  let sessionId = nextSendSessionId('single');
  let sessionFiles: Array<SendFileItem> = filesForSession(files);
  createSendSession(sessionId, device.ip, device.alias, sessionFiles, device);
  let result: SendResult = { success: false, error: { kind: 'other', message: 'Send failed' } };
  try {
    result = await sendToDeviceWithSession(device, sessionFiles, sessionId, allowPlaintext);
  } catch (e) {
    logger.error('单发已中止：' + String(e));
  } finally {
    // 终态必然落地：成功置成功终态，其余（含异常中断）兜底置失败终态
    if (result.success) {
      updateSendSessionStatus(sessionId, SendSessionStatus.finished);
    } else {
      ensureTerminalSendSession(sessionId);
    }
  }
  return result;
}

// ── 发送准备（校验和）辅助 ──

/** 是否存在待计算校验和的文件（存在 hash 未填的条目）。 */
export function hasPendingChecksum(files: Array<SendFileItem>): boolean {
  for (let i = 0; i < files.length; i++) {
    let hash: string | undefined = files[i].hash;
    if (hash === undefined || hash.length === 0) {
      return true;
    }
  }
  return false;
}

/** 本次待哈希字节总量（跳过已有 hash 的文件）。 */
export function computeChecksumPendingBytes(files: Array<SendFileItem>): number {
  let total: number = 0;
  for (let i = 0; i < files.length; i++) {
    let hash: string | undefined = files[i].hash;
    if (hash === undefined || hash.length === 0) {
      total = total + files[i].size;
    }
  }
  return total;
}

/** 统一会话是否已终态（缺失视为终态：准备期取消等场景据此跳过发送）。 */
function isUnifiedSessionTerminal(unifiedId: string): boolean {
  let session = getRegistrySession(unifiedId);
  return session === undefined || isTerminalStage(session.stage);
}

/**
 * 准备期批次是否继续（无副作用，读注册表）：存在任一非终态参与会话即返回真；
 * 全部参与会话终态（准备期被取消）时返回假，驱动校验和中止剩余文件。
 */
export function hasActiveUnifiedSession(unifiedIds: Array<string>): boolean {
  for (let i = 0; i < unifiedIds.length; i++) {
    if (!isUnifiedSessionTerminal(unifiedIds[i])) {
      return true;
    }
  }
  return false;
}

// ── 在途校验和批次（以共享 items 数组引用为键，同一批内容只计算一次）──

export interface ChecksumBatchParticipant {
  unifiedSessionId: string
  sessionFiles: Array<SendFileItem>
}

interface ChecksumBatch {
  items: Array<SendFileItem>
  participants: Array<ChecksumBatchParticipant>
  promise: Promise<void>
  // 当前批次已哈希字节与总量：供后到参与会话即时获得当前进度
  aggregateBytes: number
  totalBytes: number
  // 当前文件取消令牌（供后到参与会话即时登记准备期取消）
  currentCancelId: string
}

let checksumBatches: Map<Array<SendFileItem>, ChecksumBatch> = new Map();

/**
 * 为某会话登记准备期取消回调（经 nativeCancelHash 立即中止哈希）。
 *
 * 哈希批次由同批多个发送会话共享：单个会话取消时若仍有其他会话在准备，
 * 不能中止共享哈希，否则其余会话的当前文件会被判为哈希失败并整体剔除。
 * 仅当本批已无任何活跃参与者时才真正中止原生哈希。
 */
function registerPrepCancel(batch: ChecksumBatch, unifiedId: string, cancelId: string): void {
  beginLocalSendPrep(unifiedId, (): void => {
    if (hasActiveBatchParticipant(batch)) {
      logger.debug('准备期取消：同批仍有活跃会话，保留共享哈希 统一会话=' + unifiedId);
      return;
    }
    nativeCancelHash(cancelId).catch((_e: Object): void => {
    });
  });
}

/** 批次是否继续：存在任一非终态参与会话即为真（全部终态时中止剩余文件）。 */
function hasActiveBatchParticipant(batch: ChecksumBatch): boolean {
  let unifiedIds: Array<string> = [];
  for (let i = 0; i < batch.participants.length; i++) {
    unifiedIds.push(batch.participants[i].unifiedSessionId);
  }
  return hasActiveUnifiedSession(unifiedIds);
}

/**
 * 加入或创建在途校验和批次：同一共享 items 数组引用只计算一次。
 * 已有批次时新参与会话加入并即时获得当前进度（不重复计算）；否则新建并启动计算。
 * 返回批次 promise（计算完成/中止后 resolve），调用方 await 后即可使用回填的 hash。
 */
export function joinChecksumBatch(items: Array<SendFileItem>,
  participant: ChecksumBatchParticipant): Promise<void> {
  let existing = checksumBatches.get(items);
  if (existing !== undefined) {
    existing.participants.push(participant);
    // 即时获得当前进度，不重复计算
    setPrepProgress(participant.unifiedSessionId, existing.aggregateBytes, existing.totalBytes);
    if (existing.currentCancelId.length > 0) {
      registerPrepCancel(existing, participant.unifiedSessionId, existing.currentCancelId);
    }
    return existing.promise;
  }
  let batch: ChecksumBatch = {
    items: items,
    participants: [participant],
    promise: Promise.resolve(),
    aggregateBytes: 0,
    totalBytes: computeChecksumPendingBytes(items),
    currentCancelId: ''
  };
  // 先启动计算再登记批次：计算同步执行至首个 await 即挂起，随后登记对本批次可见
  batch.promise = runChecksumBatch(batch);
  checksumBatches.set(items, batch);
  return batch.promise;
}

/**
 * 执行批次校验和：在共享 items 上计算一次，进度扇出到全部参与会话；
 * 完成后（含中止）按路径回填全部参与会话的 hash 与文件清单（含运行期动态加入者）。
 */
async function runChecksumBatch(batch: ChecksumBatch): Promise<void> {
  let options: ChecksumRunOptions = {
    onAggregate: (aggregateBytes: number, totalBytes: number): void => {
      batch.aggregateBytes = aggregateBytes;
      batch.totalBytes = totalBytes;
      for (let i = 0; i < batch.participants.length; i++) {
        setPrepProgress(batch.participants[i].unifiedSessionId, aggregateBytes, totalBytes);
      }
    },
    shouldContinue: (): boolean => hasActiveBatchParticipant(batch),
    onCancelIdChanged: (cancelId: string): void => {
      batch.currentCancelId = cancelId;
      for (let i = 0; i < batch.participants.length; i++) {
        let unifiedId = batch.participants[i].unifiedSessionId;
        if (cancelId.length > 0) {
          registerPrepCancel(batch, unifiedId, cancelId);
        } else {
          endLocalSendPrep(unifiedId);
        }
      }
    }
  };
  let failedPaths: Array<string> = [];
  try {
    failedPaths = await calculateChecksumsForFiles(batch.items, options);
  } finally {
    let unifiedIds: Array<string> = [];
    let filesList: Array<Array<SendFileItem>> = [];
    for (let i = 0; i < batch.participants.length; i++) {
      unifiedIds.push(batch.participants[i].unifiedSessionId);
      filesList.push(batch.participants[i].sessionFiles);
    }
    backfillSessionHashes(batch.items, unifiedIds, filesList, failedPaths);
    checksumBatches.delete(batch.items);
  }
}

/** 按路径把共享 items 的 hash 回填到各参与会话的文件副本，并刷新会话文件清单。 */
// 按路径而非索引匹配：哈希失败文件已从 items 剔除，两侧索引不再对齐；
// 会话副本经 filesForSession 逐项复制，filePath 与源项一一对应（同路径重复条目取同一哈希）。
// 哈希失败的会话副本就地剔除（不可读文件发送亦必失败），剔除后会话文件清单同步刷新。
function backfillSessionHashes(items: Array<SendFileItem>, unifiedIds: Array<string>,
  sessionFilesList: Array<Array<SendFileItem>>, failedPaths: Array<string>): void {
  let hashByPath: Record<string, string> = {};
  for (let k = 0; k < items.length; k++) {
    if (items[k].hash !== undefined) {
      hashByPath[items[k].filePath] = items[k].hash as string;
    }
  }
  for (let i = 0; i < sessionFilesList.length; i++) {
    let sessionFiles: Array<SendFileItem> = sessionFilesList[i];
    // 就地剔除哈希失败的副本（倒序删除；与共享 items 持有同一数组引用时一并可见）
    for (let j = sessionFiles.length - 1; j >= 0; j--) {
      if (failedPaths.includes(sessionFiles[j].filePath)) {
        sessionFiles.splice(j, 1);
      }
    }
    let descriptors: Array<SessionFileDescriptor> = [];
    for (let j = 0; j < sessionFiles.length; j++) {
      let hash: string | undefined = hashByPath[sessionFiles[j].filePath];
      if (hash !== undefined) {
        sessionFiles[j].hash = hash;
      }
      descriptors.push({
        fileId: sessionFiles[j].fileId,
        fileName: sessionFiles[j].fileName,
        fileType: sessionFiles[j].fileType,
        totalBytes: sessionFiles[j].size,
        checksum: sessionFiles[j].hash ?? '',
        // 与会话创建同一口径：动态照片绑定预处理前的原始定位，不用缓存生成文件
        path: sessionFiles[j].originalPath ?? sessionFiles[j].filePath
      });
    }
    setSessionFiles(unifiedIds[i], descriptors);
  }
}

export async function sendToDeviceMulti(
  devices: Array<DiscoveredDevice>,
  files: Array<SendFileItem>,
  onSessionsCreated?: (unifiedIds: Array<string>) => void,
  allowPlaintext: boolean = false
): Promise<void> {
  // allowPlaintext 为本次调用级授权：调用方必须确保所有需要确认的目标都已确认。
  // 当前只有单目标入口传入；未来多设备批量需改为按设备授权，不能用一个布尔代表整批。
  // 用户已确认本次明文发送：先按设备记录，供详情页重试沿用。
  // 记录发生在建会话之前，准备期取消后重试同样沿用本次确认。
  if (allowPlaintext) {
    for (let i = 0; i < devices.length; i++) {
      let device = devices[i];
      if (needsPlaintextConfirmation(getHttpsEnabled(), device.protocol === 'https')) {
        markPlaintextApproved(device);
      }
    }
  }
  // 为每台设备创建独立的会话（唯一会话标识 + 独立文件标识），使用一致的 sessionId 映射
  let sessionIds: Array<string> = [];
  let unifiedIds: Array<string> = [];
  let sessionFilesList: Array<Array<SendFileItem>> = [];
  for (let i = 0; i < devices.length; i++) {
    let sessionId = nextSendSessionId('multi');
    let device = devices[i];
    let sessionFiles: Array<SendFileItem> = filesForSession(files);
    sessionIds.push(sessionId);
    sessionFilesList.push(sessionFiles);
    let unifiedId: string = createSendSession(sessionId, device.ip, device.alias, sessionFiles, device);
    unifiedIds.push(unifiedId);
  }
  // 会话已登记到统一注册表：立即通知调用方（供「自动进入任务详情」在发送开始前拿到新会话标识）。
  // 回调属于视图侧导航，异常不得中断已登记会话的发送，故在此兜底。
  if (onSessionsCreated !== undefined) {
    try {
      onSessionsCreated(unifiedIds);
    } catch (e) {
      logger.warn('发送会话创建回调异常：' + String(e));
    }
  }

  // 准备阶段：开关开启且存在缺失 hash 的文件时，会话立即置准备态并展示字节级进度。
  // 校验和在共享 items 上计算（同一批内容只算一次），完成后按路径回填各会话文件副本的 hash。
  if (isCreateChecksums() && hasPendingChecksum(files)) {
    let pendingBytes: number = computeChecksumPendingBytes(files);
    // 待哈希字节总量为 0（如仅含零字节文件）时无处承载准备进度，不置准备显示态，
    // 直接计算并进入传输；否则会留下无进度可清的阶段文案（徽标停留在准备文案）
    let showPrep: boolean = pendingBytes > 0;
    if (showPrep) {
      // 每个参与会话立即置准备态并展示起始分母；后到者经 join 即时获得当前进度覆盖
      for (let i = 0; i < unifiedIds.length; i++) {
        setStageProgress(unifiedIds[i], $r('app.string.session_stage_checksumming'));
        setPrepProgress(unifiedIds[i], 0, pendingBytes);
      }
    }
    // 以共享 items 数组引用为键加入/创建在途批次：同一批内容只计算一次
    let batchPromises: Array<Promise<void>> = [];
    for (let i = 0; i < unifiedIds.length; i++) {
      batchPromises.push(joinChecksumBatch(files, {
        unifiedSessionId: unifiedIds[i],
        sessionFiles: sessionFilesList[i]
      }));
    }
    await Promise.all(batchPromises);
    if (showPrep) {
      // 准备结束：清空准备显示态（准备进度 + 阶段文案），转入传输
      // （准备期被取消的会话已终态，clearPrep 对终态为空操作，且不进入发送循环）
      for (let i = 0; i < unifiedIds.length; i++) {
        clearPrep(unifiedIds[i]);
      }
    }
  }

  // 并行发送到每台设备（跳过准备期已进入终态的会话）
  let resultSlots: Array<SendResult | undefined> = [];
  for (let i = 0; i < devices.length; i++) {
    resultSlots.push(undefined);
  }
  let promises: Array<Promise<void>> = [];
  for (let i = 0; i < devices.length; i++) {
    if (isUnifiedSessionTerminal(unifiedIds[i])) {
      continue;
    }
    let device = devices[i];
    let deviceIndex: number = i;
    let promise: Promise<void> = sendToDeviceWithSession(device, sessionFilesList[i], sessionIds[i],
      allowPlaintext).then((result: SendResult): void => {
      resultSlots[deviceIndex] = result;
    });
    promises.push(promise);
  }

  // 等待所有发送完成（但不因错误而阻塞）
  try {
    await Promise.all(promises);
  } catch (e) {
    logger.error('批量发送已中止：' + String(e));
  }

  // 仅为成功的发送更新会话状态（按设备槽位对齐，跳过项不参与）
  // 失败的发送已由 sendToDeviceWithSession 设置精确状态（declined、tooManyAttempts 等）
  for (let i = 0; i < resultSlots.length; i++) {
    let result: SendResult | undefined = resultSlots[i];
    if (result !== undefined && result.success) {
      updateSendSessionStatus(sessionIds[i], SendSessionStatus.finished);
    }
  }
  // 兜底：仍在非终态的发送会话一律补终态，杜绝 active 悬挂导致永久 0%
  for (let i = 0; i < sessionIds.length; i++) {
    ensureTerminalSendSession(sessionIds[i]);
  }
  notifyChange();
  // 不在此处清理暂存文本：多目标模式下暂存列表保留，text_send/ 下的手动文本与发送产物仍需继续用于发送；
  // 旧版 filesDir/send/ 由冷启动与清除缓存回收，发送缩略图 cacheDir/send/ 随发送会话释放并由冷启动与清除缓存兜底。
}

// 判断错误是否为超时/连接失败（接收方未响应），与 sendResultErrorMessage 共用关键词表
function isTimeoutOrConnectionError(err: NativeHttpError): boolean {
  if (err.kind === 'reqwest' || err.kind === 'cancelled') {
    let msg: string = '';
    if (err.message !== undefined) {
      msg = err.message;
    }
    if (msg.length > 0 && isTimeoutOrConnectionMessage(msg)) {
      return true;
    }
  }
  return false;
}

async function sendToDeviceWithSession(
  device: DiscoveredDevice,
  files: Array<SendFileItem>,
  sessionId: string,
  allowPlaintext: boolean
): Promise<SendResult> {
  updateSendSessionStatus(sessionId, SendSessionStatus.sending);
  // 发送异常也必须落到终态：异常路径按失败终态收口，不让会话悬挂在 active
  let result: SendResult = { success: false, error: { kind: 'other', message: 'Send failed' } };
  try {
    let state = sendSessions.get(sessionId);
    let unifiedSessionId: string = state !== undefined ? state.unifiedSessionId : '';
    let nativeSendKey: string = state !== undefined ? getLocalSendNativeKey(state.unifiedSessionId) : '';
    result = await sendToDevice(device, files, nativeSendKey, unifiedSessionId, allowPlaintext);
  } catch (e) {
    logger.error('发送已中止：' + String(e));
    updateSendSessionStatus(sessionId, SendSessionStatus.finishedWithErrors, String(e));
    return result;
  }
  // 记录接收方会话 id（UUID），供重新发送到同一设备时清除此会话残留进度，避免进度直接 100%。
  if (result.sessionId !== undefined && result.sessionId.length > 0) {
    updateSendSessionReceiverId(sessionId, result.sessionId);
    // 协议标识回填：局域网发送的协议会话 ID 在创建时不可知，拿到接收方标识后按回填契约写回统一会话
    let state = sendSessions.get(sessionId);
    if (state !== undefined) {
      updateProtocolSessionId(state.unifiedSessionId, result.sessionId);
      logger.debug('协议会话标识回填 协议标识=' + result.sessionId + ' 统一会话=' + state.unifiedSessionId);
    }
  }
  if (result.success) {
    // 成功终态由调用入口收口（sendToDeviceMulti / sendToDeviceWithNewSession）
  } else if (result.error !== undefined) {
    // 结局映射的唯一实现在上游 finishSendFailure：单条文本消息的 403/204/partialFailure
    // 已被转换为成功，能进入本分支的这三类结局必然是普通文件发送，按通用失败处理即可。
    let err = result.error;
    let errMsg = sendResultErrorMessage(err);
    if (err.kind === 'statusCode' && err.status !== undefined) {
      let status = err.status;
      if (status === 401) {
        updateSendSessionStatus(sessionId, SendSessionStatus.pinRequired, errMsg);
      } else if (status === 429) {
        updateSendSessionStatus(sessionId, SendSessionStatus.tooManyAttempts, errMsg);
      } else if (status === 403) {
        updateSendSessionStatus(sessionId, SendSessionStatus.declined, errMsg);
      } else if (status === 409) {
        updateSendSessionStatus(sessionId, SendSessionStatus.recipientBusy, errMsg);
      } else {
        updateSendSessionStatus(sessionId, SendSessionStatus.finishedWithErrors, errMsg);
      }
    } else {
      let msg = err.message !== undefined ? err.message : '';
      if (msg.indexOf('declined') >= 0 || msg.indexOf('rejected') >= 0) {
        // 原始消息为英文内部标记，终态展示统一用本地化拒收文案
        let declinedMsg: string = sendResultErrorMessage({ kind: 'statusCode', status: 403 });
        updateSendSessionStatus(sessionId, SendSessionStatus.declined, declinedMsg);
      } else if (err.kind === 'cancelled' || msg === 'Send cancelled') {
        // 本地取消令牌触发的中断（Rust kind cancelled）与发送入口的取消短路标记：
        // 终态展示为已取消，不与真正的发送失败混淆；文案统一用本地化取消文案，
        // 不直接展示内部英文标记
        let cancelMsg: string = sendResultErrorMessage({ kind: 'cancelled' });
        updateSendSessionStatus(sessionId, SendSessionStatus.cancelled, cancelMsg);
      } else if (isTimeoutOrConnectionError(err)) {
        updateSendSessionStatus(sessionId, SendSessionStatus.timeout, errMsg);
      } else {
        updateSendSessionStatus(sessionId, SendSessionStatus.finishedWithErrors, errMsg);
      }
    }
  } else {
    // 无错误信息——通用失败
    updateSendSessionStatus(sessionId, SendSessionStatus.finishedWithErrors);
  }
  return result;
}

// 注册 LocalSend 发送重试入口：详情页重试经适配器回调本入口，创建新会话重新发送
setLocalSendRetryInvoker((device: DiscoveredDevice, files: Array<SendFileItem>): void => {
  // 重试沿用用户上次的明文确认（本次运行内按设备记录）；未确认过会在发送链路被拒绝
  let allowPlaintext: boolean = isPlaintextApproved(device);
  sendToDeviceWithNewSession(device, files, allowPlaintext).catch((e: Error): void => {
    logger.error('重试发送失败：' + e.message);
  });
});
