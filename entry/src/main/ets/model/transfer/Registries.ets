/**
 * Registries.ets — 三类注册表描述符类型（来源 / 方式 / 设置分组）
 *
 * 发送页与设置页对协议零硬编码：由协议注册描述符，页面通用渲染。
 */

import { DiscoveredDevice, EmptyStateLink } from '../Types';

// ── 设备来源注册表 ──

/** 来源空态描述（含条件化引导，如蓝牙/WLAN 未开时引导开启）。 */
export interface SourceEmptyStateDescriptor {
  text: ResourceStr
  // 动态副提示（可选）：设置后优先于 hint；入参为蓝牙权限是否已授予与蓝牙是否确认关闭（如互传切换权限缺失/开启蓝牙提示）
  dynamicHint?: (bluetoothPermissionGranted: boolean, bluetoothOff: boolean) => ResourceStr
  hint: ResourceStr
  // 引导是否展示（条件化：如蓝牙未开启时才提示）
  hintVisible: () => boolean
  // 空态附带地址入口（可选，如引导对方设备下载对应协议客户端）
  links?: Array<EmptyStateLink>
  // 地址区上方的说明文案（可选，仅 links 非空时展示）
  linksHint?: ResourceStr
  // 空态主操作（可选）：按当前状态返回操作文案，返回 undefined 时隐藏操作入口；入参为蓝牙权限是否已授予
  actionText?: (bluetoothPermissionGranted: boolean) => ResourceStr | undefined
  actionIcon?: Resource
  action?: () => void
}

/** 设备来源描述符（每个协议注册一份）。 */
export interface DeviceSourceDescriptor {
  key: string
  label: ResourceStr
  icon: Resource
  // 排序值越小越靠前
  order: number
  // 是否参与收藏体系（MTA 等非 LocalSend 来源不参与）
  favoritable: boolean
  // 是否作为发送页设备来源参与展示（网页来源仅用于会话来源标签，设为 false）
  deviceSource: boolean
  // 来源当前是否启用（协议总开关，关闭时发送页不展示该来源）
  enabled: () => boolean
  emptyState: SourceEmptyStateDescriptor
  // 该来源的发现数据源（发送页目标区通用渲染）
  discoveryProvider: () => Array<DiscoveredDevice>
}

// ── 传输方式注册表 ──

/** 方式分组：「网页」类（网页发送/接收）与「其它方式」（指定 IP 等）。 */
export enum TransferMethodGroup {
  web = 'web',
  other = 'other'
}

/** 传输方式描述符（不经设备发现的其它发起/接收方式）。 */
export interface TransferMethodDescriptor {
  key: string
  label: ResourceStr
  icon: Resource
  group: TransferMethodGroup
  order: number
  // 可用条件（如分享进行中时不可用）
  available: () => boolean
  action: () => void
}

// ── 设置分组注册表 ──

/** 设置分组可见性判断所需的协议总开关快照（由设置页按响应式 ViewModel 状态提供）。 */
export interface SettingsGroupVisibilityState {
  localSendEnabled: boolean
  mtaEnabled: boolean
  webSendAllowed: boolean
}

/** 设置分组描述符（通用组固定 + 协议组动态）。 */
export interface SettingGroupDescriptor {
  key: string
  title: ResourceStr
  // 排序值越小越靠前
  order: number
  // true = 协议注册的分组；false = 通用分组
  protocol: boolean
  // 页面装配用的分组渲染键（页面据此装配已知分区组件）
  sectionKey: string
  // 是否渲染该分组的分组标题：缺省（未设置）视为渲染；
  // 置假用于"首张卡片直接作为内容区首元素"的分组（不渲染标题）
  showTitle?: boolean
  // 可选：按协议总开关决定分组是否显示（缺省始终显示），用于关闭某传输方式时隐藏对应设置分组
  visible?: (state: SettingsGroupVisibilityState) => boolean
}
