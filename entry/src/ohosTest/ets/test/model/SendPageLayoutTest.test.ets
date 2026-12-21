import { describe, it, expect } from '@ohos/hypium'
import {
  SEND_COMPACT_ASPECT_RATIO,
  SEND_STAGED_MAX_VISIBLE_ROWS,
  SEND_WIDE_MIN_CONTENT_WIDTH_VP,
  hasStagedSpareSpace,
  isCompactSendHeight,
  isStagedListOverflow,
  isWideSendContentWidth,
  stagedListContentHeight,
  stagedVisibleRowCapacity
} from '../../../../main/ets/model/SendPageLayout'

// 发送页内容槽与宽屏工作台纯布局规则的单元测试。
export default function SendPageLayoutTest() {
  describe('SendPageLayoutTest', () => {
    it('wideContentWidth_thresholdBoundary', 0, () => {
      expect(isWideSendContentWidth(SEND_WIDE_MIN_CONTENT_WIDTH_VP - 1)).assertFalse()
      expect(isWideSendContentWidth(SEND_WIDE_MIN_CONTENT_WIDTH_VP)).assertTrue()
      expect(isWideSendContentWidth(SEND_WIDE_MIN_CONTENT_WIDTH_VP + 1)).assertTrue()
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
