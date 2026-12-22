import { describe, it, expect } from '@ohos/hypium'
import {
  DIALOG_WIDTH_COMPACT_VP,
  DIALOG_WIDTH_CONTENT_XL_VP,
  DIALOG_WIDTH_STANDARD_VP,
  DialogWidthKind,
  SHEET_WIDTH_LG_VP,
  SHEET_WIDTH_XL_VP,
  getDialogContentMaxHeightVp,
  getDialogMaxWidthVp,
  getHelpPopupWidthVp,
  getSheetLayout,
  useFitContentSheetHeight
} from '../../../../main/ets/common/PopupLayout'

// 弹窗尺寸跨设备规则的单测（纯函数，无系统依赖）。
export default function PopupLayoutTest() {
  describe('PopupLayoutTest', () => {
    it('sheet_phonePortrait_bottomFullWidth', 0, () => {
      let layout = getSheetLayout(WidthBreakpoint.WIDTH_SM, 360, false)
      expect(layout.preferCenter).assertFalse()
      expect(layout.width).assertEqual('100%')
    })

    it('sheet_tabletPortrait_bottomFullWidth', 0, () => {
      // 10 寸平板竖屏（md）没有侧边栏 → 底部全宽
      let layout = getSheetLayout(WidthBreakpoint.WIDTH_MD, 800, false)
      expect(layout.preferCenter).assertFalse()
      expect(layout.width).assertEqual('100%')
    })

    it('sheet_wide_lg_xl_centerWidth', 0, () => {
      // 宽屏侧边栏形态 → 居中并按断点档位取宽
      let lg = getSheetLayout(WidthBreakpoint.WIDTH_LG, 1280, true)
      expect(lg.preferCenter).assertTrue()
      expect(lg.width).assertEqual(SHEET_WIDTH_LG_VP)
      let xl = getSheetLayout(WidthBreakpoint.WIDTH_XL, 1600, true)
      expect(xl.preferCenter).assertTrue()
      expect(xl.width).assertEqual(SHEET_WIDTH_XL_VP)
    })

    it('sheet_centerWidthCappedByWindow', 0, () => {
      // 600vp 宽窗口：600vp 档位会被窗口宽 - 2×24 封顶为 552
      let layout = getSheetLayout(WidthBreakpoint.WIDTH_LG, 600, true)
      expect(layout.width).assertEqual(552)
    })

    it('sheet_phoneLandscape_bottomFullWidth', 0, () => {
      // 800×360 手机横屏没有侧边栏 → 底部全宽，高度由内容自适应
      let layout = getSheetLayout(WidthBreakpoint.WIDTH_MD, 800, false)
      expect(layout.preferCenter).assertFalse()
      expect(layout.width).assertEqual('100%')
    })

    it('sheet_sidebarActive_centerNotBottom', 0, () => {
      expect(getSheetLayout(WidthBreakpoint.WIDTH_LG, 1280, true).preferCenter).assertTrue()
      expect(getSheetLayout(WidthBreakpoint.WIDTH_LG, 1280, false).preferCenter).assertFalse()
    })

    it('sheetHeight_fitContentRules', 0, () => {
      // 居中弹窗按内容自适应
      expect(useFitContentSheetHeight(true, 800)).assertTrue()
      // 底部非矮屏（手机竖屏、小平板竖屏）用 MEDIUM
      expect(useFitContentSheetHeight(false, 800)).assertFalse()
      expect(useFitContentSheetHeight(false, 600)).assertFalse()
      // 底部矮屏（手机横屏、阔折叠外屏等）用 FIT_CONTENT
      expect(useFitContentSheetHeight(false, 599)).assertTrue()
      expect(useFitContentSheetHeight(false, 441)).assertTrue()
    })

    it('dialogWidth_byKindAndWindowCap', 0, () => {
      expect(getDialogMaxWidthVp(DialogWidthKind.COMPACT, WidthBreakpoint.WIDTH_SM, 360))
        .assertEqual(360 - 32)
      expect(getDialogMaxWidthVp(DialogWidthKind.STANDARD, WidthBreakpoint.WIDTH_XL, 1600))
        .assertEqual(DIALOG_WIDTH_STANDARD_VP)
      expect(getDialogMaxWidthVp(DialogWidthKind.COMPACT, WidthBreakpoint.WIDTH_XL, 1600))
        .assertEqual(DIALOG_WIDTH_COMPACT_VP)
      expect(getDialogMaxWidthVp(DialogWidthKind.CONTENT, WidthBreakpoint.WIDTH_XL, 1600))
        .assertEqual(DIALOG_WIDTH_CONTENT_XL_VP)
      expect(getDialogMaxWidthVp(DialogWidthKind.CONTENT, WidthBreakpoint.WIDTH_MD, 600))
        .assertEqual(600 - 48)
    })

    it('dialogContentHeight_capped', 0, () => {
      expect(getDialogContentMaxHeightVp(800)).assertEqual(560)
      expect(getDialogContentMaxHeightVp(400)).assertEqual(280)
      expect(getDialogContentMaxHeightVp(0)).assertEqual(560)
    })

    it('helpPopupWidth_cappedByWindow', 0, () => {
      expect(getHelpPopupWidthVp(WidthBreakpoint.WIDTH_SM, 360)).assertEqual(240)
      expect(getHelpPopupWidthVp(WidthBreakpoint.WIDTH_XL, 1600)).assertEqual(360)
      // 250 宽窗口：240 会被窗口宽 - 2×16 封顶为 218
      expect(getHelpPopupWidthVp(WidthBreakpoint.WIDTH_SM, 250)).assertEqual(218)
    })
  })
}
