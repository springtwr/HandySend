/**
 * LocalSendReceiveAdapter.ets — LocalSend 接收适配器
 *
 * 把 LocalSend 入站事件翻译为注册表操作：prepareUpload 创建待确认/进行中会话，
 * uploadProgress 驱动字节进度，sessionEnd / cancelReceived / prepareUploadAborted
 * 分别决定成功/失败/取消终态。确认与拒绝经注入的响应入口下发。
 */

import {
  SessionCapabilities,
  SessionContentKind,
  SessionDataFlow,
  SessionDisplayDescriptor,
  SessionFileDescriptor,
  SessionFolderInfo,
  SessionInitiator,
  SessionPeer,
  SessionStage
} from '../../../model/transfer/TransferSession';
import { summarizeInboundFolder } from '../../../model/transfer/FolderSummary';
import { nativeCancelLocalSession } from '../../NativeBridge';
import { getLogger } from '../../../utils/Logger';
import { LogDomains } from '../../../common/LogDomains';
import {
  createSession,
  finish,
  getSession,
  markFileCompleted,
  setStage,
  updateFileProgress,
  updateSessionFileTargets,
  updateSessionFilePath
} from '../TransferSessionRegistry';
import { SessionAdapter, emptyDisplayDescriptor, registerAdapter } from './SessionAdapter';

export const LOCAL_RECEIVE_KEY: string = 'localsend-receive';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SessionAdapter', '协议适配');

// 协议会话标识（接收方 UUID）→ 统一会话标识
const unifiedByProtocol: Map<string, string> = new Map();
// 协议会话标识 → 文本消息内容（仅文本消息会话有值，供详情页文本预览插槽）
const textPreviewByProtocol: Map<string, string> = new Map();
// 待确认超时定时器（协议会话标识 → timer id）：无人处理时终结为已取消
const pendingTimeouts: Map<string, number> = new Map();

// 待确认请求超时（毫秒）：无人确认/拒绝时按发送方撤回处理并释放资源
const PENDING_TIMEOUT_MS: number = 60000;

// 确认/拒绝/清理入口（由 ReceiveRepository 注入）
let confirmInvoker: ((protocolSessionId: string) => void) | undefined = undefined;
let declineInvoker: ((protocolSessionId: string) => void) | undefined = undefined;
let cleanupInvoker: ((protocolSessionId: string) => void) | undefined = undefined;

export function setLocalReceiveInvokers(
  confirm: (protocolSessionId: string) => void,
  decline: (protocolSessionId: string) => void,
  cleanup: (protocolSessionId: string) => void): void {
  confirmInvoker = confirm;
  declineInvoker = decline;
  cleanupInvoker = cleanup;
}

function cancelPendingTimeout(protocolSessionId: string): void {
  let timer = pendingTimeouts.get(protocolSessionId);
  if (timer !== undefined) {
    clearTimeout(timer);
    pendingTimeouts.delete(protocolSessionId);
  }
}

function schedulePendingTimeout(protocolSessionId: string): void {
  cancelPendingTimeout(protocolSessionId);
  let timer: number = setTimeout(() => {
    pendingTimeouts.delete(protocolSessionId);
    let unifiedId = unifiedByProtocol.get(protocolSessionId);
    if (unifiedId === undefined) {
      return;
    }
    let session = getSession(unifiedId);
    if (session === undefined || session.stage !== SessionStage.awaitingConfirmation) {
      return;
    }
    // 无人处理：按撤回处理并释放已预创建的资源
    finish(unifiedId, SessionStage.cancelled, '待确认超时', 'pending_timeout');
    if (cleanupInvoker !== undefined) {
      cleanupInvoker(protocolSessionId);
    }
  }, PENDING_TIMEOUT_MS);
  pendingTimeouts.set(protocolSessionId, timer);
}

function capabilities(): SessionCapabilities {
  return {
    canCancel: true,
    canRetry: false,
    needsConfirm: true,
    hasByteProgress: true,
    canSaveToGallery: true,
    hasVerify: true
  };
}

function buildPeer(senderAlias: string, senderIp: string, senderFingerprint: string,
  senderDeviceType: string, senderDeviceModel: string): SessionPeer {
  // 网页来源（浏览器上传）以客户端 IP 作为对端名称，不显示浏览器固定上报的别名；
  // 型号徽标一并清空（浏览器上报的型号对用户无意义）；IP 缺失时回退别名，避免空标题
  if (senderDeviceType === 'web' && senderIp.length > 0) {
    return {
      displayName: senderIp,
      ip: senderIp,
      fingerprint: senderFingerprint,
      deviceType: senderDeviceType,
      badges: []
    };
  }
  return {
    displayName: senderAlias,
    ip: senderIp,
    fingerprint: senderFingerprint,
    deviceType: senderDeviceType,
    badges: senderDeviceModel.length > 0 ? [senderDeviceModel] : []
  };
}

/**
 * 摄入一次入站请求：创建统一会话（自动接收时为进行中，否则为待确认）。
 * `textPreview` 为文本消息内容（非文本消息传空串），供详情页文本预览。
 * 返回统一会话标识。
 */
export function ensureReceiveSession(protocolSessionId: string, senderAlias: string, senderIp: string,
  senderFingerprint: string, senderDeviceType: string, senderDeviceModel: string,
  files: Array<SessionFileDescriptor>, needsConfirm: boolean, textPreview: string): string {
  let existing = unifiedByProtocol.get(protocolSessionId);
  if (existing !== undefined && getSession(existing) !== undefined) {
    return existing;
  }
  if (textPreview.length > 0) {
    textPreviewByProtocol.set(protocolSessionId, textPreview);
  }
  let folder: SessionFolderInfo | undefined = summarizeInboundFolder(files);
  let session = createSession({
    protocolKey: LOCAL_RECEIVE_KEY,
    protocolSessionId: protocolSessionId,
    dataFlow: SessionDataFlow.inbound,
    initiatedBy: SessionInitiator.remote,
    peer: buildPeer(senderAlias, senderIp, senderFingerprint, senderDeviceType, senderDeviceModel),
    files: files,
    contentKind: folder !== undefined ? SessionContentKind.folder : SessionContentKind.files,
    folder: folder,
    capabilities: capabilities(),
    stage: needsConfirm ? SessionStage.awaitingConfirmation : SessionStage.active,
    // 仅手动输入文本携带 preview；文件选择器选取的 .txt 不带该字段
    textMessage: textPreview.length > 0
  });
  unifiedByProtocol.set(protocolSessionId, session.id);
  if (needsConfirm) {
    schedulePendingTimeout(protocolSessionId);
  }
  return session.id;
}

/** 接收方向字节进度（进度事件按 会话×文件 归属）。 */
export function updateReceiveProgress(protocolSessionId: string, fileId: string,
  bytesSent: number, totalBytes: number): void {
  let unifiedId = unifiedByProtocol.get(protocolSessionId);
  if (unifiedId === undefined) {
    return;
  }
  updateFileProgress(unifiedId, fileId, bytesSent, totalBytes);
}

/** 单文件完成：按会话内已知大小补齐字节与完成阶段（进度事件缺大小时兜底）。 */
export function markReceiveFileCompleted(protocolSessionId: string, fileId: string): void {
  let unifiedId = unifiedByProtocol.get(protocolSessionId);
  if (unifiedId === undefined) {
    return;
  }
  markFileCompleted(unifiedId, fileId);
}

/**
 * 接收会话进入进行中（确认后）。
 */
export function markReceiveActive(protocolSessionId: string): void {
  cancelPendingTimeout(protocolSessionId);
  let unifiedId = unifiedByProtocol.get(protocolSessionId);
  if (unifiedId === undefined) {
    return;
  }
  setStage(unifiedId, SessionStage.active);
}

/**
 * 重置待确认超时（仅演示分支续期用）：清掉当前定时器并按原 60s 重排。
 * 会话不存在或不在待确认阶段时空操作（不改超时语义、不影响真实会话）。
 */
export function resetLocalReceivePendingTimeout(protocolSessionId: string): void {
  let unifiedId = unifiedByProtocol.get(protocolSessionId);
  if (unifiedId === undefined) {
    return;
  }
  let session = getSession(unifiedId);
  if (session === undefined || session.stage !== SessionStage.awaitingConfirmation) {
    return;
  }
  schedulePendingTimeout(protocolSessionId);
}

/** 接收会话终结（成功/部分失败/失败/取消/拒绝）。 */
export function finishLocalReceiveSession(protocolSessionId: string, stage: SessionStage,
  errorMessage?: string, errorCode?: string): void {
  cancelPendingTimeout(protocolSessionId);
  let unifiedId = unifiedByProtocol.get(protocolSessionId);
  if (unifiedId === undefined) {
    return;
  }
  finish(unifiedId, stage, errorMessage, errorCode);
}

/**
 * 运行期写入接收文件的最终磁盘路径（在会话终结前调用）：
 * 按协议会话标识解析统一标识后写入对应文件条目，供详情页按路径读取文本内容预览。
 */
export function updateReceiveSessionFilePath(protocolSessionId: string, fileId: string,
  path: string): void {
  let unifiedId = unifiedByProtocol.get(protocolSessionId);
  if (unifiedId === undefined) {
    return;
  }
  updateSessionFilePath(unifiedId, fileId, path);
}

/** 批量回写接收目标的最终路径与实际相对名（accept 阶段一次完成，避免 N 次通知）。 */
export function updateReceiveSessionFileTargets(protocolSessionId: string,
  paths: Record<string, string>, names: Record<string, string>): void {
  let unifiedId = unifiedByProtocol.get(protocolSessionId);
  if (unifiedId === undefined) {
    return;
  }
  updateSessionFileTargets(unifiedId, paths, names);
}

function resolveProtocolId(sessionId: string): string {
  let session = getSession(sessionId);
  if (session === undefined) {
    return '';
  }
  return session.protocolSessionId;
}

const adapter: SessionAdapter = {
  key: LOCAL_RECEIVE_KEY,
  initialize: (): void => {
  },
  getCapabilities: capabilities,
  getDisplayDescriptor: (sessionId: string): SessionDisplayDescriptor => {
    let session = getSession(sessionId);
    if (session === undefined) {
      return emptyDisplayDescriptor();
    }
    // 文本消息内容由摄入请求时写入（仅整批单条手动输入文本带内容）
    let text: string = textPreviewByProtocol.get(session.protocolSessionId) ?? '';
    let peerIp: string = session.peer.ip ?? '';
    // 标题已是 IP 的会话（网页来源）副标题置空，避免重复展示同一 IP
    let peerSubtitle: string = session.peer.displayName === peerIp ? '' : peerIp;
    return {
      peerTitle: session.peer.displayName.length > 0 ? session.peer.displayName :
        $r('app.string.session_peer_unknown_device'),
      peerSubtitle: peerSubtitle,
      badges: session.peer.badges,
      deviceType: session.peer.deviceType ?? 'mobile',
      directionLabel: $r('app.string.session_direction_receive'),
      supportsTextPreview: text.length > 0,
      textPreview: text
    };
  },
  confirm: (sessionId: string): void => {
    let protocolSessionId = resolveProtocolId(sessionId);
    if (protocolSessionId.length > 0 && confirmInvoker !== undefined) {
      confirmInvoker(protocolSessionId);
    }
  },
  decline: (sessionId: string): void => {
    let protocolSessionId = resolveProtocolId(sessionId);
    if (protocolSessionId.length > 0 && declineInvoker !== undefined) {
      declineInvoker(protocolSessionId);
    }
  },
  cancel: (sessionId: string): void => {
    let protocolSessionId = resolveProtocolId(sessionId);
    if (protocolSessionId.length === 0) {
      return;
    }
    nativeCancelLocalSession(protocolSessionId).catch((e: Object): void => {
      logger.warn('本地会话取消失败：' + String(e));
    });
  },
  retry: (): void => {
  },
  dispose: (sessionId: string): void => {
    let protocolSessionId = resolveProtocolId(sessionId);
    if (protocolSessionId.length > 0) {
      cancelPendingTimeout(protocolSessionId);
      unifiedByProtocol.delete(protocolSessionId);
      textPreviewByProtocol.delete(protocolSessionId);
    }
  }
};

registerAdapter(adapter);
