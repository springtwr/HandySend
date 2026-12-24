/**
 * TypographyStore.ets — 运行期字号档同步
 *
 * 主页面在窗口尺寸变化时调用：按设备类型与窗口尺寸解析显示档，
 * 仅在显示档变化时更新密集/常规两套响应式字号 token。
 */
import { DesignTokens } from './DesignTokens';
import {
  fontTokensFor,
  resolveTypographyTier,
  TypographyDensity,
  TypographyTier
} from './Typography';

let appliedTier: TypographyTier | undefined = undefined;

/** 按设备类型与窗口尺寸（vp）同步响应式字号；返回当前显示档。 */
export function syncTypographyForWindow(deviceType: string, windowWidthVp: number,
  windowHeightVp: number): TypographyTier {
  let tier: TypographyTier = resolveTypographyTier(deviceType, windowWidthVp, windowHeightVp);
  if (appliedTier === tier) {
    return tier;
  }
  appliedTier = tier;
  DesignTokens.font.apply(fontTokensFor(tier, TypographyDensity.DENSE));
  DesignTokens.regularFont.apply(fontTokensFor(tier, TypographyDensity.REGULAR));
  return tier;
}

/** 读取当前已应用的显示档（未同步前视为手机档）。 */
export function currentTypographyTier(): TypographyTier {
  return appliedTier !== undefined ? appliedTier : TypographyTier.PHONE;
}
