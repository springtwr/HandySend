/**
 * SendPageLayout.ets — 发送页内容槽与宽屏工作台的纯布局规则
 *
 * 行高、行间距由视图层按 DesignTokens 传入；本模块只负责条数/可用高度到容量与状态的换算，
 * 供发送内容区（窄屏固定槽 / 宽屏左栏）与界面单测共用同一口径。
 */

/** 宽屏工作台启用所需的最小内容区宽度（vp）：扣除侧边栏、页边距与居中留白后的实际可用宽度 */
export const SEND_WIDE_MIN_CONTENT_WIDTH_VP: number = 520;

/** 窄屏暂存槽固定可见的最大文件行数（超出后列表内部滚动并显示「查看全部」末行） */
export const SEND_STAGED_MAX_VISIBLE_ROWS: number = 4;

/** 矮窗（如 16:10 阔直屏手机）窄屏暂存槽可见行数：减少纵向占用，把设备区留在首屏 */
export const SEND_STAGED_COMPACT_VISIBLE_ROWS: number = 3;

/** 手机横屏等纵向空间极小的单栏窗口：窄屏暂存槽只保留 2 行 */
export const SEND_STAGED_LANDSCAPE_VISIBLE_ROWS: number = 2;

/** 窄屏暂存槽切换紧凑行数的窗口高宽比阈值：低于该值的窄屏（如 16:10 / 16:9 阔屏）用紧凑行数 */
export const SEND_COMPACT_ASPECT_RATIO: number = 1.9;

/** 窗口高宽比是否处于紧凑区间（宽高未知时按非紧凑处理；是否窄屏由调用方结合宽度断点判断）。 */
export function isCompactSendHeight(windowHeightVp: number, windowWidthVp: number): boolean {
  if (windowHeightVp <= 0 || windowWidthVp <= 0) {
    return false;
  }
  return windowHeightVp / windowWidthVp < SEND_COMPACT_ASPECT_RATIO;
}

/** 内容区可用宽度是否足够启用双栏工作台（宽度未知的调用方自行按断点兜底）。 */
export function isWideSendContentWidth(contentWidthVp: number): boolean {
  return contentWidthVp >= SEND_WIDE_MIN_CONTENT_WIDTH_VP;
}

/** 暂存列表纵向占位：rowCount 行、行间距 rowGap（空列表返回 0）。 */
export function stagedListContentHeight(rowCount: number, rowHeight: number, rowGap: number): number {
  if (rowCount <= 0) {
    return 0;
  }
  return rowCount * rowHeight + (rowCount - 1) * rowGap;
}

/** 给定列表可用高度（vp）最多能完整容纳的行数（放不下一行时为 0）。 */
export function stagedVisibleRowCapacity(areaHeight: number, rowHeight: number, rowGap: number): number {
  if (areaHeight <= 0 || rowHeight <= 0) {
    return 0;
  }
  let gap: number = rowGap < 0 ? 0 : rowGap;
  return Math.floor((areaHeight + gap) / (rowHeight + gap));
}

/** 暂存列表是否溢出可见容量：溢出时窄屏在列表下方显示半透明「查看全部」末行。 */
export function isStagedListOverflow(stagedCount: number, capacity: number): boolean {
  return capacity > 0 && stagedCount > capacity;
}

/**
 * 暂存列表未占满时显示虚线提示区（整个区域可点击/拖放添加）。
 * 已进入溢出态时提示区收起，由固定头部入口与「查看全部」末行承担责任。
 */
export function hasStagedSpareSpace(stagedCount: number, capacity: number): boolean {
  return capacity > 0 && stagedCount > 0 && stagedCount < capacity;
}
