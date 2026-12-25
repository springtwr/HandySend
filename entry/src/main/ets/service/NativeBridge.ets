import {
  init,
  initWithPersistedIdentity,
  createServer,
  stopServer,
  getServerStatus,
  pollPendingRequests,
  respondTransfer,
  sendFiles,
  cancelTransferRemote,
  cancelTransfer,
  cancelLocalSession,
  getCurrentSendSessionId,
  registerRecvFileFd,
  discardRecvFileFds,
  pollDebugLog,
  setLogLevel as nativeSetLogLevelFn,
  getNativeVersion,
  getProtocolVersion,
  sanitizeFileName,
  computeFingerprintHash,
  startDiscoveryV2,
  discoveryDiscoverStaged,
  discoveryScanSubnet,
  discoveryAddDevice,
  discoverySetAnswerAnnouncements,
  discoveryStop,
  discoveryGetDevice,
  discoveryMulticastError,
  clientInfo,
  createCancelToken,
  hashFileStream,
  hashFileStreamFd,
  cancelHash,
  hashBuffer,
  failFileUpload,
  startWebService,
  stopWebService,
  markWebServiceStopped,
  updateWebServiceFiles,
  setWebServiceUploadEnabled,
  setWebUploadTargets,
  acceptWebSession,
  declineWebSession,
  expireWebSession,
  cancelWebDownload,
  registerEventListener as nativeRegisterEventListener,
  nativeMtaStartServer as nativeMtaStartServerFn,
  nativeMtaStopServer as nativeMtaStopServerFn,
  nativeMtaRejectPeer as nativeMtaRejectPeerFn,
  nativeGetInterfaceMac as nativeGetInterfaceMacFn,
  nativeMtaReceiveDownload as nativeMtaReceiveDownloadFn,
  nativeMtaFetchThumbnail as nativeMtaFetchThumbnailFn,
  nativeLivePhotoInspect as nativeLivePhotoInspectFn,
  nativeLivePhotoSplit as nativeLivePhotoSplitFn,
  nativeLivePhotoSplitSync as nativeLivePhotoSplitSyncFn,
  nativeLivePhotoWriteGoogle as nativeLivePhotoWriteGoogleFn,
  nativeLivePhotoWriteOpenharmony as nativeLivePhotoWriteOpenHarmonyFn,
  nativeLivePhotoWriteOppo as nativeLivePhotoWriteOppoFn,
  nativeLivePhotoWriteVivo as nativeLivePhotoWriteVivoFn,
  TransferRequest,
  ServerHandle,
  ServerStatus,
  SendResult,
  SecurityContext,
  getSecurityContext,
  resetSecurityContext,
  getNetworkInterfaces,
  NetworkInterfaceInfo
} from 'handysend_core';

import {
  NativeMtaServerConfig,
  NativeServerConfig,
  NativeServerHandle,
  NativeServerStatus,
  NativeTargetDevice,
  NativeTransferRequest,
  NativeTransferFileInfo,
  NativeFileToSend,
  NativeSendResult,
  NativeHttpError,
  NativeCancelTarget,
  NativeDiscoveryConfig,
  NativeDiscoveredDevice,
  NativeDeviceChannel,
  NativeCancellationToken,
  NativeSecurityContext,
  NativeEvent,
  NativeLivePhotoInspectResult,
  NativeLivePhotoSplitResult,
  NativeLivePhotoWriteResult,
  parseNativeEvent,
  parseDiscoveredDevice
} from '../model/NativeTypes';

import { DeviceChannel, DiscoveredDevice } from '../model/Types';
import { getLogger } from '../utils/Logger';
import { readJsonField } from '../utils/JsonGuard';
import { LogDomains } from '../common/LogDomains';

const logger = getLogger(LogDomains.GENERAL, 'HandySend:NativeBridge', '桥接');
// Rust 网页传输日志专用输出器：Rust target 位于 bridge::web 下的行归入网页传输模块。
const rustWebLogger = getLogger(LogDomains.TRANSFER, 'HandySend:RustWeb', '网页传输');

// 期望的原生库版本（必须与 Cargo.toml 和 oh-package.json5 一致）
const EXPECTED_NATIVE_VERSION = '1.18.2';

/**
 * 校验原生库版本与期望版本一致。
 * 在应用初始化期间调用。
 * @throws 版本不匹配时抛出 Error
 */
export function verifyNativeVersion(): void {
  const actualVersion = getNativeVersion();
  if (actualVersion !== EXPECTED_NATIVE_VERSION) {
    throw new Error(`Native library version mismatch: expected ${EXPECTED_NATIVE_VERSION}, got ${actualVersion}`);
  }
}

/**
 * 获取原生库版本（用于日志与版本核对）
 */
export function getNativeLibraryVersion(): string {
  return getNativeVersion();
}

/**
 * 获取 LocalSend 协议版本（例如 "2.2"）
 */
export function getLocalSendProtocolVersion(): string {
  return getProtocolVersion();
}

// ════════════════════════════════════════════════════════════
// 类型化事件订阅（Promise 操作 + on/off 类型化订阅）
// ════════════════════════════════════════════════════════════

// 事件处理器表：事件 type → 处理器列表
const nativeEventHandlers: Map<string, Array<(event: NativeEvent) => void>> = new Map();

// NAPI 事件回调是否已注册
let nativeEventListenerRegistered = false;

/**
 * 订阅桥接层事件。
 * @param eventType 事件类型（如 'prepareUpload' / 'sessionEnd' / 'deviceFound'）
 * @param handler 事件处理器，接收类型化事件对象
 */
export function onBridgeEvent(eventType: string, handler: (event: NativeEvent) => void): void {
  let list = nativeEventHandlers.get(eventType);
  if (list === undefined) {
    list = [];
    nativeEventHandlers.set(eventType, list);
  }
  list.push(handler);
  ensureNativeEventListener();
}

/**
 * 取消订阅桥接层事件。
 * @param eventType 事件类型
 * @param handler 之前注册的处理器
 */
export function offBridgeEvent(eventType: string, handler: (event: NativeEvent) => void): void {
  let list = nativeEventHandlers.get(eventType);
  if (list !== undefined) {
    let idx = list.indexOf(handler);
    if (idx >= 0) {
      list.splice(idx, 1);
    }
  }
}

/**
 * 惰性注册 NAPI 事件回调（首次订阅时）。
 * 收到 Rust 事件 JSON（{"type":"...","payload":{...}}）后解析并按类型分发。
 */
function ensureNativeEventListener(): void {
  if (nativeEventListenerRegistered) {
    return;
  }
  nativeEventListenerRegistered = true;
  nativeRegisterEventListener((err: Error | null, eventJson: string) => {
    if (err !== null) {
      logger.error('原生事件回调异常：' + String(err));
      return;
    }
    dispatchNativeEvent(eventJson);
  });
}

/**
 * 解析并分发一个原生事件 JSON 到订阅者。
 */
function dispatchNativeEvent(eventJson: string): void {
  let event: NativeEvent | undefined = parseNativeEvent(eventJson);
  if (event === undefined) {
    return;
  }
  let list = nativeEventHandlers.get(event.type);
  if (list === undefined) {
    return;
  }
  // 拷贝列表，避免处理器内部订阅/退订影响遍历
  let snapshot: Array<(event: NativeEvent) => void> = [];
  for (let i = 0; i < list.length; i++) {
    snapshot.push(list[i]);
  }
  for (let j = 0; j < snapshot.length; j++) {
    try {
      snapshot[j](event);
    } catch (e) {
      logger.error('原生事件处理异常：' + String(e));
    }
  }
}

// ════════════════════════════════════════════════════════════
// 一次性操作（Promise）
// ════════════════════════════════════════════════════════════

/**
 * 初始化桥接层（不显式指定持久化目录，不保证跨启动保留 TLS 身份）。
 * 仅供测试等无需稳定身份的调用方；应用启动必须使用 nativeInitWithPersistedIdentity。
 */
export function nativeInit(alias: string, deviceType: string): void {
  init(alias, deviceType, undefined);
}

/**
 * 使用显式持久化目录加载/保存 TLS 身份并初始化桥接层。
 * 应用启动必须调用本函数（幂等；重复调用安全，复用已有证书）。
 */
export function nativeInitWithPersistedIdentity(alias: string, deviceType: string,
  persistDir: string): void {
  initWithPersistedIdentity(alias, deviceType, persistDir);
}

export async function nativeCreateServer(config: NativeServerConfig): Promise<NativeServerHandle> {
  let handle: ServerHandle = await createServer(JSON.stringify(config));
  let result: NativeServerHandle = {
    fingerprint: handle.fingerprint,
    port: handle.port
  };
  return result;
}

export async function nativeStopServer(): Promise<void> {
  stopServer();
}

export function nativeGetServerStatus(): NativeServerStatus {
  let status: ServerStatus = getServerStatus();
  let result: NativeServerStatus = {
    running: status.running,
    fingerprint: status.fingerprint
  };
  return result;
}

export function nativePollPendingRequests(): Array<NativeTransferRequest> {
  let requests: Array<TransferRequest> = pollPendingRequests();
  let result: Array<NativeTransferRequest> = [];
  for (let i = 0; i < requests.length; i++) {
    let r: TransferRequest = requests[i];
    let nativeFiles: Array<NativeTransferFileInfo> = [];
    for (let j = 0; j < r.files.length; j++) {
      let f = r.files[j];
      nativeFiles.push({
        fileId: f.fileId,
        fileName: f.fileName,
        size: f.size,
        fileType: f.fileType,
        preview: f.preview,
        sha256: f.sha256
      });
    }
    result.push({
      sessionId: r.sessionId,
      senderAlias: r.senderAlias,
      senderFingerprint: r.senderFingerprint,
      senderProtocol: r.senderProtocol,
      files: nativeFiles
    });
  }
  return result;
}

// ── 自研 Web 服务（与 LocalSend/MTA 同级，独立端口；token 会话） ──

/** 启动自研网页服务，返回实际绑定端口（配置为 JSON，字段见 Rust WebServiceConfig）。 */
export async function nativeStartWebService(configJson: string): Promise<number> {
  return await startWebService(configJson);
}

/** 停止自研网页服务（幂等）。 */
export function nativeStopWebService(): void {
  stopWebService();
}

/** 将网页分享标记为停止但保留服务，供页面显示结束态；由调用方延时硬停止。 */
export function nativeMarkWebServiceStopped(): void {
  markWebServiceStopped();
}

/** 就地替换自研网页服务的分享文件表，返回生效的文件数。 */
export function nativeUpdateWebServiceFiles(filesJson: string): number {
  return updateWebServiceFiles(filesJson);
}

/** 设置自研网页服务的浏览器上传入口开关。 */
export function nativeSetWebServiceUploadEnabled(enabled: boolean): void {
  setWebServiceUploadEnabled(enabled);
}

/** 设置浏览器上传的落盘目标（确认前调用；返回实际生效条目数）。 */
export function nativeSetWebUploadTargets(token: string, targetsJson: string): number {
  return setWebUploadTargets(token, targetsJson);
}

/** 取消指定网页下载批次。 */
export function nativeCancelWebDownload(batchId: string): void {
  cancelWebDownload(batchId);
}

/** 接受待确认的浏览器上传会话。 */
export function nativeAcceptWebSession(token: string): void {
  acceptWebSession(token);
}

/** 拒绝待确认的浏览器上传会话。 */
export function nativeDeclineWebSession(token: string): void {
  declineWebSession(token);
}

/** 令待确认/进行中的浏览器上传会话过期，并携带页面提示原因（缺省按会话阶段推断）。 */
export function nativeExpireWebSession(token: string, reason: string = ''): void {
  expireWebSession(token, reason);
}

export function nativeRespondTransfer(sessionId: string, accept: boolean,
  acceptedFileIds: Array<string> = []): void {
  // 底层 respondTransfer 为同步 void，无需 await
  respondTransfer(sessionId, accept, acceptedFileIds);
}

// 预注册接收文件的落盘目标（respondTransfer 前逐文件调用）。
// fd >= 0：ArkTS 已打开的临时文件写句柄，所有权移交 Rust；
// fd = -1：路径目标模式，ArkTS 只预创建空临时文件并关闭，Rust 在上传到达时打开。
export function nativeRegisterRecvFileFd(sessionId: string, fileId: string, fd: number,
  path: string): void {
  registerRecvFileFd(sessionId, fileId, fd, path);
}

// 丢弃某会话已注册但未开始上传的接收目标（respond 失败/回滚时调用；路径目标无句柄）
export function nativeDiscardRecvFileFds(sessionId: string): void {
  discardRecvFileFds(sessionId);
}

export async function nativeSendFiles(target: NativeTargetDevice, senderAlias: string,
  files: Array<NativeFileToSend>, sendKey: string): Promise<NativeSendResult> {
  let result: SendResult = await sendFiles(JSON.stringify(target), senderAlias, JSON.stringify(files), sendKey);
  let httpError: NativeHttpError | undefined = undefined;
  if (result.error !== undefined && result.error !== null) {
    let e = result.error;
    httpError = {
      kind: e.kind,
      status: e.status,
      message: e.message
    };
  }
  let nativeResult: NativeSendResult = {
    sessionId: result.sessionId,
    success: result.success,
    failedFiles: result.failedFiles,
    sourceFailedFiles: result.sourceFailedFiles,
    error: httpError
  };
  return nativeResult;
}

export async function nativeCancelTransfer(target: NativeCancelTarget, sessionId: string): Promise<void> {
  await cancelTransferRemote(JSON.stringify(target), sessionId);
}

// 触发本地 CancellationToken 取消，中断进行中的上传（不向远端发请求）。
export function nativeCancelTransferLocal(cancelKey: string): void {
  cancelTransfer(cancelKey);
}

export async function nativeCancelLocalSession(sessionId: string): Promise<void> {
  cancelLocalSession(sessionId);
}

export function nativeGetCurrentSendSessionId(): string {
  return getCurrentSendSessionId();
}

/**
 * 轮询 Rust 日志缓冲并按原始级别输出到 hilog（非 MTA 链路的统一入口）。
 * 缓冲元素为 `level|target|message`（前两个 `|` 为分隔符，target 用于按子系统归并），
 * 级别 token 与 common/LogLevels.ets 一致；无前缀的旧格式按 info 兜底。
 */
export function nativeFlushRustLogs(): void {
  let lines: Array<string> = pollDebugLog();
  for (let i = 0; i < lines.length; i++) {
    let line = lines[i];
    // 缓冲格式 `level|target|message`：两级分隔，message 内可含 `|`
    let sep = line.indexOf('|');
    let level = sep >= 0 ? line.substring(0, sep) : 'info';
    let rest = sep >= 0 ? line.substring(sep + 1) : line;
    let target = '';
    let message = rest;
    let targetSep = rest.indexOf('|');
    if (targetSep >= 0) {
      target = rest.substring(0, targetSep);
      message = rest.substring(targetSep + 1);
    }
    // 网页传输子系统（Rust target 位于 bridge::web 下）归入 [网页传输]
    if (target.includes('::bridge::web')) {
      rustWebLogger.log(level, 'Rust: ' + message);
      continue;
    }
    if (level === 'error') {
      logger.error('Rust: ' + message);
    } else if (level === 'warn') {
      logger.warn('Rust: ' + message);
    } else if (level === 'info') {
      logger.info('Rust: ' + message);
    } else {
      // debug / trace 及未知 token 统一按 debug 输出
      logger.debug('Rust: ' + message);
    }
  }
}

/**
 * 带级别的 Rust 日志轮询：元素格式为 `level|target|message`（前两个 `|` 为分隔符）。
 * 供 MTA 链路按原始级别还原展示，替代文本启发式降级。
 */
export function nativePollDebugLogWithLevels(): Array<string> {
  return pollDebugLog();
}

/** 同步 Rust 日志级别（debug/info），供诊断日志开关联动。 */
export function nativeSetRustLogLevel(level: string): void {
  nativeSetLogLevelFn(level);
}

// ── 加密 / 安全 NAPI 包装 ──

/**
 * 获取当前生效的安全上下文（私钥/公钥/证书/指纹）。
 */
export function nativeGetSecurityContext(): NativeSecurityContext {
  let ctx: SecurityContext = getSecurityContext();
  let result: NativeSecurityContext = {
    privateKey: ctx.privateKey,
    publicKey: ctx.publicKey,
    certificate: ctx.certificate,
    certificateHash: ctx.certificateHash
  };
  return result;
}

/**
 * 重置安全上下文：重新生成 TLS 证书与密钥并更新全局生效状态。
 */
export function nativeResetSecurityContext(): NativeSecurityContext {
  let ctx: SecurityContext = resetSecurityContext();
  let result: NativeSecurityContext = {
    privateKey: ctx.privateKey,
    publicKey: ctx.publicKey,
    certificate: ctx.certificate,
    certificateHash: ctx.certificateHash
  };
  return result;
}

// ── 文件哈希 NAPI 包装 ──

export async function nativeHashFileStream(path: string, cancelId?: string): Promise<string> {
  return await hashFileStream(path, cancelId);
}

// fd 版流式哈希：fd 由调用方 openSync 打开，计算完成/取消后由 Rust 关闭
export async function nativeHashFileStreamFd(fd: number, cancelId?: string): Promise<string> {
  return await hashFileStreamFd(fd, cancelId);
}

export async function nativeCancelHash(cancelId: string): Promise<void> {
  cancelHash(cancelId);
}

// ── 指纹哈希 NAPI 包装 ──

export function nativeComputeFingerprintHash(combined: string): string {
  return computeFingerprintHash(combined);
}

// ── 文件名工具 NAPI 包装 ──

export function nativeSanitizeFileName(name: string): string {
  return sanitizeFileName(name);
}

// ── 发现 v2 NAPI 包装 ──

/**
 * 以完整配置启动发现。
 */
export async function nativeStartDiscoveryV2(config: NativeDiscoveryConfig): Promise<void> {
  await startDiscoveryV2(JSON.stringify(config));
}

/**
 * 分阶段发现设备：广播 → 探测已知通道 → 等待宽限期 → 回退子网扫描。
 * 回退扫描同时覆盖 protocol 与 altProtocol（局域网内可能只有其中一种协议的设备）。
 * forceSubnetScan=true 时跳过宽限期并始终扫描子网（用户刷新 / 启动首扫），
 * 用于发现完全不响应组播、只能通过 HTTP 探测发现的设备。
 * 返回本次扫描期间确认的设备数。
 */
export async function nativeDiscoveryDiscoverStaged(
  channels: Array<NativeDeviceChannel>,
  interfaceIps: Array<string>,
  port: number,
  protocol: string,
  altProtocol: string,
  graceMs: number,
  forceSubnetScan: boolean
): Promise<number> {
  return await discoveryDiscoverStaged(JSON.stringify(channels), JSON.stringify(interfaceIps), port, protocol,
    altProtocol, graceMs, forceSubnetScan);
}

/**
 * 扫描指定网卡的 /24 子网。
 */
export async function nativeDiscoveryScanSubnet(
  interfaceIp: string,
  port: number,
  protocol: string
): Promise<void> {
  await discoveryScanSubnet(interfaceIp, port, protocol);
}

/**
 * 将发现流程之外确认的设备（例如来自服务器注册事件）加入存储。
 */
export async function nativeDiscoveryAddDevice(device: NativeDiscoveredDevice): Promise<void> {
  await discoveryAddDevice(JSON.stringify(device));
}

/**
 * 设置是否应答其他设备的广播。
 */
export function nativeDiscoverySetAnswerAnnouncements(answer: boolean): void {
  discoverySetAnswerAnnouncements(answer);
}

/**
 * 停止发现并释放所有套接字。
 */
export function nativeDiscoveryStop(): void {
  discoveryStop();
}

/**
 * 按指纹获取单个设备。
 */
export function nativeDiscoveryGetDevice(fingerprint: string): DiscoveredDevice | undefined {
  let jsonStr: string = discoveryGetDevice(fingerprint);
  if (jsonStr === 'null') {
    return undefined;
  }
  // 经 parseDiscoveredDevice 归一：deviceModel/deviceType 的 JSON null → undefined，
  // 再由下方条件给出默认值，防止 null 穿透进 DiscoveredDevice
  let d: NativeDiscoveredDevice = parseDiscoveredDevice(JSON.parse(jsonStr) as Record<string, Object>);
  let channels: Array<DeviceChannel> = [];
  if (d.channels !== undefined) {
    for (let j = 0; j < d.channels.length; j++) {
      let ch: NativeDeviceChannel = d.channels[j];
      channels.push({ host: ch.host, port: ch.port, protocol: ch.protocol });
    }
  }
  let result: DiscoveredDevice = {
    alias: d.alias,
    ip: d.host,
    port: d.port,
    fingerprint: d.fingerprint,
    version: d.version,
    deviceModel: d.deviceModel !== undefined ? d.deviceModel : '',
    deviceType: d.deviceType !== undefined ? d.deviceType : 'mobile',
    protocol: d.protocol,
    lastSeen: Date.now(),
    channels: channels
  };
  return result;
}

/**
 * 获取组播错误（若有）。
 */
export function nativeDiscoveryMulticastError(): string {
  return discoveryMulticastError();
}

// ── 客户端信息 NAPI 包装 ──

export async function nativeClientInfo(protocol: string, ip: string, port: number): Promise<string> {
  return await clientInfo(protocol, ip, port);
}

// ── 取消令牌 NAPI 包装 ──

export function nativeCreateCancelToken(): NativeCancellationToken {
  let id: string = createCancelToken();
  let result: NativeCancellationToken = { id: id };
  return result;
}

// ── 失败文件上传 NAPI 包装 ──

export function nativeFailFileUpload(sessionId: string, fileId: string): void {
  failFileUpload(sessionId, fileId);
}

// ── 内存哈希 NAPI 包装 ──

export function nativeHashBuffer(buffer: ArrayBuffer): string {
  return hashBuffer(buffer);
}

// ── 网络接口枚举 NAPI 包装 ──

/**
 * 枚举所有非回环 IPv4 网络接口，返回结构化信息。
 * 数据源为 Rust 侧 if_addrs crate，与组播绑定使用的枚举逻辑一致。
 */
export function nativeGetNetworkInterfaces(): Array<NetworkInterfaceInfo> {
  return getNetworkInterfaces();
}

// ── MTA 发送端服务器 NAPI 包装 ──

/**
 * 读取网络接口硬件地址（MAC，形如 `AA:BB:CC:DD:EE:FF`）；接口不存在或读取失败返回空串。
 * MTA 发送端用于获取本机 P2P 设备地址（`P2pInfo.mac`）。
 */
export function nativeGetInterfaceMac(interfaceName: string): string {
  try {
    return nativeGetInterfaceMacFn(interfaceName);
  } catch (e) {
    return '';
  }
}

/**
 * 拉取 MTA 发送端提供的缩略图（接收确认阶段的图片预览）：Rust 请求
 * `/thumbnail?taskId=<任务 ID>`（与下载同一 TLS 通道，跳过自签名证书校验），
 * 按魔数识别格式后写入 `targetDir`，成功返回落盘路径（含扩展名）；失败返回空串。
 * 属可选增强：不抛错、不阻断接收主流程。
 */
export async function nativeMtaFetchThumbnail(goIp: string, port: number, taskId: string,
  targetDir: string, maxBytes: number): Promise<string> {
  try {
    return await nativeMtaFetchThumbnailFn(goIp, port, taskId, targetDir, undefined, maxBytes);
  } catch (e) {
    return '';
  }
}

/**
 * 启动 MTA 发送端 TLS 服务器（流式 ZIP，无预打包），返回实际绑定端口。
 */
export async function nativeMtaStartServer(config: NativeMtaServerConfig): Promise<number> {
  let resultJson: string = await nativeMtaStartServerFn(JSON.stringify(config));
  let parsed: Object = JSON.parse(resultJson);
  let portValue: Object | undefined = readJsonField(parsed, 'port');
  return typeof portValue === 'number' ? portValue : 0;
}

/**
 * 停止 MTA 发送端服务器（幂等；不删除暂存文件，由 ArkTS 清理）。
 */
export async function nativeMtaStopServer(): Promise<void> {
  nativeMtaStopServerFn();
}

/**
 * 登记「向对端回送取消」意图（不停止服务器，服务器不存在时为空操作）。
 * 取消状态由原生侧 WS 状态机回送，成功后经 `mtaRejectSent` 事件通知。
 */
export function nativeMtaRejectPeer(): void {
  nativeMtaRejectPeerFn();
}

// ── MTA 接收端 NAPI 包装 ──

/**
 * 接收端 Rust 主导下载：Rust 直接请求 `/download`、流式解压并写入 `targetDir`。
 * 返回落盘元数据 JSON `[{name,size,modifiedUnixMs,savedPath}]`。
 * `maxEntryBytes` 为单条目解压上限（0 表示不限制）；`maxTotalBytes` 为解压总量上限。
 * `cancelTokenId` 为兼容保留参数：当前 Rust 侧忽略该值，MTA 接收取消按 `taskId` 独立处理
 * （不与 LocalSend 共享取消令牌）。`connectTimeoutMs` / `stallTimeoutMs` / `headerTimeoutMs`
 * 覆盖连接、停滞与等待响应头超时。
 */
export async function nativeMtaReceiveDownload(goIp: string, port: number, taskId: string,
  targetDir: string, totalBytes: number, maxEntries: number, maxTotalBytes: number,
  maxEntryBytes: number, cancelTokenId?: string, connectTimeoutMs?: number,
  stallTimeoutMs?: number, headerTimeoutMs?: number): Promise<string> {
  return await nativeMtaReceiveDownloadFn(goIp, port, taskId, targetDir, totalBytes, maxEntries,
    maxTotalBytes, maxEntryBytes, cancelTokenId, connectTimeoutMs, stallTimeoutMs, headerTimeoutMs);
}

// ── 动态照片格式 NAPI 包装 ──

/** 检测单文件是否为动态照片。 */
export function nativeLivePhotoInspect(path: string): NativeLivePhotoInspectResult {
  return nativeLivePhotoInspectFn(path);
}

/** 拆分动态照片为图片与视频。 */
export async function nativeLivePhotoSplit(path: string,
  outDir: string): Promise<NativeLivePhotoSplitResult> {
  return await nativeLivePhotoSplitFn(path, outDir);
}

/** 写入 Google Motion Photo。 */
export async function nativeLivePhotoWriteGoogle(imagePath: string, videoPath: string,
  outputPath: string, stillTimeMs: number, microVideo: boolean): Promise<NativeLivePhotoWriteResult> {
  return await nativeLivePhotoWriteGoogleFn(imagePath, videoPath, outputPath, stillTimeMs, microVideo);
}

/** 写入 OpenHarmony 动态照片。 */
export async function nativeLivePhotoWriteOpenHarmony(imagePath: string, videoPath: string,
  outputPath: string, stillTimeMs: number): Promise<NativeLivePhotoWriteResult> {
  return await nativeLivePhotoWriteOpenHarmonyFn(imagePath, videoPath, outputPath, stillTimeMs);
}

/** 写入 OPPO O-Live Photo。 */
export async function nativeLivePhotoWriteOppo(imagePath: string, videoPath: string,
  outputPath: string, stillTimeMs: number): Promise<NativeLivePhotoWriteResult> {
  return await nativeLivePhotoWriteOppoFn(imagePath, videoPath, outputPath, stillTimeMs);
}

/** 写入 vivo 新单文件 Live Photo。 */
export async function nativeLivePhotoWriteVivo(imagePath: string, videoPath: string,
  outputPath: string, stillTimeMs: number, width: number,
  height: number): Promise<NativeLivePhotoWriteResult> {
  return await nativeLivePhotoWriteVivoFn(imagePath, videoPath, outputPath, stillTimeMs, width, height);
}

/** 同步拆分动态照片（供同步接收链路使用）。 */
export function nativeLivePhotoSplitSync(path: string, outDir: string): NativeLivePhotoSplitResult {
  return nativeLivePhotoSplitSyncFn(path, outDir);
}
