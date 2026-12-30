/**
 * PageLayout.ets — 页面外壳布局辅助（子页面共用）
 *
 * 子页面在宽屏侧边栏形态下不覆盖侧边栏：内容列左侧让出侧边栏宽度，标题栏起始端同样让出；
 * 右侧列内超过最大容器宽度时限宽居中。非侧边栏形态内容全宽，操作型页面不做整页居中限宽。
 */

import { DesignTokens } from './DesignTokens';
import {
  PageTitlePadding,
  getPageContentMaxWidth,
  getPageTitlePaddingVp,
  isPointerInput,
  isWidescreenSideBarLayout
} from './Breakpoints';

// 侧边栏套件能力探测结果：设备级常量，探测一次后缓存
let cachedHdsPatternSupported: boolean | undefined = undefined;

export function supportsHdsPattern(): boolean {
  if (cachedHdsPatternSupported === undefined) {
    cachedHdsPatternSupported = canIUse('SystemCapability.UIDesign.HDSPattern.Standard');
  }
  return cachedHdsPatternSupported;
}

// 宽屏侧边栏形态是否生效：套件能力可用且满足宽屏侧边栏布局判定
export function isWidescreenSideBarActive(widthBp: WidthBreakpoint, heightBp: HeightBreakpoint,
  deviceType: string): boolean {
  return supportsHdsPattern() && isWidescreenSideBarLayout(widthBp, heightBp, deviceType);
}

/** 子页面内容列左侧让出的侧边栏宽度（vp）：非宽屏侧边栏形态为 0。 */
export function getSubPageSidebarInsetVp(widthBp: WidthBreakpoint, heightBp: HeightBreakpoint,
  deviceType: string): number {
  return isWidescreenSideBarActive(widthBp, heightBp, deviceType) ?
    DesignTokens.size.widescreenSideBarWidth : 0;
}

/** 子页面内容最大宽度：仅宽屏侧边栏右侧列限宽，其余形态全宽。 */
export function getSubPageContentMaxWidth(widthBp: WidthBreakpoint, heightBp: HeightBreakpoint,
  deviceType: string): Length {
  return isWidescreenSideBarActive(widthBp, heightBp, deviceType) ?
    getPageContentMaxWidth(widthBp, heightBp, deviceType) : '100%';
}

/** 子页面标题栏起止内边距（vp）：触摸贴可用区域边缘，指针跟随内容居中偏移。 */
export function getSubPageTitlePaddingVp(widthBp: WidthBreakpoint, heightBp: HeightBreakpoint,
  deviceType: string, windowWidthVp: number): PageTitlePadding {
  let sidebarVisible: boolean = isWidescreenSideBarActive(widthBp, heightBp, deviceType);
  return getPageTitlePaddingVp(windowWidthVp, sidebarVisible, isPointerInput(deviceType),
    widthBp, DesignTokens.size.widescreenSideBarWidth);
}
