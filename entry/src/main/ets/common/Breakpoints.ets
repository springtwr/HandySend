// Breakpoints.ets — 断点体系工具模块
// 基于系统宽度断点（sm/md/lg/xl）的布局参数取值工具，纯函数无系统依赖，可纳入设备端测试。
// 断点来源：@Env(SystemProperties.BREAK_POINT) 的 uiObserver.WindowSizeLayoutBreakpointInfo.widthBreakpoint，
// 类型为全局 WidthBreakpoint 枚举（WIDTH_XS/SM/MD/LG/XL，与官方断点区间 [320,600)/[600,840)/[840,1440)/[1440,+∞) 对齐）。

/**
 * 四档宽度断点取值工具。
 * 构造时传入 sm/md/lg/xl 四档值，getValue 按当前宽度断点返回对应值；
 * xs 断点（<320vp）复用 sm 值，与官方「两个宽度相近的窗口布局相同」原则一致。
 */
export class WidthBreakpointType<T> {
  private smValue: T
  private mdValue: T
  private lgValue: T
  private xlValue: T

  constructor(sm: T, md: T, lg: T, xl: T) {
    this.smValue = sm
    this.mdValue = md
    this.lgValue = lg
    this.xlValue = xl
  }

  getValue(widthBp: WidthBreakpoint): T {
    if (widthBp === WidthBreakpoint.WIDTH_XS || widthBp === WidthBreakpoint.WIDTH_SM) {
      return this.smValue
    }
    if (widthBp === WidthBreakpoint.WIDTH_MD) {
      return this.mdValue
    }
    if (widthBp === WidthBreakpoint.WIDTH_LG) {
      return this.lgValue
    }
    // WIDTH_XL 及未知取值统一返回 xl 档
    return this.xlValue
  }
}

// 宽屏侧边栏右侧内容列的最大容器宽度（含左右页边距）：仅右侧列可用宽度超过该值时居中限宽
export const WIDESCREEN_CONTENT_MAX_WIDTH_VP: number = 1200

// 是否为窄屏宽度（xs/sm，即窗口宽度 <600vp）
export function isNarrowWidth(widthBp: WidthBreakpoint): boolean {
  return widthBp === WidthBreakpoint.WIDTH_XS || widthBp === WidthBreakpoint.WIDTH_SM
}

// 是否为宽屏宽度（lg/xl，即窗口宽度 ≥840vp）：
// 宽屏使用侧边栏；md（600~840vp，10 寸平板竖屏/折叠屏展开态）与窄屏一致使用底部页签栏，
// 避免侧边栏挤压内容（剩余 <744vp）
export function isWideWidth(widthBp: WidthBreakpoint): boolean {
  return widthBp === WidthBreakpoint.WIDTH_LG || widthBp === WidthBreakpoint.WIDTH_XL
}

// 页面水平边距（vp）映射：sm→16（手机现状 space.md）、md→24、lg→24、xl→32
// 平板/宽屏加大页边距，避免内容贴边、提升大屏呼吸感
const PAGE_MARGIN_BY_BREAKPOINT: WidthBreakpointType<number> =
  new WidthBreakpointType<number>(16, 24, 24, 32)

export function getPageMargin(widthBp: WidthBreakpoint): number {
  return PAGE_MARGIN_BY_BREAKPOINT.getValue(widthBp)
}

// 平板竖屏判断：设备类型为 tablet 且纵向窗口（高宽比 ≥1.2）。
// 13 寸等大平板竖屏宽度可达 lg/xl，仍使用侧边栏；但发送页不适合双栏，保持单栏并由暂存区按窗口高度增加可见行数（最多 8 行）。
export function isTabletPortrait(deviceType: string, heightBp: HeightBreakpoint): boolean {
  return deviceType === 'tablet' && heightBp === HeightBreakpoint.HEIGHT_LG
}

// 宽屏侧边栏布局判断：宽度断点为 lg/xl（≥840vp）时，主界面采用常驻宽侧边栏 + 内容区单栏形态；
// md（600~840vp，10 寸平板竖屏/折叠屏展开态）与窄屏沿用底部浮动页签栏。
// 13 寸等大平板竖屏宽度可达 lg/xl，横向空间足够，同样使用侧边栏；窗口高度不参与判断。
// 与底部页签栏的判断互为正反面：本函数为 true 时不再使用底部页签栏。
export function isWidescreenSideBarLayout(widthBp: WidthBreakpoint, _heightBp: HeightBreakpoint,
  _deviceType: string): boolean {
  return isWideWidth(widthBp)
}

// 页面内容最大宽度：仅宽屏侧边栏右侧内容列限宽（超宽屏在右侧列内居中），其余形态返回 '100%' 全宽；
// 操作型页面不做整页居中限宽
export function getPageContentMaxWidth(widthBp: WidthBreakpoint, heightBp: HeightBreakpoint,
  deviceType: string): Length {
  if (isWidescreenSideBarLayout(widthBp, heightBp, deviceType)) {
    return WIDESCREEN_CONTENT_MAX_WIDTH_VP;
  }
  return '100%';
}

// 标题栏左右内边距（vp）：触摸设备贴可用区域边缘（侧边栏形态贴侧边栏右侧），指针设备跟随内容居中偏移
export interface PageTitlePadding {
  start: number
  end: number
}

// 指针为主设备：2in1 默认按指针处理；phone/tablet 默认按触摸处理
export function isPointerInput(deviceType: string): boolean {
  return deviceType === '2in1'
}

// 宽屏侧边栏右侧列内内容居中偏移（vp）：右侧列可用宽度超过最大容器宽度时产生的左右留白
export function getPageContentOffsetVp(windowWidthVp: number, sidebarVisible: boolean,
  sidebarWidthVp: number): number {
  if (!sidebarVisible) {
    return 0
  }
  let availableWidth: number = Math.max(0, windowWidthVp - sidebarWidthVp)
  return Math.max(0, (availableWidth - WIDESCREEN_CONTENT_MAX_WIDTH_VP) / 2)
}

// 页面标题栏起止内边距（vp）：触摸模式贴边、指针模式对齐内容左右缘
export function getPageTitlePaddingVp(windowWidthVp: number, sidebarVisible: boolean,
  pointerMode: boolean, widthBp: WidthBreakpoint, sidebarWidthVp: number): PageTitlePadding {
  let margin: number = getPageMargin(widthBp)
  let offset: number = getPageContentOffsetVp(windowWidthVp, sidebarVisible, sidebarWidthVp)
  let sidebarInset: number = sidebarVisible ? sidebarWidthVp : 0
  if (pointerMode) {
    let side: number = offset + margin
    return { start: sidebarInset + side, end: side }
  }
  return { start: sidebarInset + margin, end: margin }
}
