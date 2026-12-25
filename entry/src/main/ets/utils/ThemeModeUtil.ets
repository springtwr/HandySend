import { ConfigurationConstant } from '@kit.AbilityKit';
import { resourceManager } from '@kit.LocalizationKit';

/** 仅接受明确的浅/深色模式；COLOR_MODE_NOT_SET 或未定义返回 undefined，避免把 -1 误当作浅色 */
export function normalizeColorMode(
  mode: ConfigurationConstant.ColorMode | undefined): ConfigurationConstant.ColorMode | undefined {
  if (mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ||
    mode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT) {
    return mode;
  }
  return undefined;
}

/** 主题设置 + 解析后的系统模式 → 窗口实际应使用的浅/深色；未知/缺失系统模式兜底浅色 */
export function resolveEffectiveColorMode(theme: string,
  systemMode?: ConfigurationConstant.ColorMode): ConfigurationConstant.ColorMode {
  if (theme === 'dark') {
    return ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }
  if (theme === 'light') {
    return ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  }
  return normalizeColorMode(systemMode) ?? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
}

/** resourceManager 颜色模式 → 配置颜色模式；未知值返回 undefined */
export function fromResourceColorMode(mode: resourceManager.ColorMode | undefined):
  ConfigurationConstant.ColorMode | undefined {
  if (mode === resourceManager.ColorMode.DARK) {
    return ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }
  if (mode === resourceManager.ColorMode.LIGHT) {
    return ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  }
  return undefined;
}
