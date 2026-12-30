/**
 * SendPageLayout.ets — 发送页内容槽、限宽阈值与设备网格的纯布局规则
 *
 * 行高、行间距由表现层按 DesignTokens 传入；本模块负责条数/可用高度到容量与状态的换算，
 * 以及两栏最小栏宽、6 列入口磁贴面积、大屏竖屏暂存行数、设备网格列数等纯规则，
 * 供发送内容区（窄屏固定槽 / 宽屏左栏）与界面单测共用同一规则。
 */

/** 宽屏两栏工作台每栏最小宽度（vp）：30501 截图实测约 371vp 为可接受下限，取 370 留少量余量 */
export const SEND_WIDE_MIN_COLUMN_WIDTH_VP: number = 370;

/** 空态入口磁贴间距与卡片水平内边距（vp）：用于由内容宽度反推磁贴尺寸 */
export const SEND_TILE_GAP_VP: number = 10;
export const SEND_EMPTY_CARD_PAD_H_VP: number = 16;

/** 空态磁贴紧凑矮窗阈值（vp）：实际窗口高度低于该值时六列磁贴用紧凑 80vp，不按高宽比断点判定 */
export const SEND_COMPACT_TILE_WINDOW_HEIGHT_VP: number = 600;

/** 手机竖屏 3×2 磁贴参考面积（92×96vp）：6 列磁贴面积不小于该值时可接受 */
export const SEND_PHONE_TILE_AREA_VP2: number = 92 * 96;

/** 大屏竖屏单栏暂存区：卡片固定高度、每行步进、占窗口高度系数与可见行数上下限 */
export const SEND_STAGED_CARD_BASE_HEIGHT_VP: number = 42;
export const SEND_STAGED_ROW_STEP_VP: number = 50;
export const SEND_LARGE_PORTRAIT_STAGED_HEIGHT_RATIO: number = 0.32;
export const SEND_LARGE_PORTRAIT_STAGED_MIN_ROWS: number = 4;
export const SEND_LARGE_PORTRAIT_STAGED_MAX_ROWS: number = 8;

/** 设备网格按内容宽度计算列数：最小卡片宽度与列间距（vp），最多 3 列 */
export const SEND_DEVICE_GRID_MIN_CARD_WIDTH_VP: number = 340;
export const SEND_DEVICE_GRID_GAP_VP: number = 10;
export const SEND_DEVICE_GRID_MAX_COLUMNS: number = 3;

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

/** 内容区可用宽度是否足够启用双栏工作台：按每栏最小宽度与栏间隔计算（宽度未知的调用方自行按断点处理）。 */
export function isWideSendContentWidth(contentWidthVp: number, columnGapVp: number = 16): boolean {
  return (contentWidthVp - columnGapVp) / 2 >= SEND_WIDE_MIN_COLUMN_WIDTH_VP;
}

/** 实际窗口高度是否属于紧凑矮窗：按窗口高度 vp 判定，避免窗口宽度变化跨高宽比 0.8 时磁贴高度跳变。 */
export function isCompactSendWindowHeight(windowHeightVp: number): boolean {
  return windowHeightVp > 0 && windowHeightVp < SEND_COMPACT_TILE_WINDOW_HEIGHT_VP;
}

/** 6 列一行空态入口是否可用：单磁贴面积不小于手机竖屏 3×2 磁贴参考面积。 */
export function shouldUseSixColumnEntry(contentWidthVp: number, tileHeightVp: number): boolean {
  if (contentWidthVp <= 0 || tileHeightVp <= 0) {
    return false;
  }
  let tileWidth: number =
    (contentWidthVp - 2 * SEND_EMPTY_CARD_PAD_H_VP - 5 * SEND_TILE_GAP_VP) / 6;
  return tileWidth > 0 && tileWidth * tileHeightVp >= SEND_PHONE_TILE_AREA_VP2;
}

/** 大屏竖屏单栏暂存区可见行数：按窗口高度反算并限制在 4~8 行（13 寸竖屏约 8 行）。 */
export function largePortraitStagedRows(windowHeightVp: number): number {
  if (windowHeightVp <= 0) {
    return SEND_LARGE_PORTRAIT_STAGED_MIN_ROWS;
  }
  let rows: number = Math.floor(
    (windowHeightVp * SEND_LARGE_PORTRAIT_STAGED_HEIGHT_RATIO - SEND_STAGED_CARD_BASE_HEIGHT_VP) /
      SEND_STAGED_ROW_STEP_VP);
  return Math.min(SEND_LARGE_PORTRAIT_STAGED_MAX_ROWS,
    Math.max(SEND_LARGE_PORTRAIT_STAGED_MIN_ROWS, rows));
}

/** 设备网格列数：按内容宽度与最小卡片宽度计算，限制 1~3 列；宽度未知返回 0 由调用方按断点处理。 */
export function deviceGridColumnCount(contentWidthVp: number): number {
  if (contentWidthVp <= 0) {
    return 0;
  }
  let columns: number = Math.floor(
    (contentWidthVp + SEND_DEVICE_GRID_GAP_VP) / (SEND_DEVICE_GRID_MIN_CARD_WIDTH_VP + SEND_DEVICE_GRID_GAP_VP));
  return Math.min(SEND_DEVICE_GRID_MAX_COLUMNS, Math.max(1, columns));
}

/** 添加文件气泡：最窄档左右边距、缺省宽度与磁贴高度（vp），以及六列单格最小宽度 */
export const SEND_PICKER_POPUP_EDGE_MARGIN_VP: number = 16;
export const SEND_PICKER_POPUP_FALLBACK_WIDTH_VP: number = 300;
const SEND_PICKER_POPUP_FALLBACK_TILE_HEIGHT_VP: number = 72;
const SEND_PICKER_POPUP_SIX_COLUMN_MIN_TILE_WIDTH_VP: number = 92;

export interface SendPickerPopupLayout {
  width: number
  padding: number
  gap: number
  tileHeight: number
  sixColumns: boolean
}

/** 添加文件气泡左右边距按可用内容宽度分档：窄屏加密紧凑，宽屏随内容宽度加大留白。 */
export function resolveSendPickerPopupEdgeMarginVp(availableWidthVp: number): number {
  if (availableWidthVp >= 960) {
    return 48;
  }
  if (availableWidthVp >= 640) {
    return 32;
  }
  if (availableWidthVp >= 420) {
    return 24;
  }
  return SEND_PICKER_POPUP_EDGE_MARGIN_VP;
}

/**
 * 添加文件气泡布局：气泡宽度按实际可用内容宽度扣除分档左右边距封顶（双栏传两栏总宽），
 * 内边距与间距沿用空态入口布局规则；排列形态与磁贴高度由调用方按空态入口规则取得后传入。
 */
export function resolveSendPickerPopupLayout(availableWidthVp: number, tileHeightVp: number,
  sixColumns: boolean): SendPickerPopupLayout {
  let edgeMargin: number = resolveSendPickerPopupEdgeMarginVp(availableWidthVp);
  let width: number = availableWidthVp > 0 ?
    Math.max(0, availableWidthVp - 2 * edgeMargin) : SEND_PICKER_POPUP_FALLBACK_WIDTH_VP;
  return {
    width: width,
    padding: SEND_EMPTY_CARD_PAD_H_VP,
    gap: SEND_TILE_GAP_VP,
    tileHeight: tileHeightVp > 0 ? tileHeightVp : SEND_PICKER_POPUP_FALLBACK_TILE_HEIGHT_VP,
    sixColumns: sixColumns
  };
}

/**
 * 宽屏工作台气泡是否用六列一行：按整块内容区可用宽度（两栏总宽）换算真实气泡网格，
 * 单格宽度不小于空态参考磁贴宽且单格面积不小于参考面积时才启用。
 */
export function shouldUseSixColumnWidePickerPopup(contentWidthVp: number, tileHeightVp: number): boolean {
  if (contentWidthVp <= 0 || tileHeightVp <= 0) {
    return false;
  }
  let edgeMargin: number = resolveSendPickerPopupEdgeMarginVp(contentWidthVp);
  let popupWidth: number = Math.max(0, contentWidthVp - 2 * edgeMargin);
  let tileWidth: number =
    (popupWidth - 2 * SEND_EMPTY_CARD_PAD_H_VP - 5 * SEND_TILE_GAP_VP) / 6;
  return tileWidth >= SEND_PICKER_POPUP_SIX_COLUMN_MIN_TILE_WIDTH_VP &&
    tileWidth * tileHeightVp >= SEND_PHONE_TILE_AREA_VP2;
}

/** 气泡相对左栏锚点标题行中心的水平右移量：使气泡中心对齐整块内容区中心，单栏或未知宽度为 0。 */
export function resolveSendPickerPopupOffsetXVp(anchorWidthVp: number, contentWidthVp: number): number {
  if (anchorWidthVp <= 0 || contentWidthVp <= anchorWidthVp) {
    return 0;
  }
  return (contentWidthVp - anchorWidthVp) / 2;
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
