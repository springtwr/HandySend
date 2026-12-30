// ── 枚举类型 ──

import { image } from '@kit.ImageKit';

export enum AutoConfirmMode {
  off = 'off',
  paired = 'paired',
  on = 'on'
}

export enum SendSessionStatus {
  waiting = 'waiting',
  sending = 'sending',
  finished = 'finished',
  finishedWithErrors = 'finishedWithErrors',
  declined = 'declined',
  cancelled = 'cancelled',
  tooManyAttempts = 'tooManyAttempts',
  recipientBusy = 'recipientBusy',
  timeout = 'timeout',
  pinRequired = 'pinRequired'
}

// ── 数据类型 ──

/** 空态内的可点击地址：名称作展示，url 同时作为可见地址与打开目标。 */
export interface EmptyStateLink {
  label: ResourceStr
  url: string
}

/** 空态分区图标类型：系统符号用 SymbolGlyph 渲染，图片/SVG 资源按品牌色着色渲染。 */
export enum EmptyStateSectionIconKind {
  symbol = 'symbol',
  image = 'image'
}

/** 空态分区主操作（浅蓝底胶囊按钮）。 */
export interface EmptyStateSectionAction {
  text: ResourceStr
  onAction: () => void
}

/** 空态分区：多方式并列时各自展示图标、标题、说明与可选操作/地址入口。 */
export interface EmptyStateSection {
  key: string
  title: ResourceStr
  iconKind: EmptyStateSectionIconKind
  icon: Resource
  hint?: ResourceStr
  action?: EmptyStateSectionAction
  links?: Array<EmptyStateLink>
}

export interface DeviceChannel {
  host: string
  port: number
  protocol: string
}

export interface DiscoveredDevice {
  alias: string
  ip: string
  port: number
  fingerprint: string
  version: string
  deviceModel: string
  deviceType: string
  protocol: string
  lastSeen: number
  channels: Array<DeviceChannel>
  // ── MTA（互传联盟）来源可选字段（仅 protocol === 'mta' 时有效） ──
  // MTA 设备以 BLE 设备标识为唯一键（同时用作 fingerprint），与 LocalSend 指纹互不干扰。
  mtaBleAddress?: string
  mtaSenderIdHex?: string
  mtaBrandId?: number
  mtaBrandName?: string
  mtaIs5Ghz?: boolean
  mtaRssi?: number
}

// ── 网络接口类型 ──

export enum NetworkType {
  wifi = 'wifi',
  cellular = 'cellular',
  ethernet = 'ethernet',
  // VPN 与隧道接口（tun/tap、WireGuard、EasyTier、ZeroTier 等），跨网传输的主要通道
  vpn = 'vpn',
  // 容器网桥接口（anco、docker、veth、br-<网络 ID> 等），本机处于网关侧
  bridge = 'bridge',
  unknown = 'unknown'
}

export interface NetworkInterface {
  ip: string
  prefixLength: number
  type: NetworkType
  isDefault: boolean // 是否为默认网络
  isHotspot: boolean // 是否为热点（SoftAP）接口
  name: string // 接口名（如 "wlan0"、"eth0"）
}

export interface LocalDeviceInfo {
  alias: string
  fingerprint: string
  ip: string // 默认 IP
  interfaces: Array<NetworkInterface> // 所有网卡
}

export interface PendingRequestFile {
  fileId: string
  fileName: string
  size: number
  fileType: string
  preview?: string
  sha256?: string
}

export interface PendingRequest {
  sessionId: string
  senderAlias: string
  senderFingerprint: string
  senderProtocol: string
  // 原生 prepare_upload 事件携带的发送方网络身份。
  // 在轮询回退路径上为空（该路径缺少这些字段）；调用方
  // 然后回退到基于发现的查找。
  senderIp: string
  senderDeviceType: string
  senderDeviceModel: string
  // 事件层已自动确认并接收请求时为 true。
  // 传输页仍会路由并自动确认，使用户看到
  // 进度/完成而非静默后台保存。
  autoConfirmed: boolean
  files: Array<PendingRequestFile>
}

export interface TransferProgress {
  sessionId: string
  fileId: string
  bytesSent: number
  totalBytes: number
  filePath: string
}

// ── 传输页展示层类型 ──

// 传输页文件元数据，供渲染文件清单（无需重复查询仓库）。
export interface TransferFileDescriptor {
  fileId: string
  fileName: string
  size: number
  fileType: string
  // 图库来源的动态照片标记：false 表示普通图片，发送前可跳过媒体库 subtype 查询；
  // undefined 表示来源未提供标记（文件选择器、文件夹等），仍需按内容探测。
  isLivePhoto?: boolean
  // 发送预处理前的原始定位（图库 URI 或原磁盘路径）：动态照片生成临时文件后，
  // 会话详情据此绑定原始位置，实际发送仍使用 fileUris 中的生成文件。
  originalPath?: string
}

export interface SendFileItem {
  fileId: string
  filePath: string
  fileName: string
  fileType: string
  size: number
  preview?: string
  hash?: string
  // 源文件修改时间（Unix 毫秒，可缺省）；用于接收端还原文件时间
  lastModified?: number
  // 暂存阶段已打开的只读源句柄：发送据此 dup（Rust 以 pread 从文件头读取），
  // 校验和 dup 后归位偏移，网页分享直接借用
  sourceFd?: number
  // 走路径模式：不打开 fd，发送时把 filePath 交给 Rust 逐文件打开。
  // 文件夹条目与文档 Picker 条目使用；图库来源仍用 fd。
  pathSource?: boolean
  // 图库来源的动态照片标记：false 表示普通图片，发送前可跳过媒体库 subtype 查询；
  // undefined 表示来源未提供标记（文件选择器、文件夹等），仍需按内容探测。
  isLivePhoto?: boolean
  // 发送预处理前的原始定位：动态照片 filePath 被替换为缓存生成文件后，
  // 会话详情与历史记录仍绑定原始位置；实际发送继续使用 filePath。
  originalPath?: string
}

/**
 * 已读到的源文件元数据（大小 + 修改时间）：
 * 暂存阶段补全后随发送准备一并传入，避免准备层为同一批文件再次逐项 open/stat。
 * wireName/sourcePath 仅文件夹与文档路径模式使用：
 * - wireName 是发送给对端的相对路径（优先于 URI 末段）；
 * - sourcePath 是本机读取路径（优先于 URI）。
 */
export interface SourceFileMeta {
  size: number
  lastModified: number
  wireName?: string
  sourcePath?: string
}

export interface LogEntry {
  timestamp: number
  level: string
  tag: string
  message: string
}

/** 诊断日志页从文件尾部解析出的单行条目（offset 为文件内字节偏移，用于稳定列表键）。 */
export interface LogViewEntry extends LogEntry {
  offset: number
}

export interface StagedFile {
  uri: string
  fileName: string
  fileType: string
  isImage: boolean
  // 文件夹聚合条目：uri 为目录 URI，fileName 为目录名；
  // 发送时通过 ViewModel 的扫描缓存展开，不逐文件进入暂存列表。
  isFolder?: boolean
  folderFileCount?: number
  folderTotalBytes?: number
  folderScanId?: string
  isManualText?: boolean
  // 手输文本是否已随某次发送发起（已发起 = 其持久文件不再随暂存列表清理删除）
  persisted?: boolean
  // 手输文本的正文预览（换行折叠为空格）：列表以正文代替沙箱文件名展示
  textPreview?: string
  // 源文件修改时间（Unix 毫秒，可缺省）：暂存时由异步补全读取原文件属性，
  // 随发送文件 JSON 传递，供接收端还原文件时间
  lastModified?: number
  // 文件字节数（异步补全，缺省表示尚未读取）
  size?: number
  // 图库原图元数据：选择器 URI 末段可能是兼容 JPEG 名，列表展示以媒体库为准
  displayName?: string
  displaySize?: number
  // 图库资产是否为动态照片（媒体库 PHOTO_SUBTYPE 判定，仅用于列表标签）
  isLivePhoto?: boolean
  // 视频缩略图（异步懒加载生成）；未生成/失败时为 undefined（显示类型图标）
  previewPixelMap?: image.PixelMap
}

// ── 相册保存相关类型 ──

export interface MediaFileInfo {
  filePath: string
  fileName: string
  fileType: string
  isImage: boolean
  // 动态照片的视频部分（存在时按 MOVING_PHOTO 双资源保存）
  liveVideoPath?: string
  // 动态照片封面时间（毫秒）
  liveStillTimeMs?: number
}

export interface GallerySaveResult {
  successCount: number
  failCount: number
  errors: Array<string>
}

// ── 设备收藏与媒体保存类型 ──

export interface FavoriteDevice {
  id: string
  fingerprint: string
  ip: string
  port: number
  alias: string
  customAlias: boolean
  lastProtocol?: string // 上次成功连接的协议 ('http'|'https')；在线被发现同步时刷新并随收藏记录持久化
  // 最近一次从发现同步得到的广播别名：用于「恢复默认别名」。
  // 非空才覆盖；历史收藏记录无该字段时「恢复默认别名」暂不可用，设备上线同步一次后补齐。
  broadcastAlias?: string
  // 以下三项均来自收藏时的发现快照（DiscoveredDevice），随收藏记录持久化，
  // 并在设备在线被发现同步时刷新（非空才覆盖）；用于设备离线后的信息展示。
  deviceModel?: string // 设备型号——离线渲染条目型号徽标与详情页型号的来源
  deviceType?: string // 设备类型——离线渲染设备类型图标的映射来源
  version?: string // LocalSend 协议版本——详情页协议版本号的来源
  // 收藏来源：'mta' 表示互传联盟；缺省按 LocalSend（局域网）处理，兼容历史记录。
  // MTA 收藏的 fingerprint 为 `mta:<发送者 ID>`（见 model/DeviceIdentity.ets）。
  protocol?: string
  // ── 以下字段仅 MTA 收藏使用（来源快照），用于离线展示与自动确认匹配 ──
  mtaSenderIdHex?: string // 对端发送者 ID（跨会话身份，自动确认配对的匹配依据）
  mtaBleAddress?: string // 最近一次发现的 BLE 地址（仅展示/诊断；地址会轮换，不作身份）
  mtaBrandId?: number // 对端品牌标识（-1 表示未知）
  mtaBrandName?: string // 对端品牌名（离线徽标展示）
}

export interface ReceiveHistoryEntry {
  id: string
  fileName: string
  fileType: string
  path: string
  savedToGallery: boolean
  isMessage: boolean
  fileSize: number
  senderAlias: string
  timestamp: number
  // 文件夹条目：一个接收会话只记一条摘要；旧条目缺省按普通文件处理。
  isFolder?: boolean
  // 文件夹内文件总数（普通文件条目缺省为 1）
  fileCount?: number
  // 文件夹内失败文件数（普通文件条目缺省为 0）
  failedCount?: number
  // 兼容契约：仅历史 Web 上传文本消息读取此字段，当前写入路径不产生该字段；
  // 消费方一律按 path 读取文件本身，读取旧历史时识别并清理。
  textContent?: string
}

export interface SendSessionState {
  sessionId: string
  // 统一会话标识（注册表标识）：本发送会话的进度与终态一律经它归属，
  // 不再按逻辑会话标识做首匹配查找
  unifiedSessionId: string
  targetIp: string
  targetAlias: string
  status: SendSessionStatus
  files: Array<SendFileItem>
  totalFiles: number
  // 接收方返回的会话 id（UUID），用于按接收方会话清除/归属该会话的进度条目。
  // 单目标/多目标发送完成时记录；重新发送到同一设备时据此清除旧会话残留进度。
  receiverSessionId?: string
  // 终态错误消息（finishedWithErrors/其他失败状态），供 UI 显示具体原因而非笼统"错误"。
  errorMessage?: string
}

// ── 路由参数类型（Navigation pushPathByName 参数契约） ──

// VerifyPage 验证参数：本地与远端指纹（经 VerifyPageBuilder 传入）。
export interface VerifyPageParams {
  localFingerprint: string
  remoteFingerprint: string
}
