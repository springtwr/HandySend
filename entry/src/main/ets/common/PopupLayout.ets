/**
 * PopupLayout.ets — 弹窗尺寸与呈现类型的跨设备规则
 *
 * 半模态：呈现类型与宽屏侧边栏形态一致——出现侧边栏时居中，宽度按宽度断点取档并受窗口宽度封顶；
 * 无侧边栏（手机、10 寸平板竖屏、折叠屏外屏、手机横屏等）时底部全宽。
 * 对话框：按类型取建议宽度并受窗口宽度封顶；长文本内容区限制高度并内部滚动。
 */

import { getPageMargin } from './Breakpoints';

// 居中半模态宽度档位（vp）：md / lg / xl
export const SHEET_WIDTH_MD_VP: number = 560;
export const SHEET_WIDTH_LG_VP: number = 600;
export const SHEET_WIDTH_XL_VP: number = 640;

// 对话框宽度档位（vp）
export const DIALOG_WIDTH_COMPACT_VP: number = 400;
export const DIALOG_WIDTH_STANDARD_VP: number = 480;
export const DIALOG_WIDTH_CONTENT_MD_VP: number = 560;
export const DIALOG_WIDTH_CONTENT_LG_VP: number = 600;
export const DIALOG_WIDTH_CONTENT_XL_VP: number = 640;
// 长文本对话框内容区最大高度：min(560vp, 窗口高度 × 0.7)
export const DIALOG_CONTENT_MAX_HEIGHT_VP: number = 560;
export const DIALOG_CONTENT_HEIGHT_RATIO: number = 0.7;

export enum DialogWidthKind {
  COMPACT = 0,
  STANDARD = 1,
  CONTENT = 2
}

export interface SheetLayout {
  // true 用居中半模态（SheetType.CENTER），false 用底部半模态（SheetType.BOTTOM）
  preferCenter: boolean
  // 半模态宽度：底部全宽 '100%'，居中为封顶后的档位宽度
  width: Dimension
}

// 矮屏判定阈值（vp）：底部弹窗所在窗口高度低于该值时按内容拉高，避免 MEDIUM 显示内容过少
export const SHEET_COMPACT_WINDOW_HEIGHT_VP: number = 600;

// 普通内容半模态是否使用 FIT_CONTENT：
// - 宽屏侧边栏居中弹窗：按内容自适应，避免固定高度留白；
// - 无侧边栏底部弹窗且非矮屏（手机竖屏、小平板竖屏）：用 MEDIUM（60% 窗高），避免内容少时弹层过矮不便点击；
// - 无侧边栏底部弹窗且矮屏（手机横屏、阔折叠外屏等）：用 FIT_CONTENT 拉高显示内容。
export function useFitContentSheetHeight(preferCenter: boolean, windowHeightVp: number): boolean {
  if (preferCenter) {
    return true;
  }
  return windowHeightVp > 0 && windowHeightVp < SHEET_COMPACT_WINDOW_HEIGHT_VP;
}

function preferredSheetWidthVp(widthBp: WidthBreakpoint): number {
  if (widthBp === WidthBreakpoint.WIDTH_XL) {
    return SHEET_WIDTH_XL_VP;
  }
  if (widthBp === WidthBreakpoint.WIDTH_LG) {
    return SHEET_WIDTH_LG_VP;
  }
  return SHEET_WIDTH_MD_VP;
}

// 半模态布局：有宽屏侧边栏时居中并按窗口宽度与页边距封顶；无侧边栏时底部全宽；高度不设自定义上限
export function getSheetLayout(widthBp: WidthBreakpoint, windowWidthVp: number,
  sidebarActive: boolean = false): SheetLayout {
  if (!sidebarActive) {
    return {
      preferCenter: false,
      width: '100%'
    };
  }
  let preferred: number = preferredSheetWidthVp(widthBp);
  let margin: number = getPageMargin(widthBp);
  let width: Dimension = windowWidthVp > 0 ?
    Math.min(preferred, Math.max(0, windowWidthVp - 2 * margin)) : preferred;
  return {
    preferCenter: true,
    width: width
  };
}

// 对话框最大宽度（vp）：按类型取建议宽度，再按窗口宽度与页边距封顶
export function getDialogMaxWidthVp(kind: DialogWidthKind, widthBp: WidthBreakpoint,
  windowWidthVp: number): number {
  let preferred: number;
  if (kind === DialogWidthKind.COMPACT) {
    preferred = DIALOG_WIDTH_COMPACT_VP;
  } else if (kind === DialogWidthKind.CONTENT) {
    if (widthBp === WidthBreakpoint.WIDTH_XL) {
      preferred = DIALOG_WIDTH_CONTENT_XL_VP;
    } else if (widthBp === WidthBreakpoint.WIDTH_LG) {
      preferred = DIALOG_WIDTH_CONTENT_LG_VP;
    } else {
      preferred = DIALOG_WIDTH_CONTENT_MD_VP;
    }
  } else {
    preferred = DIALOG_WIDTH_STANDARD_VP;
  }
  if (windowWidthVp <= 0) {
    return preferred;
  }
  let margin: number = getPageMargin(widthBp);
  return Math.min(preferred, Math.max(0, windowWidthVp - 2 * margin));
}

// 长文本对话框内容区最大高度（vp）
export function getDialogContentMaxHeightVp(windowHeightVp: number): number {
  if (windowHeightVp <= 0) {
    return DIALOG_CONTENT_MAX_HEIGHT_VP;
  }
  return Math.min(DIALOG_CONTENT_MAX_HEIGHT_VP, windowHeightVp * DIALOG_CONTENT_HEIGHT_RATIO);
}

// 帮助气泡宽度：宽度断点档位并受窗口宽度封顶
export function getHelpPopupWidthVp(widthBp: WidthBreakpoint, windowWidthVp: number): number {
  let preferred: number = 240;
  if (widthBp === WidthBreakpoint.WIDTH_MD) {
    preferred = 280;
  } else if (widthBp === WidthBreakpoint.WIDTH_LG) {
    preferred = 320;
  } else if (widthBp === WidthBreakpoint.WIDTH_XL) {
    preferred = 360;
  }
  if (windowWidthVp <= 0) {
    return preferred;
  }
  let margin: number = getPageMargin(widthBp);
  return Math.min(preferred, Math.max(0, windowWidthVp - 2 * margin));
}
