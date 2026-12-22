import { describe, it, expect } from '@ohos/hypium'
import {
  SEND_COMPACT_ASPECT_RATIO,
  SEND_STAGED_MAX_VISIBLE_ROWS,
  SEND_WIDE_MIN_COLUMN_WIDTH_VP,
  deviceGridColumnCount,
  hasStagedSpareSpace,
  isCompactSendHeight,
  isCompactSendWindowHeight,
  isStagedListOverflow,
  isWideSendContentWidth,
  largePortraitStagedRows,
  shouldUseSixColumnEntry,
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
