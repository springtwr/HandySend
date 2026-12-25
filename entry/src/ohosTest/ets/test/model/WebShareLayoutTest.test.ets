import { describe, it, expect } from '@ohos/hypium'
import {
  WEB_COMPACT_QR_MIN_SIZE_VP,
  WEB_COMPACT_WINDOW_HEIGHT_VP,
  WEB_QR_CARD_PADDING_VP,
  WEB_QR_HINT_RESERVED_VP,
  compactQrSize,
  isCompactWebWindow
} from '../../../../main/ets/model/WebShareLayout'

// 网页分享面板矮窗紧凑布局纯规则的单元测试。
export default function WebShareLayoutTest() {
  describe('WebShareLayoutTest', () => {
    it('compactWebWindow_heightThreshold', 0, () => {
      // 阈值以下（手机横屏、阔折叠外屏、分屏小窗）启用紧凑布局，达到阈值或高度未知时不启用
      expect(isCompactWebWindow(WEB_COMPACT_WINDOW_HEIGHT_VP - 1)).assertTrue()
      expect(isCompactWebWindow(WEB_COMPACT_WINDOW_HEIGHT_VP)).assertFalse()
      expect(isCompactWebWindow(380)).assertTrue()
      expect(isCompactWebWindow(0)).assertFalse()
    })

    it('compactQrSize_fittedByAvailableArea', 0, () => {
      // 手机横屏左栏约 399×300：按可用宽高与基准尺寸取最小值
      let expected: number = Math.min(240, 399 - WEB_QR_CARD_PADDING_VP * 2,
        300 - WEB_QR_CARD_PADDING_VP * 2 - WEB_QR_HINT_RESERVED_VP)
      expect(compactQrSize(240, 399, 300)).assertEqual(expected)
      // 空间充裕：保持宽度断点基准尺寸
      expect(compactQrSize(200, 600, 600)).assertEqual(200)
      // 宽度受限：按可用宽度扣除卡片内边距
      expect(compactQrSize(240, 220, 600)).assertEqual(220 - WEB_QR_CARD_PADDING_VP * 2)
      // 未测量到可用区域：回退基准尺寸
      expect(compactQrSize(200, 0, 300)).assertEqual(200)
      expect(compactQrSize(200, 300, 0)).assertEqual(200)
      // 可用宽度不足保底卡片宽度：仍按最小可扫描边长保底
      expect(compactQrSize(200, 160, 600)).assertEqual(WEB_COMPACT_QR_MIN_SIZE_VP)
    })

    it('compactQrSize_minSizeAndPreferredCap', 0, () => {
      // 极矮窗放不下：保底最小可扫描边长
      expect(compactQrSize(200, 400, 150)).assertEqual(WEB_COMPACT_QR_MIN_SIZE_VP)
      // 基准尺寸本来就小于保底值时按基准尺寸、不放大
      expect(compactQrSize(120, 400, 150)).assertEqual(120)
      expect(compactQrSize(0, 400, 300)).assertEqual(0)
    })
  })
}
