/**
 * SourceEmptyStateModels.ets — 设备来源空态与合并空态分区纯逻辑
 *
 * 解析来源空态动态提示与主操作，并给出多来源全空合并空态的分区顺序；
 * 与界面解耦，供发送目标区与设备端测试共用同一口径。
 */

import { DeviceSourceDescriptor } from './Registries';

/** 合并空态中网页传输分区的固定键（不是设备来源，不参与来源注册表） */
export const COMBINED_EMPTY_SECTION_KEY_WEB: string = 'web';

/** 来源空态提示文案：声明 dynamicHint 时按当前权限与蓝牙状态求值并优先于静态 hint。 */
export function resolveSourceEmptyStateHint(
  descriptor: DeviceSourceDescriptor,
  bluetoothPermissionGranted: boolean,
  bluetoothOff: boolean
): ResourceStr {
  return descriptor.emptyState.dynamicHint !== undefined ?
    descriptor.emptyState.dynamicHint(bluetoothPermissionGranted, bluetoothOff) : descriptor.emptyState.hint;
}

/** 来源空态主操作文案：未声明 actionText 或当前状态无需操作时返回 undefined。 */
export function resolveSourceEmptyStateActionText(
  descriptor: DeviceSourceDescriptor,
  bluetoothPermissionGranted: boolean
): ResourceStr | undefined {
  return descriptor.emptyState.actionText !== undefined ?
    descriptor.emptyState.actionText(bluetoothPermissionGranted) : undefined;
}

/**
 * 合并空态（多来源全部无设备）的分区顺序：网页传输不依赖设备发现、可用性最高，固定排第一；
 * 其余按可见设备来源顺序展示（LocalSend、互传联盟）。
 */
export function combinedEmptyStateSectionKeys(visibleSourceKeys: Array<string>): Array<string> {
  let keys: Array<string> = [COMBINED_EMPTY_SECTION_KEY_WEB];
  for (let i = 0; i < visibleSourceKeys.length; i++) {
    keys.push(visibleSourceKeys[i]);
  }
  return keys;
}
