// NoticeBanner 语义映射测试：三种 tone 的前景/浅底/柔和描边/图标须指向对应设计令牌。
import { describe, it, expect } from '@ohos/hypium'
import {
  NoticeBannerTone,
  noticeBannerBorderColor,
  noticeBannerSoftBgColor,
  noticeBannerSymbol,
  noticeBannerTextColor,
  resolveNoticeActionTouchRegion
} from '../../../../main/ets/components/NoticeBanner'

/** 取资源 id；非 Resource 返回 -1。 */
function resourceIdOf(value: ResourceColor): number {
  if (typeof value === 'object') {
    let resource: Resource = value;
    return resource.id;
  }
  return -1;
}

function dimensionNumber(value: Length | undefined): number {
  return typeof value === 'number' ? value : -1;
}

export default function NoticeBannerTest() {
  describe('NoticeBannerTest', () => {
    it('warning_tone_maps_to_warning_tokens', 0, () => {
      expect(resourceIdOf(noticeBannerTextColor(NoticeBannerTone.warning)))
        .assertEqual($r('app.color.warning_text').id);
      expect(resourceIdOf(noticeBannerSoftBgColor(NoticeBannerTone.warning)))
        .assertEqual($r('app.color.warning_bg').id);
      expect(resourceIdOf(noticeBannerBorderColor(NoticeBannerTone.warning)))
        .assertEqual($r('app.color.warning_border').id);
      expect(noticeBannerSymbol(NoticeBannerTone.warning).id)
        .assertEqual($r('sys.symbol.exclamationmark_triangle').id);
    })

    it('danger_tone_maps_to_danger_tokens', 0, () => {
      expect(resourceIdOf(noticeBannerTextColor(NoticeBannerTone.danger)))
        .assertEqual($r('app.color.danger_text').id);
      expect(resourceIdOf(noticeBannerSoftBgColor(NoticeBannerTone.danger)))
        .assertEqual($r('app.color.danger_bg').id);
      expect(resourceIdOf(noticeBannerBorderColor(NoticeBannerTone.danger)))
        .assertEqual($r('app.color.danger_border').id);
      expect(noticeBannerSymbol(NoticeBannerTone.danger).id)
        .assertEqual($r('sys.symbol.exclamationmark_triangle').id);
    })

    it('info_tone_maps_to_brand_tokens', 0, () => {
      expect(resourceIdOf(noticeBannerTextColor(NoticeBannerTone.info)))
        .assertEqual($r('app.color.brand_text').id);
      expect(resourceIdOf(noticeBannerSoftBgColor(NoticeBannerTone.info)))
        .assertEqual($r('app.color.brand_soft_bg').id);
      expect(resourceIdOf(noticeBannerBorderColor(NoticeBannerTone.info)))
        .assertEqual($r('app.color.brand_border').id);
      expect(noticeBannerSymbol(NoticeBannerTone.info).id)
        .assertEqual($r('sys.symbol.info_circle').id);
    })

    it('actionTouchRegion_noBodyThreePartDoesNotExpandUpward', 0, () => {
      // 无正文 + 可关闭 + 主操作：只向下借卡片底部留白，不侵入标题行关闭按钮热区
      let region: Rectangle = resolveNoticeActionTouchRegion(34, 28, false, false, false)
      expect(dimensionNumber(region.x)).assertEqual(-7)
      expect(dimensionNumber(region.y)).assertEqual(0)
      expect(dimensionNumber(region.width)).assertEqual(48)
      expect(dimensionNumber(region.height)).assertEqual(36)
    })

    it('actionTouchRegion_withBodyExpandsSymmetrically', 0, () => {
      let region: Rectangle = resolveNoticeActionTouchRegion(34, 28, true, false, false)
      expect(dimensionNumber(region.x)).assertEqual(-7)
      expect(dimensionNumber(region.y)).assertEqual(-8)
      expect(dimensionNumber(region.width)).assertEqual(48)
      expect(dimensionNumber(region.height)).assertEqual(44)
    })

    it('actionTouchRegion_dualActionsKeepGap', 0, () => {
      // 两按钮中心间隔 8vp，每侧最多扩 3vp，热区间仍留 2vp
      let region: Rectangle = resolveNoticeActionTouchRegion(28, 28, true, false, true)
      expect(dimensionNumber(region.x)).assertEqual(-3)
      expect(dimensionNumber(region.width)).assertEqual(34)
      expect(dimensionNumber(region.height)).assertEqual(44)
    })

    it('actionTouchRegion_largeVisualNotShrunk', 0, () => {
      let region: Rectangle = resolveNoticeActionTouchRegion(60, 50, false, false, false)
      expect(dimensionNumber(region.x)).assertEqual(0)
      expect(dimensionNumber(region.y)).assertEqual(0)
      expect(dimensionNumber(region.width)).assertEqual(60)
      expect(dimensionNumber(region.height)).assertEqual(50)
    })

    it('actionTouchRegion_unmeasuredFallsBackToComponent', 0, () => {
      let region: Rectangle = resolveNoticeActionTouchRegion(0, 0, false, false, false)
      expect(region.width).assertEqual('100%')
      expect(region.height).assertEqual('100%')
    })
  })
}
