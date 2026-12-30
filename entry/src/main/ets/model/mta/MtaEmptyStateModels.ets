/**
 * MtaEmptyStateModels.ets — MTA 来源空态纯逻辑模型
 *
 * 仅包含无设备、无系统 API 依赖的 MTA 空态判定：蓝牙权限缺失优先于硬件蓝牙关闭，
 * 权限缺失时展示「开启权限」操作入口。供 DefaultRegistrations 与设备端测试共用同一规则。
 */

import { MtaBluetoothStatus } from './MtaDiscoveryModels';

/** MTA 来源空态提示类别 */
export enum MtaEmptyStateHint {
  /** 蓝牙权限缺失 */
  PERMISSION_MISSING = 'permission_missing',
  /** 蓝牙确认关闭 */
  BLUETOOTH_OFF = 'bluetooth_off',
  /** 常驻无设备提示 */
  DEFAULT = 'default'
}

/** MTA 来源空态判定结果 */
export class MtaEmptyStateDecision {
  hint: MtaEmptyStateHint = MtaEmptyStateHint.DEFAULT;
  showPermissionAction: boolean = false;
}

/**
 * 解析 MTA 来源空态：权限缺失优先于硬件蓝牙关闭；权限已授予且蓝牙确认关闭时提示开启蓝牙，
 * 不可确定或已开启时展示常驻无设备提示。仅权限缺失时展示「开启权限」操作。
 */
export function resolveMtaEmptyState(
  bluetoothPermissionGranted: boolean,
  bluetoothStatus: MtaBluetoothStatus
): MtaEmptyStateDecision {
  let decision = new MtaEmptyStateDecision();
  if (!bluetoothPermissionGranted) {
    decision.hint = MtaEmptyStateHint.PERMISSION_MISSING;
    decision.showPermissionAction = true;
    return decision;
  }
  if (bluetoothStatus === MtaBluetoothStatus.DISABLED) {
    decision.hint = MtaEmptyStateHint.BLUETOOTH_OFF;
  }
  return decision;
}
