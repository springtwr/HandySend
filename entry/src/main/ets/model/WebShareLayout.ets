/**
 * WebShareLayout.ets — 网页分享面板矮窗紧凑布局的纯布局规则
 *
 * 矮窗（手机横屏、阔折叠外屏、分屏小窗等）：窗口高度低于阈值时启用卡片式紧凑重排，
 * 二维码按可用区域反算边长并优先保证卡片与扫码提示完整可见（极矮窗保底最小边长时由滚动承载）。
 * 高度阈值与项目其它矮屏口径一致，按实际窗口高度判定而不按高宽比断点，避免窗口宽度微调跨比例阈值时布局跳变。
 */

import { DesignTokens } from '../common/DesignTokens'

/** 网页分享紧凑布局窗口高度阈值（vp） */
export const WEB_COMPACT_WINDOW_HEIGHT_VP: number = 600

/** 二维码卡片白底内边距（vp）：WebQrCodeCard 与几何计算共用同一常量 */
export const WEB_QR_CARD_PADDING_VP: number = DesignTokens.space.md

/** 扫码提示预留高度（vp）：提示上间距加最多两行文字，按可用高度反算二维码边长时扣除 */
export const WEB_QR_HINT_RESERVED_VP: number = 48

/** 矮窗下二维码最小边长（vp）：空间不足时保底可扫描尺寸，完整卡片由滚动承载 */
export const WEB_COMPACT_QR_MIN_SIZE_VP: number = 140

/** 窗口高度是否属于矮窗紧凑布局：高度未知（0）按非矮窗处理 */
export function isCompactWebWindow(windowHeightVp: number): boolean {
  return windowHeightVp > 0 && windowHeightVp < WEB_COMPACT_WINDOW_HEIGHT_VP
}

/**
 * 矮窗下二维码边长：在宽度断点基准尺寸内，按可用区域宽高反算可完整容纳的最大边长
 * （扣除卡片内边距与最多两行扫码提示预留）；未测量到可用区域时回退基准尺寸。
 * 放不下最小可扫描边长时保底为 WEB_COMPACT_QR_MIN_SIZE_VP，但不超过基准尺寸；
 * 极端窄窗口可用宽度小于保底卡片宽度时，卡片宽度会超出可用区域，由外层滚动承载。
 */
export function compactQrSize(preferredSizeVp: number, areaWidthVp: number, areaHeightVp: number): number {
  if (preferredSizeVp <= 0) {
    return 0
  }
  if (areaWidthVp <= 0 || areaHeightVp <= 0) {
    return preferredSizeVp
  }
  let fitByWidth: number = Math.floor(areaWidthVp - WEB_QR_CARD_PADDING_VP * 2)
  let fitByHeight: number = Math.floor(
    areaHeightVp - WEB_QR_CARD_PADDING_VP * 2 - WEB_QR_HINT_RESERVED_VP)
  let fitted: number = Math.min(preferredSizeVp, fitByWidth, fitByHeight)
  if (fitted >= WEB_COMPACT_QR_MIN_SIZE_VP) {
    return fitted
  }
  return Math.min(preferredSizeVp, WEB_COMPACT_QR_MIN_SIZE_VP)
}
