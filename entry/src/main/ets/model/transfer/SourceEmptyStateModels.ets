/**
 * SourceEmptyStateModels.ets — 设备来源空态纯逻辑
 *
 * 解析来源空态动态提示与主操作，并在多来源全空的合并空态中选取优先来源；
 * 与界面解耦，供发送目标区与设备端测试共用同一口径。
 */

import { DeviceSourceDescriptor } from './Registries';

/** 来源空态提示文案：声明 dynamicHint 时按当前状态求值并优先于静态 hint。 */
export function resolveSourceEmptyStateHint(
  descriptor: DeviceSourceDescriptor,
  bluetoothPermissionGranted: boolean
): ResourceStr {
  return descriptor.emptyState.dynamicHint !== undefined ?
    descriptor.emptyState.dynamicHint(bluetoothPermissionGranted) : descriptor.emptyState.hint;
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
 * 合并空态（多来源全部无设备）下优先采用的来源：首个当前状态下提供可用空态主操作
 * （actionText 返回非 undefined）的来源（如互传权限缺失）。无此类来源时返回 undefined，调用点保持通用合并空态。
 */
export function selectCombinedEmptyStatePrioritySource(
  sources: Array<DeviceSourceDescriptor>,
  bluetoothPermissionGranted: boolean
): DeviceSourceDescriptor | undefined {
  for (let i = 0; i < sources.length; i++) {
    if (resolveSourceEmptyStateActionText(sources[i], bluetoothPermissionGranted) !== undefined) {
      return sources[i];
    }
  }
  return undefined;
}
