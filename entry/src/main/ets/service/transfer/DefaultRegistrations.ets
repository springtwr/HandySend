/**
 * DefaultRegistrations.ets — 协议默认注册（设备来源 / 传输方式 / 设置分组）
 *
 * 这是「新增协议」的唯一接入清单之一：协议在此注册描述符与适配器即可被
 * 发送页、任务与设置页通用渲染，无需改动页面外壳。
 */

import {
  DeviceSourceDescriptor,
  SettingGroupDescriptor,
  SettingsGroupVisibilityState,
  TransferMethodDescriptor,
  TransferMethodGroup
} from '../../model/transfer/Registries';
import { DiscoveredDevice, EmptyStateLink } from '../../model/Types';
import { registerSource } from './DeviceSourceRegistry';
import { registerMethod } from './TransferMethodRegistry';
import { registerSettingsGroup } from './SettingsGroupRegistry';
import { getDiscoveredDevices } from '../repository/DiscoveryRepository';
import {
  applyMtaReceiveEnabled,
  getMtaDiscoveredDevices,
  startMtaDiscoveryScan
} from '../repository/MtaRepository';
import { MtaBluetoothStatus } from '../../model/mta/MtaDiscoveryModels';
import { isMtaDevice } from '../../model/mta/MtaMainModels';
import { getLocalSendEnabled, getMtaEnabled } from '../repository/SettingsRepository';
import { getAppContext, triggerRefresh } from '../repository/AppCore';
import {
  announcePermissionSettingOpening,
  guideToBluetoothPermissionSetting,
  isBluetoothPermissionGranted,
  requestBluetoothPermission
} from '../PermissionService';
import { MtaEmptyStateHint, resolveMtaEmptyState } from '../../model/mta/MtaEmptyStateModels';
import { errorText } from '../../utils/FormatUtil';
import { getLogger } from '../../utils/Logger';
import { LogDomains } from '../../common/LogDomains';

const logger = getLogger(LogDomains.GENERAL, 'HandySend:DefaultRegistrations', '注册');

// ── 方式动作分发（由发送页注入真实副作用：弹窗/导航/分享链接） ──

let methodDispatcher: ((key: string) => void) | undefined = undefined;

/** 注入方式动作分发（发送页 onAppear 时调用）。 */
export function setTransferMethodDispatcher(dispatcher: (key: string) => void): void {
  methodDispatcher = dispatcher;
}

function dispatch(key: string): void {
  if (methodDispatcher !== undefined) {
    methodDispatcher(key);
  }
}

// ── 设备来源 ──

/** LocalSend 下载入口：国内加速地址（下载页内同时声明可访问时优先从官方地址下载）。 */
export const LOCALSEND_DOWNLOAD_LINKS: Array<EmptyStateLink> = [
  {
    label: $r('app.string.localsend_download_address'),
    url: 'https://gitcode.com/springtwr/localsend-ohos/releases'
  }
];

/** 非 MTA 的局域网设备（LocalSend 来源）。 */
function localSendDevices(): Array<DiscoveredDevice> {
  let all = getDiscoveredDevices();
  let result: Array<DiscoveredDevice> = [];
  for (let i = 0; i < all.length; i++) {
    if (!isMtaDevice(all[i])) {
      result.push(all[i]);
    }
  }
  return result;
}

/** MTA（互传联盟）来源设备。 */
function mtaDevices(): Array<DiscoveredDevice> {
  return getMtaDiscoveredDevices();
}

// MTA 空态权限流程防重入：快速连点只执行一次
let mtaPermissionRequestInFlight: boolean = false;

/**
 * MTA 空态「开启权限」用户主动操作：申请蓝牙权限，被拒后播报并引导到权限设置；
 * 授权成功后补启 MTA 接收与发现扫描并刷新页面（自动/事件路径不调用此入口）。
 */
async function requestMtaBluetoothPermissionFromEmptyState(): Promise<void> {
  if (mtaPermissionRequestInFlight) {
    return;
  }
  mtaPermissionRequestInFlight = true;
  try {
    let context = getAppContext();
    if (context === undefined) {
      logger.warn('互传空态申请蓝牙权限失败：缺少应用上下文');
      return;
    }
    let granted: boolean = await requestBluetoothPermission(context);
    if (!granted) {
      logger.info('互传空态申请蓝牙权限未通过，引导权限设置');
      announcePermissionSettingOpening(context);
      await guideToBluetoothPermissionSetting(context);
      granted = isBluetoothPermissionGranted();
    }
    if (!granted) {
      logger.info('用户未授予蓝牙权限，互传保持不可用');
      return;
    }
    logger.info('互传空态已获得蓝牙权限，恢复接收与发现扫描');
    applyMtaReceiveEnabled();
    startMtaDiscoveryScan();
    triggerRefresh();
  } finally {
    mtaPermissionRequestInFlight = false;
  }
}

/** 注册协议默认的设备来源描述符。 */
export function registerDefaultSources(): void {
  let localSend: DeviceSourceDescriptor = {
    key: 'localsend',
    label: $r('app.string.discovery_source_localsend'),
    icon: $r('app.media.ic_tab_send'),
    order: 10,
    favoritable: true,
    deviceSource: true,
    enabled: (): boolean => getLocalSendEnabled(),
    emptyState: {
      text: $r('app.string.no_devices_found'),
      hint: $r('app.string.discovery_empty_hint_localsend'),
      hintVisible: (): boolean => true,
      links: LOCALSEND_DOWNLOAD_LINKS
    },
    discoveryProvider: localSendDevices
  };
  registerSource(localSend);

  let mta: DeviceSourceDescriptor = {
    key: 'mta',
    label: $r('app.string.discovery_source_mta'),
    icon: $r('app.media.ic_tab_receive'),
    order: 20,
    favoritable: false,
    deviceSource: true,
    enabled: (): boolean => getMtaEnabled(),
    emptyState: {
      text: $r('app.string.mta_devices_empty'),
      // 权限缺失优先说明；状态由响应式镜像传入，权限已授予后仅在「确认关闭」时切换为开启蓝牙提示，
      // 不可确定/已开启展示常驻原因提示
      dynamicHint: (bluetoothPermissionGranted: boolean, bluetoothOff: boolean): ResourceStr => {
        if (!bluetoothPermissionGranted) {
          return $r('app.string.mta_permission_missing_hint');
        }
        let decision = resolveMtaEmptyState(true,
          bluetoothOff ? MtaBluetoothStatus.DISABLED : MtaBluetoothStatus.UNKNOWN);
        return decision.hint === MtaEmptyStateHint.BLUETOOTH_OFF ?
          $r('app.string.mta_bluetooth_off') : $r('app.string.mta_devices_empty_hint');
      },
      hint: $r('app.string.mta_devices_empty_hint'),
      hintVisible: (): boolean => true,
      actionText: (bluetoothPermissionGranted: boolean): ResourceStr | undefined => {
        return bluetoothPermissionGranted ? undefined : $r('app.string.mta_permission_open_action');
      },
      action: (): void => {
        requestMtaBluetoothPermissionFromEmptyState().catch((e: Error): void => {
          logger.warn('互传空态权限流程异常：' + errorText(e));
        });
      }
    },
    discoveryProvider: mtaDevices
  };
  registerSource(mta);

  // 网页分享（浏览器下载）不对应可发现设备：注册来源描述符仅为统一会话条目提供「来源协议标签」。
  // 空发现数据源使其不会成为发送页来源标签（标签按「曾发现过设备」出现）。
  let web: DeviceSourceDescriptor = {
    key: 'web',
    label: $r('app.string.discovery_source_web'),
    icon: $r('app.media.ic_tab_send'),
    order: 30,
    favoritable: false,
    deviceSource: false,
    enabled: (): boolean => false,
    emptyState: {
      text: $r('app.string.no_devices_found'),
      hint: $r('app.string.no_devices_found'),
      hintVisible: (): boolean => false
    },
    discoveryProvider: (): Array<DiscoveredDevice> => []
  };
  registerSource(web);
}

// ── 传输方式 ──

/** 注册协议默认的传输方式描述符（「网页」组与「其它方式」组）。 */
export function registerDefaultMethods(): void {
  let byIp: TransferMethodDescriptor = {
    key: 'by-ip',
    label: $r('app.string.send_method_ip'),
    icon: $r('app.media.ic_tab_send'),
    group: TransferMethodGroup.other,
    order: 30,
    // 按 IP 直连仍走 LocalSend 协议，随总开关置灰
    available: (): boolean => getLocalSendEnabled(),
    action: (): void => {
      dispatch('by-ip');
    }
  };
  registerMethod(byIp);

  let favorites: TransferMethodDescriptor = {
    key: 'favorites',
    label: $r('app.string.send_zone_favorites'),
    icon: $r('app.media.ic_tab_send'),
    group: TransferMethodGroup.other,
    order: 40,
    // 收藏可包含 LocalSend 与 MTA 设备：任一来源开启即可打开面板（面板内按开关过滤）
    available: (): boolean => getLocalSendEnabled() || getMtaEnabled(),
    action: (): void => {
      dispatch('favorites');
    }
  };
  registerMethod(favorites);
}

// ── 设置分组 ──

/**
 * 注册默认设置分组：按使用频率顺序排列——
 * 本机 → 传输方式 → 接收与发送 → LocalSend → MTA（互传联盟）→ 网页传输 → 外观 → 更多。
 * 通用组与协议组共用同一 order 序列（见 SettingsGroupRegistry.listSettingsGroups）。
 */
export function registerDefaultSettingsGroups(): void {
  let base: SettingGroupDescriptor = {
    key: 'base',
    title: $r('app.string.settings_group_base'),
    order: 10,
    protocol: false,
    sectionKey: 'base'
  };
  registerSettingsGroup(base);

  let transferModes: SettingGroupDescriptor = {
    key: 'transfer_modes',
    title: $r('app.string.settings_group_transfer_modes'),
    order: 20,
    protocol: false,
    sectionKey: 'transfer_modes'
  };
  registerSettingsGroup(transferModes);

  let general: SettingGroupDescriptor = {
    key: 'general',
    title: $r('app.string.settings_group_receive_send'),
    order: 30,
    protocol: false,
    sectionKey: 'general'
  };
  registerSettingsGroup(general);

  let localSend: SettingGroupDescriptor = {
    key: 'localsend',
    title: $r('app.string.settings_source_localsend'),
    order: 40,
    protocol: true,
    sectionKey: 'localsend',
    visible: (state: SettingsGroupVisibilityState): boolean => state.localSendEnabled
  };
  registerSettingsGroup(localSend);

  let mta: SettingGroupDescriptor = {
    key: 'mta',
    title: $r('app.string.mta_settings'),
    order: 50,
    protocol: true,
    sectionKey: 'mta',
    visible: (state: SettingsGroupVisibilityState): boolean => state.mtaEnabled
  };
  registerSettingsGroup(mta);

  let web: SettingGroupDescriptor = {
    key: 'web',
    title: $r('app.string.web_settings'),
    order: 55,
    protocol: true,
    sectionKey: 'web',
    visible: (state: SettingsGroupVisibilityState): boolean => state.webSendAllowed
  };
  registerSettingsGroup(web);

  let appearance: SettingGroupDescriptor = {
    key: 'appearance',
    title: $r('app.string.appearance_settings'),
    order: 60,
    protocol: false,
    sectionKey: 'appearance'
  };
  registerSettingsGroup(appearance);

  let more: SettingGroupDescriptor = {
    key: 'more',
    title: $r('app.string.more_settings'),
    order: 70,
    protocol: false,
    sectionKey: 'more'
  };
  registerSettingsGroup(more);
}

/** 注册全部默认项（门面初始化时调用；幂等由注册表覆盖语义保证）。 */
export function registerProtocolDefaults(): void {
  registerDefaultSources();
  registerDefaultMethods();
  registerDefaultSettingsGroups();
  // 桩协议仅用于扩展性测试（测试期由用例显式调用 registerStubProtocol），
  // 生产流程不注册，避免桩来源标签与桩设置分组出现在发送页与设置页。
}
