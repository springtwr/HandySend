import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { dataSharePredicates } from '@kit.ArkData';
import { deviceInfo } from '@kit.BasicServicesKit';
import { formatSizeDetailed } from '../utils/FormatUtil';
import { USER_DOWNLOAD_URI } from '../utils/UserStoragePaths';
import {
  MAX_BATCH_FILES,
  MAX_PICK_SELECT_NUMBER,
  isOverBatchLimit,
  needsCompressHint
} from '../model/TransferLimits';
import {
  FolderScanPickResult,
  FolderScanResult,
  FolderScanStatus,
  pickAndScanFolder,
  scanFolderUri
} from '../service/repository/FolderScan';
import { isFolderSelectionSupported } from '../utils/FolderSelection';
import { applyGalleryCompatibleOptions } from '../utils/GallerySelectOptions';
import { DeviceItemViewModel } from './DeviceItemViewModel';
import {
  getDiscoveredDevices,
  rescanDevices,
  isScanningStatus,
  prepareSendFiles,
  createShareLink,
  getShareLink,
  hasSharedFiles,
  updateShareFiles,
  processSharedUris,
  isAutoClearStagedAfterSend,
  isSendOriginal,
  isServerRunning,
  isServerRestarting,
  getNoWifiWarning,
  getAllInterfacesDisabled,
  consumePendingSharedUris,
  consumePendingSharedFolders,
  consumePendingSharedTexts,
  consumePendingSharedTruncatedCount,
  consumePendingSharedTextTruncatedCount,
  sendToDeviceMulti,
  deviceNeedsPlaintextConfirmation,
  startServer,
  restartServer,
  clearAllSendSessions,
  querySessions,
  setPrePreparedItems,
  peekPrePreparedItems,
  invalidatePrePreparedItems,
  getMtaDiscoveredDevices,
  getMtaBluetoothStatus,
  isMtaWifiOn,
  isMtaConnectionWarnings,
  markMtaSendClicked,
  rescanMtaDiscovery,
  isMtaManualRefreshInFlight,
  getLocalSendEnabled,
  getMtaEnabled,
  setWebSendAllowed,
  getWebSendAllowed,
  getWebReceiveAllowed,
  isShareActive,
  isSharingPath,
  sendTextDir,
  connectByIp,
  getPort
} from '../service/AppService';
import {
  DiscoveredDevice,
  SendFileItem,
  SourceFileMeta,
  StagedFile,
  FavoriteDevice,
  TransferFileDescriptor,
  SendSessionStatus
} from '../model/Types';
import { TransferSession, SessionFilter, SessionStage, isTerminalStage } from '../model/transfer/TransferSession';
import { LOCAL_SEND_KEY } from '../service/transfer/adapters/LocalSendSendAdapter';
import {
  MTA_SEND_KEY,
  isMtaSendSessionActive,
  startMtaSend as startMtaSendFlow
} from '../service/transfer/adapters/MtaSendAdapter';
import { collectManualTextUris, isAllManualText } from '../model/SendTextPreparation';
import { DragDropParseResult } from '../model/DragDropParser';
import { prepareLocalSendItems, clearLivePhotoPrepareCache,
  cleanLivePhotoSendCache } from '../service/livephoto/LivePhotoPreparer';
import {
  addFavoriteFromDiscovered,
  removeFavorite,
  isFavorite,
  getFavorites as getFavoritesService,
  subscribeFavorites,
  unsubscribeFavorites
} from '../service/repository/FavoritesService';
import { buildMtaSendRequest, combineTextContents, MtaSendRequest } from '../model/mta/MtaMainModels';
import {
  canFavoriteDevice,
  favoriteKeyOf,
  isMtaFavorite,
  isSameDeviceFingerprint
} from '../model/DeviceIdentity';
import { MtaBluetoothStatus } from '../model/mta/MtaDiscoveryModels';
import { partitionDevicesByType, DeviceTypePartition } from '../model/SendDeviceGrouping';
import { getDemoDevices } from '../service/demo/DemoDevices';
import {
  getMimeForExt as mimeGetMimeForExt,
  getMimeForFileName as mimeGetMimeForFileName,
  isImageExtension
} from '../utils/MimeUtils';
import { generateVideoThumbnail, cancelVideoThumbnail } from '../utils/VideoThumbnailUtil';
import { readJsonString } from '../utils/JsonGuard';
import { getLogger } from '../utils/Logger';
import { forEachConcurrently, forEachConcurrentlyWithLimit } from '../utils/AsyncBatch';
import { persistPickedUris } from '../utils/UriPermission';
import { LogDomains } from '../common/LogDomains';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SendViewModel', '发送页');

/** 动态照片徽标状态（isMovingPhotoBadgeShown）的起始 API。 */
const MOVING_PHOTO_BADGE_MIN_API: number = 22;
/** 图库元数据查询并发上限：媒体库查询不宜过高，避免挤占文件服务。 */
const MEDIA_QUERY_CONCURRENCY: number = 4;

// 设备来源键（与 DeviceSourceRegistry 中注册的来源描述符 key 一一对应）
const SOURCE_KEY_LOCAL_SEND: string = 'localsend';
const SOURCE_KEY_MTA: string = 'mta';


/** 统一刷新按钮的最短加载显示时间（毫秒）：避免两个来源瞬间完成导致按钮闪烁 */
const REFRESH_MIN_DISPLAY_MS: number = 500;

/** 暂存项保留句柄 + 元数据的快照（打开一次即取得两者） */
interface StagedHandleSnapshot {
  size: number
  lastModified: number
}

// 暂存项句柄缓存上限：只保留普通文件句柄；文件夹不占缓存。
// 文档 Picker 来源的发送走路径模式，不依赖该缓存；缓存主要服务图库、校验和、
// 网页挂载与元数据复用。这是空闲句柄优化，不是发送数量上限。
const MAX_CACHED_STAGED_HANDLES: number = 500;

// ── 点击设备即发送的发起结果 ──

/** 批量/文件夹提示的种类：视图层据类型取本地化文案，避免 ViewModel 持有界面文案。 */
export enum BatchNoticeKind {
  none = 'none',
  unsupported = 'unsupported',
  emptyFolder = 'emptyFolder',
  folderTooMany = 'folderTooMany',
  scanFailed = 'scanFailed',
  overLimit = 'overLimit',
  softHint = 'softHint'
}

/** 「点击设备即发送」的发起结果。 */
export enum SendInitiateResult {
  /** 已进入发送流程 */
  initiated = 'initiated',
  /** 该目标已有进行中的发送，本次被拒绝执行 */
  blocked = 'blocked',
  /** 无暂存内容可发送 */
  noContent = 'no_content'
}

// ── MTA 发送准备结果 ──

/** MTA 发送准备结果的状态：调用方据此给出唯一提示。 */
export enum MtaSendPrepareStatus {
  /** 可发起发送 */
  ok = 'ok',
  /** 暂存含文件夹，MTA 无文件夹语义，阻止发送 */
  folderUnsupported = 'folder_unsupported',
  /** 无暂存内容或文本内容为空 */
  noContent = 'no_content'
}

/** MTA 发送准备结果：状态 + 成功时的请求参数。 */
export class MtaSendPrepareResult {
  status: MtaSendPrepareStatus = MtaSendPrepareStatus.noContent
  request: MtaSendRequest | undefined = undefined
}

// ── 发送失败浮卡的数据源 ──

/** 一次发送失败的可展示摘要（失败浮卡内容来源）。 */
export interface SendFailureNotice {
  /** 统一会话标识：单条失败时浮卡据此进入该会话详情页 */
  sessionId: string
  /** 对端设备名 */
  alias: string
  /** 失败错误码（用于界面错误码映射；空串表示无） */
  errorCode: string
  /** 失败原因（会话记录的本地化错误信息；已知错误码映射未命中时用于回退，可能为空） */
  message: string
  /** 是否建议刷新设备列表（仅超时/连接类失败：对端可能已更换网络或 IP） */
  suggestRefresh: boolean
}

/** 一次 MTA 发起的结局：是否已结算、新建会话标识，以及失败时的展示摘要。 */
export class MtaSendOutcome {
  /** 本次发起是否已有结论（会话全部终态，或确认未产生会话） */
  settled: boolean = false
  /** 失败摘要（成功/取消/未产生会话时为空） */
  failure: SendFailureNotice | undefined = undefined
  /** 本次发起新建的会话标识（尚未出现新会话时为空串） */
  sessionId: string = ''
}

/** 需要向用户提示的失败终态：失败、部分失败与对方拒收；取消由用户主动发起，不提示。 */
function isNotifiableFailureStage(stage: SessionStage): boolean {
  return stage === SessionStage.failed || stage === SessionStage.partiallyFailed ||
    stage === SessionStage.declined;
}

/**
 * 从「本次点击后新建的会话」中挑选最近一条失败会话（纯函数，便于单测）：
 * 只统计标识不在 beforeIds 中的会话，避免历史失败被当成本次结果重复提示；
 * peerIp 非空时只取该设备的会话（局域网多设备可并发点击，须按目标区分）；
 * 为空表示按协议取（MTA 会话不携带对端 IP，同一时刻只允许一个发送）。
 */
export function pickNewSendFailure(beforeIds: Array<string>, sessions: Array<TransferSession>,
  peerIp: string): SendFailureNotice | undefined {
  let latest: TransferSession | undefined = undefined;
  for (let i = 0; i < sessions.length; i++) {
    let session: TransferSession = sessions[i];
    if (beforeIds.indexOf(session.id) >= 0) {
      continue;
    }
    if (peerIp.length > 0 && session.peer.ip !== peerIp) {
      continue;
    }
    if (!isNotifiableFailureStage(session.stage)) {
      continue;
    }
    // 结束时刻相同时取后出现的一条（`sessions` 为注册表插入序）：
    // 多个任务在同一毫秒失败时，"最近一条"必须确定为最后新建的那条
    if (latest === undefined || session.finishedAt >= latest.finishedAt) {
      latest = session;
    }
  }
  if (latest === undefined) {
    return undefined;
  }
  return {
    sessionId: latest.id,
    alias: latest.peer.displayName,
    errorCode: latest.errorCode,
    message: latest.errorMessage,
    // 仅超时/连接类失败提示刷新设备列表：对端可能已更换网络或 IP；
    // 拒收、取消、PIN 错误等失败刷新列表无意义
    suggestRefresh: latest.errorCode === SendSessionStatus.timeout
  };
}

// ── 从收藏面板发起发送的结果 ──

/** 从收藏面板发起发送的结果（供视图给出对应提示）。 */
export enum FavoriteSendResult {
  /** 已进入发送流程 */
  initiated = 'initiated',
  /** 离线定向探测失败，未发起发送 */
  probeFailed = 'probe_failed',
  /** 无暂存内容可发送 */
  noContent = 'no_content',
  /** 该目标已有进行中的发送，本次被拒绝执行 */
  busy = 'busy',
  /** 目标未启用加密、需要用户确认明文发送 */
  plaintextRequired = 'plaintext_required',
  /** LocalSend 协议总开关关闭（防御分支） */
  disabled = 'disabled'
}

/**
 * 统计本次选择中真正会新增的 URI 数：排除已在暂存列表的项，并去掉本次选择内部的重复。
 * 上限/软提示按该数计算，避免“选择 500、暂存去重后只有 480”造成提示数量与实际列表不一致。
 */
export function countNewStagedUris(uris: Array<string>, staged: Array<StagedFile>): number {
  let seen: Set<string> = new Set();
  for (let i = 0; i < staged.length; i++) {
    seen.add(staged[i].uri);
  }
  let count: number = 0;
  for (let i = 0; i < uris.length; i++) {
    let uri: string = uris[i];
    if (uri.length === 0 || seen.has(uri)) {
      continue;
    }
    seen.add(uri);
    count++;
  }
  return count;
}

/**
 * 判定「点击设备即发送」的发起结果（纯函数，无副作用）：
 * 在途或已有活跃会话优先判为被拦截（不误伤正常路径），否则按是否有可发送内容判为已发起/无内容。
 */
export function decideSendInitiateResult(inFlight: boolean, hasActiveSession: boolean,
  hasContent: boolean): SendInitiateResult {
  if (inFlight || hasActiveSession) {
    return SendInitiateResult.blocked;
  }
  if (!hasContent) {
    return SendInitiateResult.noContent;
  }
  return SendInitiateResult.initiated;
}

/**
 * 读取分享文本记录中的字符串字段：缺失或类型不符返回空串（统一走 JsonGuard）。
 * 动态取值的唯一收口，后续字段新增复用此处守卫。
 */
function readSharedTextField(record: Object, key: string): string {
  return readJsonString(record, key, '');
}

/**
 * 失效手动文本条目筛选（纯函数，可注入文件存在性判定，便于单测）：
 * 移除标记为手动文本（isManualText）且底层文件已不存在的条目，保留其余条目。
 * 仅处理应用自建的发送文本条目；文件选择器等外部来源条目不在此列，不受影响。
 */
export function pruneMissingManualTextFiles(files: Array<StagedFile>,
  fileExists: (uri: string) => boolean): Array<StagedFile> {
  let kept: Array<StagedFile> = [];
  for (let i = 0; i < files.length; i++) {
    let staged: StagedFile = files[i];
    if (staged.isManualText === true && !fileExists(staged.uri)) {
      continue;
    }
    kept.push(staged);
  }
  return kept;
}

/**
 * 协议总开关设备来源过滤（纯函数，可独立测试）：
 * LocalSend 总开关关闭时局域网设备组清空、MTA 总开关关闭时互传设备组清空。
 */
export function filterDevicesByProtocolToggles(partition: DeviceTypePartition,
  localSendEnabled: boolean, mtaEnabled: boolean): DeviceTypePartition {
  return {
    local: localSendEnabled ? partition.local : [],
    mta: mtaEnabled ? partition.mta : []
  };
}

/**
 * 协议总开关收藏过滤（纯函数，可独立测试）：
 * 按收藏来源与对应协议总开关过滤，关闭某个协议时其收藏隐藏。
 */
export function filterFavoritesByProtocolToggles(favorites: Array<FavoriteDevice>,
  localSendEnabled: boolean, mtaEnabled: boolean): Array<FavoriteDevice> {
  let result: Array<FavoriteDevice> = [];
  for (let i = 0; i < favorites.length; i++) {
    let favorite: FavoriteDevice = favorites[i];
    let mtaSource: boolean = isMtaFavorite(favorite);
    if (mtaSource ? mtaEnabled : localSendEnabled) {
      result.push(favorite);
    }
  }
  return result;
}

/**
 * 「部分传输方式已关闭」提示卡显隐判定（纯函数，可独立测试）：
 * 仅针对 LocalSend / 互传联盟（网页传输默认关闭且面板内自带开启入口，不单独提示）；
 * 至少一个关闭且并非所有方式都关闭，且用户未在本次会话内关闭过该提示时显示。
 */
export function shouldShowPartialProtocolDisabledHint(localSendEnabled: boolean, mtaEnabled: boolean,
  webSendEnabled: boolean, dismissed: boolean): boolean {
  if (dismissed) {
    return false;
  }
  if (localSendEnabled && mtaEnabled) {
    return false;
  }
  // 全部方式关闭由「所有传输方式均已关闭」提示负责
  return localSendEnabled || mtaEnabled || webSendEnabled;
}

/**
 * 「所有传输方式均禁用」提示卡显隐判定（纯函数，可独立测试）：
 * 仅 LocalSend、互传联盟与网页传输总开关都关闭时显示；
 * 此时应用无可用传输路径，提示卡作为常驻恢复指引，不提供关闭入口。
 */
export function shouldShowProtocolDisabledHint(localSendEnabled: boolean, mtaEnabled: boolean,
  webSendEnabled: boolean): boolean {
  return !localSendEnabled && !mtaEnabled && !webSendEnabled;
}

/** 展开后的发送输入：普通文件与文件夹内文件统一成一次 prepare 的入参。 */
interface PreparedSendInputs {
  uris: Array<string>
  manualTextUris: Array<string>
  meta: Map<string, SourceFileMeta>
  fds: Map<string, number>
}

// 发送页签业务状态 + 命令，从 SendContent 抽出。
// 持有服务器状态镜像 + 收藏快照，无需 AppStorage 即可响应式渲染。
@ObservedV2
export class SendViewModel {
  @Trace public stagedFiles: Array<StagedFile> = []
  // 文件夹扫描中：入口置灰并显示加载态
  @Trace public isScanningFolder: boolean = false
  // 最近一次批量/文件夹提示（由视图消费后清除；none 表示无提示）
  @Trace public batchNotice: BatchNoticeKind = BatchNoticeKind.none
  // 提示文案中 %d 的取值（仅 overLimit/softHint/folderTooMany 使用）：
  // 超上限类提示传上限值，softHint 传当前文件总数
  @Trace public batchNoticeCount: number = 0
  // 外部分享被代码上限截断的数量：发送页显示一次防御性提示
  @Trace public shareTruncatedCount: number = 0
  // 系统分享文本因条数/字符上限被截断的数量：发送页独立提示，与文件项上限分开计数
  @Trace public shareTextTruncatedCount: number = 0
  // 文件夹扫描结果缓存：StagedFile.folderScanId → 扫描结果
  private folderScans: Map<string, FolderScanResult> = new Map()
  private folderScanSeq: number = 0
  // 暂存区变化后同步已挂载网页分享的防抖定时器（-1 表示无待处理同步）
  private shareSyncTimer: number = -1
  @Trace public discoveredDevices: Array<DiscoveredDevice> = []
  // 互传发现快照（由 MtaRepository 独立持有，discoveredDevices 不含）：
  // 供收藏面板在线判定与从收藏面板发起互传发送使用
  @Trace public mtaDiscoveredDevices: Array<DiscoveredDevice> = []
  // 按设备类型拆分的展示数据源：局域网（LocalSend）与互传联盟（MTA）各占一组，供设备类型标签分别渲染。
  @Trace public localDeviceItemViewModels: Array<DeviceItemViewModel> = []
  @Trace public mtaDeviceItemViewModels: Array<DeviceItemViewModel> = []
  /** 上次构建设备项时的内容签名（未变则不重建条目对象，避免扫描高频通知反复重绑列表节点） */
  private localItemsSignature: string = ''
  private mtaItemsSignature: string = ''
  // 本机蓝牙开关状态（三态）：确认关闭时才清空/隐藏互传分组，不可确定时保持上一稳定展示态
  @Trace public mtaBluetoothStatus: MtaBluetoothStatus = MtaBluetoothStatus.UNKNOWN
  // 本机蓝牙「上一稳定态」镜像：仅在三态为已开启/确认关闭时更新，不可确定时保持不变，
  // 作为互传分组 gate 与蓝牙未开启提示的判定依据（避免状态不可得被当作关闭而隐藏分组）
  @Trace public mtaBluetoothOn: boolean = true
  // 本机 WLAN 开关状态：互传 P2P 传输依赖 WLAN，关闭时提示可发现但无法传输
  @Trace public mtaWifiOn: boolean = true
  // 显示互传提醒开关：关闭时不显示互传相关的连接警告横幅
  @Trace public mtaConnectionWarnings: boolean = true
  // 协议总开关镜像：关闭时隐藏对应来源设备/收藏并 gate 连接警告（收藏按来源分别跟随本地开关）
  @Trace public localSendEnabled: boolean = true
  @Trace public mtaEnabled: boolean = true
  @Trace public cachedTotalSizeText: string = ''
  @Trace public isCreatingShareLink: boolean = false
  // 暂存元数据补全中：选择大量文件后列表先出现，大小等属性异步补齐，界面显示等待动画
  @Trace public isFillingStagedMeta: boolean = false
  // 服务器状态 + 设置镜像
  @Trace public serverReady: boolean = false
  // stop/start 重启窗口内抑制“服务未启动”横幅，避免一闪而过
  @Trace public serverRestarting: boolean = false
  // 网页服务是否运行：驱动方式区网页图标绿点（服务启动即亮，不要求已挂载文件）
  @Trace public webServiceActive: boolean = false
  // 网页方向允许开关镜像：驱动菜单勾选（勾选表达开关意向，不表达传输中）
  @Trace public webSendAllowed: boolean = true
  @Trace public webReceiveAllowed: boolean = true
  // 刷新按钮旋转角（发送页目标区刷新反馈）
  @Trace public refreshAngle: number = 0
  @Trace public favoriteDevices: Array<FavoriteDevice> = []
  @Trace public isScanning: boolean = false
  // 统一刷新按钮的加载态：覆盖 LocalSend 扫描与 MTA 手动刷新窗口
  @Trace public isRefreshing: boolean = false
  private isMtaRefreshing: boolean = false
  private pendingRefresh: boolean = false
  private refreshStartedMs: number = 0
  private refreshSettleTimer: number = -1
  @Trace public noWifiWarning: boolean = false
  @Trace public allInterfacesDisabled: boolean = false
  private context: common.UIAbilityContext | undefined = undefined
  // 在途发送目标 IP 集合：点击后立即置位、发送收口后清除，弥补注册表会话创建前的空窗
  private inFlightSendIps: Set<string> = new Set()
  // 暂存项大小缓存（uri → 字节数）：异步补全后写入，避免重复系统调用
  private stagedSizeCache: Map<string, number> = new Map()
  // 已补全元数据（大小 / 源修改时间）的暂存 uri：含 stat 失败项，避免对同一文件反复尝试
  private metaFilledUris: Set<string> = new Set()
  // 元数据补全在途链：同一时刻只保留一条，并供发送/分享准备等待其完成
  private metaPrefetchPromise: Promise<void> | undefined = undefined
  // 补全在途期间又有新条目需要补全：本轮结束后自动再补一轮
  private metaPrefetchDirty: boolean = false
  // 图库原图元数据补全在途链：发送/分享准备前需要拿到真实展示名
  private galleryMetaPromise: Promise<void> | undefined = undefined
  // 暂存项已打开的只读句柄：发送、网页挂载、校验和据此 dup，避免同一批文件被反复 open
  private stagedHandles: Map<string, fs.File> = new Map()
  // 网页分享仍引用、暂不能关闭的句柄（同一 uri 可能因重写内容产生多个旧句柄）：
  // 等分享表更新后再关闭，避免原生层读到已关闭的 fd
  private deferredCloseHandles: Map<string, Array<fs.File>> = new Map()
  private favoritesCallback: () => void = () => {
  }
  // 已触发视频缩略图生成的 uri 集合（防重复加载）
  private videoPreviewRequestedUris: Set<string> = new Set()

  init(context: common.UIAbilityContext): void {
    this.context = context;
  }

  // 订阅收藏设备变化（由持有该视图模型的页面宿主在生命周期内调用）。
  subscribeFavorites(): void {
    this.favoritesCallback = () => {
      // 按协议总开关隐藏对应来源的收藏
      this.favoriteDevices = filterFavoritesByProtocolToggles(getFavoritesService().slice(),
        this.localSendEnabled, this.mtaEnabled);
      // 收藏变更（新增/重命名/删除）即时回填附近列表别名，保证两处口径一致
      this.applyFavoriteAliases();
    };
    subscribeFavorites(this.favoritesCallback);
  }

  // 取消订阅收藏设备变化（由持有该视图模型的页面宿主在生命周期内调用）。
  unsubscribeFavorites(): void {
    unsubscribeFavorites(this.favoritesCallback);
  }

  // 检查 URI 是否已在暂存列表中（基于 URI 精确匹配）。
  // Picker 返回的用户文件 URI 是文件的唯一标识，同一文件多次选中 URI 字符串一致，
  // 因此直接比对字符串即可可靠去重。
  private isAlreadyStaged(uri: string): boolean {
    for (let i = 0; i < this.stagedFiles.length; i++) {
      if (this.stagedFiles[i].uri === uri) {
        return true;
      }
    }
    return false;
  }

  // 过滤掉已暂存的文件，返回新增项。
  private filterNewStaged(files: Array<StagedFile>): Array<StagedFile> {
    let result: Array<StagedFile> = [];
    for (let i = 0; i < files.length; i++) {
      if (!this.isAlreadyStaged(files[i].uri)) {
        result.push(files[i]);
      }
    }
    return result;
  }

  /** 关闭发送页外部分享截断提示。 */
  clearShareTruncatedCount(): void {
    this.shareTruncatedCount = 0;
  }

  /** 关闭发送页系统分享文本截断提示。 */
  clearShareTextTruncatedCount(): void {
    this.shareTextTruncatedCount = 0;
  }

  refresh(): void {
    // 失效手动文本条目自检：清除发送文本文件后移除底层文件已消失的条目（先于消费新内容收敛）
    this.pruneMissingStagedTextFiles();
    let pendingJson: string = consumePendingSharedUris();
    if (pendingJson.length > 0) {
      let sharedFiles: Array<StagedFile> = processSharedUris(pendingJson);
      let newFiles: Array<StagedFile> = this.filterNewStaged(sharedFiles);
      if (newFiles.length > 0) {
        // 分享意图带来的条目同样持有临时授权：一并转成持久授权，供后续（过期 / 重启后）访问
        let sharedUris: Array<string> = [];
        for (let i = 0; i < newFiles.length; i++) {
          sharedUris.push(newFiles[i].uri);
        }
        persistPickedUris(sharedUris).catch((): void => {
        });
        // 合并而非替换：保留用户已手动暂存的文件
        for (let i = 0; i < newFiles.length; i++) {
          this.stagedFiles.push(newFiles[i]);
        }
        invalidatePrePreparedItems();
        this.prefetchStagedMeta();
        this.updateTotalSizeCache();
        this.scheduleShareSync();
      }
    }
    let shareTruncated: number = consumePendingSharedTruncatedCount();
    if (shareTruncated > 0) {
      this.shareTruncatedCount += shareTruncated;
    }
    let shareTextTruncated: number = consumePendingSharedTextTruncatedCount();
    if (shareTextTruncated > 0) {
      this.shareTextTruncatedCount += shareTextTruncated;
    }
    // 消费系统分享的文件夹：逐个扫描后以聚合条目暂存（扫描是异步的，失败只提示）
    let pendingFoldersJson: string = consumePendingSharedFolders();
    if (pendingFoldersJson.length > 0) {
      this.stageSharedFolders(pendingFoldersJson).catch((e: Object): void => {
        logger.warn('消费分享文件夹失败：' + String(e));
      });
    }
    // 消费分享的文本/链接数据，写入文件后暂存
    let pendingTextsJson: string = consumePendingSharedTexts();
    if (pendingTextsJson.length > 0) {
      try {
        let parsed: Object = JSON.parse(pendingTextsJson);
        if (Array.isArray(parsed)) {
          let textRecords: Array<Object> = parsed as Array<Object>;
          for (let i = 0; i < textRecords.length; i++) {
            let record: Object = textRecords[i];
            let content: string = readSharedTextField(record, 'content');
            let title: string = readSharedTextField(record, 'title');
            let utd: string = readSharedTextField(record, 'utd');
            // 组合文本内容：超链接类型组合标题+内容，纯文本类型仅用内容
            let text: string = '';
            if (utd === 'general.hyperlink') {
              if (title.length > 0 && content.length > 0) {
                text = title + '\n' + content;
              } else if (content.length > 0) {
                text = content;
              } else if (title.length > 0) {
                text = title;
              }
            } else {
              text = content.length > 0 ? content : title;
            }
            // 跳过空内容（content 和 title 均为空）
            if (text.length === 0) {
              continue;
            }
            // prefix 根据 utd 类型区分：超链接 → 'link_'，其他 → 'share_'
            let prefix: string = utd === 'general.hyperlink' ? 'link_' : 'share_';
            // 失效时机由 stageTextFile 在确有新增时承担（空内容在上一分支已 continue）
            this.stageTextFile(text, prefix);
          }
        }
      } catch (_e) {
        logger.warn('解析待分享文本失败：' + String(_e));
      }
    }
    // .slice() 强制产生新数组引用：V2 状态管理下 @Trace 数组同引用重复赋值不触发 UI 刷新
    // （官方 FAQ faqs-arkui-1011 场景一）；被动 device_found 到达时 mergeDeviceIntoList
    // 仅做元素替换、原始数组引用不变，透传原始引用会使界面不更新。取副本保证每次
    // 通知均可被观测，与下方 favoriteDevices 的既有 .slice() 惯例保持一致。
    this.discoveredDevices = getDiscoveredDevices().slice();
    // 本机蓝牙状态（三态）：仅「已开启」置为 true、「确认关闭」置为 false；
    // 「不可确定」不修改上一稳定态，保证查询异常/中间态时互传分组不被隐藏、不被清空
    let btStatus: MtaBluetoothStatus = getMtaBluetoothStatus();
    this.mtaBluetoothStatus = btStatus;
    if (btStatus === MtaBluetoothStatus.ENABLED) {
      this.mtaBluetoothOn = true;
    } else if (btStatus === MtaBluetoothStatus.DISABLED) {
      this.mtaBluetoothOn = false;
    }
    this.mtaWifiOn = isMtaWifiOn();
    this.mtaConnectionWarnings = isMtaConnectionWarnings();
    // 协议总开关镜像：驱动来源设备/收藏过滤与连接警告 gate
    this.localSendEnabled = getLocalSendEnabled();
    this.mtaEnabled = getMtaEnabled();
    // 合并 LocalSend（discoveredDevices）与 MTA（由 MtaRepository 独立持有，discoveredDevices 不含）
    // 为统一设备集，再按来源协议拆分为局域网/互传两组展示数据源。
    let mtaDiscovered: Array<DiscoveredDevice> = [];
    if (this.mtaBluetoothOn && this.mtaEnabled) {
      mtaDiscovered = getMtaDiscoveredDevices();
    }
    this.mtaDiscoveredDevices = mtaDiscovered.slice();
    let allDevices: Array<DiscoveredDevice> = [];
    for (let i = 0; i < this.discoveredDevices.length; i++) {
      allDevices.push(this.discoveredDevices[i]);
    }
    for (let i = 0; i < mtaDiscovered.length; i++) {
      allDevices.push(mtaDiscovered[i]);
    }
    let partition: DeviceTypePartition = partitionDevicesByType(allDevices);
    // 协议总开关关闭时隐藏对应来源设备（LocalSend=局域网组，MTA=互传组）
    let visible: DeviceTypePartition = filterDevicesByProtocolToggles(partition,
      this.localSendEnabled, this.mtaEnabled);
    // 仅在「展示/发送所需内容」变化时重建条目对象：扫描期间 RSSI 等非展示字段以约 10Hz 触发通知，
    // 每次通知都新建条目对象会让 Repeat 反复重绑节点，Image 异步加载下偶发一帧错配（图标抖动）。
    // 签名不变即保持既有条目对象与数组引用，Repeat 不重绑。
    // 演示虚拟设备常驻合并（仅演示分支存在）：各来源真实设备之后追加，排序置后（真实设备优先）；
    // 演示设备为常量，纳入签名后即使真实设备为空也能建立。
    let localSource: Array<DiscoveredDevice> = [];
    for (let i = 0; i < visible.local.length; i++) {
      localSource.push(visible.local[i]);
    }
    let demoLocal = getDemoDevices('localsend');
    for (let i = 0; i < demoLocal.length; i++) {
      localSource.push(demoLocal[i]);
    }
    let localSignature = this.buildLocalItemsSignature(localSource);
    if (localSignature !== this.localItemsSignature) {
      this.localItemsSignature = localSignature;
      let localViewModels: Array<DeviceItemViewModel> = [];
      for (let i = 0; i < localSource.length; i++) {
        localViewModels.push(new DeviceItemViewModel(localSource[i]));
      }
      this.localDeviceItemViewModels = localViewModels;
    }
    let mtaSource: Array<DiscoveredDevice> = [];
    for (let i = 0; i < visible.mta.length; i++) {
      mtaSource.push(visible.mta[i]);
    }
    // 演示 MTA 设备不受蓝牙开关门控（常驻可见）
    let demoMta = getDemoDevices('mta');
    for (let i = 0; i < demoMta.length; i++) {
      mtaSource.push(demoMta[i]);
    }
    let mtaSignature = this.buildMtaItemsSignature(mtaSource);
    if (mtaSignature !== this.mtaItemsSignature) {
      this.mtaItemsSignature = mtaSignature;
      let mtaViewModels: Array<DeviceItemViewModel> = [];
      for (let i = 0; i < mtaSource.length; i++) {
        mtaViewModels.push(new DeviceItemViewModel(mtaSource[i]));
      }
      this.mtaDeviceItemViewModels = mtaViewModels;
    }
    // 互传发现扫描的启停由页面可见性驱动（MainTabFloating），数据刷新不再拉起扫描
    this.isScanning = isScanningStatus();
    this.serverReady = isServerRunning();
    this.serverRestarting = isServerRestarting();
    this.noWifiWarning = getNoWifiWarning();
    this.allInterfacesDisabled = getAllInterfacesDisabled();
    // 网页方向允许开关镜像：驱动菜单勾选（勾选表达开关意向，不表达传输中）
    this.webSendAllowed = getWebSendAllowed();
    this.webReceiveAllowed = getWebReceiveAllowed();
    // 网页服务运行态（独立服务，地址存在即已启动）：只读镜像，用于方式区图标绿点
    let webServiceWasActive: boolean = this.webServiceActive;
    this.webServiceActive = getShareLink().length > 0;
    // 服务从停止变为运行时，若已有暂存文件但尚未挂载，自动补一次分享表同步，
    // 避免首次从网页查看时还要等进入网页面板才挂载
    if (!webServiceWasActive && this.webServiceActive &&
      !hasSharedFiles() && this.stagedFiles.length > 0) {
      this.scheduleShareSync();
    }
    // 按协议总开关隐藏对应来源的收藏
    this.favoriteDevices = filterFavoritesByProtocolToggles(getFavoritesService().slice(),
      this.localSendEnabled, this.mtaEnabled);
    // 收藏自定义别名回填附近列表（与面板口径一致）
    this.applyFavoriteAliases();
    // 统一刷新状态：MTA 手动刷新窗口随仓储变更通知同步，两个来源都结束后恢复按钮
    this.isMtaRefreshing = isMtaManualRefreshInFlight();
    this.tryFinishRefresh();
  }

  /** 局域网设备项内容签名：覆盖列表展示与发起发送所需字段（不含 RSSI 等非展示字段） */
  private buildLocalItemsSignature(devices: Array<DiscoveredDevice>): string {
    let parts: Array<string> = [];
    for (let i = 0; i < devices.length; i++) {
      let d = devices[i];
      // protocol 参与签名：对端切换协议后若签名不变，条目对象不会重建，发送会继续用旧协议
      parts.push(`${d.fingerprint}|${d.alias}|${this.favoriteAliasFor(favoriteKeyOf(d))}|${d.ip}` +
        `|${d.port}|${d.protocol}|${d.deviceModel}|${d.deviceType}|${d.version}`);
    }
    return parts.join('\n');
  }

  /** 互传设备项内容签名：覆盖身份、品牌与发起发送所需字段（不含 RSSI 等非展示字段） */
  private buildMtaItemsSignature(devices: Array<DiscoveredDevice>): string {
    let parts: Array<string> = [];
    for (let i = 0; i < devices.length; i++) {
      let d = devices[i];
      let senderId = d.mtaSenderIdHex !== undefined ? d.mtaSenderIdHex : '';
      let bleAddress = d.mtaBleAddress !== undefined ? d.mtaBleAddress : d.fingerprint;
      let brandId = d.mtaBrandId !== undefined ? d.mtaBrandId : -1;
      let brandName = d.mtaBrandName !== undefined ? d.mtaBrandName : '';
      let is5Ghz = d.mtaIs5Ghz !== undefined && d.mtaIs5Ghz;
      parts.push(`${senderId}|${bleAddress}|${d.alias}|${brandId}|${brandName}|${is5Ghz}|${d.protocol}` +
        `|${this.favoriteAliasFor(favoriteKeyOf(d))}`);
    }
    return parts.join('\n');
  }

  /**
   * 收藏自定义别名回填：为附近列表条目写入其收藏的自定义别名，使面板与附近列表对同一设备
   * 显示一致；未收藏或无自定义别名时清空覆盖，回退设备广播别名。
   */
  private applyFavoriteAliases(): void {
    for (let i = 0; i < this.localDeviceItemViewModels.length; i++) {
      let item: DeviceItemViewModel = this.localDeviceItemViewModels[i];
      item.aliasOverride = this.favoriteAliasFor(favoriteKeyOf(item.item));
    }
    for (let i = 0; i < this.mtaDeviceItemViewModels.length; i++) {
      let item: DeviceItemViewModel = this.mtaDeviceItemViewModels[i];
      item.aliasOverride = this.favoriteAliasFor(favoriteKeyOf(item.item));
    }
  }

  /** 该设备收藏的自定义别名（未收藏或未设置自定义别名时返回空串）。 */
  private favoriteAliasFor(favoriteKey: string): string {
    for (let i = 0; i < this.favoriteDevices.length; i++) {
      let favorite: FavoriteDevice = this.favoriteDevices[i];
      if (favorite.fingerprint === favoriteKey) {
        // 仅自定义别名参与覆盖，避免收藏记录中的广播别名滞后于实时发现
        return favorite.customAlias ? favorite.alias : '';
      }
    }
    return '';
  }

  /**
   * 目标区某来源键的设备项数据源（响应式：来源注册表描述符 key → ViewModel 设备项数组）。
   * 目标区据此渲染设备网格，保证设备发现刷新能驱动 Repeat/Grid 重渲染；
   * 未接入映射的来源返回空数组，由调用方回退到注册表的发现数据源。
   */
  deviceItemsForSource(sourceKey: string): Array<DeviceItemViewModel> {
    if (sourceKey === SOURCE_KEY_LOCAL_SEND) {
      return this.localDeviceItemViewModels;
    }
    if (sourceKey === SOURCE_KEY_MTA) {
      return this.mtaDeviceItemViewModels;
    }
    return [];
  }

  /**
   * 失效手动文本条目自检：清空发送文本目录（或条目文件被外部移除）后，移除暂存列表中
   * 底层文件已不存在的手动文本条目，避免残留「点发送必然失败」的失效条目；
   * 文件选择器等外部来源条目不在此列。确有移除时失效预准备结果并刷新总大小统计。
   */
  private pruneMissingStagedTextFiles(): void {
    let kept: Array<StagedFile> = pruneMissingManualTextFiles(this.stagedFiles,
      (uri: string): boolean => this.stagedFileExists(uri));
    if (kept.length === this.stagedFiles.length) {
      return;
    }
    // 被移除条目的 stat 缓存项随之作废，避免缓存键累积
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let uri: string = this.stagedFiles[i].uri;
      let retained: boolean = false;
      for (let j = 0; j < kept.length; j++) {
        if (kept[j].uri === uri) {
          retained = true;
          break;
        }
      }
      if (!retained) {
        this.stagedSizeCache.delete(uri);
        this.metaFilledUris.delete(uri);
        this.closeStagedHandle(uri);
      }
    }
    this.stagedFiles = kept;
    this.scheduleShareSync();
    invalidatePrePreparedItems();
    this.updateTotalSizeCache();
  }

  /** 判定暂存项 uri 对应文件是否存在（访问异常按不存在处理）。 */
  private stagedFileExists(uri: string): boolean {
    let file: fs.File | undefined = undefined;
    try {
      file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      return fs.statSync(file.fd).isFile();
    } catch (_e) {
      try {
        return fs.accessSync(uri);
      } catch (_fallbackErr) {
        return false;
      }
    } finally {
      if (file !== undefined) {
        try {
          fs.closeSync(file);
        } catch (_closeErr) {
        }
      }
    }
  }

  /** 暂存项大小文案：元数据尚未补全时显示占位，避免误显示为 0 B。 */
  getStagedFileSizeText(index: number): string {
    let staged: StagedFile | undefined = this.stagedFiles[index];
    if (staged === undefined) {
      return '—';
    }
    let size: number | undefined = staged.displaySize !== undefined ? staged.displaySize : staged.size;
    if (size === undefined) {
      return '—';
    }
    return formatSizeDetailed(size);
  }

  /**
   * 选择器返回后先让出一次事件循环，让系统 Picker 窗口完成关闭动画，
   * 再处理数百个 URI 的去重/暂存；否则主线程在 Picker 退场期间继续工作，
   * 用户会感觉 Picker 停在原地没有响应。
   */
  private enqueuePickedUris(uris: Array<string>, source: string, galleryOriginal: boolean = false,
    badgeStates: Array<photoAccessHelper.MovingPhotoBadgeStateType> | undefined = undefined): void {
    setTimeout((): void => {
      let startMs: number = Date.now();
      if (this.acceptFileCount(countNewStagedUris(uris, this.stagedFiles))) {
        this.stageUris(uris);
        this.markLivePhotoByBadgeStates(uris, badgeStates);
        if (galleryOriginal) {
          // 原图 URI 末段仍可能是选择器的兼容文件名；用媒体库元数据覆盖展示名与大小。
          this.galleryMetaPromise = this.enrichGalleryOriginalMeta(uris, true).catch((error: Error): void => {
            logger.warn('图库原图元数据补全失败：' + String(error));
          });
        } else if (badgeStates === undefined || badgeStates.length < uris.length) {
          // 徽标状态缺失时才回退媒体库 subtype 查询，避免普通图片逐张查询。
          this.galleryMetaPromise = this.enrichGalleryOriginalMeta(uris, false).catch((error: Error): void => {
            logger.warn('图库元数据读取失败：' + String(error));
          });
        }
      }
      logger.debug(source + '结果暂存耗时=' + (Date.now() - startMs) + 'ms 数量=' + uris.length);
    }, 0);
  }

  async pickFiles(defaultDirectoryUri: string = ''): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    let documentPicker = new picker.DocumentViewPicker(this.context);
    let options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = MAX_PICK_SELECT_NUMBER;
    if (defaultDirectoryUri.length > 0) {
      // 仅作为选择器起始位置，不改变用户的默认目录设置
      options.defaultFilePathUri = defaultDirectoryUri;
    }
    try {
      let startMs: number = Date.now();
      let uris: Array<string> = await documentPicker.select(options);
      logger.debug('文件选择器返回耗时=' + (Date.now() - startMs) + 'ms 数量=' + uris.length);
      this.enqueuePickedUris(uris, '文件选择器');
    } catch (e) {
      logger.warn('选择文件失败：' + JSON.stringify(e));
    }
  }

  /** 「下载」入口：文件选择器直接定位到 Download 目录。 */
  async pickDownload(): Promise<void> {
    // “下载”入口的起始目录：DocumentViewPicker 以此目录打开，选择其中的文件
    await this.pickFiles(USER_DOWNLOAD_URI);
  }

  private setBatchNotice(kind: BatchNoticeKind, count: number = 0): void {
    this.batchNoticeCount = count;
    this.batchNotice = kind;
  }

  /** 批量上限检查；超过软阈值只提示，不阻断。 */
  private acceptFileCount(count: number): boolean {
    let total: number = this.stagedFileCount() + count;
    if (isOverBatchLimit(total)) {
      // 超限文案展示单次上限，而不是本次尝试发送的总数
      this.setBatchNotice(BatchNoticeKind.overLimit, MAX_BATCH_FILES);
      return false;
    }
    if (needsCompressHint(total)) {
      this.setBatchNotice(BatchNoticeKind.softHint, total);
    }
    return true;
  }

  // 图片与视频选择：图库选择器不设 MIMEType 即同时展示图片与视频（可混选）。
  // 使用 Media Library Kit 的 photoAccessHelper（@ohos.file.picker 的 PhotoViewPicker 自 API 12 起废弃）
  async pickMedia(): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    let sendOriginal: boolean = isSendOriginal();
    let photoPicker = new photoAccessHelper.PhotoViewPicker();
    let options = new photoAccessHelper.PhotoSelectOptions();
    options.maxSelectNumber = MAX_PICK_SELECT_NUMBER;
    // 让选择器返回动态照片徽标状态：即使原图未勾选、资产被转换为兼容图，
    // 也能在暂存列表显示动态照片标签（API 22+）。
    if (deviceInfo.sdkApiVersion >= MOVING_PHOTO_BADGE_MIN_API &&
      deviceInfo.apiAvailable(MOVING_PHOTO_BADGE_MIN_API)) {
      options.isMovingPhotoBadgeShown = true;
    }
    // 「发送原图」开关决定选择器是否提供原图选项及兼容能力声明：
    // 版本分支、能力字段与官方运行时兼容判断统一由 applyGalleryCompatibleOptions 配置。
    applyGalleryCompatibleOptions(options, {
      sdkApiVersion: deviceInfo.sdkApiVersion,
      sendOriginal: sendOriginal
    });
    try {
      let startMs: number = Date.now();
      let result = await photoPicker.select(options);
      let uris: Array<string> = result.photoUris;
      let badgeStates: Array<photoAccessHelper.MovingPhotoBadgeStateType> | undefined = undefined;
      if (deviceInfo.sdkApiVersion >= MOVING_PHOTO_BADGE_MIN_API &&
        deviceInfo.apiAvailable(MOVING_PHOTO_BADGE_MIN_API)) {
        badgeStates = result.movingPhotoBadgeStates;
      }
      logger.debug('图库选择器返回耗时=' + (Date.now() - startMs) + 'ms 数量=' + uris.length +
        ' 原图=' + result.isOriginalPhoto + ' 设置=' + sendOriginal);
      // 开关开启时 URI 末段可能仍是选择器的兼容文件名，暂存后按媒体库元数据补全展示名与大小。
      this.enqueuePickedUris(uris, '图库选择器', sendOriginal, badgeStates);
    } catch (e) {
      logger.warn('选择图片或视频失败：' + JSON.stringify(e));
    }
  }

  /** 设备是否支持文件夹选择（入口始终展示，仅点击时据此拦截并提示）。 */
  isFolderPickSupported(): boolean {
    return isFolderSelectionSupported();
  }

  /** 是否包含文件夹批次（MTA 守卫/网页路径共用）。 */
  hasFolderBatch(): boolean {
    for (let i = 0; i < this.stagedFiles.length; i++) {
      if (this.stagedFiles[i].isFolder === true) {
        return true;
      }
    }
    return false;
  }

  /** 暂存内容折算后的文件总数：文件夹按扫描到的文件数计。 */
  stagedFileCount(): number {
    let count: number = 0;
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let staged: StagedFile = this.stagedFiles[i];
      if (staged.isFolder === true) {
        count += staged.folderFileCount !== undefined ? staged.folderFileCount : 0;
      } else {
        count += 1;
      }
    }
    return count;
  }

  /** 暂存内容中的文件夹条目数（一条聚合文件夹算一个）。 */
  stagedFolderCount(): number {
    let count: number = 0;
    for (let i = 0; i < this.stagedFiles.length; i++) {
      if (this.stagedFiles[i].isFolder === true) {
        count += 1;
      }
    }
    return count;
  }

  /**
   * 选择并扫描一个文件夹；成功后以单个聚合条目进入暂存列表。
   * 扫描/上限失败只记录提示，不产生部分暂存。
   */
  async pickFolder(): Promise<void> {
    if (this.context === undefined || this.isScanningFolder) {
      return;
    }
    if (!this.isFolderPickSupported()) {
      this.setBatchNotice(BatchNoticeKind.unsupported);
      return;
    }
    this.isScanningFolder = true;
    try {
      let picked: FolderScanPickResult = await pickAndScanFolder(this.context);
      if (picked.status === FolderScanStatus.success && picked.result !== undefined) {
        this.stageFolderResult(picked.result);
      } else if (picked.status === FolderScanStatus.empty) {
        this.setBatchNotice(BatchNoticeKind.emptyFolder);
      } else if (picked.status === FolderScanStatus.tooMany) {
        this.setBatchNotice(BatchNoticeKind.folderTooMany, MAX_BATCH_FILES);
      } else if (picked.status === FolderScanStatus.unsupported) {
        this.setBatchNotice(BatchNoticeKind.unsupported);
      } else if (picked.status === FolderScanStatus.failed) {
        this.setBatchNotice(BatchNoticeKind.scanFailed);
      }
    } finally {
      this.isScanningFolder = false;
    }
  }

  /** 消费系统分享的文件夹 URI：扫描成功则以聚合条目暂存。 */
  private async stageSharedFolders(json: string): Promise<void> {
    let parsed: Object = JSON.parse(json);
    if (!Array.isArray(parsed)) {
      return;
    }
    await this.stageFolderUris(parsed as Array<string>);
  }

  /**
   * 消费文件夹 URI（拖入或系统分享）：逐个扫描，成功则以聚合条目暂存；
   * 已暂存的同一目录跳过，扫描为空/超限/失败经既有批量提示通道反馈。
   */
  private async stageFolderUris(folderUris: Array<string>): Promise<void> {
    for (let i = 0; i < folderUris.length; i++) {
      let uri: string = folderUris[i];
      if (uri.length === 0 || this.isAlreadyStaged(uri)) {
        continue;
      }
      let picked: FolderScanPickResult = await scanFolderUri(uri);
      if (picked.status === FolderScanStatus.success && picked.result !== undefined) {
        this.stageFolderResult(picked.result);
      } else if (picked.status === FolderScanStatus.tooMany) {
        this.setBatchNotice(BatchNoticeKind.folderTooMany, MAX_BATCH_FILES);
      } else if (picked.status === FolderScanStatus.failed) {
        this.setBatchNotice(BatchNoticeKind.scanFailed);
      } else if (picked.status === FolderScanStatus.empty) {
        this.setBatchNotice(BatchNoticeKind.emptyFolder);
      }
    }
  }

  private stageFolderResult(result: FolderScanResult): void {
    if (this.isAlreadyStaged(result.rootUri)) {
      return;
    }
    if (isOverBatchLimit(this.stagedFileCount() + result.entries.length)) {
      this.setBatchNotice(BatchNoticeKind.overLimit, MAX_BATCH_FILES);
      return;
    }
    this.folderScanSeq++;
    let scanId: string = 'folder_' + this.folderScanSeq + '_' + Date.now();
    this.folderScans.set(scanId, result);
    let staged: StagedFile = {
      uri: result.rootUri,
      fileName: result.rootName,
      fileType: 'folder',
      isImage: false,
      isFolder: true,
      folderFileCount: result.entries.length,
      folderTotalBytes: result.totalBytes,
      folderScanId: scanId,
      size: result.totalBytes
    };
    this.stagedFiles.push(staged);
    this.metaFilledUris.add(result.rootUri);
    this.stagedSizeCache.set(result.rootUri, result.totalBytes);
    invalidatePrePreparedItems();
    this.updateTotalSizeCache();
    this.scheduleShareSync();
    if (result.skipped > 0) {
      logger.warn('文件夹扫描跳过 ' + result.skipped + ' 个文件');
    }
  }

  private folderScanOf(staged: StagedFile): FolderScanResult | undefined {
    let scanId: string | undefined = staged.folderScanId;
    if (scanId === undefined) {
      return undefined;
    }
    return this.folderScans.get(scanId);
  }

  private dropFolderScan(staged: StagedFile): void {
    if (staged.folderScanId !== undefined) {
      this.folderScans.delete(staged.folderScanId);
    }
  }

  // 文本为空时返回 false（调用方显示空内容 Toast）。
  handlePasteData(text: string): boolean {
    if (text.length === 0) {
      return false;
    }
    this.stageTextFile(text, 'clipboard_');
    return true;
  }

  // 拖拽内容入口：解析结果 → 暂存列表（内部复用 stageUris / stageFolderUris / stageTextFile，不复制实现）。
  // uris 非空 → 按扩展名判定图片走 stageUris；folders 逐项异步扫描后以单个聚合条目暂存
  // （与文件夹选择、系统分享同源）；texts 逐条以 drop_ 前缀走 stageTextFile
  // （空内容跳过、内容与既有文本条目重复则静默跳过）。
  // 返回 true 表示至少新增一条文件/文本暂存；文件夹扫描异步进行，新增与否在扫描完成后体现
  // （供视图决定 Toast 与拖拽结果）。
  applyDroppedContent(result: DragDropParseResult): boolean {
    let added: boolean = false;
    if (result.uris.length > 0) {
      let beforeCount: number = this.stagedFiles.length;
      this.stageUris(result.uris);
      if (this.stagedFiles.length > beforeCount) {
        added = true;
      }
    }
    if (result.folders.length > 0) {
      // 目录遍历与逐文件 stat 耗时可能较长：放下后异步扫描，结果经既有批量提示通道反馈
      this.stageFolderUris(result.folders).catch((e: Error) => {
        logger.warn('拖入文件夹扫描异常：' + String(e));
      });
    }
    for (let i = 0; i < result.texts.length; i++) {
      let item = result.texts[i];
      if (item.content.length === 0) {
        continue;
      }
      // 文本条目由 stageTextFile 新建沙箱文件承载、URI 每次拖入均不同，无法按 URI 去重，
      // 故按内容精确匹配：已存在相同内容时静默跳过（不新增条目、不提示）
      if (this.isTextContentStaged(item.content)) {
        logger.debug('拖入文本已跳过（内容重复）：isLink=' + item.isLink);
        continue;
      }
      let beforeCount: number = this.stagedFiles.length;
      this.stageTextFile(item.content, 'drop_');
      if (this.stagedFiles.length > beforeCount) {
        added = true;
      }
      // isLink 仅用于来源追溯日志（拖入的超链接以组合文本暂存，行为与纯文本一致）
      logger.debug('拖入文本已暂存：isLink=' + item.isLink + ' prefix=drop_');
    }
    return added;
  }

  // 判定暂存列表中是否已存在内容完全相同的文本条目（仅比较写入沙箱的文本条目）。
  // 文本条目 URI 指向自建文件，需读取内容逐条精确比较；读取失败（文件缺失等）视为未命中。
  private isTextContentStaged(content: string): boolean {
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let staged: StagedFile = this.stagedFiles[i];
      if (staged.isManualText !== true) {
        continue;
      }
      let existing: string = '';
      try {
        existing = fs.readTextSync(staged.uri);
      } catch (_e) {
        continue;
      }
      if (existing === content) {
        return true;
      }
    }
    return false;
  }

  // 会话标志：应用进程内是否已弹过拖入可靠性提示（进程重启后重置）
  private static dropReliabilityHintShown: boolean = false;

  // 判定是否需要弹出拖入可靠性提示：仅移动端（非 2in1，电脑上直接拖拽不涉及中转站）、
  // 本次拖入含文件或文件夹类记录（文本已写入沙箱、不受来源关闭影响）、且本会话尚未提示过；
  // 命中时置位会话标志（保证同一会话仅弹一次），返回是否需要弹窗。
  shouldShowDropReliabilityHint(hasFileRecords: boolean): boolean {
    if (!hasFileRecords) {
      return false;
    }
    if (deviceInfo.deviceType === '2in1') {
      return false;
    }
    if (SendViewModel.dropReliabilityHintShown) {
      return false;
    }
    SendViewModel.dropReliabilityHintShown = true;
    return true;
  }

  // 文本消息的列表标题：取正文并把换行折叠为空格，供暂存列表直接展示
  private textPreviewOf(text: string): string {
    return text.replace(/\r\n|\r|\n/g, ' ').trim();
  }

  stageTextFile(text: string, prefix: string): void {
    if (this.context === undefined) {
      return;
    }
    // 手动文本写入「发送文本」统一目录（应用私有持久目录，filesDir/text_send/）：
    // 写入与「清空任务历史」的清空共用同一路径来源（见 SendRepository.sendTextDir）；
    // 未发起发送的文本在移出暂存/清空暂存时仍按既有规则删除（见 deleteStagedTextFile）
    let sendDir: string = sendTextDir();
    if (sendDir.length === 0) {
      return;
    }
    try {
      fs.mkdirSync(sendDir);
    } catch (_e) {
    }
    let fileName: string = prefix + Date.now() + '.txt';
    let filePath: string = sendDir + fileName;
    // 同毫秒内多次暂存会命中同一文件名（后写覆盖先写造成内容串扰），冲突时追加序号改名
    if (fs.accessSync(filePath, fs.AccessModeType.EXIST)) {
      let seq: number = 1;
      do {
        fileName = prefix + Date.now() + '_' + seq + '.txt';
        filePath = sendDir + fileName;
        seq++;
      } while (fs.accessSync(filePath, fs.AccessModeType.EXIST));
    }
    let file: fs.File = fs.openSync(filePath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY);
    try {
      fs.writeSync(file.fd, text);
    } finally {
      fs.closeSync(file);
    }
    let staged: StagedFile = {
      uri: filePath,
      fileName: fileName,
      fileType: 'text/plain',
      isImage: false,
      isManualText: true,
      textPreview: this.textPreviewOf(text)
    };
    this.stagedFiles.push(staged);
    // 暂存列表新增条目后，既有预准备结果不再对应当前内容，须失效，
    // 否则下次发送会复用旧条目（内容静默丢失）
    invalidatePrePreparedItems();
    this.prefetchStagedMeta();
    this.updateTotalSizeCache();
    this.scheduleShareSync();
  }

  // 编辑文本消息：覆盖写原文件（WRITE_ONLY | CREATE | TRUNC），不改变条目身份与持久化语义——
  // uri/fileName/fileType/isManualText/persisted 等字段全部保持不变，仅更新文件承载的文本内容；
  // 已随某次发送发起的条目（persisted）编辑后其底层文件仍不随暂存列表清理删除。
  // 内容变化后使预准备结果失效，并删除该条目的大小缓存、刷新暂存总大小统计。
  updateStagedTextFile(index: number, newText: string): void {
    let staged: StagedFile | undefined = this.stagedFiles[index];
    if (staged === undefined || staged.isManualText !== true) {
      return;
    }
    try {
      let file: fs.File = fs.openSync(staged.uri,
        fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, newText);
      } finally {
        fs.closeSync(file);
      }
    } catch (_e) {
      return;
    }
    // 列表标题跟随正文变化：重建条目对象并替换数组引用，驱动列表刷新
    let updated: Array<StagedFile> = this.stagedFiles.slice();
    updated[index] = {
      uri: staged.uri,
      fileName: staged.fileName,
      fileType: staged.fileType,
      isImage: staged.isImage,
      isManualText: true,
      persisted: staged.persisted,
      lastModified: staged.lastModified,
      size: staged.size,
      previewPixelMap: staged.previewPixelMap,
      textPreview: this.textPreviewOf(newText)
    };
    this.stagedFiles = updated;
    // 文件内容已变化：既有预准备结果不再对应当前内容，须失效（与 stageTextFile 的失效时机一致）
    invalidatePrePreparedItems();
    // 该条目字节大小已随内容变化：作废旧的大小与元数据标记，由异步补全重新读取
    this.stagedSizeCache.delete(staged.uri);
    this.metaFilledUris.delete(staged.uri);
    this.closeStagedHandle(staged.uri);
    this.prefetchStagedMeta();
    this.updateTotalSizeCache();
    this.scheduleShareSync();
  }

  // 手动文本暂存项的 uri 指向 text_send/ 下的自建文件，移出/清空暂存列表时
  // 同步删除底层文件；但已随发送发起的条目（persisted）其文件是发送产物的本地副本，
  // 不随暂存列表清理删除。picker URI 非本应用所有，不处理；文件已不存在时静默忽略。
  private deleteStagedTextFile(staged: StagedFile): void {
    if (staged.isManualText !== true || staged.persisted === true) {
      return;
    }
    try {
      fs.unlinkSync(staged.uri);
    } catch (_e) {
    }
  }

  /** 标记手输文本条目为「已发起发送」：其落盘文件此后不随暂存列表清理删除。 */
  private markManualTextPersisted(): void {
    for (let i = 0; i < this.stagedFiles.length; i++) {
      if (this.stagedFiles[i].isManualText === true) {
        this.stagedFiles[i].persisted = true;
      }
    }
  }

  // 释放暂存条目携带的缩略图显存（被丢弃条目不再展示，需主动释放）
  private releaseStagedPreview(staged: StagedFile): void {
    let preview = staged.previewPixelMap;
    if (preview !== undefined) {
      try {
        preview.release();
      } catch (_e) {
      }
    }
  }

  removeStagedFile(index: number): void {
    let removed: StagedFile | undefined = this.stagedFiles[index];
    if (removed !== undefined) {
      this.deleteStagedTextFile(removed);
      this.releaseStagedPreview(removed);
      // 被移除条目的在途解码已过期，通知丢弃（仅匹配该来源时生效）
      cancelVideoThumbnail(removed.uri);
      this.stagedSizeCache.delete(removed.uri);
      this.metaFilledUris.delete(removed.uri);
      this.dropFolderScan(removed);
      this.closeStagedHandle(removed.uri);
      // 释放缩略图请求标记：同一文件再次被选中时（URI 稳定）需重新生成缩略图
      this.videoPreviewRequestedUris.delete(removed.uri);
    }
    let updated: Array<StagedFile> = [];
    for (let i = 0; i < this.stagedFiles.length; i++) {
      if (i !== index) {
        updated.push(this.stagedFiles[i]);
      }
    }
    this.stagedFiles = updated;
    this.scheduleShareSync();
    // 文件列表变化，清空预准备缓存
    invalidatePrePreparedItems();
    // 当所有文件被移除时，清除会话状态
    if (updated.length === 0) {
      clearAllSendSessions();
    }
    this.updateTotalSizeCache();
  }

  // 视频暂存项的缩略图懒加载（fire-and-forget）。
  // 生成成功后原地写入缩略图字段并替换数组引用，配合列表 key 含就绪标记实现界面刷新；
  // 文件不可用/解码失败时静默回退类型图标。
  // 由竖向列表条目的 onAppear 触发；缩略图未就绪的条目先显示视频类型图标。
  async loadVideoPreview(index: number): Promise<void> {
    let src = this.stagedFiles[index];
    if (src === undefined) {
      return;
    }
    if (!src.fileType.startsWith('video/')) {
      return;
    }
    if (src.previewPixelMap !== undefined || this.videoPreviewRequestedUris.has(src.uri)) {
      return;
    }
    this.videoPreviewRequestedUris.add(src.uri);
    let pixelMap = await generateVideoThumbnail(src.uri, 96, 96);
    if (pixelMap === undefined) {
      // 取消或解码失败均回退图标，并释放请求标记以便下次出现时重试
      this.videoPreviewRequestedUris.delete(src.uri);
      logger.warn('生成失败，回退类型图标 uri=' + src.uri);
      return;
    }
    // await 期间暂存列表可能已被删除/清空（条目前移），按 uri 重新定位
    // 目标条目，避免按过期 index 写回造成缩略图错位
    let currentIndex: number = -1;
    let updated: Array<StagedFile> = this.stagedFiles.slice();
    for (let i = 0; i < updated.length; i++) {
      if (updated[i].uri === src.uri) {
        currentIndex = i;
        break;
      }
    }
    if (currentIndex < 0) {
      // 条目已删：已解码帧无处写回，直接释放避免泄漏
      try {
        pixelMap.release();
      } catch (_e) {
      }
      return;
    }
    let base: StagedFile = updated[currentIndex];
    if (base.previewPixelMap !== undefined) {
      // 等待期间已由其他请求写入缩略图：释放本次结果，避免覆盖时旧帧显存泄漏
      try {
        pixelMap.release();
      } catch (_e) {
      }
      return;
    }
    // 原地更新字段后替换数组引用，保留 await 期间媒体库补全写入的展示名/大小/动态照片标记等字段
    base.previewPixelMap = pixelMap;
    this.stagedFiles = updated;
  }

  clearStagedFiles(): void {
    for (let i = 0; i < this.stagedFiles.length; i++) {
      this.deleteStagedTextFile(this.stagedFiles[i]);
      this.releaseStagedPreview(this.stagedFiles[i]);
      this.dropFolderScan(this.stagedFiles[i]);
    }
    // 清空时全部解码过期，无条件取消在途解码
    cancelVideoThumbnail();
    this.stagedFiles = [];
    this.scheduleShareSync();
    this.stagedSizeCache.clear();
    this.metaFilledUris.clear();
    let handledUris: Array<string> = [];
    this.stagedHandles.forEach((_handle: fs.File, uri: string): void => {
      handledUris.push(uri);
    });
    for (let i = 0; i < handledUris.length; i++) {
      this.closeStagedHandle(handledUris[i]);
    }
    this.videoPreviewRequestedUris.clear();
    invalidatePrePreparedItems();
    // 仅在无在途发送/网页分享时删除生成文件；否则保留给仍在读取的发送使用
    let canDeleteLiveCache: boolean = this.inFlightSendIps.size === 0 &&
      !isMtaSendSessionActive() && !hasSharedFiles();
    clearLivePhotoPrepareCache(canDeleteLiveCache);
    if (canDeleteLiveCache && this.context !== undefined) {
      cleanLivePhotoSendCache(this.context);
    }
    clearAllSendSessions();
    this.cachedTotalSizeText = '';
  }

  updateTotalSizeCache(): void {
    let totalBytes = this.sumCachedStagedSize();
    this.cachedTotalSizeText = totalBytes === 0 ? '' : formatSizeDetailed(totalBytes);
  }

  getTotalSizeText(): string {
    return this.cachedTotalSizeText;
  }

  /** 暂存内容总字节数（大文件提示阈值判定）：以异步补全的大小缓存为主。
   *  补全尚未完成时（如选完立即发送）仅为缺项补一次同步 stat——正常路径不会有缺项，
   *  而阈值判断不能建立在可能不完整的总量上；发送链路各自读取真实文件，不依赖该值。 */
  getStagedTotalBytes(): number {
    let total: number = this.sumCachedStagedSize();
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let uri: string = this.stagedFiles[i].uri;
      if (this.stagedSizeCache.has(uri)) {
        continue;
      }
      let size: number | undefined = this.statSizeSync(uri);
      if (size !== undefined) {
        this.stagedSizeCache.set(uri, size);
        total = total + size;
      }
    }
    return total;
  }

  // 同步读取文件大小（仅用于补全未完成时的兜底统计）：fd 模式兼容 picker URI
  private statSizeSync(uri: string): number | undefined {
    let file: fs.File | undefined = undefined;
    try {
      file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      return fs.statSync(file.fd).size;
    } catch (_e) {
      return undefined;
    } finally {
      if (file !== undefined) {
        try {
          fs.closeSync(file);
        } catch (_closeErr) {
        }
      }
    }
  }

  /**
   * 统一刷新入口：并行触发 LocalSend 与 MTA 刷新，返回是否真正发起。
   * 刷新中再次点击只合并为一次待补刷，保留 LocalSend 既有“扫描中排队一次”语义。
   */
  refreshAllDevices(): boolean {
    if (this.isRefreshing) {
      this.pendingRefresh = true;
      return false;
    }
    this.isRefreshing = true;
    this.refreshStartedMs = Date.now();
    if (this.serverReady) {
      rescanDevices();
    }
    rescanMtaDiscovery();
    this.isScanning = isScanningStatus();
    this.isMtaRefreshing = isMtaManualRefreshInFlight();
    this.tryFinishRefresh();
    return true;
  }

  /**
   * 统一刷新完成判定：LocalSend 扫描与 MTA 手动刷新窗口都结束后，
   * 且满足最短展示时间，才恢复按钮；有合并请求时补刷一次。
   */
  private tryFinishRefresh(): void {
    if (!this.isRefreshing) {
      return;
    }
    if (this.refreshSettleTimer >= 0) {
      return;
    }
    let remaining: number = REFRESH_MIN_DISPLAY_MS - (Date.now() - this.refreshStartedMs);
    if (remaining > 0) {
      this.refreshSettleTimer = setTimeout((): void => {
        this.refreshSettleTimer = -1;
        this.tryFinishRefresh();
      }, remaining);
      return;
    }
    if (this.isScanning || this.isMtaRefreshing) {
      return;
    }
    this.isRefreshing = false;
    if (this.pendingRefresh) {
      this.pendingRefresh = false;
      // 先让本轮结束态完成一次渲染，再消费待补刷，避免按钮状态合并丢失
      setTimeout((): void => {
        this.refreshAllDevices();
      }, 0);
    }
  }

  // 触发一轮 LocalSend 发现扫描（MTA 扫描由调用方另行触发，避免重复发起）
  rescanDevices(): void {
    rescanDevices();
  }

  // 构建 MTA 发送参数（复用暂存文件）：返回结构化准备结果，由调用方按状态给出唯一提示。
  async buildMtaSendParams(device: DiscoveredDevice): Promise<MtaSendPrepareResult> {
    let prepared = new MtaSendPrepareResult();
    if (this.stagedFiles.length === 0) {
      return prepared;
    }
    if (this.hasFolderBatch()) {
      // MTA 没有文件夹语义，且接收端会把 zip 条目压成末段名；首版直接阻止。
      prepared.status = MtaSendPrepareStatus.folderUnsupported;
      return prepared;
    }
    // 图库原图的实际文件名与大小由媒体库异步补全，发送前等待其完成
    await this.ensureStagedMeta();
    // 文本发送：全部暂存项均为手动文本时以 MTA 原生文本方式发送
    // 判定由共享纯函数提供，不再自行遍历暂存项构建布尔数组
    if (isAllManualText(this.stagedFiles)) {
      let contents: Array<string> = [];
      for (let i = 0; i < this.stagedFiles.length; i++) {
        try {
          contents.push(fs.readTextSync(this.stagedFiles[i].uri));
        } catch (_e) {
        }
      }
      let textContent = combineTextContents(contents);
      if (textContent.length === 0) {
        return prepared;
      }
      let request = buildMtaSendRequest(device, [], [], true, textContent);
      // 单一手输文本：携带其持久文件路径，供详情页按路径读取内容预览
      // （多个手输文本合并为一条协议文本，无单一文件与之对应，故不携带路径）
      if (this.stagedFiles.length === 1) {
        request.textFilePath = this.stagedFiles[0].uri;
      }
      prepared.status = MtaSendPrepareStatus.ok;
      prepared.request = request;
      return prepared;
    }
    let uris: Array<string> = [];
    let descriptors: Array<TransferFileDescriptor> = [];
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let staged = this.stagedFiles[i];
      uris.push(staged.uri);
      // 图库原图的选择器 URI 末段可能是兼容文件名，发送名以媒体库元数据为准
      let sendName: string = staged.displayName !== undefined ? staged.displayName : staged.fileName;
      // 尺寸取暂存元数据（异步补全）：MtaSendService 打开直读 fd 时会以句柄属性重算实际大小，
      // 此处仅为请求声明，无需再逐项同步 stat
      descriptors.push({
        fileId: '',
        fileName: sendName,
        size: staged.size !== undefined ? staged.size : 0,
        fileType: staged.displayName !== undefined ? mimeGetMimeForFileName(sendName) : staged.fileType,
        isLivePhoto: staged.isLivePhoto,
        // 会话详情绑定原始定位：动态照片预处理会把 fileUris 换成缓存生成文件，
        // 这里先留下暂存项的源 URI，避免详情与历史记录指向会失效的临时文件
        originalPath: staged.uri
      });
    }
    prepared.status = MtaSendPrepareStatus.ok;
    prepared.request = buildMtaSendRequest(device, uris, descriptors, false, '');
    return prepared;
  }

  /** 是否存在进行中的 MTA 发送（发送页「设备忙」反馈，判定取 isMtaSendSessionActive：覆盖预处理/发起窗口与未终态注册表会话）。 */
  isMtaSendBusy(): boolean {
    return isMtaSendSessionActive();
  }

  /**
   * 发起 MTA 发送：编排（服务生命周期/收发互斥/注册表登记）由 MTA 发送适配器承接。
   * 建链完成即返回，不等待对端确认/传输结束——结果反馈由发送页按本次会话的终态监听
   * （见 `mtaSendOutcome`）。
   */
  startMtaSend(params: MtaSendRequest): void {
    let context = this.context;
    if (context === undefined) {
      return;
    }
    markMtaSendClicked();
    startMtaSendFlow(params, context).catch((e: Object): void => {
      logger.error('MTA 发送启动失败：' + String(e));
    });
  }

  // 返回要导航到的分享链接 URL；未创建链接时返回 ''
  // （选择器被取消或失败）。
  // 网页分享是一次性动作，不改变发送模式值。
  /**
   * 暂存区变化：已挂载的网页分享随之更新。
   *
   * 网页分享运行期间，浏览器可下载的清单应与本机当前选择保持一致——退出面板后
   * 增删文件，对方刷新网页即可看到新清单，不必重新生成分享链接。
   *
   * 触发方式：增删改各入口在改动完成处显式调用 `scheduleShareSync`（数组原地 push
   * 不一定产生属性级通知，仅靠监视会漏更新）；此处的监视作为整体替换类改动的兜底，
   * 重复触发由防抖合并。
   */
  @Monitor('stagedFiles')
  onStagedFilesChanged(): void {
    this.scheduleShareSync();
  }

  /** 合并连续变化后再同步（拖拽排序、批量删除只换表一次）。 */
  private scheduleShareSync(): void {
    // 服务已运行时即使尚未挂载文件也同步：首次选文件不必等进入网页面板
    if (!hasSharedFiles() && getShareLink().length === 0) {
      return;
    }
    if (this.shareSyncTimer >= 0) {
      clearTimeout(this.shareSyncTimer);
    }
    this.shareSyncTimer = setTimeout(() => {
      this.shareSyncTimer = -1;
      this.syncSharedFiles();
    }, 400);
  }

  /** 以当前暂存内容替换分享文件表（失败时保留原有挂载）。 */
  private async syncSharedFiles(): Promise<void> {
    if (!hasSharedFiles() && getShareLink().length === 0) {
      // 分享已不存在：此前因分享引用而延迟关闭的句柄可以回收
      this.flushDeferredHandles();
      return;
    }
    // 发送进行中跳过：同步会重新准备条目并更新原生文件表，与发送启动相互干扰
    // （发送结束后由调用处补一次同步）
    if (this.inFlightSendIps.size > 0) {
      return;
    }
    try {
      // 先等普通文件元数据补全；文件夹扫描结果在暂存时已就绪
      await this.ensureStagedMeta();
      let inputs: PreparedSendInputs = this.buildPreparedInputs();
      let items: Array<SendFileItem> = await prepareSendFiles(inputs.uris, inputs.manualTextUris,
        inputs.meta, inputs.fds);
      this.applyStagedLivePhotoFlags(items);
      // 暂存内容变化后重新挂载的清单同样使用 Android 通用动态照片格式
      let preparedItems: Array<SendFileItem> = await prepareLocalSendItems(this.context, items);
      await updateShareFiles(preparedItems);
    } catch (_e) {
      // 同步失败：保留原有挂载，不打断进行中的下载
    } finally {
      // 分享表已更新（或失败但旧表仍在）：关闭不再被引用的延迟句柄
      this.flushDeferredHandles();
    }
  }

  /** 网页分享是否已挂载当前暂存内容：面板入口据此避免重复挂载并重置本次授权。 */
  isWebShareMounted(): boolean {
    return hasSharedFiles();
  }

  async shareByLink(): Promise<string> {
    // 菜单仅在发送开关开启时才走挂载；此处再写一次允许开关以保持幂等
    setWebSendAllowed(true);
    if (this.isCreatingShareLink) {
      return '';
    }
    if (this.stagedFiles.length === 0) {
      await this.pickFiles();
    }
    if (this.stagedFiles.length === 0) {
      // 未选择文件或选择器被取消
      return '';
    }
    this.isCreatingShareLink = true;
    try {
      // 先等普通文件元数据补全；文件夹扫描结果在暂存时已就绪
      await this.ensureStagedMeta();
      let inputs: PreparedSendInputs = this.buildPreparedInputs();
      let items: Array<SendFileItem> = await prepareSendFiles(inputs.uris, inputs.manualTextUris,
        inputs.meta, inputs.fds);
      this.applyStagedLivePhotoFlags(items);
      if (items.length > 0) {
        await createShareLink(items);
        let shareUrl = getShareLink();
        if (shareUrl.length > 0) {
          return shareUrl;
        }
      }
    } catch (_e) {
      // 链接创建失败
      return '';
    } finally {
      this.isCreatingShareLink = false;
    }
    return '';
  }

  // 点击设备即发送（无单/多目标模式差异）：默认发送后停留发送页，进度经任务/详情页呈现；
  // 「自动进入任务详情」开启时由视图层按新会话回调跳转详情。
  // 目标是否已有活跃发送取自统一会话注册表，另以在途 IP 集合弥补「点击→会话创建」的空窗；
  // 不再维护以 IP 为键的发送状态/进度/错误映射。
  // 返回明确发起结果：被拦截不再静默返回，由视图层据结果给出可见提示。
  // `onSessionCreated` 在会话登记后立即回调（发送仍在继续），供「自动进入任务详情」使用。
  async sendToMultipleDeviceInline(device: DiscoveredDevice,
    onSessionCreated?: (sessionId: string) => void,
    allowPlaintext: boolean = false): Promise<SendInitiateResult> {
    // 已有缓存的预准备文件（已含校验和）即视为有内容；否则以暂存内容为准
    let cached: Array<SendFileItem> | undefined = peekPrePreparedItems();
    let hasContent: boolean = (cached !== undefined && cached.length > 0) || this.stagedFiles.length > 0;
    // 该目标已有非终态发送会话或在途即拒绝重复点击；在途集合弥补「点击→会话创建」之间的空窗
    let result: SendInitiateResult = decideSendInitiateResult(this.inFlightSendIps.has(device.ip),
      this.hasActiveSendTo(device.ip), hasContent);
    if (result !== SendInitiateResult.initiated) {
      return result;
    }
    // 本次发送已发起：手输文本的持久文件此后不随暂存列表清理而删除
    this.markManualTextPersisted();
    this.inFlightSendIps.add(device.ip);
    try {
      // 复用缓存的预准备文件（快速准备产物），避免每点一台设备就重新 prepare
      let items: Array<SendFileItem> | undefined = cached;
      if (items === undefined || items.length === 0) {
        // 首次点击：快速准备文件并缓存供后续设备复用；校验和改由发送仓储在会话登记后计算
        items = await this.prepareAndCacheItems();
        if (items.length === 0) {
          return SendInitiateResult.noContent;
        }
      }
      // 发送前该目标已有会话标识：用于识别本次新建的会话
      let beforeIds: Array<string> = this.sendSessionIdsForIp(device.ip);
      // LocalSend 目标统一使用 Android 通用格式；缓存 items 不被改写，供其他设备复用
      let preparedItems: Array<SendFileItem> = await prepareLocalSendItems(this.context, items);
      // 使用 sendToDeviceMulti 发送单设备——它会创建会话并驱动进度（点击即发送，无模式差异）
      await sendToDeviceMulti([device], preparedItems, (unifiedIds: Array<string>) => {
        if (onSessionCreated !== undefined && unifiedIds.length > 0) {
          onSessionCreated(unifiedIds[0]);
        }
      }, allowPlaintext);
      // 暂存内容默认保留以支持连续发送；仅在「发送成功后自动清空暂存」开启且本次成功时清空
      if (isAutoClearStagedAfterSend() && this.hasNewSucceededSendTo(device.ip, beforeIds)) {
        this.clearStagedFiles();
        invalidatePrePreparedItems();
      }
      return SendInitiateResult.initiated;
    } finally {
      this.inFlightSendIps.delete(device.ip);
      // 发送期间跳过的分享表同步在此补一次（保证网页面板与暂存内容一致）
      this.scheduleShareSync();
    }
  }

  /**
   * 从当前统一发现快照中查找收藏的 MTA 设备（按收藏键匹配；离线返回 undefined）。
   * MTA 收藏无法像 LocalSend 一样按保存地址定向探测，只能依赖当前 BLE 发现结果。
   */
  findOnlineMtaDeviceForFavorite(favorite: FavoriteDevice): DiscoveredDevice | undefined {
    if (!isMtaFavorite(favorite)) {
      return undefined;
    }
    for (let i = 0; i < this.mtaDiscoveredDevices.length; i++) {
      if (favoriteKeyOf(this.mtaDiscoveredDevices[i]) === favorite.fingerprint) {
        return this.mtaDiscoveredDevices[i];
      }
    }
    return undefined;
  }

  /**
   * LocalSend 收藏设备发送编排：在线（发现快照命中）直接发送；离线按已保存地址与端口定向探测，
   * 探测成功后再发送。返回结果枚举供视图层给出提示。
   * 互传收藏由发送页按当前 BLE 发现结果分流（见 SendContent.mtaFavoriteSend），不经本方法。
   */
  async sendToFavorite(favorite: FavoriteDevice,
    onSessionCreated?: (sessionId: string) => void,
    allowPlaintext: boolean = false): Promise<FavoriteSendResult> {
    // LocalSend 总开关关闭时不允许发送（入口已置灰，此处为防御纵深）
    if (!this.localSendEnabled) {
      return FavoriteSendResult.disabled;
    }
    let device: DiscoveredDevice | undefined = undefined;
    for (let i = 0; i < this.discoveredDevices.length; i++) {
      if (this.discoveredDevices[i].fingerprint === favorite.fingerprint) {
        device = this.discoveredDevices[i];
        break;
      }
    }
    // 离线：按保存地址定向探测（端口缺失时回退当前服务端口）
    if (device === undefined) {
      let port: number = favorite.port > 0 ? favorite.port : getPort();
      let probed: DiscoveredDevice | undefined = await connectByIp(favorite.ip, port);
      if (probed === undefined) {
        return FavoriteSendResult.probeFailed;
      }
      // 收藏按 IP 定向探测，DHCP 复用后该地址可能已属于其他设备：必须按指纹确认
      // 身份，避免把文件发给错误目标。
      if (!isSameDeviceFingerprint(probed.fingerprint, favorite.fingerprint)) {
        logger.warn('收藏设备地址已指向其他设备：alias=' + favorite.alias +
          ' 收藏指纹=' + favorite.fingerprint + ' 实际指纹=' + probed.fingerprint +
          ' ip=' + favorite.ip);
        return FavoriteSendResult.probeFailed;
      }
      device = probed;
    }
    // 本机启用加密而目标未启用：先让视图弹风险确认，确认后带 allowPlaintext 重发
    if (deviceNeedsPlaintextConfirmation(device) && !allowPlaintext) {
      return FavoriteSendResult.plaintextRequired;
    }
    let result: SendInitiateResult = await this.sendToMultipleDeviceInline(device, onSessionCreated,
      allowPlaintext);
    if (result === SendInitiateResult.blocked) {
      return FavoriteSendResult.busy;
    }
    if (result === SendInitiateResult.noContent) {
      return FavoriteSendResult.noContent;
    }
    return FavoriteSendResult.initiated;
  }

  /** 本次点击后新建会话中的失败摘要（失败浮卡数据源；无失败返回 undefined）。 */
  newSendFailure(ip: string, beforeIds: Array<string>): SendFailureNotice | undefined {
    let filter: SessionFilter = { protocolKey: LOCAL_SEND_KEY };
    return pickNewSendFailure(beforeIds, querySessions(filter), ip);
  }

  /** MTA 发送会话快照（失败提示据此排除历史会话）。 */
  mtaSendSessionIds(): Array<string> {
    let filter: SessionFilter = { protocolKey: MTA_SEND_KEY };
    let sessions: Array<TransferSession> = querySessions(filter);
    let ids: Array<string> = [];
    for (let i = 0; i < sessions.length; i++) {
      ids.push(sessions[i].id);
    }
    return ids;
  }

  /**
   * 本次 MTA 发起的结局（供发送页在变更通知里轮询到终态）：
   * - 已出现新会话且全部终态 → 结算，失败时给出摘要；
   * - 新会话仍在进行 → 未结算；
   * - 尚未出现新会话：发起中则继续等，否则视为本次未产生会话（预检失败等），结算且不提示。
   * 不能依赖 `startMtaSend` 的返回时刻——建链完成就返回，早于对端确认与传输结束。
   */
  mtaSendOutcome(beforeIds: Array<string>): MtaSendOutcome {
    let filter: SessionFilter = { protocolKey: MTA_SEND_KEY };
    let sessions: Array<TransferSession> = querySessions(filter);
    let freshCount: number = 0;
    let freshId: string = '';
    let pending: boolean = false;
    for (let i = 0; i < sessions.length; i++) {
      let session: TransferSession = sessions[i];
      if (beforeIds.indexOf(session.id) >= 0) {
        continue;
      }
      freshCount++;
      if (freshId.length === 0) {
        freshId = session.id;
      }
      if (!isTerminalStage(session.stage)) {
        pending = true;
      }
    }
    let outcome = new MtaSendOutcome();
    outcome.sessionId = freshId;
    if (freshCount === 0) {
      outcome.settled = !isMtaSendSessionActive();
      return outcome;
    }
    if (pending) {
      return outcome;
    }
    outcome.settled = true;
    outcome.failure = pickNewSendFailure(beforeIds, sessions, '');
    return outcome;
  }

  /**
   * 发起前的可发送性预判（与 sendToMultipleDeviceInline 同一判定）：
   * 视图据此决定先给「已开始发送」确认还是直接给拦截提示，避免两条提示互相打架。
   */
  precheckSend(device: DiscoveredDevice): SendInitiateResult {
    let cached: Array<SendFileItem> | undefined = peekPrePreparedItems();
    let hasContent: boolean = (cached !== undefined && cached.length > 0) || this.stagedFiles.length > 0;
    return decideSendInitiateResult(this.inFlightSendIps.has(device.ip),
      this.hasActiveSendTo(device.ip), hasContent);
  }

  /** 该目标是否存在进行中的发送会话（点击去重判定，来源＝统一会话注册表）。 */
  private hasActiveSendTo(ip: string): boolean {
    let filter: SessionFilter = { protocolKey: LOCAL_SEND_KEY };
    let sessions: Array<TransferSession> = querySessions(filter);
    for (let i = 0; i < sessions.length; i++) {
      let session = sessions[i];
      if (session.peer.ip === ip && !isTerminalStage(session.stage)) {
        return true;
      }
    }
    return false;
  }

  /** 该目标当前在注册表中的发送会话标识集合（发送前快照；失败提示据此排除历史会话）。 */
  sendSessionIdsForIp(ip: string): Array<string> {
    let filter: SessionFilter = { protocolKey: LOCAL_SEND_KEY };
    let sessions: Array<TransferSession> = querySessions(filter);
    let ids: Array<string> = [];
    for (let i = 0; i < sessions.length; i++) {
      if (sessions[i].peer.ip === ip) {
        ids.push(sessions[i].id);
      }
    }
    return ids;
  }

  /** 本次发送是否成功（该目标新出现的成功终态会话）。 */
  private hasNewSucceededSendTo(ip: string, beforeIds: Array<string>): boolean {
    let filter: SessionFilter = { protocolKey: LOCAL_SEND_KEY };
    let sessions: Array<TransferSession> = querySessions(filter);
    for (let i = 0; i < sessions.length; i++) {
      let session = sessions[i];
      if (session.peer.ip === ip && session.stage === SessionStage.succeeded &&
        beforeIds.indexOf(session.id) < 0) {
        return true;
      }
    }
    return false;
  }

  toggleFavorite(device: DiscoveredDevice): void {
    if (!canFavoriteDevice(device)) {
      return;
    }
    let key: string = favoriteKeyOf(device);
    if (isFavorite(key)) {
      removeFavorite(key);
    } else {
      addFavoriteFromDiscovered(device);
    }
  }

  startServer(): Promise<string | void> {
    return startServer();
  }

  restartServer(): Promise<string | void> {
    return restartServer();
  }

  private extractFileNameFromUri(uri: string): string {
    let decoded: string = uri;
    try {
      decoded = decodeURIComponent(uri);
    } catch (_e) {
      // 畸形百分号编码保持原串，避免选择器/分享暂存因解码异常中断
      decoded = uri;
    }
    let idx = decoded.lastIndexOf('/');
    if (idx >= 0 && idx < decoded.length - 1) {
      return decoded.substring(idx + 1);
    }
    return 'file_' + Date.now();
  }

  private getExtension(fileName: string): string {
    let dot = fileName.lastIndexOf('.');
    if (dot >= 0 && dot < fileName.length - 1) {
      return fileName.substring(dot + 1).toLowerCase();
    }
    return '';
  }

  // ── 私有辅助：选择/统计/prepare 收敛 ──

  /**
   * 用选择器返回的动态照片徽标状态标记暂存项。
   *
   * 未勾选原图时系统可能返回兼容静态图，媒体库 PHOTO_SUBTYPE 会丢失；
   * 徽标状态来自选择器本身，可在这种情况下仍识别动态照片。
   */
  private markLivePhotoByBadgeStates(uris: Array<string>,
    states: Array<photoAccessHelper.MovingPhotoBadgeStateType> | undefined): void {
    if (states === undefined || states.length === 0) {
      return;
    }
    let itemByUri: Map<string, StagedFile> = new Map<string, StagedFile>();
    for (let k = 0; k < this.stagedFiles.length; k++) {
      itemByUri.set(this.stagedFiles[k].uri, this.stagedFiles[k]);
    }
    let changed: boolean = false;
    let liveCount: number = 0;
    for (let i = 0; i < uris.length && i < states.length; i++) {
      let isLive: boolean = states[i] !== photoAccessHelper.MovingPhotoBadgeStateType.NOT_MOVING_PHOTO;
      if (isLive) {
        liveCount++;
      }
      let item: StagedFile | undefined = itemByUri.get(uris[i]);
      if (item !== undefined && item.isLivePhoto !== isLive) {
        item.isLivePhoto = isLive;
        changed = true;
      }
    }
    if (changed) {
      this.stagedFiles = this.stagedFiles.slice();
    }
    if (liveCount > 0) {
      logger.debug('图库动态照片标记 数量=' + liveCount);
    }
  }

  /**
   * 图库元数据：
   * - 原图模式覆盖展示名与大小；
   * - 非原图模式仅在徽标状态缺失时回退，用于识别动态照片。
   */
  private async enrichGalleryOriginalMeta(uris: Array<string>, applyOriginalMeta: boolean): Promise<void> {
    if (this.context === undefined || uris.length === 0) {
      return;
    }
    let helper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(this.context);
    let changed: boolean = false;
    let liveCount: number = 0;
    let heicCount: number = 0;
    await forEachConcurrentlyWithLimit(uris.length, MEDIA_QUERY_CONCURRENCY,
      async (i: number): Promise<void> => {
        let uri: string = uris[i];
        if (!uri.startsWith('file://media/Photo/')) {
          return;
        }
        try {
          let predicates: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
          predicates.equalTo(photoAccessHelper.PhotoKeys.URI, uri);
          let options: photoAccessHelper.FetchOptions = {
            fetchColumns: [photoAccessHelper.PhotoKeys.DISPLAY_NAME,
              photoAccessHelper.PhotoKeys.MEDIA_SUFFIX,
              photoAccessHelper.PhotoKeys.SIZE,
              photoAccessHelper.PhotoKeys.TITLE,
              photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE],
            predicates: predicates
          };
          let fetched: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> =
            await helper.getAssets(options);
          let finalName: string = '';
          let size: number = 0;
          let isLivePhoto: boolean = false;
          let suffixLower: string = '';
          try {
            let asset: photoAccessHelper.PhotoAsset = await fetched.getFirstObject();
            let rawName: Object = asset.get(photoAccessHelper.PhotoKeys.DISPLAY_NAME);
            let rawSuffix: Object = asset.get(photoAccessHelper.PhotoKeys.MEDIA_SUFFIX);
            let rawTitle: Object = asset.get(photoAccessHelper.PhotoKeys.TITLE);
            let rawSize: Object = asset.get(photoAccessHelper.PhotoKeys.SIZE);
            let rawSubtype: Object = asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE);
            let displayName: string = typeof rawName === 'string' ? rawName : '';
            let suffix: string = typeof rawSuffix === 'string' ? rawSuffix : '';
            let title: string = typeof rawTitle === 'string' ? rawTitle : '';
            size = typeof rawSize === 'number' ? rawSize : 0;
            let subtype: number = typeof rawSubtype === 'number' ? rawSubtype : -1;
            finalName = this.normalizeAssetDisplayName(displayName, suffix, title);
            isLivePhoto = subtype === photoAccessHelper.PhotoSubtype.MOVING_PHOTO;
            suffixLower = suffix.toLowerCase();
          } finally {
            try {
              fetched.close();
            } catch (_closeErr) {
            }
          }
          if (isLivePhoto) {
            liveCount++;
          } else if (suffixLower === 'heic') {
            heicCount++;
          }
          // 等待期间暂存条目可能已被移除或替换，写回前按 uri 重新定位当前条目
          let item: StagedFile | undefined = undefined;
          for (let k = 0; k < this.stagedFiles.length; k++) {
            if (this.stagedFiles[k].uri === uri) {
              item = this.stagedFiles[k];
              break;
            }
          }
          if (item === undefined) {
            return;
          }
          if (isLivePhoto) {
            item.isLivePhoto = true;
          } else if (item.isLivePhoto !== true) {
            item.isLivePhoto = false;
          }
          if (applyOriginalMeta && finalName.length > 0) {
            item.displayName = finalName;
            if (size > 0) {
              item.displaySize = size;
            }
          }
          changed = true;
        } catch (error) {
          logger.warn('图库原图元数据读取失败 uri=' + uri + '：' + String(error));
        }
      });
    if (liveCount > 0 || heicCount > 0) {
      // 汇总一行，避免图片多时逐张记录
      logger.debug('图库元数据查询完成 文件数=' + uris.length + ' 动态照片=' + liveCount +
        ' HEIC=' + heicCount);
    }
    if (changed) {
      // 整表替换触发暂存列表刷新（displayName/displaySize 参与列表键）。
      this.stagedFiles = this.stagedFiles.slice();
    }
  }

  /** 用媒体库扩展名修正选择器显示名：优先保留原名主干，缺失时退回 TITLE。 */
  private normalizeAssetDisplayName(displayName: string, suffix: string, title: string): string {
    let name: string = displayName.length > 0 ? displayName : title;
    if (name.length === 0) {
      return '';
    }
    let normalizedSuffix: string = suffix.toLowerCase();
    if (normalizedSuffix.length === 0 || name.toLowerCase().endsWith('.' + normalizedSuffix)) {
      return name;
    }
    let dot: number = name.lastIndexOf('.');
    if (dot > 0) {
      return name.substring(0, dot) + '.' + suffix;
    }
    return name + '.' + suffix;
  }

  // 将选择器返回的 uri 列表去重后暂存为 StagedFile 并刷新总大小缓存；
  // 确有条目新增时使既有预准备结果失效（未新增则保持复用）。
  // 图片与视频按扩展名区分：图片直显缩略图，视频由暂存列表懒生成缩略图。
  private stageUris(uris: Array<string>): void {
    // 一次性构建新数组再赋值：逐条 push @Trace 数组会触发数百次观察通知，
    // 大选择量下会拖慢选择器关闭后的首帧。
    let next: Array<StagedFile> = this.stagedFiles.slice();
    let seen: Set<string> = new Set<string>();
    for (let i = 0; i < next.length; i++) {
      seen.add(next[i].uri);
    }
    let totalFiles: number = this.stagedFileCount();
    let addedCount: number = 0;
    for (let i = 0; i < uris.length; i++) {
      let uri = uris[i];
      if (uri.length === 0 || seen.has(uri)) {
        continue;
      }
      if (isOverBatchLimit(totalFiles + 1)) {
        this.setBatchNotice(BatchNoticeKind.overLimit, MAX_BATCH_FILES);
        break;
      }
      seen.add(uri);
      let name = this.extractFileNameFromUri(uri);
      let ext = this.getExtension(name);
      let isImg: boolean = isImageExtension(ext);
      let mime = mimeGetMimeForExt(ext);
      // 大小与源修改时间不在选择返回时读取：选择器 URI 逐项同步 open/stat 会阻塞 UI 线程，
      // 数百个文件的累计耗时可达秒级。此处先入列表（文件名/图标即时可见），
      // 元数据随后由 prefetchStagedMeta 异步补全
      let staged: StagedFile = {
        uri: uri,
        fileName: name,
        fileType: mime,
        isImage: isImg
      };
      next.push(staged);
      totalFiles++;
      addedCount++;
    }
    if (addedCount > 0) {
      this.stagedFiles = next;
      invalidatePrePreparedItems();
      this.scheduleShareSync();
      this.prefetchStagedMeta();
    }
    this.persistPickedUrisAfterMeta(uris);
    this.updateTotalSizeCache();
  }

  /**
   * URI 持久化会占用文件服务，与元数据补全同时执行会抢主线程、推迟 Toast：
   * 等元数据补全结束后再持久化；补全失败/被跳过时也照常执行一次。
   */
  private persistPickedUrisAfterMeta(uris: Array<string>): void {
    let done: boolean = false;
    let run: () => void = (): void => {
      if (done) {
        return;
      }
      done = true;
      setTimeout((): void => {
        persistPickedUris(uris).catch((): void => {
        });
      }, 0);
    };
    let meta: Promise<void> | undefined = this.metaPrefetchPromise;
    if (meta === undefined) {
      run();
      return;
    }
    meta.then(run).catch(run);
  }

  /** 暂存内容指纹：文件夹带上扫描标识，扫描结果更换时缓存失效。 */
  private stagedFingerprint(): string {
    let parts: Array<string> = [];
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let staged: StagedFile = this.stagedFiles[i];
      let part: string = staged.uri;
      if (staged.isFolder === true && staged.folderScanId !== undefined) {
        part += '#' + staged.folderScanId;
      }
      parts.push(part);
    }
    return parts.join('\n');
  }

  /**
   * 展开暂存内容：普通文件按原 URI，文件夹按扫描结果逐文件展开；
   * 文件夹文件的 wireName/sourcePath 随元数据下传，发送时走路径模式。
   */
  private buildPreparedInputs(): PreparedSendInputs {
    let uris: Array<string> = [];
    let meta: Map<string, SourceFileMeta> = new Map();
    let fds: Map<string, number> = new Map();
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let staged: StagedFile = this.stagedFiles[i];
      if (staged.isFolder === true) {
        let scan: FolderScanResult | undefined = this.folderScanOf(staged);
        if (scan === undefined) {
          logger.warn('文件夹扫描结果缺失，跳过：' + staged.fileName);
          continue;
        }
        for (let k = 0; k < scan.entries.length; k++) {
          let entry = scan.entries[k];
          uris.push(entry.uri);
          meta.set(entry.uri, {
            size: entry.size,
            lastModified: entry.lastModified,
            wireName: entry.relativeName,
            sourcePath: entry.path
          });
        }
        continue;
      }
      uris.push(staged.uri);
      if (staged.size !== undefined && staged.lastModified !== undefined) {
        // 图库原图的实际文件名可能与选择器 URI 末段不同，发送清单以媒体库展示名为准
        if (staged.displayName !== undefined) {
          meta.set(staged.uri, {
            size: staged.size,
            lastModified: staged.lastModified,
            wireName: staged.displayName
          });
        } else {
          meta.set(staged.uri, { size: staged.size, lastModified: staged.lastModified });
        }
      }
      let handle: fs.File | undefined = this.stagedHandles.get(staged.uri);
      if (handle !== undefined) {
        fds.set(staged.uri, handle.fd);
      }
    }
    return {
      uris: uris,
      manualTextUris: collectManualTextUris(this.stagedFiles),
      meta: meta,
      fds: fds
    };
  }

  // 暂存文件总字节数：仅累计已补全的大小（不做同步 IO）；
  // 补全完成前未就绪的条目按 0 计入，由补全结束后的刷新修正。
  private sumCachedStagedSize(): number {
    let total: number = 0;
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let cached: number | undefined = this.stagedSizeCache.get(this.stagedFiles[i].uri);
      if (cached !== undefined) {
        total = total + cached;
      }
    }
    return total;
  }

  // 异步补全暂存项的大小与源修改时间：受限并发走异步 open/stat（不阻塞 UI 线程），
  // 全部完成后整表替换一次，行内大小与总大小随之刷新。
  // 补全只在暂存内容变化后触发，同一时刻只保留一条补全链。
  private prefetchStagedMeta(): void {
    if (this.metaPrefetchPromise !== undefined) {
      this.metaPrefetchDirty = true;
      return;
    }
    this.metaPrefetchDirty = false;
    this.isFillingStagedMeta = true;
    this.metaPrefetchPromise = this.runStagedMetaPrefetch();
  }

  /**
   * 等待暂存元数据补全完成（发送/分享准备复用这些元数据时调用）：
   * 补全在途则等待其结束，仍有未补全项时再补一轮；补全失败不影响后续流程。
   */
  private async ensureStagedMeta(): Promise<void> {
    let galleryMeta: Promise<void> | undefined = this.galleryMetaPromise;
    if (galleryMeta !== undefined) {
      try {
        await galleryMeta;
      } catch (_e) {
        // 展示名补全失败不影响发送：发送名回退选择器 URI 末段
      }
      this.galleryMetaPromise = undefined;
    }
    for (let round = 0; round < 8; round++) {
      let promise: Promise<void> | undefined = this.metaPrefetchPromise;
      if (promise === undefined) {
        if (!this.hasUnfilledStagedMeta()) {
          return;
        }
        this.prefetchStagedMeta();
        promise = this.metaPrefetchPromise;
        if (promise === undefined) {
          return;
        }
      }
      try {
        await promise;
      } catch (_e) {
        // 补全失败按缺项处理：准备层会为缺失条目自行读取
        return;
      }
    }
  }

  // 是否仍有未补全元数据的暂存项（补全失败项已记入 metaFilledUris，不会重复计数）
  private hasUnfilledStagedMeta(): boolean {
    for (let i = 0; i < this.stagedFiles.length; i++) {
      if (!this.metaFilledUris.has(this.stagedFiles[i].uri)) {
        return true;
      }
    }
    return false;
  }

  private async runStagedMetaPrefetch(): Promise<void> {
    // 先取一份待补全快照：补全期间新增的条目由下一轮补全处理
    let pending: Array<string> = [];
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let uri: string = this.stagedFiles[i].uri;
      if (!this.metaFilledUris.has(uri)) {
        pending.push(uri);
      }
    }
    let filled: number = 0;
    let processed: number = 0;
    let startMs: number = Date.now();
    let completed: boolean = false;
    try {
      await forEachConcurrently(pending.length, async (index: number): Promise<void> => {
        let uri: string = pending[index];
        // 打开后保留句柄：发送与网页挂载都只需要 dup 一份就能拿到相同文件，
        // 否则同一批文件会被反复 open（媒体库 URI 单次打开在并发下可达数十毫秒）；
        // 发送由 Rust 以 pread 从文件头读取，dup 副本共享偏移也不影响
        let opened: StagedHandleSnapshot | undefined = await this.openStagedHandle(uri);
        if (!this.isAlreadyStaged(uri)) {
          // 补全期间条目已被移除：撤回已写的补全标记，并释放刚登记进 stagedHandles 的句柄
          // （仍被网页分享表借用时由 closeStagedHandle 转入延迟关闭）
          this.metaFilledUris.delete(uri);
          this.closeStagedHandle(uri);
          return;
        }
        // 失败同样记为已处理：避免不可读文件在每次刷新时被反复重试
        this.metaFilledUris.add(uri);
        if (opened === undefined) {
          // 打开失败（句柄未保留）：跳过元数据写回
          return;
        }
        this.stagedSizeCache.set(uri, opened.size);
        this.applyStagedMeta(uri, opened.size, opened.lastModified);
        filled++;
        processed++;
        // 每 20 个文件让出一次事件循环：用户此时点击设备/页面按钮能及时得到 Toast 反馈
        if (processed % 20 === 0) {
          await new Promise<void>((resolve: () => void) => {
            setTimeout(resolve, 0);
          });
        }
      });
      logger.debug('补全暂存元数据耗时=' + (Date.now() - startMs) + 'ms 文件数=' + pending.length);
      completed = true;
    } finally {
      this.metaPrefetchPromise = undefined;
      if (filled > 0) {
        // 整表替换：Repeat 的键包含已知大小，替换后行内文案与总大小同步刷新
        this.stagedFiles = this.stagedFiles.slice();
        this.updateTotalSizeCache();
      }
      // 补全在途期间新增或编辑的条目在本轮结束后自动再补一轮；失败项已记入 metaFilledUris，不会无限重入
      let shouldContinue: boolean = completed &&
        (this.metaPrefetchDirty || this.hasUnfilledStagedMeta());
      this.metaPrefetchDirty = false;
      if (shouldContinue) {
        this.prefetchStagedMeta();
      } else {
        this.isFillingStagedMeta = false;
      }
    }
  }

  /**
   * 打开暂存项并读取元数据；句柄在数量上限内保留于 stagedHandles，供发送 / 网页挂载复用
   * （复用方式是 dup，避免同一文件被再次 open）。超过上限或失败时同样返回元数据。
   */
  private async openStagedHandle(uri: string): Promise<StagedHandleSnapshot | undefined> {
    // 文档 Picker 来源走路径模式发送，不需要保留 fd；直接按路径 stat，
    // 避免为 500 个文件逐一 open 后占住句柄，也减少文件服务往返。
    if (uri.startsWith('file://docs/')) {
      try {
        let path: string = new fileUri.FileUri(uri).path;
        let stat: fs.Stat = await fs.stat(path);
        return {
          size: stat.size,
          lastModified: Math.floor(stat.mtime * 1000)
        };
      } catch (_e) {
        // 路径不可读时回退通用 open 流程，保留已有的错误降级行为
      }
    }
    let file: fs.File | undefined = undefined;
    try {
      file = await fs.open(uri, fs.OpenMode.READ_ONLY);
      // 异步 stat：500 个文件同步 stat 会连续占用主线程，选择器关闭后首帧明显卡顿
      let stat: fs.Stat = await fs.stat(file.fd);
      let snapshot: StagedHandleSnapshot = {
        size: stat.size,
        lastModified: Math.floor(stat.mtime * 1000)
      };
      let existing: fs.File | undefined = this.stagedHandles.get(uri);
      if (existing !== undefined) {
        this.closeStagedHandle(uri);
      }
      if (this.stagedHandles.size < MAX_CACHED_STAGED_HANDLES) {
        this.stagedHandles.set(uri, file);
        // 句柄所有权已交给 stagedHandles，由 closeStagedHandle 统一关闭
        file = undefined;
      }
      return snapshot;
    } catch (_e) {
      return undefined;
    } finally {
      if (file !== undefined) {
        try {
          fs.closeSync(file);
        } catch (_closeErr) {
        }
      }
    }
  }

  /**
   * 关闭并移除某暂存项保留的句柄（条目移除 / 清空 / 内容重写时调用）。
   *
   * 网页分享表借用这些句柄（原生层下载时自行 dup，不取得所有权）：只要该文件仍在
   * 分享表中，就不能关闭句柄——否则原生层可能读到已关闭的 fd。此时先转入延迟关闭，
   * 待分享表更新完成后由 flushDeferredHandles 关闭。
   */
  private closeStagedHandle(uri: string): void {
    let handle: fs.File | undefined = this.stagedHandles.get(uri);
    if (handle === undefined) {
      return;
    }
    this.stagedHandles.delete(uri);
    if (isShareActive() && isSharingPath(uri)) {
      let pending: Array<fs.File> | undefined = this.deferredCloseHandles.get(uri);
      if (pending === undefined) {
        pending = [];
        this.deferredCloseHandles.set(uri, pending);
      }
      pending.push(handle);
      this.scheduleShareSync();
      return;
    }
    try {
      fs.closeSync(handle);
    } catch (_closeErr) {
    }
  }

  /** 关闭已不再被分享表引用的延迟句柄（分享表更新成功后调用）。 */
  private flushDeferredHandles(): void {
    let ready: Array<string> = [];
    this.deferredCloseHandles.forEach((_handles: Array<fs.File>, uri: string): void => {
      if (!isSharingPath(uri)) {
        ready.push(uri);
      }
    });
    for (let i = 0; i < ready.length; i++) {
      let handles: Array<fs.File> | undefined = this.deferredCloseHandles.get(ready[i]);
      this.deferredCloseHandles.delete(ready[i]);
      if (handles === undefined) {
        continue;
      }
      for (let k = 0; k < handles.length; k++) {
        try {
          fs.closeSync(handles[k]);
        } catch (_closeErr) {
        }
      }
    }
  }

  // 回填某暂存项的大小与源修改时间（按 uri 定位，避免补全期间增删导致下标漂移）
  private applyStagedMeta(uri: string, size: number, lastModified: number): void {
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let item: StagedFile = this.stagedFiles[i];
      if (item.uri !== uri) {
        continue;
      }
      item.size = size;
      item.lastModified = lastModified;
      return;
    }
  }

  // 快速准备暂存文件（prepareSendFiles + 源修改时间回填）并缓存预准备结果，供发送链路复用。
  // 校验和不在本层计算：改由发送仓储在会话登记（任务即时可见）后于准备态计算，供多设备复用。
  // 手动文本条目的 preview 补设随 uris 一并交由共享准备层统一完成。
  // 返回准备结果；无文件/失败时返回空数组。
  /**
   * 按暂存 URI 回填动态照片标记，供发送/分享预处理跳过普通图库图片。
   * 图库来源在暂存阶段已由徽标或媒体库 subtype 标记；未提供标记的来源保持 undefined。
   */
  private applyStagedLivePhotoFlags(items: Array<SendFileItem>): void {
    if (this.stagedFiles.length === 0 || items.length === 0) {
      return;
    }
    let liveByUri: Map<string, boolean> = new Map<string, boolean>();
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let staged: StagedFile = this.stagedFiles[i];
      let live: boolean | undefined = staged.isLivePhoto;
      if (live !== undefined) {
        liveByUri.set(staged.uri, live);
      }
    }
    if (liveByUri.size === 0) {
      return;
    }
    for (let i = 0; i < items.length; i++) {
      let live: boolean | undefined = liveByUri.get(items[i].filePath);
      if (live !== undefined) {
        items[i].isLivePhoto = live;
      }
    }
  }

  private async prepareAndCacheItems(): Promise<Array<SendFileItem>> {
    // await 前的暂存指纹：准备期间用户增删暂存会使 await 前后指纹不一致
    let fingerprintBefore: string = this.stagedFingerprint();
    // 先等普通文件的元数据补全；文件夹扫描结果在暂存时已就绪
    await this.ensureStagedMeta();
    let inputs: PreparedSendInputs = this.buildPreparedInputs();
    if (isOverBatchLimit(inputs.uris.length)) {
      this.setBatchNotice(BatchNoticeKind.overLimit, MAX_BATCH_FILES);
      return [];
    }
    let items: Array<SendFileItem> = await prepareSendFiles(inputs.uris, inputs.manualTextUris,
      inputs.meta, inputs.fds);
    if (items.length === 0) {
      return items;
    }
    this.applyStagedLivePhotoFlags(items);
    // 回填源修改时间：按源 URI 匹配（prepareSendFiles 可能跳过失败项，索引不保证对齐）
    let modifiedByUri: Record<string, number> = {};
    for (let i = 0; i < this.stagedFiles.length; i++) {
      let m = this.stagedFiles[i].lastModified;
      if (m !== undefined) {
        modifiedByUri[this.stagedFiles[i].uri] = m;
      }
    }
    for (let i = 0; i < items.length; i++) {
      let m = modifiedByUri[items[i].filePath];
      if (m !== undefined) {
        items[i].lastModified = m;
      }
    }
    // 暂存指纹未变才缓存预准备结果：await 期间暂存被增删/清空时跳过缓存，
    // 避免旧快照污染后续点击发送（本次仍按点击时刻的内容发送）
    if (this.stagedFingerprint() === fingerprintBefore) {
      setPrePreparedItems(items);
    }
    return items;
  }
}
