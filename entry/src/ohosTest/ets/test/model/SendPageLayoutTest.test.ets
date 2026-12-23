import { describe, it, expect } from '@ohos/hypium'
import {
  SEND_COMPACT_ASPECT_RATIO,
  SEND_PICKER_POPUP_EDGE_MARGIN_VP,
  SEND_PICKER_POPUP_FALLBACK_WIDTH_VP,
  SEND_STAGED_MAX_VISIBLE_ROWS,
  SEND_WIDE_MIN_COLUMN_WIDTH_VP,
  deviceGridColumnCount,
  resolveSendPickerPopupEdgeMarginVp,
  resolveSendPickerPopupLayout,
  resolveSendPickerPopupOffsetXVp,
  hasStagedSpareSpace,
  isCompactSendHeight,
  isCompactSendWindowHeight,
  isStagedListOverflow,
  isWideSendContentWidth,
  largePortraitStagedRows,
  shouldUseSixColumnEntry,
  shouldUseSixColumnWidePickerPopup,
  stagedListContentHeight,
  stagedVisibleRowCapacity
} from '../../../../main/ets/model/SendPageLayout'

// 发送页内容槽与宽屏工作台纯布局规则的单元测试。
export default function SendPageLayoutTest() {
  describe('SendPageLayoutTest', () => {
    it('wideContentWidth_thresholdBoundary', 0, () => {
      // 每栏最小 370vp：lg 栏间隔 16 时内容净宽需 756vp；xl 栏间隔 32 时需 772vp
      expect(isWideSendContentWidth(755, 16)).assertFalse()
      expect(isWideSendContentWidth(756, 16)).assertTrue()
      expect(isWideSendContentWidth(771, 32)).assertFalse()
      expect(isWideSendContentWidth(772, 32)).assertTrue()
      // 30501 实测净宽约 759（lg）可通过；30610 约 580 不可通过
      expect(isWideSendContentWidth(759, 16)).assertTrue()
      expect(isWideSendContentWidth(580, 16)).assertFalse()
      expect(SEND_WIDE_MIN_COLUMN_WIDTH_VP).assertEqual(370)
    })

    it('sixColumnEntry_tileAreaBoundary', 0, () => {
      // 手机 360 窗口内容区约 328、md/lg 磁贴高度 96/112
      expect(shouldUseSixColumnEntry(328, 96)).assertFalse()
      // 600 宽平板内容区约 552：6 列磁贴 78×96 小于手机参考面积
      expect(shouldUseSixColumnEntry(552, 96)).assertFalse()
      // 10 寸竖屏内容区约 752：磁贴 112×96 通过
      expect(shouldUseSixColumnEntry(752, 96)).assertTrue()
      // 30610 宽度右侧列内容区约 580：磁贴 83×112 通过
      expect(shouldUseSixColumnEntry(580, 112)).assertTrue()
      // 30501 宽度内容区约 759：磁贴约 113×112 通过
      expect(shouldUseSixColumnEntry(759, 112)).assertTrue()
      expect(shouldUseSixColumnEntry(0, 112)).assertFalse()
      expect(shouldUseSixColumnEntry(759, 0)).assertFalse()
    })

    it('largePortraitStagedRows_byWindowHeight', 0, () => {
      expect(largePortraitStagedRows(800)).assertEqual(4)
      expect(largePortraitStagedRows(960)).assertEqual(5)
      expect(largePortraitStagedRows(1100)).assertEqual(6)
      expect(largePortraitStagedRows(1280)).assertEqual(7)
      expect(largePortraitStagedRows(1440)).assertEqual(8)
      expect(largePortraitStagedRows(2000)).assertEqual(8)
      expect(largePortraitStagedRows(0)).assertEqual(4)
    })

    it('compactTileWindowHeight_threshold', 0, () => {
      expect(isCompactSendWindowHeight(599)).assertTrue()
      expect(isCompactSendWindowHeight(600)).assertFalse()
      expect(isCompactSendWindowHeight(686)).assertFalse()
      expect(isCompactSendWindowHeight(0)).assertFalse()
    })

    it('deviceGridColumns_byContentWidth', 0, () => {
      expect(deviceGridColumnCount(0)).assertEqual(0)
      expect(deviceGridColumnCount(328)).assertEqual(1)
      expect(deviceGridColumnCount(580)).assertEqual(1)
      expect(deviceGridColumnCount(752)).assertEqual(2)
      expect(deviceGridColumnCount(912)).assertEqual(2)
      expect(deviceGridColumnCount(1136)).assertEqual(3)
      expect(deviceGridColumnCount(2000)).assertEqual(3)
    })


    it('pickerPopupLayout_mirrorsZoneAndEmptyTile', 0, () => {
      // 宽度未知时按兜底尺寸；内边距与间距沿用空态卡片口径
      let unknown = resolveSendPickerPopupLayout(0, 0, false)
      expect(unknown.width).assertEqual(SEND_PICKER_POPUP_FALLBACK_WIDTH_VP)
      expect(unknown.tileHeight).assertEqual(72)
      expect(unknown.sixColumns).assertFalse()
      expect(unknown.padding).assertEqual(16)
      expect(unknown.gap).assertEqual(10)

      // 手机竖屏内容区 328：扣除左右边距封顶、三列两行、空态 96 高磁贴
      let phone = resolveSendPickerPopupLayout(328, 96, false)
      expect(phone.width).assertEqual(328 - 2 * SEND_PICKER_POPUP_EDGE_MARGIN_VP)
      expect(phone.tileHeight).assertEqual(96)
      expect(phone.sixColumns).assertFalse()

      // 13 寸竖屏内容区 1136：宽屏边距 48、扣除左右边距封顶、六列一行、空态 128 高磁贴
      let large = resolveSendPickerPopupLayout(1136, 128, true)
      expect(large.width).assertEqual(1136 - 2 * 48)
      expect(large.tileHeight).assertEqual(128)
      expect(large.sixColumns).assertTrue()

      // 双栏最小总宽 lg 756 / 磁贴 112：边距 32、气泡按总宽扣边距封顶、六列一行
      let wide = resolveSendPickerPopupLayout(756, 112, true)
      expect(wide.width).assertEqual(756 - 2 * 32)
      expect(wide.tileHeight).assertEqual(112)
      expect(wide.sixColumns).assertTrue()

      // 极窄可用宽度不为负
      expect(resolveSendPickerPopupLayout(20, 96, false).width).assertEqual(0)
    })

    it('pickerPopupEdgeMargin_byAvailableWidthTiers', 0, () => {
      // 手机竖屏 16vp；420 起 24vp；640 起 32vp；960 起 48vp
      expect(resolveSendPickerPopupEdgeMarginVp(0)).assertEqual(16)
      expect(resolveSendPickerPopupEdgeMarginVp(328)).assertEqual(16)
      expect(resolveSendPickerPopupEdgeMarginVp(419)).assertEqual(16)
      expect(resolveSendPickerPopupEdgeMarginVp(420)).assertEqual(24)
      expect(resolveSendPickerPopupEdgeMarginVp(639)).assertEqual(24)
      expect(resolveSendPickerPopupEdgeMarginVp(640)).assertEqual(32)
      expect(resolveSendPickerPopupEdgeMarginVp(752)).assertEqual(32)
      expect(resolveSendPickerPopupEdgeMarginVp(959)).assertEqual(32)
      expect(resolveSendPickerPopupEdgeMarginVp(960)).assertEqual(48)
      expect(resolveSendPickerPopupEdgeMarginVp(1136)).assertEqual(48)
    })

    it('widePickerSixColumns_byTotalContentWidth', 0, () => {
      // 13 寸竖屏 / 双栏总宽 1136 / 磁贴 128：气泡宽 1040，六列单格约 160×128，达标
      expect(shouldUseSixColumnWidePickerPopup(1136, 128)).assertTrue()
      // 双栏最小总宽 lg 756 / 磁贴 112：气泡宽 692，六列单格约 102×112，面积与宽度均达标
      expect(shouldUseSixColumnWidePickerPopup(756, 112)).assertTrue()
      // 总宽 756 / 紧凑磁贴 80：单格约 102×80，面积约 8133 小于 92×96 参考面积，不启用六列
      expect(shouldUseSixColumnWidePickerPopup(756, 80)).assertFalse()
      // 10 寸竖屏 752 / 磁贴 96：气泡宽 688，单格约 101×96，达标
      expect(shouldUseSixColumnWidePickerPopup(752, 96)).assertTrue()
      // 单栏左列宽度 552 与手机竖屏 328 不满足
      expect(shouldUseSixColumnWidePickerPopup(552, 128)).assertFalse()
      expect(shouldUseSixColumnWidePickerPopup(328, 96)).assertFalse()
      // 非法输入不启用六列
      expect(shouldUseSixColumnWidePickerPopup(0, 128)).assertFalse()
      expect(shouldUseSixColumnWidePickerPopup(1136, 0)).assertFalse()
    })

    it('pickerPopupOffset_centersOnTotalContentWidth', 0, () => {
      // 单栏：锚点即整块内容区，无水平偏移
      expect(resolveSendPickerPopupOffsetXVp(328, 328)).assertEqual(0)
      // 双栏 xl：总宽 1136、左栏 552，中心右移 292
      expect(resolveSendPickerPopupOffsetXVp(552, 1136)).assertEqual(292)
      // 双栏 lg：总宽 756、左栏 370，中心右移 193
      expect(resolveSendPickerPopupOffsetXVp(370, 756)).assertEqual(193)
      // 宽度未知或总宽不大于锚点宽时不做偏移
      expect(resolveSendPickerPopupOffsetXVp(0, 1136)).assertEqual(0)
      expect(resolveSendPickerPopupOffsetXVp(552, 0)).assertEqual(0)
      expect(resolveSendPickerPopupOffsetXVp(552, 552)).assertEqual(0)
      expect(resolveSendPickerPopupOffsetXVp(552, 500)).assertEqual(0)
    })

    it('stagedListContentHeight_emptyAndRows', 0, () => {
      expect(stagedListContentHeight(0, 48, 2)).assertEqual(0)
      expect(stagedListContentHeight(1, 48, 2)).assertEqual(48)
      expect(stagedListContentHeight(4, 48, 2)).assertEqual(4 * 48 + 3 * 2)
    })

    it('stagedVisibleRowCapacity_fitAndBoundary', 0, () => {
      // 4 行内容高度恰好容纳 4 行；少 1vp 只能放 3 行
      expect(stagedVisibleRowCapacity(4 * 48 + 3 * 2, 48, 2)).assertEqual(4)
      expect(stagedVisibleRowCapacity(4 * 48 + 3 * 2 - 1, 48, 2)).assertEqual(3)
      expect(stagedVisibleRowCapacity(0, 48, 2)).assertEqual(0)
      expect(stagedVisibleRowCapacity(-10, 48, 2)).assertEqual(0)
      // 高度参数非法时返回 0，避免除零
      expect(stagedVisibleRowCapacity(200, 0, 2)).assertEqual(0)
    })

    it('stagedOverflow_onlyWhenCountExceedsCapacity', 0, () => {
      expect(isStagedListOverflow(4, SEND_STAGED_MAX_VISIBLE_ROWS)).assertFalse()
      expect(isStagedListOverflow(5, SEND_STAGED_MAX_VISIBLE_ROWS)).assertTrue()
      expect(isStagedListOverflow(5, 0)).assertFalse()
    })

    it('stagedSpareSpace_onlyWhenNonEmptyAndBelowCapacity', 0, () => {
      expect(hasStagedSpareSpace(0, 4)).assertFalse()
      expect(hasStagedSpareSpace(1, 4)).assertTrue()
      expect(hasStagedSpareSpace(3, 4)).assertTrue()
      expect(hasStagedSpareSpace(4, 4)).assertFalse()
      expect(hasStagedSpareSpace(5, 4)).assertFalse()
      expect(hasStagedSpareSpace(1, 0)).assertFalse()
    })

    it('compactHeight_aspectRatioAndUnknown', 0, () => {
      // 16:10 阔屏（高宽比 1.6）判为紧凑；20:9 常规竖屏（高宽比约 2.22）不紧凑
      expect(isCompactSendHeight(160, 100)).assertTrue()
      expect(isCompactSendHeight(222, 100)).assertFalse()
      // 边界按阈值判断（小于阈值紧凑，等于不紧凑）
      expect(isCompactSendHeight(SEND_COMPACT_ASPECT_RATIO * 100 - 1, 100)).assertTrue()
      expect(isCompactSendHeight(SEND_COMPACT_ASPECT_RATIO * 100, 100)).assertFalse()
      // 宽高未知时按非紧凑处理
      expect(isCompactSendHeight(0, 100)).assertFalse()
      expect(isCompactSendHeight(160, 0)).assertFalse()
    })
  })
}
