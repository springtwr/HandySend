/**
 * TransferSession.ets — 统一会话领域模型
 *
 * 统一会话建模「用户可见的一次有界传输活动」，与协议层会话/授权解耦：
 * - 协议层会话由适配器内部管理（可能长期授权、可能无结束信号、可能时序上 1:N）；
 * - 注册表只持有统一会话，并负责终态后的可见窗口、归档与回收；
 * - 传输模型由两个正交维度描述：数据流向（outbound/inbound）与发起方（local/remote）。
 */

// ── 枚举 ──

/** 统一生命周期状态。协议特有阶段必须映射到该集合。 */
export enum SessionStage {
  awaitingConfirmation = 'awaitingConfirmation',
  active = 'active',
  succeeded = 'succeeded',
  partiallyFailed = 'partiallyFailed',
  failed = 'failed',
  cancelled = 'cancelled',
  declined = 'declined'
}

/** 数据流向：本机为数据源（outbound）或本机为接收方（inbound）。 */
export enum SessionDataFlow {
  outbound = 'outbound',
  inbound = 'inbound'
}

/** 内容类型：普通文件批次或文件夹批次；协议层仍按文件传输。 */
export enum SessionContentKind {
  files = 'files',
  folder = 'folder'
}

/** 单根文件夹摘要：每个根文件夹独立一条记录。 */
export interface SessionFolderRoot {
  // 根目录名（相对路径第一段）
  name: string
  // 根目录路径；接收确认前可能为空
  path: string
  // 该根内的文件数与总字节（不含同批次的独立文件）
  fileCount: number
  totalBytes: number
  // 归档摘要使用：该根已完成/失败文件数；实时态由逐文件状态汇总，可为缺省
  completedCount?: number
  failedCount?: number
}

/** 文件夹批次的摘要信息（发送源目录或接收写入根目录）。 */
export interface SessionFolderInfo {
  // 单根时为根目录名；多根时为空
  name: string
  // 单根时为根目录路径；多根时为空
  path: string
  // 根目录数量；单根为 1
  rootCount: number
  // 文件夹内文件数/总字节（不含同批次的独立文件）
  fileCount: number
  totalBytes: number
  // 同批次中不属于任何文件夹的独立文件数与总字节（旧条目缺省为 0）
  looseFileCount?: number
  looseBytes?: number
  // 每个根文件夹的独立摘要；旧条目缺省
  roots?: Array<SessionFolderRoot>
}

/** 发起方：本机发起（local）或对端发起（remote）。 */
export enum SessionInitiator {
  local = 'local',
  remote = 'remote'
}

/** 任务历史记录的结果。 */
export enum SessionHistoryOutcome {
  succeeded = 'succeeded',
  partiallyFailed = 'partiallyFailed',
  failed = 'failed',
  cancelled = 'cancelled',
  declined = 'declined'
}

/** 单文件传输阶段。 */
export enum SessionFileStage {
  waiting = 'waiting',
  transferring = 'transferring',
  completed = 'completed',
  failed = 'failed',
  // 部分失败：仅用于文件夹聚合行（借用会话整体结果），普通文件不会置为该状态
  partiallyFailed = 'partiallyFailed',
  // 已取消：会话被取消时，未完成（等待中/传输中）文件置为该终态；已完成/已失败文件不变
  cancelled = 'cancelled'
}

/** 详情页时间线事件类别。 */
export enum SessionEventKind {
  created = 'created',
  confirmed = 'confirmed',
  started = 'started',
  completed = 'completed',
  failed = 'failed',
  cancelled = 'cancelled',
  declined = 'declined'
}

// ── 值对象 ──

/** 对端标识（可为匿名，仅有 IP）。 */
export interface SessionPeer {
  displayName: string
  ip?: string
  fingerprint?: string
  // 对端设备类型（缺失/未知时展示层回退手机图标）
  deviceType?: string
  // MTA 来源品牌标识：存在即表示对端为互传（MTA）来源，值决定设备卡品牌图标；
  // -1 表示未知品牌（回退默认 MTA 图标）；非 MTA 来源不设置（undefined）
  mtaBrandId?: number
  // 对端在接收确认阶段提供的预览图本地路径（目前仅 MTA 缩略图；缺失表示无预览）
  previewImagePath?: string
  badges: Array<string>
}

/** 会话能力声明：驱动动作区与统一取消分发。 */
export interface SessionCapabilities {
  canCancel: boolean
  canRetry: boolean
  needsConfirm: boolean
  hasByteProgress: boolean
  canSaveToGallery: boolean
  hasVerify: boolean
}

/** 关键事件时间线（事件携带统一会话标识，供后续按会话检索诊断）。 */
export interface SessionTimelineEvent {
  kind: SessionEventKind
  timestamp: number
  detail?: string
  sessionId: string
}

/** 协议无关的整体聚合快照（后台长时任务与通知消费）。 */
export interface OverallSnapshot {
  active: boolean
  percent: number
  bytesSent: number
  totalBytes: number
  sessionCount: number
  deviceCount: number
  allFinished: boolean
  hasFailure: boolean
}

/** 任务筛选条件（字段缺省表示不筛）。 */
export interface SessionFilter {
  stage?: SessionStage
  protocolKey?: string
  dataFlow?: SessionDataFlow
}

/** 创建会话时的文件描述（分母可后续增长）。 */
export interface SessionFileDescriptor {
  fileId: string
  fileName: string
  fileType: string
  totalBytes: number
  occurrence?: number
  // 校验和/哈希（协议或链路提供时携带，未提供为空）
  checksum?: string
  // 该文件在磁盘上的位置（可选）：用于按路径读取文本内容预览；
  // 接收侧由接收目标解析结果写入，发送侧由发送条目写入；缺省表示不可预览
  path?: string
}

/** 创建会话的输入描述。 */
export interface SessionCreateInput {
  protocolKey: string
  protocolSessionId: string
  dataFlow: SessionDataFlow
  initiatedBy: SessionInitiator
  peer: SessionPeer
  files: Array<SessionFileDescriptor>
  capabilities: SessionCapabilities
  stage?: SessionStage
  stageText?: ResourceStr
  // 会话是否为手动输入的文本消息（区别于文件选择器选中的 .txt 等文本文件）。
  // 由协议适配器在创建时显式声明，详情页据此决定是否渲染文本消息卡片。
  textMessage?: boolean
  // 协议在逐文件清单可用前声明的文件总数（0 或缺省表示未知）：仅用于实时展示，
  // 真实清单回填后由注册表清零，避免与已写入磁盘条数混淆
  declaredFileCount?: number
  // 内容类型；缺省按普通文件批次处理
  contentKind?: SessionContentKind
  // 文件夹摘要；contentKind 为 folder 时提供
  folder?: SessionFolderInfo
}

/**
 * 适配器提供的展示描述符：通用详情页/中心条目所需的协议差异展示信息。
 * 页面外壳不含任何协议分支，差异仅经描述符、能力声明与可选插槽表达。
 * 对端名称/副标题与方向文案以 ResourceStr 承载，随系统语言切换。
 */
export interface SessionDisplayDescriptor {
  // 对端标题：对端名称非空时为原字符串，缺失时为本地化回退文案
  peerTitle: ResourceStr
  // 对端副标题：通常为对端 IP，缺失时为空
  peerSubtitle: ResourceStr
  badges: Array<string>
  // 对端设备类型（驱动详情页设备图标；缺失/未知时为 'mobile'）
  deviceType: string
  // MTA 来源品牌标识：存在即表示对端为互传（MTA）来源（-1 为未知品牌，回退默认 MTA 图标）；
  // 非 MTA 来源不设置（undefined），设备卡据此选择设备类型图标
  mtaBrandId?: number
  directionLabel: ResourceStr
  supportsTextPreview: boolean
  textPreview?: string
}

// ── 可变实体 ──

/** 会话内的单个文件（@Trace 字段支持列表行内刷新）。 */
@ObservedV2
export class SessionFile {
  fileId: string = ''
  fileName: string = ''
  fileType: string = ''
  totalBytes: number = 0
  // 文件夹聚合行显示的文件数（普通文件条目为空）
  folderFileCount?: number
  // 同一文件在一次会话内的第几次出现（Web 下载由访问会话按 token 区分，通常为 1）
  occurrence: number = 1
  // 校验和/哈希（协议或链路提供时记录，未提供为空串）
  checksum: string = ''
  // 该文件在磁盘上的位置（空串表示不可预览）：用于按路径读取文本内容
  path: string = ''
  @Trace bytesSent: number = 0
  @Trace stage: SessionFileStage = SessionFileStage.waiting
}

/** 一次用户可见的有界传输活动。 */
@ObservedV2
export class TransferSession {
  // 统一会话标识（由适配器生成，含来源前缀）
  id: string = ''
  protocolKey: string = ''
  // 适配器侧协议标识（供适配器维护映射，进度归属不依赖文件标识回退匹配）
  protocolSessionId: string = ''
  dataFlow: SessionDataFlow = SessionDataFlow.outbound
  initiatedBy: SessionInitiator = SessionInitiator.local
  @Trace stage: SessionStage = SessionStage.active
  // 是否为手动输入的文本消息会话（非文本文件）；创建后不变，不参与进度刷新
  textMessage: boolean = false
  // 内容类型与文件夹摘要：创建后不变；历史归档据此决定摘要/逐文件明细
  contentKind: SessionContentKind = SessionContentKind.files
  folder?: SessionFolderInfo = undefined
  // 协议在逐文件清单可用前声明的文件总数（0 表示未知）：仅用于实时展示，
  // 真实清单回填后清零；终态展示与归档历史一律以 files.length 为准
  @Trace declaredFileCount: number = 0
  peer: SessionPeer = emptyPeer()
  @Trace files: Array<SessionFile> = []
  @Trace bytesSent: number = 0
  @Trace totalBytes: number = 0
  // 准备（校验和计算）阶段进度：只承载准备字节，与传输进度（bytesSent/totalBytes）严格分离。
  // prepTotalBytes 为 0 表示当前不处于准备阶段。
  @Trace prepBytes: number = 0
  @Trace prepTotalBytes: number = 0
  // 离散阶段规则文案（无字节进度的协议使用；以资源承载以便随语言切换）
  @Trace stageText: ResourceStr = ''
  // 对端已确认接收（发送侧 prepare-upload 成功返回，或协议阶段进入实际传输）：
  // 用于展示状态在首个字节进度之前即从待确认切换为传输中；仅内存态，不随历史归档持久化
  @Trace peerAccepted: boolean = false
  @Trace errorMessage: string = ''
  // 协议/链路错误码（无法取得时为空串）
  @Trace errorCode: string = ''
  // 本机设备标识（昵称 / 承载会话的 IP / 网卡接口名）：创建会话时按对端 IP 选择承载接口
  // （发送方向跨网段时取默认路由接口；对端 IP 缺失/非法时留空）；写入历史以支撑详情展示
  localAlias: string = ''
  localIp: string = ''
  localInterfaceName: string = ''
  // 传输性能指标（不可得时为 0）
  @Trace averageSpeedBps: number = 0
  @Trace peakSpeedBps: number = 0
  // 会话开始时刻（创建/确认时刻）：列表排序与历史归档使用
  startedAt: number = 0
  // 实际开始传输时刻（首个字节进度）；0 表示尚未传输过字节。
  // 耗时与平均速度以此起点计时，不把等待确认、校验和计算与建链时间计入传输耗时
  transferStartedAt: number = 0
  @Trace finishedAt: number = 0
  capabilities: SessionCapabilities = defaultCapabilities()
  @Trace timeline: Array<SessionTimelineEvent> = []
}

// ── 纯逻辑辅助 ──

/** 是否终态。 */
export function isTerminalStage(stage: SessionStage): boolean {
  return stage === SessionStage.succeeded || stage === SessionStage.partiallyFailed ||
    stage === SessionStage.failed || stage === SessionStage.cancelled ||
    stage === SessionStage.declined;
}

/**
 * 是否处于准备态（校验和计算中）：非终态且已置入准备分母（prepTotalBytes > 0）。
 * 准备进度只经 prepBytes/prepTotalBytes 承载，绝不写入 bytesSent/totalBytes。
 */
export function isPreparing(session: TransferSession): boolean {
  return !isTerminalStage(session.stage) && session.prepTotalBytes > 0;
}

/**
 * 会话当前应展示的文件数：
 * 逐文件清单尚不可用时（如 MTA 接收在下载前只有一条占位条目）取协议声明的文件总数；
 * 声明值缺失或已进入终态时回退真实清单条数，与归档历史保持同一规则。
 */
export function displayFileCount(session: TransferSession): number {
  if (!isTerminalStage(session.stage) && session.declaredFileCount > 0) {
    return session.declaredFileCount;
  }
  return session.files.length;
}

/** 起止时刻各自截断毫秒后取差（秒级截断规则）；end 不晚于 start 时为 0。 */
function truncatedElapsedMs(start: number, end: number): number {
  if (end <= start) {
    return 0;
  }
  return (Math.floor(end / 1000) - Math.floor(start / 1000)) * 1000;
}

/**
 * 耗时（毫秒，展示规则）：起止时刻各自截断毫秒后取差，不足 1 秒记 1 秒
 * （短时长同样真实发生过，不因截断成 0 而退化为占位符）。
 * 起点缺失（0）或结束早于起点（时钟异常）时返回 0，由展示层降级为占位符。
 */
export function displayDurationMs(start: number, end: number): number {
  if (start <= 0 || end < start) {
    return 0;
  }
  let elapsed: number = truncatedElapsedMs(start, end);
  return elapsed > 0 ? elapsed : 1000;
}

/** 是否成功类终态（用于聚合成败汇总）。 */
export function isSuccessStage(stage: SessionStage): boolean {
  return stage === SessionStage.succeeded;
}

/** 统一状态 → 历史结果（非终态返回 undefined）。 */
export function outcomeForStage(stage: SessionStage): SessionHistoryOutcome | undefined {
  if (stage === SessionStage.succeeded) {
    return SessionHistoryOutcome.succeeded;
  }
  if (stage === SessionStage.partiallyFailed) {
    return SessionHistoryOutcome.partiallyFailed;
  }
  if (stage === SessionStage.failed) {
    return SessionHistoryOutcome.failed;
  }
  if (stage === SessionStage.cancelled) {
    return SessionHistoryOutcome.cancelled;
  }
  if (stage === SessionStage.declined) {
    return SessionHistoryOutcome.declined;
  }
  return undefined;
}

/** 默认能力声明（不支持任何动作）。 */
export function defaultCapabilities(): SessionCapabilities {
  return {
    canCancel: false,
    canRetry: false,
    needsConfirm: false,
    hasByteProgress: true,
    canSaveToGallery: false,
    hasVerify: false
  };
}

/** 空对端（匿名）。 */
export function emptyPeer(): SessionPeer {
  return { displayName: '', badges: [] };
}

/** 会话动作可用性：任务列表行与会话详情页共用的统一动作规则。 */
export interface SessionActionAvailability {
  canConfirm: boolean
  canDecline: boolean
  canCancel: boolean
}

/**
 * 解析会话可用动作（纯函数）：统一动作规则的单一事实源（SSOT，Single Source of Truth）。
 * - 待确认且适配器声明需确认：可确认、可拒绝（文本消息会话沿用同一判定，仅按钮标签不同）；
 * - 非终态且适配器声明可取消：可取消（该规则天然覆盖发送任务「等待对端接收/确认」阶段）。
 * 可用性与是否文本消息无关，按钮标签由调用方自行选择。
 */
export function resolveSessionActions(stage: SessionStage,
  capabilities: SessionCapabilities): SessionActionAvailability {
  let awaiting: boolean = stage === SessionStage.awaitingConfirmation && capabilities.needsConfirm;
  return {
    canConfirm: awaiting,
    canDecline: awaiting,
    canCancel: !isTerminalStage(stage) && capabilities.canCancel
  };
}

/**
 * 展示用状态（纯函数）：本地发起的外发会话在尚未获得对端确认、无任何传输进度时
 * （`peerAccepted` 为假且 `transferStartedAt` / `bytesSent` 均为 0），按「待确认」展示；
 * 其余情况返回会话实际阶段。
 * - 对端确认由发送侧 prepare-upload 成功事件写入 `peerAccepted`（确认瞬间即切换为传输中）；
 * 字节进度作为回退，不依赖事件必达；
 * - 准备态（校验和计算）不属于等待对端确认，按实际阶段展示；
 * - 仅影响展示规则，不改变动作判定（取消仍按 active + canCancel 分发）。
 */
export function displayStageOf(session: TransferSession): SessionStage {
  if (session.stage !== SessionStage.active) {
    return session.stage;
  }
  if (session.dataFlow !== SessionDataFlow.outbound ||
    session.initiatedBy !== SessionInitiator.local) {
    return session.stage;
  }
  if (isPreparing(session)) {
    return session.stage;
  }
  if (session.peerAccepted || session.transferStartedAt > 0 || session.bytesSent > 0) {
    return session.stage;
  }
  return SessionStage.awaitingConfirmation;
}
