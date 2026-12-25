/**
 * MtaReceiveAdapter.ets — MTA 接收适配器
 *
 * 消费 MtaRepository 的接收状态快照，把接收阶段映射为统一会话状态：
 * REQUEST_RECEIVED → 待确认；建链/下载/落盘 → 进行中；COMPLETED/FAILED → 终态。
 * 确认/拒绝/取消/接受文本与相册媒体经 MtaRepository 注入的入口下发；
 * 文本消息会话经展示描述符携带文本内容，正向动作为「接受文本」（不进入下载），
 * 接受后的终态由落盘完成通知在回填真实路径后给出，剪贴板写入由 UI 侧在用户选择「复制」时独立完成。
 */

import {
  SessionCapabilities,
  SessionDataFlow,
  SessionDisplayDescriptor,
  SessionFileDescriptor,
  SessionInitiator,
  SessionPeer,
  SessionStage,
  isTerminalStage
} from '../../../model/transfer/TransferSession';
import {
  ReceiverStage, ReceiverState, isMtaReceivingStage
} from '../../../model/mta/MtaProtocolModels';
import {
  createSession,
  finish,
  getSession,
  setSessionFiles,
  setStage,
  setStageProgress,
  updateFileProgress,
  updateSessionFilePath,
  updateSessionPeerPreview
} from '../TransferSessionRegistry';
import { SessionAdapter, emptyDisplayDescriptor, registerAdapter } from './SessionAdapter';
import { MediaFileInfo } from '../../../model/Types';
import { MtaConstants } from '../../mta/MtaConstants';
import { mtaBrandBadgeText } from '../../../model/mta/MtaMainModels';
import { getMimeForFileName } from '../../../utils/MimeUtils';
import { copyText } from '../../../utils/ClipboardUtil';
import { DialogService } from '../../DialogService';

export const MTA_RECEIVE_KEY: string = 'mta-receive';

/**
 * 对端接受窗口（毫秒）：发送端等待对端开始接收的上限。
 * 本机待确认超时必须严格长于该值，避免抢在对端仍在等待时误终结。
 */
export const MTA_PEER_ACCEPT_WINDOW_MS: number = MtaConstants.PEER_ACCEPT_TIMEOUT_MS;

/** MTA 接收待确认超时（毫秒）：无人处理时按已取消终结并释放接收侧资源。 */
export const MTA_PENDING_TIMEOUT_MS: number = 60000;

// MTA 接收任一时刻至多一个会话：请求未携带任务标识时回退该固定常量，保证协议会话 ID 始终有值可核对
const PROTOCOL_ID: string = 'mta-receive-session';

// MTA 接收会话占位条目的文件标识：下载前协议不提供逐文件清单，仅以主文件名占位。
// 取值与完成回填后的真实条目标识（mta-<i>）不相交，回填后键集合随之变化，
// 被替换的行必然重建并读取真实名称/大小；占位描述符、整包进度归属与文本路径回填共用该标识。
const MTA_RECEIVE_TEXT_FILE_ID: string = 'mta-main';

let activeUnifiedId: string | undefined = undefined;
// 当前活跃会话是否已确认接受；用于取消时区分待确认拒绝与已接受中断，避免误拒已接受文本
let activeAccepted: boolean = false;

// 待确认超时定时器（-1 表示未运行；同一时刻至多一个接收会话）
let pendingTimeoutId: number = -1;

// 文本接受后的落盘兜底超时（毫秒）：落盘通知始终不达时按失败收尾，避免会话永久停在进行中
const MTA_TEXT_SAVE_TIMEOUT_MS: number = 15000;

// 文本落盘兜底定时器（-1 表示未运行）
let textSaveTimeoutId: number = -1;

function cancelPendingTimeout(): void {
  if (pendingTimeoutId >= 0) {
    clearTimeout(pendingTimeoutId);
    pendingTimeoutId = -1;
  }
}

function cancelTextSaveTimeout(): void {
  if (textSaveTimeoutId >= 0) {
    clearTimeout(textSaveTimeoutId);
    textSaveTimeoutId = -1;
  }
}

/** 释放当前活跃会话引用并清理其计时器；仅当回收的仍是该会话时生效。 */
function releaseActiveIf(sessionId: string): void {
  if (activeUnifiedId !== sessionId) {
    return;
  }
  cancelPendingTimeout();
  cancelTextSaveTimeout();
  activeUnifiedId = undefined;
  activeAccepted = false;
}

/** 启动文本落盘兜底超时：仅当触发的仍是本次文本会话时按失败收尾。 */
function scheduleTextSaveTimeout(sessionId: string): void {
  cancelTextSaveTimeout();
  textSaveTimeoutId = setTimeout(() => {
    textSaveTimeoutId = -1;
    if (activeUnifiedId !== sessionId) {
      return;
    }
    let session = getSession(sessionId);
    if (session === undefined || session.stage !== SessionStage.active ||
      textContentByUnifiedId.get(sessionId) === undefined) {
      return;
    }
    finish(sessionId, SessionStage.failed, '文本落盘超时', 'text_save_timeout');
    activeUnifiedId = undefined;
    activeAccepted = false;
  }, MTA_TEXT_SAVE_TIMEOUT_MS);
}

function schedulePendingTimeout(sessionId: string): void {
  cancelPendingTimeout();
  pendingTimeoutId = setTimeout(() => {
    pendingTimeoutId = -1;
    expirePendingConfirm(sessionId);
  }, MTA_PENDING_TIMEOUT_MS);
}

// 统一会话标识 → 原生文本内容（文本消息接收时以「接受文本」作为正向动作）
const textContentByUnifiedId: Map<string, string> = new Map();

let acceptInvoker: (() => void) | undefined = undefined;
let rejectInvoker: (() => void) | undefined = undefined;
let cancelInvoker: (() => void) | undefined = undefined;
// 接受文本收尾（回接受 ack 与成功状态，不进入下载流程）
let acceptTextInvoker: (() => void) | undefined = undefined;
// 当前接收会话可保存到相册的媒体文件（由协议仓库提供）
let galleryMediaProvider: (() => Array<MediaFileInfo>) | undefined = undefined;

export function setMtaReceiveInvokers(
  accept: () => void,
  reject: () => void,
  cancel: () => void,
  acceptText: () => void,
  provideGalleryMedia: () => Array<MediaFileInfo>): void {
  acceptInvoker = accept;
  rejectInvoker = reject;
  cancelInvoker = cancel;
  acceptTextInvoker = acceptText;
  galleryMediaProvider = provideGalleryMedia;
}

/**
 * 「文本已落盘（带路径）」通知：把真实保存路径回填到当前活跃统一会话的文本文件条目；
 * 用户已接受（会话进行中）时同时以此作为文本接收的终态信号，按成功收尾。
 * 先回填后收尾，保证归档的历史条目携带真实路径，详情页在实时态与历史态均可按路径读取文本内容预览。
 * 回填只允许「空 → 非空」且仅非终态写入，故会话不存在、已终态或参数为空时均为空操作，不产生异常。
 */
export function notifyMtaTextSaved(savedPath: string): void {
  if (activeUnifiedId === undefined) {
    return;
  }
  let sessionId: string = activeUnifiedId;
  if (!updateSessionFilePath(sessionId, MTA_RECEIVE_TEXT_FILE_ID, savedPath)) {
    return;
  }
  let session = getSession(sessionId);
  // 未经用户接受（仍为待确认）时只回填路径、不终结，终态仍由用户动作决定
  if (session === undefined || session.stage !== SessionStage.active ||
    textContentByUnifiedId.get(sessionId) === undefined) {
    return;
  }
  cancelTextSaveTimeout();
  finish(sessionId, SessionStage.succeeded);
  activeUnifiedId = undefined;
  activeAccepted = false;
}

/**
 * 待确认超时终结（供定时器与测试直接调用）：按已取消终结统一会话，
 * 并复用拒绝入口释放接收侧资源（关闭连接、复位到可继续接收状态）。
 */
export function expirePendingConfirm(sessionId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || session.stage !== SessionStage.awaitingConfirmation) {
    return;
  }
  cancelPendingTimeout();
  cancelTextSaveTimeout();
  if (rejectInvoker !== undefined) {
    rejectInvoker();
  }
  finish(sessionId, SessionStage.cancelled, '待确认超时', 'pending_timeout');
  releaseActiveIf(sessionId);
}

/**
 * 重置待确认超时（仅演示分支续期用）：清掉当前定时器并按原 60s 重排。
 * 会话不存在或不在待确认阶段时空操作（不改超时语义、不影响真实会话）。
 */
export function resetMtaPendingTimeout(sessionId: string): void {
  let session = getSession(sessionId);
  if (session === undefined || session.stage !== SessionStage.awaitingConfirmation) {
    return;
  }
  schedulePendingTimeout(sessionId);
}

function capabilities(): SessionCapabilities {
  return {
    canCancel: true,
    canRetry: false,
    needsConfirm: true,
    hasByteProgress: true,
    canSaveToGallery: true,
    hasVerify: false
  };
}

/**
 * 构建对端标识。
 * MTA 协议载荷（BLE 广播、GATT DeviceInfo、sendRequest 的 ReceiveRequest）均不携带
 * 对端设备类型或型号，故此处不设置 deviceType；展示层据此恒回退手机图标，不伪造数据。
 * 品牌由仓储按发送者 ID 从发现/收藏快照补齐（见 MtaRepository.enrichMtaReceiverPeerBrand）。
 */
function buildPeer(state: ReceiverState): SessionPeer {
  let request = state.receiveRequest;
  let name: string = request !== undefined ? request.senderName : '';
  let peer: SessionPeer = {
    displayName: name,
    // 品牌名作为徽标与发送侧同口径展示；仅品牌已知时添加，避免空徽标或未知占位
    badges: state.peerBrandName.length > 0 && state.peerBrandId >= 0 ?
      [mtaBrandBadgeText(state.peerBrandName)] : [],
    // 接收载荷不携带品牌：使用仓储补齐的品牌标识（-1 表示未知），
    // 并随历史归档保证设备卡品牌图标在结束后不变
    mtaBrandId: state.peerBrandId
  };
  // 对端身份复用 fingerprint 字段：优先接收请求携带的发送端 ID（跨会话稳定，且与发送侧
  // 「同设备」判定同一口径），为空时回退已连接 GATT 的对端标识（会轮换的 BLE 地址）；
  // 两者皆空则不设置（按不可用降级）
  let peerId: string = request !== undefined && request.senderId.length > 0 ? request.senderId :
    state.connectedPeerId;
  if (peerId.length > 0) {
    peer.fingerprint = peerId;
  }
  // 发送端预览图：接收确认阶段已预取到（为空表示对端未提供或未取到）
  if (state.requestThumbnailPath.length > 0) {
    peer.previewImagePath = state.requestThumbnailPath;
  }
  return peer;
}

/** 阶段文案（离散阶段口径）。 */
function stageTextOf(stage: ReceiverStage): ResourceStr {
  if (stage === ReceiverStage.P2P_INFO_RECEIVED || stage === ReceiverStage.P2P_CONNECTING) {
    return $r('app.string.session_stage_connecting');
  }
  if (stage === ReceiverStage.P2P_CONNECTED || stage === ReceiverStage.WS_CONNECTING) {
    return $r('app.string.session_stage_connected');
  }
  if (stage === ReceiverStage.NEGOTIATED) {
    return $r('app.string.session_stage_negotiating');
  }
  if (stage === ReceiverStage.DOWNLOADING) {
    return $r('app.string.session_stage_receiving');
  }
  return '';
}

/** 以已落盘清单整体替换统一会话文件（成功或部分完成路径共用）。 */
function applyReceivedFiles(sessionId: string, state: ReceiverState): void {
  if (state.receivedFiles.length === 0) {
    return;
  }
  let descriptors: Array<SessionFileDescriptor> = [];
  for (let i = 0; i < state.receivedFiles.length; i++) {
    let received = state.receivedFiles[i];
    let savedPath: string = i < state.savedFiles.length ? state.savedFiles[i] : '';
    // 真实类型缺失（未解析）时按文件名扩展名兜底，与接收历史口径一致
    let fileType: string = received.fileType.length > 0 ? received.fileType :
      getMimeForFileName(received.name);
    descriptors.push({
      fileId: 'mta-' + i,
      fileName: received.name,
      fileType: fileType,
      totalBytes: received.size,
      path: savedPath
    });
  }
  setSessionFiles(sessionId, descriptors);
}

/**
 * 消费 MTA 接收状态快照：按阶段映射为统一会话操作。
 * 由 MtaRepository 的状态回调驱动。
 */
export function handleMtaReceiveState(state: ReceiverState): void {
  let request = state.receiveRequest;
  let stage: ReceiverStage = state.stage;

  // 发送端缩略图就绪后回填会话（仅用于待确认弹窗的预览；失败不影响流程）
  if (activeUnifiedId !== undefined && state.requestThumbnailPath.length > 0) {
    updateSessionPeerPreview(activeUnifiedId, state.requestThumbnailPath);
  }

  // 新请求到达（REQUEST_RECEIVED）：创建待确认会话
  if (stage === ReceiverStage.REQUEST_RECEIVED) {
    // 收尾复位会先清空 receiveRequest 再通知，此时阶段可能仍停留在 REQUEST_RECEIVED；
    // 无请求的快照不得生成待确认会话（否则文本接收成功后会弹出无内容的确认框）
    if (request === undefined) {
      return;
    }
    if (activeUnifiedId !== undefined) {
      let existing = getSession(activeUnifiedId);
      if (existing !== undefined && !isTerminalStage(existing.stage)) {
        return;
      }
    }
    let totalBytes: number = request !== undefined ? request.totalSize : 0;
    let fileName: string = request !== undefined ? request.fileName : '';
    let textContent: string = request !== undefined ? request.textContent : '';
    // 协议在下载前不提供逐文件清单：多文件时以「主文件名 + 省略号」示意，单文件保持主文件名；
    // 文件总数取请求声明的 fileCount，实时展示不依赖单条占位条目数
    let fileCount: number = request !== undefined ? request.fileCount : 0;
    // 协议会话 ID 取请求携带的协议任务标识；请求缺失或未携带任务标识时回退固定常量
    let protocolSessionId: string = request !== undefined && request.taskId.length > 0 ?
      request.taskId : PROTOCOL_ID;
    let descriptors: Array<SessionFileDescriptor> = [];
    descriptors.push({
      fileId: MTA_RECEIVE_TEXT_FILE_ID,
      fileName: fileCount > 1 ? fileName + '…' : fileName,
      fileType: textContent.length > 0 ? 'text/plain' : getMimeForFileName(fileName),
      totalBytes: totalBytes
    });
    // 新会话开始：上一会话遗留的文本落盘兜底与待确认定时器不再适用
    cancelPendingTimeout();
    cancelTextSaveTimeout();
    let session = createSession({
      protocolKey: MTA_RECEIVE_KEY,
      protocolSessionId: protocolSessionId,
      dataFlow: SessionDataFlow.inbound,
      initiatedBy: SessionInitiator.remote,
      peer: buildPeer(state),
      files: descriptors,
      capabilities: capabilities(),
      // 自动确认命中的会话从创建起即为进行中；服务侧随后直接进入接受/下载流程
      stage: state.autoAccepted ? SessionStage.active : SessionStage.awaitingConfirmation,
      textMessage: textContent.length > 0,
      // 下载前只有占位条目：实时文件数用请求声明值，真实清单回填后由注册表清零
      declaredFileCount: fileCount
    });
    activeUnifiedId = session.id;
    activeAccepted = state.autoAccepted;
    if (textContent.length > 0) {
      textContentByUnifiedId.set(session.id, textContent);
      // 与 LocalSend 自动接收口径一致：免确认收到纯文本时立即复制到剪贴板并提示，
      // 避免自动接收的消息只落在任务历史中、用户没有感知
      if (state.autoAccepted) {
        if (copyText(textContent)) {
          DialogService.showCenterToast($r('app.string.received_text_copied_toast'));
        }
        // 自动接收文本没有用户确认动作，由适配器直接等待落盘通知；
        // 与手动接受共用落盘兜底，避免通知不达时会话永久停在进行中
        scheduleTextSaveTimeout(session.id);
      }
    }
    // 待确认阶段具备接收侧超时：用户始终不处理且对端不关闭连接时自行收尾；
    // 自动接收不需要待确认超时
    if (!state.autoAccepted) {
      schedulePendingTimeout(session.id);
    }
    return;
  }

  if (activeUnifiedId === undefined) {
    return;
  }

  // 服务已复位/停止：该请求已不可能被接受，待确认会话按已取消收口；
  // 自动接收或已进入接收的会话若仍处于进行中，说明链路已中断，按失败收口
  if (stage === ReceiverStage.SERVICE_RUNNING || stage === ReceiverStage.IDLE) {
    let session = getSession(activeUnifiedId);
    if (session !== undefined && (session.stage === SessionStage.awaitingConfirmation ||
      session.stage === SessionStage.active)) {
      cancelPendingTimeout();
      cancelTextSaveTimeout();
      if (session.stage === SessionStage.awaitingConfirmation) {
        finish(activeUnifiedId, SessionStage.cancelled, '接收请求已失效', 'request_lost');
      } else {
        finish(activeUnifiedId, SessionStage.failed, '接收请求已失效', 'request_lost');
      }
      activeUnifiedId = undefined;
      activeAccepted = false;
    } else if (session === undefined || isTerminalStage(session.stage)) {
      // 会话已终态但引用尚未释放（如拒绝/超时后的复位快照）：清理引用与计时器，
      // 避免后续新请求被旧会话阻塞
      cancelPendingTimeout();
      cancelTextSaveTimeout();
      activeUnifiedId = undefined;
      activeAccepted = false;
    }
    return;
  }

  // 建链/下载/落盘：进行中 + 阶段文案 + 字节进度
  if (isMtaReceivingStage(stage)) {
    // 防御性推进：已进入接收阶段说明对端已开始传输，会话不应停留在待确认
    let current = getSession(activeUnifiedId);
    if (current !== undefined && current.stage === SessionStage.awaitingConfirmation) {
      setStage(activeUnifiedId, SessionStage.active);
      activeAccepted = true;
    }
    setStageProgress(activeUnifiedId, stageTextOf(stage));
    if (state.progress.receivedBytes > 0) {
      let total: number = request !== undefined ? request.totalSize : state.progress.totalBytes;
      updateFileProgress(activeUnifiedId, MTA_RECEIVE_TEXT_FILE_ID, state.progress.receivedBytes, total);
    }
  } else if (stage === ReceiverStage.COMPLETED) {
    // 下载落盘完成：以真实逐文件清单整体替换创建期的单条「主文件名」占位条目。
    // 状态快照中的 receivedFiles（名称/大小/真实类型）与 savedFiles（逐文件路径）按下标一对一，
    // 是本次落盘的完整事实源；路径随描述符一并写入，保证终结归档后历史态仍可按路径读取。
    applyReceivedFiles(activeUnifiedId, state);
    finish(activeUnifiedId, SessionStage.succeeded);
    cancelTextSaveTimeout();
    activeUnifiedId = undefined;
    activeAccepted = false;
  } else if (stage === ReceiverStage.FAILED) {
    cancelTextSaveTimeout();
    // 部分条目已提交后失败：保留已提交文件并按部分完成收口，避免出现“文件已落盘但无历史”。
    // 统一写入 partial/failed 错误码供界面本地化映射；原始 lastError 保留用于归档与诊断。
    if (state.endedWithPartialFiles && state.receivedFiles.length > 0) {
      applyReceivedFiles(activeUnifiedId, state);
      finish(activeUnifiedId, SessionStage.partiallyFailed, state.lastError, 'partial');
    } else {
      finish(activeUnifiedId, SessionStage.failed, state.lastError, 'failed');
    }
    activeUnifiedId = undefined;
    activeAccepted = false;
  }
}

function releaseActive(): void {
  activeUnifiedId = undefined;
  activeAccepted = false;
}

const adapter: SessionAdapter = {
  key: MTA_RECEIVE_KEY,
  initialize: (): void => {
  },
  getCapabilities: capabilities,
  getDisplayDescriptor: (sessionId: string): SessionDisplayDescriptor => {
    let session = getSession(sessionId);
    if (session === undefined) {
      return emptyDisplayDescriptor();
    }
    let text: string = textContentByUnifiedId.get(sessionId) ?? '';
    return {
      peerTitle: session.peer.displayName.length > 0 ? session.peer.displayName :
        $r('app.string.session_peer_mta_device'),
      peerSubtitle: $r('app.string.session_peer_mta_union'),
      badges: session.peer.badges,
      // 协议不携带设备类型：恒回退手机图标（见 buildPeer 说明）
      deviceType: session.peer.deviceType ?? 'mobile',
      // 品牌由仓储补齐并随会话保存；未知时回退默认 MTA 品牌图标
      mtaBrandId: session.peer.mtaBrandId !== undefined ? session.peer.mtaBrandId : -1,
      directionLabel: $r('app.string.session_direction_receive'),
      supportsTextPreview: text.length > 0,
      textPreview: text
    };
  },
  confirm: (sessionId: string): void => {
    // 用户已处理（确认或接受文本）：取消待确认超时
    cancelPendingTimeout();
    if (sessionId === activeUnifiedId) {
      activeAccepted = true;
    }
    // 文本消息：接受即回接受 ack 与成功状态（不进入下载流程）；终态由落盘完成通知在
    // 回填真实保存路径后给出，避免会话在路径归档前终结导致历史条目缺路径、详情页无法读取内容。
    // 剪贴板是否写入由 UI 侧在用户选择「复制」时独立完成，不混入协议接受语义
    if (textContentByUnifiedId.get(sessionId) !== undefined) {
      if (acceptTextInvoker !== undefined) {
        acceptTextInvoker();
        scheduleTextSaveTimeout(sessionId);
      }
      return;
    }
    if (acceptInvoker !== undefined) {
      acceptInvoker();
    }
  },
  decline: (sessionId: string): void => {
    // 用户已处理：取消待确认超时并释放活跃引用
    cancelPendingTimeout();
    cancelTextSaveTimeout();
    if (rejectInvoker !== undefined) {
      rejectInvoker();
    }
    releaseActiveIf(sessionId);
  },
  cancel: (sessionId: string): void => {
    // 待确认阶段取消须走拒绝入口释放原生待确认请求；已接受会话走协议取消入口，
    // 避免已接受文本在收尾窗口内被误回拒绝。随后释放活跃引用与计时器。
    let wasAccepted: boolean = activeUnifiedId === sessionId && activeAccepted;
    cancelPendingTimeout();
    cancelTextSaveTimeout();
    if (wasAccepted) {
      if (cancelInvoker !== undefined) {
        cancelInvoker();
      }
    } else if (rejectInvoker !== undefined) {
      rejectInvoker();
    }
    releaseActiveIf(sessionId);
  },
  retry: (): void => {
  },
  getGalleryMediaFiles: (sessionId: string): Array<MediaFileInfo> => {
    // 文本消息无可保存媒体；文件接收返回协议仓库当前会话的媒体文件
    if (textContentByUnifiedId.get(sessionId) !== undefined) {
      return [];
    }
    return galleryMediaProvider !== undefined ? galleryMediaProvider() : [];
  },
  dispose: (sessionId: string): void => {
    textContentByUnifiedId.delete(sessionId);
    // 仅当回收的正是当前活跃会话时才释放引用；旧会话到期回收不得误清
    // 新会话刚设置的 activeUnifiedId，否则新会话的状态信号被丢弃而永久卡死
    if (activeUnifiedId === sessionId) {
      cancelPendingTimeout();
      cancelTextSaveTimeout();
      releaseActive();
    }
  }
};

registerAdapter(adapter);
