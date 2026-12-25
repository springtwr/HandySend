import { fileIo as fs, statfs } from '@kit.CoreFileKit';
import {
  PendingRequest,
  PendingRequestFile,
  TransferProgress,
  AutoConfirmMode,
  FavoriteDevice,
  ReceiveHistoryEntry,
  MediaFileInfo
} from '../../model/Types';
import { buildFolderReceiveHistoryEntries } from '../../model/transfer/FolderSummary';
import {
  NativePrepareUploadEvent,
  NativeProgressEvent,
  NativeCancelReceivedEvent,
  NativeSessionEndEvent,
  NativeTransferFileInfo,
  NativePrepareUploadAbortedEvent
} from '../../model/NativeTypes';
import {
  nativeRespondTransfer,
  nativePollPendingRequests,
  nativeCancelTransferLocal,
  nativeDiscardRecvFileFds
} from '../NativeBridge';
import {
  MAX_RECV_FILES,
  ReceivedFileEntry,
  RecvPrepareError,
  RecvPrepareOutcome,
  clearRecvTargets,
  prepareRecvTargets,
  removeRecvTargetFiles
} from './ReceiveTargets';
import { consumeReceiveDirectoryFallbackNotice, ensureReceiveDirectory } from './ReceiveDirectory';
import { getFavorites } from './FavoritesService';
import { addEntries as addHistoryEntries } from './ReceiveHistoryService';
import { getAppContext, notifyChange } from './AppCore';
import { DialogService } from '../DialogService';
import { getAutoConfirmMode, isSaveToGallery } from './SettingsRepository';
import { isServerRunning, getReceiveCacheDir } from './ServerRepository';
import {
  getActiveProgress,
  upsertProgress,
  removeProgressForSession,
  handleSendProgress,
  updateSendProgressForFile,
  getSendFileInfo,
  SendFileInfo
} from './SendRepository';
import { isImage, isVideo } from '../../utils/MimeUtils';
import { inspectLivePhoto, splitLivePhotoSync } from '../livephoto/LivePhotoService';
import { formatSizeDetailed } from '../../utils/FormatUtil';
import {
  RECEIVE_STORAGE_RESERVE_BYTES, StorageCheckVerdict, decideStorageCheck
} from '../../utils/StorageCheck';
import { progressLogThrottle } from '../../utils/ProgressLogThrottle';
import { getLogger } from '../../utils/Logger';
import { copyText } from '../../utils/ClipboardUtil';
import { LogDomains } from '../../common/LogDomains';
import {
  SessionDataFlow,
  SessionFileDescriptor,
  SessionFileStage,
  SessionInitiator,
  SessionPeer,
  SessionStage
} from '../../model/transfer/TransferSession';
import {
  ensureReceiveSession,
  finishLocalReceiveSession,
  markReceiveActive,
  markReceiveFileCompleted,
  setLocalReceiveInvokers,
  updateReceiveProgress,
  updateReceiveSessionFileTargets,
  LOCAL_RECEIVE_KEY
} from '../transfer/adapters/LocalSendReceiveAdapter';
import {
  baseNameOf,
  TEMP_SUBDIR_LOCAL_SEND,
  tempPathForFinal
} from '../../model/transfer/TransferTempPaths';
import { findByProtocol, notifyProgressChange } from '../transfer/TransferSessionRegistry';
import {
  SESSION_DRAFT_SCHEMA_VERSION,
  SessionDraft,
  SessionDraftFile,
  appendSessionDraftRecord,
  removeSessionDraft,
  saveSessionDraft
} from '../transfer/SessionDraftStore';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:ReceiveRepository', '接收');

// ── 接收状态 ──

let pendingRequests: Array<PendingRequest> = [];
let requestDoNotDisturb: Array<string> = [];
let requestPollTimer: number | undefined = undefined;

let sessionTotalFiles: Record<string, number> = {};
let sessionCompletedCount: Record<string, number> = {};
let sessionExported: Record<string, boolean> = {};
let sessionFileMap: Record<string, Array<ReceivedFileEntry>> = {};
// 会话文件大小/路径映射（sessionId:fileId → 值），用于进度事件补齐 bytesSent/totalBytes/filePath
let sessionFileSizes: Record<string, number> = {};
let sessionFilePaths: Record<string, string> = {};
let completedFileIds: Record<string, boolean> = {};

// 接收成功会话的聚合可见窗口（毫秒）：窗口内保留会话状态/文件大小/发送方别名，
// 使后台聚合可在窗口内计算出终态帧，之后统一回收（见 scheduleReceiveSessionReclaim）
const RECEIVE_TERMINAL_VISIBLE_MS = 3000;
// 成功会话聚合字段回收定时器（sessionId → timer id）
let receiveReclaimTimers: Record<string, number> = {};

// ── 接收会话状态跟踪 ──
let receiveSessionStates: Record<string, string> = {
}; // sessionId -> 状态：'waiting'（等待）|'sending'（发送中）|'finished'（完成）|'finishedWithErrors'（完成但有错误）|'canceledBySender'（发送方取消）|'failed'（传输中断失败）
let receiveSessionAutoAccepted: Record<string, boolean> = {}; // sessionId -> 是否已自动接收
let receiveSessionSenderAlias: Record<string, string> = {}; // sessionId -> 用于历史记录的发送方别名
// 已补记「部分完成」接收历史的会话：取消/失败存在多条事件路径，避免历史重复写入
let sessionPartialHistoryRecorded: Record<string, boolean> = {};

// ── 强杀恢复草稿（LocalSend 接收） ──

/** 草稿使用统一会话标识；注册表缺失时回退协议会话标识。 */
function localDraftSessionId(sessionId: string): string {
  let unified = findByProtocol(LOCAL_RECEIVE_KEY, sessionId);
  return unified !== undefined ? unified.id : sessionId;
}

/** 单文件文本消息判定（与接收历史口径一致）。 */
function isLocalTextMessage(entries: Array<ReceivedFileEntry> | undefined): boolean {
  return entries !== undefined && entries.length === 1 &&
    entries[0].fileType === 'text/plain' && entries[0].preview !== undefined &&
    entries[0].preview.length > 0;
}

/**
 * 接受后写草稿：记录文件最终路径、临时路径与未完成状态。
 * LocalSend 在 `.handysend-temp/localsend/` 写临时文件，完成后由 Rust 提交到最终路径；
 * 草稿用于强杀恢复时识别已完成文件。
 */
function writeLocalSendDraft(sessionId: string, stage: SessionStage): void {
  let entries: Array<ReceivedFileEntry> | undefined = sessionFileMap[sessionId];
  if (entries === undefined || entries.length === 0) {
    return;
  }
  let unified = findByProtocol(LOCAL_RECEIVE_KEY, sessionId);
  let alias: string = receiveSessionSenderAlias[sessionId];
  if (alias === undefined) {
    alias = '';
  }
  let peer: SessionPeer = unified !== undefined ? unified.peer : {
    displayName: alias,
    badges: []
  };
  let files: Array<SessionDraftFile> = [];
  for (let i = 0; i < entries.length; i++) {
    let entry: ReceivedFileEntry = entries[i];
    let key: string = sessionId + ':' + entry.fileId;
    let totalBytes: number = sessionFileSizes[key] !== undefined ? sessionFileSizes[key] : 0;
    let completed: boolean = completedFileIds[key] === true;
    files.push({
      fileId: entry.fileId,
      fileName: entry.fileName,
      fileType: entry.fileType,
      totalBytes: totalBytes,
      occurrence: 1,
      checksum: '',
      finalPath: entry.filePath,
      tempPath: entry.filePath.length > 0 ?
        tempPathForFinal(entry.filePath, TEMP_SUBDIR_LOCAL_SEND) : '',
      stage: completed ? SessionFileStage.completed : SessionFileStage.waiting,
      bytesSent: completed ? totalBytes : 0,
      completedAt: completed ? Date.now() : 0,
      isTextMessage: isLocalTextMessage(entries)
    });
  }
  let draft: SessionDraft = {
    schemaVersion: SESSION_DRAFT_SCHEMA_VERSION,
    sessionId: localDraftSessionId(sessionId),
    protocolKey: LOCAL_RECEIVE_KEY,
    protocolSessionId: sessionId,
    dataFlow: SessionDataFlow.inbound,
    initiatedBy: SessionInitiator.remote,
    stage: stage,
    textMessage: isLocalTextMessage(entries),
    peer: peer,
    localAlias: unified !== undefined ? unified.localAlias : '',
    localIp: unified !== undefined ? unified.localIp : '',
    localInterfaceName: unified !== undefined ? unified.localInterfaceName : '',
    startedAt: unified !== undefined && unified.startedAt > 0 ? unified.startedAt : Date.now(),
    transferStartedAt: unified !== undefined ? unified.transferStartedAt : 0,
    updatedAt: Date.now(),
    files: files,
    capabilities: unified !== undefined ? unified.capabilities : undefined
  };
  saveSessionDraft(draft);
}

/** 单文件完成：追加完成日志，恢复时按最终路径回放；不再全量重写会话头。 */
function updateLocalSendDraftDone(sessionId: string, fileId: string, path: string): void {
  appendSessionDraftRecord(localDraftSessionId(sessionId), {
    fileId: fileId,
    stage: SessionFileStage.completed,
    bytes: 0,
    at: Date.now(),
    path: path
  });
}

/** 会话终结后删除草稿。 */
function removeLocalSendDraft(sessionId: string): void {
  removeSessionDraft(localDraftSessionId(sessionId));
  removeSessionDraft(sessionId);
}

// ── 一次性传输事件 ──
let pendingRecvCompleted: string = '';
// 媒体文件信息（JSON 序列化），传输完成时设置，由会话详情页的存相册动作消费
let pendingRecvMediaFiles: string = '';

// ── 一次性传输事件消费者（peek = 检查，consume = 读取并清除） ──

export function peekRecvCompleted(): string {
  return pendingRecvCompleted;
}

export function consumeRecvMediaFiles(): string {
  let json: string = pendingRecvMediaFiles;
  pendingRecvMediaFiles = '';
  return json;
}

// 返回当前待消费（相册保存弹窗仍引用）的媒体文件沙箱路径列表，
// 供服务器启动时的孤儿文件清理跳过这些路径，避免误删仍在使用的沙箱副本。
export function getPendingRecvMediaPaths(): Array<string> {
  let result: Array<string> = [];
  if (pendingRecvMediaFiles.length === 0) {
    return result;
  }
  try {
    let parsed: Object = JSON.parse(pendingRecvMediaFiles);
    if (Array.isArray(parsed)) {
      let mediaList = parsed as Array<MediaFileInfo>;
      for (let i = 0; i < mediaList.length; i++) {
        if (mediaList[i].filePath.length > 0) {
          result.push(mediaList[i].filePath);
        }
        let livePath: string | undefined = mediaList[i].liveVideoPath;
        if (livePath !== undefined && livePath.length > 0) {
          result.push(livePath);
        }
      }
    }
  } catch (_e) {
    // 解析失败时返回空列表（不跳过任何文件，孤儿清理照常进行）
  }
  return result;
}

export function getPendingRequests(): Array<PendingRequest> {
  return pendingRequests;
}

// ── 请求轮询（生命周期由 AppService 门面管理） ──

export function startRequestPolling(): void {
  if (requestPollTimer !== undefined) {
    return;
  }
  requestPollTimer = setInterval(() => {
    doPollRequests();
  }, 30000);
}

export function stopRequestPolling(): void {
  if (requestPollTimer !== undefined) {
    clearInterval(requestPollTimer);
    requestPollTimer = undefined;
  }
}

// 移除会话的免打扰登记：终态后释放，避免请求列表与去重表持续增长。
function removeRequestDoNotDisturb(sessionId: string): void {
  let kept: Array<string> = [];
  for (let i = 0; i < requestDoNotDisturb.length; i++) {
    if (requestDoNotDisturb[i] !== sessionId) {
      kept.push(requestDoNotDisturb[i]);
    }
  }
  requestDoNotDisturb = kept;
}

// 移除会话的待处理请求登记：终态后释放其中保存的文件元数据与文本预览。
function removePendingRequest(sessionId: string): void {
  let kept: Array<PendingRequest> = [];
  for (let i = 0; i < pendingRequests.length; i++) {
    if (pendingRequests[i].sessionId !== sessionId) {
      kept.push(pendingRequests[i]);
    }
  }
  pendingRequests = kept;
}

// 清理会话在接收请求追踪表中的条目（终态统一出口）。
function cleanupReceiveRequestTracking(sessionId: string): void {
  removeRequestDoNotDisturb(sessionId);
  removePendingRequest(sessionId);
}

export function hasActiveTransfers(): boolean {
  return getActiveProgress().length > 0;
}

// 入站传输请求统一摄入（事件回调与轮询备份两条路径共用）：
// 去重/免打扰检查 → 构建文件列表 → 自动接收判定 → 会话状态初始化并入队待处理请求。
// 两条路径仅发送方网络身份来源不同（轮询不携带）；自动接收动作共用 acceptAutoReceive（预注册接收目标后接受）。
// 返回 true 表示已入队，调用方负责 notifyChange。
function ingestIncomingRequest(
  sessionId: string,
  senderAlias: string,
  senderFingerprint: string,
  senderProtocol: string,
  senderIp: string,
  senderDeviceType: string,
  senderDeviceModel: string,
  files: Array<NativeTransferFileInfo>,
  acceptAction: (sid: string, allFileIds: Array<string>) => void
): boolean {
  let alreadyKnown = false;
  for (let j = 0; j < pendingRequests.length; j++) {
    if (pendingRequests[j].sessionId === sessionId) {
      alreadyKnown = true;
      break;
    }
  }
  let dnd = false;
  for (let k = 0; k < requestDoNotDisturb.length; k++) {
    if (requestDoNotDisturb[k] === sessionId) {
      dnd = true;
      break;
    }
  }
  if (alreadyKnown || dnd) {
    return false;
  }

  let reqFiles: Array<PendingRequestFile> = [];
  let fileEntries: Array<ReceivedFileEntry> = [];
  let hasMessage: boolean = false;
  // 文本消息内容（仅手动输入的文本消息带 preview，供详情页文本预览）
  let messageText: string = '';
  let allFileIds: Array<string> = [];
  for (let fi = 0; fi < files.length; fi++) {
    let f = files[fi];
    reqFiles.push({
      fileId: f.fileId,
      fileName: f.fileName,
      size: f.size,
      fileType: f.fileType,
      preview: f.preview,
      sha256: f.sha256
    });
    fileEntries.push({
      sessionId: sessionId,
      fileId: f.fileId,
      filePath: '',
      fileName: f.fileName,
      fileType: f.fileType,
      preview: f.preview
    });
    allFileIds.push(f.fileId);
    // 记录文件大小/路径，供进度事件补齐、存储检查与草稿恢复使用
    sessionFileSizes[sessionId + ':' + f.fileId] = f.size;
    sessionFilePaths[sessionId + ':' + f.fileId] = '';
    // 与 LocalSend 接收端一致：文本消息必须是整批恰好一个文本条目且携带 preview；
    // 混合批次即使携带 preview 也按普通文件处理，不展示文本预览。
    let filePreview: string | undefined = f.preview;
    if (files.length === 1 && f.fileType === 'text/plain' && filePreview !== undefined &&
      filePreview.length > 0) {
      hasMessage = true;
      if (messageText.length === 0) {
        messageText = filePreview;
      }
    }
  }

  let request: PendingRequest = {
    sessionId: sessionId,
    senderAlias: senderAlias,
    senderFingerprint: senderFingerprint,
    senderProtocol: senderProtocol,
    senderIp: senderIp,
    senderDeviceType: senderDeviceType,
    senderDeviceModel: senderDeviceModel,
    autoConfirmed: false,
    files: reqFiles
  };

  // 统一会话描述（待确认/自动接收共用）
  let descriptors: Array<SessionFileDescriptor> = [];
  for (let d = 0; d < reqFiles.length; d++) {
    descriptors.push({
      fileId: reqFiles[d].fileId,
      fileName: reqFiles[d].fileName,
      fileType: reqFiles[d].fileType,
      totalBytes: reqFiles[d].size,
      // 逐文件校验和：协议提供时（启用校验和）随请求携带
      checksum: reqFiles[d].sha256 ?? ''
    });
  }

  // ── 自动确认接收集成 ──
  if (shouldAutoAccept(senderFingerprint)) {
    // 自动接收：立即接收所有文件，但仍展示
    // 请求，使传输页进行路由并展示进度/完成。
    requestDoNotDisturb.push(sessionId);
    sessionTotalFiles[sessionId] = files.length;
    sessionCompletedCount[sessionId] = 0;
    sessionFileMap[sessionId] = fileEntries;
    receiveSessionStates[sessionId] = 'sending';
    receiveSessionAutoAccepted[sessionId] = true;
    receiveSessionSenderAlias[sessionId] = senderAlias;
    logger.info('自动接收来自 ' + senderAlias + '：' +
      reqFiles.length + ' 个文件', { direction: 'recv', targetAlias: senderAlias });
    request.autoConfirmed = true;
    // 纯文本消息（整条请求只有一条文本条目）直接复制到剪贴板并在屏幕中央提示；
    // 文本与其他文件混合时不动剪贴板——此时用户关注点在文件，避免覆盖已有剪贴板内容
    if (hasMessage && files.length === 1) {
      if (copyText(messageText)) {
        DialogService.showCenterToast($r('app.string.received_text_copied_toast'));
      } else {
        logger.warn('接收文本消息写入剪贴板失败', { direction: 'recv', targetAlias: senderAlias });
      }
    }
    ensureReceiveSession(sessionId, senderAlias, senderIp, senderFingerprint, senderDeviceType,
      senderDeviceModel, descriptors, false, messageText);
    writeLocalSendDraft(sessionId, SessionStage.active);
    acceptAction(sessionId, allFileIds);
    pendingRequests.push(request);
  } else {
    // 需要手动确认：加入待处理请求列表
    pendingRequests.push(request);
    sessionTotalFiles[sessionId] = files.length;
    sessionCompletedCount[sessionId] = 0;
    sessionFileMap[sessionId] = fileEntries;
    receiveSessionStates[sessionId] = 'waiting';
    receiveSessionAutoAccepted[sessionId] = false;
    receiveSessionSenderAlias[sessionId] = senderAlias;
    logger.info('收到来自 ' + senderAlias + ' 的传输：' +
      reqFiles.length + ' 个文件', { direction: 'recv', targetAlias: senderAlias });
    // 统一会话事实源：建模为待确认会话（确认/拒绝在任务完成）；
    // 后台关注通知由 BackgroundAttentionNotifier 订阅注册表统一发布
    ensureReceiveSession(sessionId, senderAlias, senderIp, senderFingerprint, senderDeviceType,
      senderDeviceModel, descriptors, true, messageText);
    // 待确认阶段也写草稿：强杀后恢复为已取消，避免任务整条丢失。
    writeLocalSendDraft(sessionId, SessionStage.awaitingConfirmation);
  }
  return true;
}

// 自动接收失败/异常的统一收口：落终态、清理草稿与请求追踪，避免会话与登记表残留。
function failAutoReceive(sid: string, errorText: string): void {
  if (receiveSessionStates[sid] === 'sending') {
    receiveSessionStates[sid] = 'failed';
    finishLocalReceiveSession(sid, SessionStage.failed, errorText, 'prepare_failed');
    // 干净失败不需要强杀恢复草稿；避免下次启动把已终结会话重复归档
    removeLocalSendDraft(sid);
  }
  cleanupReceiveRequestTracking(sid);
  logger.warn('会话自动接收失败 会话=' + sid + '，原因=' + errorText);
  notifyChange();
}

// 自动接收统一动作（事件与轮询备份路径共用）：必须先准备并预注册接收目标再接受。
function acceptAutoReceive(sid: string, allFileIds: Array<string>): void {
  acceptWithTargets(sid, allFileIds).then((acceptError: string): void => {
    if (acceptError.length > 0) {
      failAutoReceive(sid, acceptError);
    }
  }).catch((e: Error): void => {
    failAutoReceive(sid, e.message);
  });
}

function doPollRequests(): void {
  // 轮询现为备份/诊断路径——主要请求处理通过回调（handleNativeEvent）
  // 保留此逻辑以应对回调投递丢失的场景
  if (!isServerRunning()) {
    return;
  }
  let raw = nativePollPendingRequests();
  let changed = false;
  for (let i = 0; i < raw.length; i++) {
    let r = raw[i];
    // 轮询路径不携带发送方网络身份——调用方回退到基于发现的查找
    let ingested = ingestIncomingRequest(
      r.sessionId,
      r.senderAlias,
      r.senderFingerprint,
      r.senderProtocol,
      '',
      '',
      '',
      r.files,
      acceptAutoReceive
    );
    changed = changed || ingested;
  }
  if (changed) {
    notifyChange();
  }
}

// ── 接收事件处理器（由 handleNativeEvent 路由） ──

export function handlePrepareUploadEventTyped(event: NativePrepareUploadEvent): void {
  let sessionId: string = event.sessionId;
  // 服务器无 TLS 时，certFingerprint 可能为 null（来自 JSON null）或 undefined
  let certFp: string = (event.certFingerprint !== undefined && event.certFingerprint !== null) ?
    event.certFingerprint : '';
  let infoFp: string = (event.senderFingerprint !== undefined && event.senderFingerprint !== null) ?
    event.senderFingerprint : '';
  if (sessionId.length === 0) {
    logger.debug('上传准备事件缺少会话标识，已忽略');
    return;
  }
  let senderAlias: string = event.senderAlias;
  let senderIp: string = event.senderIp;
  let senderDeviceType: string = '';
  if (event.senderDeviceType !== undefined && event.senderDeviceType !== null) {
    senderDeviceType = event.senderDeviceType;
  }
  let senderDeviceModel: string = '';
  if (event.senderDeviceModel !== undefined && event.senderDeviceModel !== null) {
    senderDeviceModel = event.senderDeviceModel;
  }
  let senderFingerprint: string = '';
  if (certFp.length > 0) {
    senderFingerprint = certFp;
  } else {
    senderFingerprint = infoFp;
  }
  let senderProtocol: string = 'http';
  if (certFp.length > 0) {
    senderProtocol = 'https';
  }

  let ingested = ingestIncomingRequest(
    sessionId,
    senderAlias,
    senderFingerprint,
    senderProtocol,
    senderIp,
    senderDeviceType,
    senderDeviceModel,
    event.files,
    (sid: string, allFileIds: Array<string>) => {
      // 自动接收同样走"预注册接收目标 → accept"流程（Rust 以 Stream 写入并按需校验提交）；
      // 失败是本地原因（沙箱/目标注册错误），置 failed 而非 canceledBySender，
      // 使 UI 呈现"传输失败"而非误导性的"发送方已取消"
      acceptAutoReceive(sid, allFileIds);
    }
  );
  if (ingested) {
    notifyChange();
  }
}

/**
 * 会话结束事件归属判定（纯函数，无副作用）：仅当标识已在本机接收侧出现过
 * （接收协议标识映射 / 接收状态表中的键）时，才视为「本机接收会话」的事件；
 * 发送方向或陌生标识的同类事件判定为应忽略。
 */
export function isLocalReceiveSessionId(sessionId: string, knownReceiveIds: Array<string>): boolean {
  return sessionId.length > 0 && knownReceiveIds.indexOf(sessionId) >= 0;
}

export function handleSessionEndEventTyped(event: NativeSessionEndEvent): void {
  let sessionId: string = event.sessionId;
  if (sessionId.length === 0) {
    return;
  }
  // 方向过滤：接收侧状态表只承载本机接收会话；发送方向/陌生标识的同类事件一律忽略并留痕，
  // 不改动任何接收侧状态表（不清理接收目录、不发布多余变更通知）。
  if (!isLocalReceiveSessionId(sessionId, Object.keys(receiveSessionStates))) {
    logger.debug('忽略非本机接收会话的会话结束事件：' + sessionId);
    return;
  }
  if (event.reason === 'Cancelled' || event.reason === 'cancelled') {
    // 发送方在传输中取消：Rust 服务器发 SessionEnd(reason=Cancelled)
    // 而非 cancel_received，必须按取消处理，否则已传完的文件
    // 进度会把会话判定为完成，用户看到"传输完成"的错误反馈。
    receiveSessionStates[sessionId] = 'canceledBySender';
    removeProgressForSession(sessionId);
    finishLocalReceiveSession(sessionId, SessionStage.cancelled);
    // 清理该会话在沙箱目录中的半成品文件
    cleanupSessionReceiveFiles(sessionId);
    logger.info('发送方已取消传输');
    notifyChange();
  } else {
    // reason === 'Finished'：Rust 侧会话已结束。可能是成功完成（全部文件
    // 到位），也可能是失败（网络中断/写入或提交失败导致文件未全部完成）。
    // 正常路径 Rust 提交成功后先发 100% 再回结果 Ok，上游随后才返回本次请求 200；会话全部文件终态时才发出 SessionEnd
    // （仍受既有 1 秒事件通道超时影响）；保留 3 秒延迟判定作为事件通道超时/调度边界兜底：
    // 期间会话完成导出则视为成功，否则按失败处理并清理未完成文件。
    scheduleSessionEndFinishedCheck(sessionId);
  }
}

// 延迟判定 SessionEnd(Finished)：为既有事件通道 1 秒超时/调度边界保留的 3 秒兜底。
let sessionEndCheckTimers: Record<string, number> = {};

// 已成功完成导出的会话标记。finishReceiveSession 结尾会同步清理各状态
// （含 receiveSessionStates 置 ''、sessionExported 置 false），延迟判定若依赖
// 这些被清理的字段将无法识别成功会话（仅靠 '' 不匹配失败分支碰巧不误判；
// 一旦 finishReceiveSession 引入 await 即会误判失败并误删文件），
// 因此用独立标记显式表达终结语义。
let sessionFinished: Record<string, boolean> = {};

function scheduleSessionEndFinishedCheck(sessionId: string): void {
  if (sessionEndCheckTimers[sessionId] !== undefined) {
    return;
  }
  sessionEndCheckTimers[sessionId] = setTimeout(() => {
    // ArkTS 禁止 delete，重建 Record 移除当前条目
    let newTimers: Record<string, number> = {};
    let timerKeys: Array<string> = Object.keys(sessionEndCheckTimers);
    for (let i = 0; i < timerKeys.length; i++) {
      if (timerKeys[i] !== sessionId) {
        newTimers[timerKeys[i]] = sessionEndCheckTimers[timerKeys[i]];
      }
    }
    sessionEndCheckTimers = newTimers;
    // 会话已成功完成（finishReceiveSession 已执行导出）——无需处理
    if (sessionFinished[sessionId] === true || receiveSessionStates[sessionId] === 'finished') {
      logger.debug('会话已结束（已完成） 会话=' + sessionId);
      return;
    }
    // 仍未完成：按传输中断处理（已有完成文件为部分失败，否则整批失败），
    // 清理进度与半成品文件并通知 UI。
    if (receiveSessionStates[sessionId] === 'sending' || receiveSessionStates[sessionId] === 'failed') {
      receiveSessionStates[sessionId] = 'failed';
      removeProgressForSession(sessionId);
      let completedFiles: number = sessionCompletedCount[sessionId] || 0;
      finishLocalReceiveSession(sessionId, interruptedReceiveStage(completedFiles),
        transferInterruptedMessage(), 'transfer_interrupted');
      // 清理该会话在沙箱目录中的半成品文件
      cleanupSessionReceiveFiles(sessionId);
      logger.info('传输中断（异常结束）');
      notifyChange();
    }
  }, 3000);
}

// 重建 Record 并剔除 drop 中列出的键（ArkTS 禁止 delete，用重建实现）
function recordWithoutKeys<T>(source: Record<string, T>, drop: Record<string, boolean>): Record<string, T> {
  let result: Record<string, T> = {};
  let keys: Array<string> = Object.keys(source);
  for (let i = 0; i < keys.length; i++) {
    if (drop[keys[i]] === undefined) {
      result[keys[i]] = source[keys[i]];
    }
  }
  return result;
}

// 重建以 sessionId:fileId 为键的 Record，剔除属于 drop 中会话的条目
function fileIdRecordWithoutSessions<T>(source: Record<string, T>,
  drop: Record<string, boolean>): Record<string, T> {
  let result: Record<string, T> = {};
  let keys: Array<string> = Object.keys(source);
  for (let i = 0; i < keys.length; i++) {
    let sep: number = keys[i].indexOf(':');
    let sid: string = sep >= 0 ? keys[i].substring(0, sep) : keys[i];
    if (drop[sid] === undefined) {
      result[keys[i]] = source[keys[i]];
    }
  }
  return result;
}

// 会话状态表键数超阈值时剔除已终结会话的全部状态条目，防止键无界增长。
// 剔除 ''（已清理）/ 'finished'（成功终态，正常由延迟回收处理，此处兜底）
// / 'failed' / 'canceledBySender' 的会话；
// waiting/sending 等进行中会话条目保留，不受影响。
// 旧实现为按计数全量重置，会波及进行中会话：sessionTotalFiles 被清后
// total=0，该会话所有文件传完也无法判定完成。
function pruneTerminalSessionState(): void {
  let ids: Array<string> = Object.keys(receiveSessionStates);
  if (ids.length <= 100) {
    return;
  }
  let drop: Record<string, boolean> = {};
  let dropped: number = 0;
  for (let i = 0; i < ids.length; i++) {
    let st: string = receiveSessionStates[ids[i]];
    if (st === '' || st === 'finished' || st === 'failed' || st === 'canceledBySender') {
      drop[ids[i]] = true;
      dropped++;
    }
  }
  // 无可剔除项时跳过重建，避免无谓开销
  if (dropped === 0) {
    return;
  }
  sessionTotalFiles = recordWithoutKeys(sessionTotalFiles, drop);
  sessionCompletedCount = recordWithoutKeys(sessionCompletedCount, drop);
  sessionExported = recordWithoutKeys(sessionExported, drop);
  sessionFinished = recordWithoutKeys(sessionFinished, drop);
  sessionPartialHistoryRecorded = recordWithoutKeys(sessionPartialHistoryRecorded, drop);
  sessionFileMap = recordWithoutKeys(sessionFileMap, drop);
  receiveSessionStates = recordWithoutKeys(receiveSessionStates, drop);
  receiveSessionAutoAccepted = recordWithoutKeys(receiveSessionAutoAccepted, drop);
  receiveSessionSenderAlias = recordWithoutKeys(receiveSessionSenderAlias, drop);
  completedFileIds = fileIdRecordWithoutSessions(completedFileIds, drop);
  sessionFileSizes = fileIdRecordWithoutSessions(sessionFileSizes, drop);
  sessionFilePaths = fileIdRecordWithoutSessions(sessionFilePaths, drop);
}

export function handleCancelReceivedEventTyped(event: NativeCancelReceivedEvent): void {
  let sessionId: string = event.sessionId;
  if (sessionId.length === 0) {
    return;
  }
  // 协议层仅在取消目标不属于本机接收会话时上报 cancelReceived：多数情况下
  // 该标识属于本机发送会话（接收方主动取消）。先按接收状态表区分，避免把
  // 发送标识写进接收状态表、或对发送会话执行接收侧清理。
  if (isLocalReceiveSessionId(sessionId, Object.keys(receiveSessionStates))) {
    receiveSessionStates[sessionId] = 'canceledBySender';
    removeProgressForSession(sessionId);
    finishLocalReceiveSession(sessionId, SessionStage.cancelled);
    // 清理该会话在沙箱目录中的半成品文件
    cleanupSessionReceiveFiles(sessionId);
    logger.info('发送方已取消传输');
    notifyChange();
    return;
  }
  // 发送方向：接收方取消，按接收方会话标识别名触发本机发送令牌
  nativeCancelTransferLocal(sessionId);
  removeProgressForSession(sessionId);
  logger.info('接收方已取消传输 对端=' + event.ip);
  notifyChange();
}

// 发送方在我们仍在决策时丢弃了 prepare-upload 请求
// （即在我们确认之前已取消）。Rust 服务器通过以下方式报告此情况
// prepare_upload_aborted；将其视同取消，以便
// 传输页即使在 Idle 状态也会作出反应。
export function handlePrepareUploadAbortedEventTyped(event: NativePrepareUploadAbortedEvent): void {
  let sessionId: string = event.sessionId;
  if (sessionId.length === 0) {
    return;
  }
  receiveSessionStates[sessionId] = 'canceledBySender';
  removeProgressForSession(sessionId);
  finishLocalReceiveSession(sessionId, SessionStage.cancelled);
  // 清理该会话在沙箱目录中的半成品文件
  cleanupSessionReceiveFiles(sessionId);
  logger.debug('发送方在确认前已中止传输 会话=' + sessionId);
  notifyChange();
}

export function handleProgressUpdateTyped(event: NativeProgressEvent): void {
  let sessionId: string = event.sessionId;
  let fileId: string = event.fileId;
  let progress: number = event.progress;

  if (sessionId.length === 0 || fileId.length === 0) {
    return;
  }

  // 发送方向进度：转发给 SendRepository 处理
  if (event.direction === 'send') {
    handleSendProgressProgress(sessionId, fileId, progress);
    // 注册表进度入口已按 120ms 合并通知；此处不再逐条刷新全应用界面
    notifyProgressChange();
    return;
  }

  // 接收方向：从会话文件大小映射补齐 totalBytes/bytesSent/filePath（新事件仅携带 progress）
  let key: string = sessionId + ':' + fileId;
  let size: number = sessionFileSizes[key] !== undefined ? sessionFileSizes[key] : 0;
  if (size <= 0 && progressLogThrottle.shouldLog(sessionId + ':missing-size', Date.now())) {
    // 诊断：进度事件到达但声明大小缺失，逐文件字节推算会退化为 0
    logger.warn('接收进度缺少声明大小 会话=' + sessionId + ' 文件=' + fileId);
  }
  let totalBytes: number = size;
  let bytesSent: number = Math.floor(progress * size);
  let filePath: string = sessionFilePaths[key] !== undefined ? sessionFilePaths[key] : '';
  if (filePath.length === 0) {
    // 兜底：接收文件保存路径 = 保存目录 + 文件名
    let entries = sessionFileMap[sessionId];
    if (entries !== undefined) {
      for (let i = 0; i < entries.length; i++) {
        if (entries[i].fileId === fileId) {
          // 目标确定后 entry.filePath 已是实际最终路径（含嵌套目录）；
          // 仅在尚未登记时回退旧的缓存目录拼接，避免把相对名拼成错误路径。
          filePath = entries[i].filePath.length > 0 ?
            entries[i].filePath : getReceiveCacheDir() + entries[i].fileName;
          break;
        }
      }
    }
  }

  let progressEntry: TransferProgress = {
    sessionId: sessionId,
    fileId: fileId,
    bytesSent: bytesSent,
    totalBytes: totalBytes,
    filePath: filePath
  };

  upsertProgress(progressEntry);
  // 统一会话事实源：同步接收方向字节进度
  updateReceiveProgress(sessionId, fileId, bytesSent, totalBytes);

  if (progress >= 1) {
    handleRecvProgress(progressEntry, true);
  } else {
    handleRecvProgress(progressEntry, false);
  }

  // 接收方向进度日志：与发送方向同一口径（进行中按会话每 5 秒最多 1 条、终态必发）；
  // 无字节进度的会话（totalBytes 为 0，如纯文本消息）不输出
  if (totalBytes > 0) {
    let progressKey: string = sessionId + ':progress';
    if (progress >= 1) {
      // 逐文件完成日志按会话节流：上千文件逐条写日志会长时间占用主线程
      if (progressLogThrottle.shouldLog(sessionId + ':recv-completed', Date.now())) {
        logger.debug('接收文件完成', { sessionId: sessionId, fileId: fileId, direction: 'recv' });
      }
    } else if (progressLogThrottle.shouldLog(progressKey, Date.now())) {
      logger.debug('接收进度：' + bytesSent + '/' + totalBytes + ' 字节',
        { sessionId: sessionId, fileId: fileId, direction: 'recv' });
    }
  }

  // 进度通知合并：逐文件进度不再各刷一次全应用界面
  notifyProgressChange();
}

/**
 * 发送方向进度：转发给 SendRepository（从 SendRepository 获取 totalBytes/filePath）。
 * 首个发送方向进度事件的「对端已开始接收（推断）」诊断由该转发链路的
 * updateSendProgressForFile 统一产出（每个会话最多一条），此处不重复记录。
 */
function handleSendProgressProgress(sessionId: string, fileId: string, progress: number): void {
  let info: SendFileInfo | undefined = getSendFileInfo(fileId);
  let totalBytes: number = info !== undefined ? info.size : 0;
  let bytesSent: number = Math.floor(progress * totalBytes);
  let filePath: string = info !== undefined ? info.filePath : '';
  let progressEntry: TransferProgress = {
    sessionId: sessionId,
    fileId: fileId,
    bytesSent: bytesSent,
    totalBytes: totalBytes,
    filePath: filePath
  };
  upsertProgress(progressEntry);
  // 统一会话事实源：按文件标识归属到发送会话后，经统一会话标识同步本方向字节进度；
  // 事件携带的会话标识即接收方协议会话标识，同时用于提前回填
  updateSendProgressForFile(fileId, bytesSent, totalBytes, sessionId);
  handleSendProgress(progressEntry);
}

/**
 * 处理单个接收进度更新事件。
 * 处理：文件完成检测、会话完成、文件导出、历史记录、清理。
 */
function handleRecvProgress(progress: TransferProgress, completed: boolean): void {
  let sessionId: string = progress.sessionId;
  let fileId: string = progress.fileId;
  let bytesSent: number = progress.bytesSent;
  let totalBytes: number = progress.totalBytes;
  let filePath: string = progress.filePath;

  // 检查该文件是否刚完成（progress >= 1 或字节数达标）
  let key = sessionId + ':' + fileId;
  if ((completed || (bytesSent >= totalBytes && totalBytes > 0)) &&
    completedFileIds[key] === undefined) {
    // 已完成文件的去重表（防止迟到进度事件重复计数导致提前误判完成）；
    // 条目随已终结会话在 pruneTerminalSessionState 中剔除，不做整表重置
    completedFileIds[key] = true;
    let prev = sessionCompletedCount[sessionId] || 0;
    sessionCompletedCount[sessionId] = prev + 1;

    // 更新会话文件映射中的文件路径
    let entries = sessionFileMap[sessionId];
    if (entries !== undefined) {
      for (let j = 0; j < entries.length; j++) {
        if (entries[j].fileId === fileId) {
          entries[j].filePath = filePath;
          break;
        }
      }
    }
    updateLocalSendDraftDone(sessionId, fileId, filePath);
    // 进度事件可能缺少声明大小（bytesSent 推算为 0）：完成信号到达时按会话内大小补齐，
    // 确保任务详情/历史中的文件与文件夹行都进入完成态
    markReceiveFileCompleted(sessionId, fileId);

    // 检查会话是否已完成（所有文件传输完毕）
    // 已取消/已失败的会话不再判定为完成——发送方取消时
    // 已传完文件的进度事件仍可能到达，须跳过；本地接收
    // 失败（如自动接收目标注册失败）同理。
    let total = sessionTotalFiles[sessionId] || 0;
    if (sessionCompletedCount[sessionId] >= total && total > 0 &&
      sessionExported[sessionId] === undefined &&
      receiveSessionStates[sessionId] !== 'canceledBySender' &&
      receiveSessionStates[sessionId] !== 'failed') {
      sessionExported[sessionId] = true;
      finishReceiveSession(sessionId);
    }
  }
}

/** 会话是否包含带目录分量的文件：有目录时不做整会话“保存到相册”。 */
function sessionContainsDirectories(entries: Array<ReceivedFileEntry> | undefined): boolean {
  if (entries === undefined) {
    return false;
  }
  for (let i = 0; i < entries.length; i++) {
    if (entries[i].fileName.indexOf('/') >= 0) {
      return true;
    }
  }
  return false;
}

/**
 * 完成一个接收会话：导出文件、记录历史、清理。
 * 当会话中的所有文件均下载完成时调用。全程同步执行。
 */
function finishReceiveSession(sessionId: string): void {
  // 防御：会话已被发送方取消或本地置为失败时，不再走完成流程
  // （取消/失败事件与最后文件进度事件的竞态窗口）。
  if (receiveSessionStates[sessionId] === 'canceledBySender' ||
    receiveSessionStates[sessionId] === 'failed') {
    return;
  }
  // 移除本会话的进度条目
  removeProgressForSession(sessionId);
  // 统一会话事实源：成功终态
  finishLocalReceiveSession(sessionId, SessionStage.succeeded);

  // ── 接收会话状态机：标记为已完成 ──
  receiveSessionStates[sessionId] = 'finished';
  // 显式标记成功终结，供 3 秒延迟判定识别（见 sessionFinished 声明处注释）
  sessionFinished[sessionId] = true;

  // ── 记录接收历史 ──
  let senderAlias = receiveSessionSenderAlias[sessionId];
  let sessionEntries = sessionFileMap[sessionId];
  if (senderAlias === undefined) {
    senderAlias = '';
  }

  let entries = sessionFileMap[sessionId];
  // 文本消息判断：单文件 + text/plain + preview 有内容
  // （LocalSend 协议中手动输入文本的 preview 包含文本内容，文本文件无 preview）
  let isTextMessage = entries !== undefined && entries.length === 1 &&
    entries[0].fileType === 'text/plain' && entries[0].filePath.length > 0 &&
    entries[0].preview !== undefined && entries[0].preview.length > 0;

  if (isTextMessage) {
    // 文本消息分支：文件已落应用私有接收文本目录（filesDir/text_recv/），
    // 正文只存在于文件本身（文本即文件，需持久保留），预览由详情页按路径读取
    if (sessionEntries !== undefined && sessionEntries.length > 0) {
      // 接收历史只记路径与元数据，不写正文（正文只存在于文件本身）
      let pathMap: Record<string, string> = {};
      pathMap[sessionEntries[0].fileId] = sessionEntries[0].filePath;
      recordReceiveHistory(sessionId, sessionEntries, senderAlias, pathMap);
    }
  } else {
    // 非文本分支：文件已提交到接收目录最终路径（预注册目标写入），
    // 无需导出；历史 path 直接用登记的真实路径（含去重后文件名）
    let pathMap: Record<string, string> = {};
    if (sessionEntries !== undefined && sessionEntries.length > 0) {
      for (let i = 0; i < sessionEntries.length; i++) {
        let e = sessionEntries[i];
        if (e.filePath.length > 0) {
          pathMap[e.fileId] = e.filePath;
        }
      }
      recordReceiveHistory(sessionId, sessionEntries, senderAlias, pathMap);
    }
  }
  // 会话正常终结：草稿已无恢复价值，删除。
  removeLocalSendDraft(sessionId);
  // 前置守卫已排除取消/失败态且函数全程同步，不存在中途状态翻转窗口，
  // 直接置完成信号即可
  pendingRecvCompleted = sessionId;
  logger.debug('已设置接收完成标记 会话=' + sessionId, { sessionId: sessionId, direction: 'recv' });

  // ── 提取媒体文件信息供相册保存弹窗使用 ──
  // 文件夹会话不做整会话相册保存：保存后文件会脱离目录结构；单文件菜单的手动保存仍保留
  let allEntriesForGallery = sessionFileMap[sessionId];
  if (isSaveToGallery() && !sessionContainsDirectories(allEntriesForGallery)) {
    let allEntries = allEntriesForGallery;
    if (allEntries !== undefined && allEntries.length > 0) {
      let mediaFiles: Array<MediaFileInfo> = [];
      let appContext = getAppContext();
      let liveDir: string = appContext !== undefined ? appContext.cacheDir + '/live_photo_inbox' : '';
      for (let i = 0; i < allEntries.length; i++) {
        let e = allEntries[i];
        let isImg: boolean = isImage(e.fileType);
        let isVid: boolean = isVideo(e.fileType);
        if (!((isImg || isVid) && e.filePath.length > 0)) {
          continue;
        }
        // 单文件动态照片：同步拆分后以 MOVING_PHOTO 双资源保存。
        if (isImg && liveDir.length > 0 && inspectLivePhoto(e.filePath) !== undefined) {
          let split = splitLivePhotoSync(e.filePath, liveDir + '/' + Date.now() + '_' + i);
          if (split !== undefined) {
            mediaFiles.push({
              filePath: split.imagePath,
              fileName: split.imagePath.substring(split.imagePath.lastIndexOf('/') + 1),
              fileType: split.imagePath.toLowerCase().endsWith('.heic') ? 'image/heic' : 'image/jpeg',
              isImage: true,
              liveVideoPath: split.videoPath,
              liveStillTimeMs: split.info.stillTimeMs
            });
            continue;
          }
        }
        mediaFiles.push({
          filePath: e.filePath,
          fileName: e.fileName,
          fileType: e.fileType,
          isImage: isImg
        });
      }
      if (mediaFiles.length > 0) {
        pendingRecvMediaFiles = JSON.stringify(mediaFiles);
        logger.debug('已设置 pendingRecvMediaFiles count=' + mediaFiles.length,
          { sessionId: sessionId, direction: 'recv' });
      }
    }
  }

  // ── 通知 UI 刷新 ──
  // 调用方 handleProgressUpdateTyped 在调用 handleRecvProgress 后立即 notifyChange()，
  // 此时 pendingRecvCompleted 和 pendingRecvMediaFiles 尚未设置。
  // 必须在设置完这些信号后再次通知 UI，使 refreshCallback → updateProgress 能够消费它们。
  notifyChange();

  // 成功会话保留有界的聚合可见窗口（约 3s）：期间会话仍判定为 'finished' 且
  // 文件大小/发送方别名可得，后台聚合可在窗口内计算出 100% 终态帧；
  // 窗口结束后统一回收该会话的聚合字段（见 scheduleReceiveSessionReclaim）。
  scheduleReceiveSessionReclaim(sessionId);
}

// 安排成功接收会话的聚合字段回收（有界窗口，防止会话状态键无界增长）。
// 窗口内保留会话状态/文件映射/发送方别名与文件大小表，供后台聚合计算终态帧。
function scheduleReceiveSessionReclaim(sessionId: string): void {
  let existing: number | undefined = receiveReclaimTimers[sessionId];
  if (existing !== undefined) {
    clearTimeout(existing);
  }
  receiveReclaimTimers[sessionId] = setTimeout(() => {
    // ArkTS 禁止 delete，重建 Record 移除当前条目
    let newTimers: Record<string, number> = {};
    let timerKeys: Array<string> = Object.keys(receiveReclaimTimers);
    for (let i = 0; i < timerKeys.length; i++) {
      if (timerKeys[i] !== sessionId) {
        newTimers[timerKeys[i]] = receiveReclaimTimers[timerKeys[i]];
      }
    }
    receiveReclaimTimers = newTimers;
    // 仅回收仍处于成功终态的会话（被重建/取消时不回收，避免误清新会话）
    if (receiveSessionStates[sessionId] !== 'finished') {
      return;
    }
    let drop: Record<string, boolean> = {};
    drop[sessionId] = true;
    // 清理会话状态以防内存泄漏
    sessionTotalFiles[sessionId] = 0;
    sessionCompletedCount[sessionId] = 0;
    // 标记为已清理——完成逻辑中通过 === undefined 检查，
    // 因此设置为 false 可防止重复触发（false !== undefined）。
    sessionExported[sessionId] = false;
    sessionFileMap[sessionId] = [];
    // 成功会话的目标文件即交付物（不删除），仅清空登记表避免内存增长
    clearRecvTargets(sessionId);
    // 清理接收会话状态以防内存泄漏
    receiveSessionStates[sessionId] = '';
    receiveSessionAutoAccepted[sessionId] = false;
    receiveSessionSenderAlias[sessionId] = '';
    sessionFileSizes = fileIdRecordWithoutSessions(sessionFileSizes, drop);
    sessionFilePaths = fileIdRecordWithoutSessions(sessionFilePaths, drop);
    // 会话状态表键数超阈值时剔除已终结会话条目（原全量重置会波及进行中会话）
    pruneTerminalSessionState();
    // 终止后清理本会话的请求追踪条目，防止免打扰与待处理列表无界增长
    cleanupReceiveRequestTracking(sessionId);
  }, RECEIVE_TERMINAL_VISIBLE_MS);
}

// 收集某会话全部待接收文件的 fileId。
function collectSessionFileIds(sessionId: string): Array<string> {
  let result: Array<string> = [];
  let entries: Array<ReceivedFileEntry> | undefined = sessionFileMap[sessionId];
  if (entries === undefined) {
    return result;
  }
  for (let i = 0; i < entries.length; i++) {
    result.push(entries[i].fileId);
  }
  return result;
}

// ── 请求响应 ──

// 落盘前存储预留检查：按请求声明的文件大小汇总判定落盘卷可用空间
// （文本条目落沙箱、普通文件落接收目录，按同卷合并判定）。
// 大小均未知（轮询路径未登记）或目录/查询不可得时跳过检查、记录后放行；
// 不足时返回可直接展示的原因，调用方拒绝会话。
async function checkStorageBeforeAccept(sessionId: string, fileIds: Array<string>): Promise<string> {
  let total: number = 0;
  let known: number = 0;
  for (let i = 0; i < fileIds.length; i++) {
    let size: number | undefined = sessionFileSizes[sessionId + ':' + fileIds[i]];
    if (size !== undefined && size > 0) {
      total = total + size;
      known++;
    }
  }
  if (known === 0) {
    logger.debug('跳过存储检查：会话 ' + sessionId + ' 无声明大小');
    return '';
  }
  let dir: string = await ensureReceiveDirectory();
  if (dir.length === 0) {
    // 目录不可得时跳过检查：目标准备阶段会整体拒绝，不在此处误报存储不足
    return '';
  }
  let free: number = -1;
  try {
    free = await statfs.getFreeSize(dir);
  } catch (e) {
    logger.warn('查询可用空间失败：' + String(e));
  }
  if (free < 0) {
    logger.debug('跳过存储检查：会话 ' + sessionId + ' 可用空间未知');
    return '';
  }
  if (decideStorageCheck(free, total, RECEIVE_STORAGE_RESERVE_BYTES) ===
    StorageCheckVerdict.insufficient) {
    return storageInsufficientMessage(free, total + RECEIVE_STORAGE_RESERVE_BYTES);
  }
  return '';
}

// 存储不足提示文案（本地化；资源读取失败时回退中文文案）
function storageInsufficientMessage(freeBytes: number, requiredBytes: number): string {
  let template: string = '存储空间不足：可用 %s，需要 %s（含预留）';
  try {
    let appContext = getAppContext();
    if (appContext !== undefined) {
      template = appContext.resourceManager.getStringSync(
        $r('app.string.storage_insufficient_message').id);
    }
  } catch (_e) {
  }
  return template.replace('%s', formatSizeDetailed(freeBytes))
    .replace('%s', formatSizeDetailed(requiredBytes));
}

// 传输中断提示文案（本地化；资源读取失败时回退中文文案）
function transferInterruptedMessage(): string {
  let fallback: string = '传输中断，未完成的文件已清理';
  try {
    let appContext = getAppContext();
    if (appContext !== undefined) {
      return appContext.resourceManager.getStringSync(
        $r('app.string.transfer_interrupted_message').id);
    }
  } catch (_e) {
  }
  return fallback;
}

/**
 * 接收传输中断时的终态：已有文件完成则按部分失败收口，否则整批失败。
 * 已完成文件由中断清理计划保留并补记接收历史，故部分失败与实际交付一致。
 */
export function interruptedReceiveStage(completedFiles: number): SessionStage {
  return completedFiles > 0 ? SessionStage.partiallyFailed : SessionStage.failed;
}

// 目标准备失败提示文案（本地化；资源读取失败时回退中文文案）
function acceptPrepareFailedMessage(): string {
  let fallback: string = '准备接收文件失败';
  try {
    let appContext = getAppContext();
    if (appContext !== undefined) {
      return appContext.resourceManager.getStringSync(
        $r('app.string.accept_targets_failed').id);
    }
  } catch (_e) {
  }
  return fallback;
}

/** 读取接收相关本地化文案；应用上下文缺失/读取失败时回退英文。 */
function receiveFolderMessage(res: Resource, fallback: string): string {
  try {
    let appContext = getAppContext();
    if (appContext !== undefined) {
      return appContext.resourceManager.getStringSync(res.id);
    }
  } catch (_e) {
  }
  return fallback;
}

/** 接收目标准备失败原因 → 可直接展示的本地化文案。 */
function recvPrepareErrorMessage(error: RecvPrepareError): string {
  if (error === RecvPrepareError.tooMany) {
    return receiveFolderMessage($r('app.string.receive_folder_too_many_files'),
      'Too many files in the incoming folder, rejected').replace('%s', String(MAX_RECV_FILES));
  }
  if (error === RecvPrepareError.invalidPath) {
    return receiveFolderMessage($r('app.string.receive_folder_invalid_path'),
      'The sender provided an invalid file path, rejected');
  }
  if (error === RecvPrepareError.reservedName) {
    return receiveFolderMessage($r('app.string.receive_folder_reserved_name'),
      'The sender folder contains a reserved temporary directory name, rejected');
  }
  return acceptPrepareFailedMessage();
}

// 执行"接收确认"：先校验存储预留，再规划最终路径/创建临时文件并注册路径目标，
// 最后向 Rust 发送 accept 响应。路径目标模式下不预持有 fd，Rust 在上传到达时
// 用 O_NOFOLLOW 打开临时路径。
// 存储不足/目标准备失败/respond 抛异常时直接拒绝会话并回滚；返回空串表示接受成功，
// 否则返回可直接展示给用户的失败原因（调用方透传到会话错误信息）。
async function acceptWithTargets(sessionId: string, fileIds: Array<string>): Promise<string> {
  if (fileIds.length === 0) {
    logger.debug('接受时文件列表为空，拒绝会话');
    try {
      nativeRespondTransfer(sessionId, false, []);
    } catch (_e) {
    }
    return acceptPrepareFailedMessage();
  }
  // 文件数硬上限先于存储检查：避免为超限请求做无谓的目录/空间查询
  if (fileIds.length > MAX_RECV_FILES) {
    logger.warn('接收文件数超过上限，拒绝会话 文件数=' + fileIds.length +
      ' 上限=' + MAX_RECV_FILES);
    try {
      nativeRespondTransfer(sessionId, false, []);
    } catch (_e) {
    }
    return recvPrepareErrorMessage(RecvPrepareError.tooMany);
  }
  // 落盘前存储预留检查：可用空间不足时直接拒绝，避免写坏文件与半成品残留
  let storageError: string = await checkStorageBeforeAccept(sessionId, fileIds);
  if (storageError.length > 0) {
    logger.warn('存储预留检查失败，拒绝会话：' + storageError);
    try {
      nativeRespondTransfer(sessionId, false, []);
    } catch (_e) {
    }
    return storageError;
  }
  let outcome: RecvPrepareOutcome =
    await prepareRecvTargets(sessionId, fileIds, sessionFileMap[sessionId],
      (): void => {
        // 路径已确定、目录/临时文件尚未创建：先把最终/临时路径落进草稿，
        // 强杀后启动恢复仍能据此清理临时区。
        writeLocalSendDraft(sessionId, SessionStage.active);
      });
  if (outcome.paths === undefined) {
    logger.warn('准备接收目标失败，拒绝会话 原因=' + outcome.error);
    try {
      nativeRespondTransfer(sessionId, false, []);
    } catch (_e) {
    }
    return recvPrepareErrorMessage(outcome.error);
  }
  let targetPaths: Record<string, string> = outcome.paths;
  // 回写最终路径与实际相对名：进度事件/历史记录/详情名称均按登记值补齐。
  // 批量写入：大文件夹逐文件通知会造成 N 次全数组复制与 N 次 UI 刷新。
  let pathKeys: Array<string> = Object.keys(targetPaths);
  let entries = sessionFileMap[sessionId];
  let targetNames: Record<string, string> = {};
  for (let k = 0; k < pathKeys.length; k++) {
    let fileId: string = pathKeys[k];
    sessionFilePaths[sessionId + ':' + fileId] = targetPaths[fileId];
    if (entries !== undefined) {
      for (let e = 0; e < entries.length; e++) {
        if (entries[e].fileId === fileId) {
          // 描述符里的原始名可能带相对前缀或未去重：回写实际落盘名
          targetNames[fileId] = entries[e].fileName;
          break;
        }
      }
    }
  }
  updateReceiveSessionFileTargets(sessionId, targetPaths, targetNames);
  // 准备期间对方取消/本地失败：不再放行，回滚已建目标；终态由取消路径负责，不覆盖
  if (receiveSessionStates[sessionId] !== 'sending') {
    logger.debug('准备目标期间会话已终态，回滚目标并跳过放行 会话=' + sessionId);
    nativeDiscardRecvFileFds(sessionId);
    removeRecvTargetFiles(sessionId);
    removeLocalSendDraft(sessionId);
    return '';
  }
  // 草稿已在创建临时文件前写入（含最终/临时路径），此处直接向对端确认。
  try {
    nativeRespondTransfer(sessionId, true, fileIds);
    logger.info('已接受请求，共 ' + fileIds.length + ' 个文件');
  } catch (e) {
    // respond 失败（如会话已被发送方清理/过期）：回滚已注册路径与已建文件
    logger.error('接受响应失败：' + e);
    nativeDiscardRecvFileFds(sessionId);
    removeRecvTargetFiles(sessionId);
    removeLocalSendDraft(sessionId);
    return acceptPrepareFailedMessage();
  }
  // 接收已放行：再校验一次目录，纯文本接收不落普通目录，但也要让用户感知保存目录失效。
  // 此步骤失败不影响已放行的接收，单独兜底。
  try {
    let receiveDir: string = await ensureReceiveDirectory();
    if (receiveDir.length > 0 && consumeReceiveDirectoryFallbackNotice()) {
      DialogService.showCenterToast($r('app.string.receive_directory_fallback_toast'), 3000);
    }
  } catch (e) {
    logger.warn('接收放行后校验保存目录失败：' + String(e));
  }
  return '';
}

export async function respondToRequest(sessionId: string, accept: boolean,
  acceptedFileIds: Array<string> = []): Promise<void> {
  // 重复响应去重：快速双击等重入直接返回，避免 DND 与会话动作重复执行
  if (requestDoNotDisturb.includes(sessionId)) {
    return;
  }
  requestDoNotDisturb.push(sessionId);
  let newPending: Array<PendingRequest> = [];
  for (let i = 0; i < pendingRequests.length; i++) {
    if (pendingRequests[i].sessionId !== sessionId) {
      newPending.push(pendingRequests[i]);
    }
  }
  pendingRequests = newPending;
  if (accept) {
    receiveSessionStates[sessionId] = 'sending';
    markReceiveActive(sessionId);
    let ids: Array<string> = acceptedFileIds.length > 0 ? acceptedFileIds : collectSessionFileIds(sessionId);
    let acceptError: string = await acceptWithTargets(sessionId, ids);
    if (acceptError.length > 0) {
      // 准备期间对方取消时状态已不在 sending：不覆盖既有终态
      if (receiveSessionStates[sessionId] === 'sending') {
        // 准备失败/响应异常：按取消呈现（发送方收到拒绝；本端清理已建文件），
        // 失败原因透传到会话错误信息（存储不足、路径非法、文件过多等用户可见）
        receiveSessionStates[sessionId] = 'canceledBySender';
        finishLocalReceiveSession(sessionId, SessionStage.failed, acceptError, 'prepare_failed');
        // 干净失败不需要强杀恢复草稿；避免下次启动把已终结会话重复归档
        removeLocalSendDraft(sessionId);
        logger.debug('会话因本地准备失败被拒绝 会话=' + sessionId);
      } else {
        logger.debug('准备失败但会话已终态，保留既有终态 会话=' + sessionId +
          ' 状态=' + receiveSessionStates[sessionId]);
      }
      cleanupReceiveRequestTracking(sessionId);
    }
  } else {
    receiveSessionStates[sessionId] = 'canceledBySender';
    finishLocalReceiveSession(sessionId, SessionStage.declined);
    try {
      nativeRespondTransfer(sessionId, false, acceptedFileIds);
      logger.info('请求已拒绝');
    } catch (e) {
      logger.error('响应失败：' + e);
    }
    // 拒绝后的资源清理：释放预注册接收目标（通常未创建）与半成品文件
    removeRecvTargetFiles(sessionId);
    nativeDiscardRecvFileFds(sessionId);
    removeLocalSendDraft(sessionId);
    // 拒绝即终态：同步移除免打扰条目（终态延迟清理仅用于接受链路的可见期保留）
    removeRequestDoNotDisturb(sessionId);
  }
  notifyChange();
}

// ── 自动确认逻辑：判断入站请求是否应自动接收 ──

/**
 * 自动接收决策的纯逻辑（可独立测试）。
 * - on 模式：始终自动接收（文本消息同样适用）
 * - paired 模式：仅收藏设备自动接收
 * - off 模式：不自动接收
 */
export function computeShouldAutoAccept(
  mode: AutoConfirmMode,
  favorites: Array<FavoriteDevice>,
  senderFingerprint: string
): boolean {
  if (mode === AutoConfirmMode.on) {
    return true;
  }
  if (mode === AutoConfirmMode.paired) {
    for (let i = 0; i < favorites.length; i++) {
      if (favorites[i].fingerprint === senderFingerprint) {
        return true;
      }
    }
  }
  return false;
}

export function shouldAutoAccept(senderFingerprint: string): boolean {
  return computeShouldAutoAccept(getAutoConfirmMode(), getFavorites(), senderFingerprint);
}

// ── 接收历史记录 ──

function realPathOf(file: ReceivedFileEntry, pathMap?: Record<string, string>): string {
  if (pathMap !== undefined && pathMap[file.fileId] !== undefined) {
    return pathMap[file.fileId];
  }
  return file.filePath;
}

function fileSizeOf(path: string): number {
  if (path.length === 0) {
    return 0;
  }
  try {
    return fs.statSync(path).size;
  } catch (_e) {
    return 0;
  }
}

// textMessageBatch：调用方按原始批次给出的文本消息判定；缺省按 files 判定。
function recordReceiveHistory(sessionId: string, files: Array<ReceivedFileEntry>, senderAlias: string,
  pathMap?: Record<string, string>, textMessageBatch?: boolean): void {
  // 文件夹会话只记一条摘要：接收历史是文件级列表，2000 个文件会挤占大量条目。
  let names: Array<string> = [];
  let sizes: Array<number> = [];
  for (let i = 0; i < files.length; i++) {
    names.push(files[i].fileName);
    let declaredSize: number | undefined = sessionFileSizes[sessionId + ':' + files[i].fileId];
    sizes.push(declaredSize !== undefined ? declaredSize : files[i].filePath.length > 0 ?
      fileSizeOf(files[i].filePath) : 0);
  }
  // 先构建全部条目再一次性落盘：逐条写入会让每次追加都全量序列化整个历史。
  // 文件夹批次按根一条摘要；混合批次的独立文件仍逐条记录。
  let paths: Array<string> = [];
  for (let i = 0; i < files.length; i++) {
    paths.push(realPathOf(files[i], pathMap));
  }
  let folderEntries: Array<ReceiveHistoryEntry> = buildFolderReceiveHistoryEntries(sessionId,
    names, sizes, paths, senderAlias);
  let entries: Array<ReceiveHistoryEntry> = [];
  for (let i = 0; i < folderEntries.length; i++) {
    entries.push(folderEntries[i]);
  }
  if (folderEntries.length > 0) {
    logger.debug('已添加文件夹接收历史 roots=' + folderEntries.length);
  }
  // 文本消息判定按整批（调用方可传入原始批次判定，覆盖部分成功的子集）；
  // 未传入时按本次传入条目判定。
  let isTextMessageBatch: boolean = textMessageBatch !== undefined ? textMessageBatch :
    isLocalTextMessage(files);
  for (let i = 0; i < files.length; i++) {
    let f = files[i];
    if (folderEntries.length > 0 && f.fileName.indexOf('/') >= 0) {
      continue;
    }
    // 优先使用导出后的真实路径（pathMap），导出失败或未导出的条目回退沙箱路径
    let realPath: string = f.filePath;
    if (pathMap !== undefined && pathMap[f.fileId] !== undefined) {
      realPath = pathMap[f.fileId];
    }
    // 导出路径包含重命名后的实际文件名（如 "photo (1).jpg"），
    // 历史记录应显示磁盘上的真实文件名而非发送方原始文件名；
    // 文件夹会话同时保留相对目录前缀：Photos/2024/a (1).jpg。
    let displayFileName: string = f.fileName;
    if (pathMap !== undefined && pathMap[f.fileId] !== undefined) {
      let realBase: string = baseNameOf(realPath);
      if (realBase.length === 0) {
        realBase = realPath;
      }
      let lastSlash: number = f.fileName.lastIndexOf('/');
      displayFileName = lastSlash >= 0 ?
        f.fileName.substring(0, lastSlash + 1) + realBase : realBase;
    }
    // 文件大小优先取请求声明值（已由 Rust 写入时校验），避免大文件夹逐文件同步 stat；
    // 旧会话/无声明值的条目才回退磁盘查询。
    let fileSize: number = 0;
    let declaredSize: number | undefined = sessionFileSizes[sessionId + ':' + f.fileId];
    if (declaredSize !== undefined) {
      fileSize = declaredSize;
    } else if (realPath.length > 0) {
      try {
        let stat = fs.statSync(realPath);
        fileSize = stat.size;
      } catch (_e) {
        // 回退：保持 0
      }
    }
    // isMessage 判断：与文本消息口径一致，仅整批恰好一条带 preview 的文本条目；
    // 混合批次中的文本条目按普通文本文件记录。
    let isMsg: boolean = isTextMessageBatch && f.fileType === 'text/plain' &&
      f.preview !== undefined && f.preview.length > 0;
    let entry: ReceiveHistoryEntry = {
      id: sessionId + '_' + i,
      fileName: displayFileName,
      fileType: f.fileType,
      path: realPath,
      savedToGallery: false, // 初始为 false，相册保存成功后更新
      isMessage: isMsg,
      fileSize: fileSize,
      senderAlias: senderAlias,
      timestamp: Date.now()
    };
    entries.push(entry);
  }
  addHistoryEntries(entries);
}

// ── 会话清理 ──

// 中断清理计划：已完成文件是完整交付物（须保留并补记历史），其余文件按半成品清理。
export interface InterruptedReceiveCleanupPlan {
  keepFileIds: Record<string, boolean>
  completedEntries: Array<ReceivedFileEntry>
}

/**
 * 规划接收会话中断（取消/失败）时的文件清理（纯函数）。
 * completed 的键口径与 completedFileIds 一致（sessionId:fileId）；
 * 只有该表中登记的文件才视为已完成，未登记的一律按半成品清理。
 */
export function planInterruptedReceiveCleanup(sessionId: string,
  entries: Array<ReceivedFileEntry> | undefined,
  completed: Record<string, boolean>): InterruptedReceiveCleanupPlan {
  let keepFileIds: Record<string, boolean> = {};
  let completedEntries: Array<ReceivedFileEntry> = [];
  let plan: InterruptedReceiveCleanupPlan = {
    keepFileIds: keepFileIds,
    completedEntries: completedEntries
  };
  if (entries === undefined) {
    return plan;
  }
  for (let i = 0; i < entries.length; i++) {
    if (completed[sessionId + ':' + entries[i].fileId] === true) {
      keepFileIds[entries[i].fileId] = true;
      completedEntries.push(entries[i]);
    }
  }
  return plan;
}

// 记录中断会话中已完成文件的历史（部分成功）：路径与元数据取自接收侧登记。
function recordPartialReceiveHistory(sessionId: string,
  completedEntries: Array<ReceivedFileEntry>): void {
  let senderAlias: string = receiveSessionSenderAlias[sessionId] ?? '';
  let pathMap: Record<string, string> = {};
  for (let i = 0; i < completedEntries.length; i++) {
    let entry: ReceivedFileEntry = completedEntries[i];
    if (entry.filePath.length > 0) {
      pathMap[entry.fileId] = entry.filePath;
    }
  }
  recordReceiveHistory(sessionId, completedEntries, senderAlias, pathMap,
    isLocalTextMessage(sessionFileMap[sessionId]));
}

// 清理接收会话残留文件（传输被取消或失败时调用）。
// 预注册目标模式下预创建的是临时区文件（recvTargetTempPaths 登记）；
// 已完成文件已提交到最终路径，属于部分交付物，保留并补记接收历史；
// 只有未完成临时文件按半成品删除。
function cleanupSessionReceiveFiles(sessionId: string): void {
  let plan: InterruptedReceiveCleanupPlan =
    planInterruptedReceiveCleanup(sessionId, sessionFileMap[sessionId], completedFileIds);
  if (plan.completedEntries.length > 0 && sessionPartialHistoryRecorded[sessionId] !== true) {
    sessionPartialHistoryRecorded[sessionId] = true;
    logger.info('会话中断时保留已完成文件 ' + plan.completedEntries.length + ' 个', { sessionId: sessionId });
    // 历史写入失败不得中断清理：已完成文件已落盘，半成品仍需删除
    try {
      recordPartialReceiveHistory(sessionId, plan.completedEntries);
    } catch (e) {
      logger.warn('补记部分完成接收历史失败：' + String(e));
    }
  }
  removeRecvTargetFiles(sessionId, plan.keepFileIds);
  // 取消/失败终态：任务历史已归档，草稿不再需要；未完成文件由 removeRecvTargetFiles 清理。
  removeLocalSendDraft(sessionId);
  cleanupReceiveRequestTracking(sessionId);
}

// 注册 LocalSend 接收确认/拒绝/清理入口：任务的待确认操作经适配器回调本仓库
setLocalReceiveInvokers(
  (protocolSessionId: string): void => {
    respondToRequest(protocolSessionId, true).catch((e: Object): void => {
      logger.error('确认失败：' + String(e));
    });
  },
  (protocolSessionId: string): void => {
    respondToRequest(protocolSessionId, false).catch((e: Object): void => {
      logger.error('拒绝失败：' + String(e));
    });
  },
  (protocolSessionId: string): void => {
    // 待确认超时：释放预注册接收目标与半成品文件
    removeRecvTargetFiles(protocolSessionId);
    nativeDiscardRecvFileFds(protocolSessionId);
    cleanupSessionReceiveFiles(protocolSessionId);
    receiveSessionStates[protocolSessionId] = '';
  }
);
