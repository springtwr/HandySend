import { describe, it, expect } from '@ohos/hypium'
import {
  WidthBreakpointType,
  isNarrowWidth,
  getPageContentMaxWidth,
  getPageContentOffsetVp,
  getPageTitlePaddingVp,
  isPointerInput,
  isTabletPortrait,
  isWidescreenSideBarLayout
} from '../../../../main/ets/common/Breakpoints'

// 断点工具模块的纯逻辑单测（无 UIContext/系统依赖）。
export default function BreakpointsTest() {
  describe('BreakpointsTest', () => {
    // ── WidthBreakpointType.getValue 断点映射 ──

    it('getValue_xs_uses_sm', 0, () => {
      let bp: WidthBreakpointType<string> = new WidthBreakpointType<string>('sm', 'md', 'lg', 'xl')
      expect(bp.getValue(WidthBreakpoint.WIDTH_XS)).assertEqual('sm')
    })

    it('getValue_sm_uses_sm', 0, () => {
      let bp: WidthBreakpointType<string> = new WidthBreakpointType<string>('sm', 'md', 'lg', 'xl')
      expect(bp.getValue(WidthBreakpoint.WIDTH_SM)).assertEqual('sm')
    })

    it('getValue_md_uses_md', 0, () => {
      let bp: WidthBreakpointType<string> = new WidthBreakpointType<string>('sm', 'md', 'lg', 'xl')
      expect(bp.getValue(WidthBreakpoint.WIDTH_MD)).assertEqual('md')
    })

    it('getValue_lg_uses_lg', 0, () => {
      let bp: WidthBreakpointType<string> = new WidthBreakpointType<string>('sm', 'md', 'lg', 'xl')
      expect(bp.getValue(WidthBreakpoint.WIDTH_LG)).assertEqual('lg')
    })

    it('getValue_xl_uses_xl', 0, () => {
      let bp: WidthBreakpointType<string> = new WidthBreakpointType<string>('sm', 'md', 'lg', 'xl')
      expect(bp.getValue(WidthBreakpoint.WIDTH_XL)).assertEqual('xl')
    })

    // ── getPageContentMaxWidth 页面内容限宽：仅宽屏侧边栏右侧列限宽，其余全宽 ──

    it('pageContentMaxWidth_sm_full', 0, () => {
      expect(getPageContentMaxWidth(WidthBreakpoint.WIDTH_SM,
        HeightBreakpoint.HEIGHT_MD, 'phone')).assertEqual('100%')
    })

    it('pageContentMaxWidth_lg_sidebar_1200', 0, () => {
      expect(getPageContentMaxWidth(WidthBreakpoint.WIDTH_LG,
        HeightBreakpoint.HEIGHT_MD, 'phone')).assertEqual(1200)
    })

    it('pageContentMaxWidth_tablet_portrait_sidebar_1200', 0, () => {
      // 13 寸等大平板竖屏（lg/xl 宽度）使用侧边栏，右侧列限宽 1200vp
      expect(getPageContentMaxWidth(WidthBreakpoint.WIDTH_XL,
        HeightBreakpoint.HEIGHT_LG, 'tablet')).assertEqual(1200)
    })

    // ── 宽屏侧边栏内容居中偏移 ──

    it('contentOffset_sidebarNarrow_zero', 0, () => {
      // 1047 窗口扣除 240 侧边栏后右侧列 807 < 1200，不产生居中偏移
      expect(getPageContentOffsetVp(1047, true, 240)).assertEqual(0)
    })

    it('contentOffset_sidebarWide_centered', 0, () => {
      // 1664 窗口扣除 240 侧边栏后右侧列 1424，超出 1200 的部分左右各 112
      expect(getPageContentOffsetVp(1664, true, 240)).assertEqual(112)
    })

    it('contentOffset_noSidebar_zero', 0, () => {
      expect(getPageContentOffsetVp(1664, false, 240)).assertEqual(0)
    })

    // ── 标题栏内边距：触摸贴边、指针跟随内容偏移 ──

    it('titlePadding_touchSidebar_fixedEdge', 0, () => {
      let padding = getPageTitlePaddingVp(1664, true, false, WidthBreakpoint.WIDTH_XL, 240)
      expect(padding.start).assertEqual(240 + 32)
      expect(padding.end).assertEqual(32)
    })

    it('titlePadding_pointerSidebar_followContent', 0, () => {
      let padding = getPageTitlePaddingVp(1664, true, true, WidthBreakpoint.WIDTH_XL, 240)
      expect(padding.start).assertEqual(240 + 112 + 32)
      expect(padding.end).assertEqual(112 + 32)
    })

    it('titlePadding_touchNarrow_edge', 0, () => {
      let padding = getPageTitlePaddingVp(360, false, false, WidthBreakpoint.WIDTH_SM, 240)
      expect(padding.start).assertEqual(16)
      expect(padding.end).assertEqual(16)
    })

    it('pointerInput_only2in1', 0, () => {
      expect(isPointerInput('2in1')).assertTrue()
      expect(isPointerInput('tablet')).assertFalse()
      expect(isPointerInput('phone')).assertFalse()
    })

    // ── isNarrowWidth 边界 ──

    it('isNarrowWidth_xs_true', 0, () => {
      expect(isNarrowWidth(WidthBreakpoint.WIDTH_XS)).assertTrue()
    })
    it('isNarrowWidth_sm_true', 0, () => {
      expect(isNarrowWidth(WidthBreakpoint.WIDTH_SM)).assertTrue()
    })

    it('isNarrowWidth_md_false', 0, () => {
      expect(isNarrowWidth(WidthBreakpoint.WIDTH_MD)).assertFalse()
    })

    it('isNarrowWidth_lg_false', 0, () => {
      expect(isNarrowWidth(WidthBreakpoint.WIDTH_LG)).assertFalse()
    })

    it('isNarrowWidth_xl_false', 0, () => {
      expect(isNarrowWidth(WidthBreakpoint.WIDTH_XL)).assertFalse()
    })

    // ── isWidescreenSideBarLayout 宽屏侧边栏布局判定 ──

    it('widescreenSideBar_lg_phone_true', 0, () => {
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_LG,
        HeightBreakpoint.HEIGHT_MD, 'phone')).assertTrue()
    })

    it('widescreenSideBar_xl_2in1_true', 0, () => {
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_XL,
        HeightBreakpoint.HEIGHT_MD, '2in1')).assertTrue()
    })

    it('widescreenSideBar_md_false', 0, () => {
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_MD,
        HeightBreakpoint.HEIGHT_MD, 'phone')).assertFalse()
    })

    it('widescreenSideBar_sm_false', 0, () => {
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_SM,
        HeightBreakpoint.HEIGHT_MD, 'phone')).assertFalse()
    })

    it('widescreenSideBar_tablet_portrait_lg_xl_true', 0, () => {
      // 13 寸等大平板竖屏（lg/xl 宽度）使用侧边栏
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_XL,
        HeightBreakpoint.HEIGHT_LG, 'tablet')).assertTrue()
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_LG,
        HeightBreakpoint.HEIGHT_LG, 'tablet')).assertTrue()
    })

    it('widescreenSideBar_tablet_portrait_md_false', 0, () => {
      // 10 寸平板竖屏（md 宽度）仍用底部页签
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_MD,
        HeightBreakpoint.HEIGHT_LG, 'tablet')).assertFalse()
    })

    it('tabletPortrait_lg_true_md_false', 0, () => {
      // 13 寸平板竖屏（lg/xl 宽度）使用侧边栏但发送页仍按平板竖屏保持单栏
      expect(isTabletPortrait('tablet', HeightBreakpoint.HEIGHT_LG)).assertTrue()
      expect(isTabletPortrait('tablet', HeightBreakpoint.HEIGHT_MD)).assertFalse()
      expect(isTabletPortrait('phone', HeightBreakpoint.HEIGHT_LG)).assertFalse()
    })

    // 窗口高度不参与判定：矮窗（高度断点 sm）下宽屏仍使用侧边栏
    it('widescreenSideBar_short_height_true', 0, () => {
      expect(isWidescreenSideBarLayout(WidthBreakpoint.WIDTH_LG,
        HeightBreakpoint.HEIGHT_SM, '2in1')).assertTrue()
    })
  })
}
