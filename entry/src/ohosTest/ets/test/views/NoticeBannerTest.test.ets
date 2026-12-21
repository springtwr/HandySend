// NoticeBanner 语义映射测试：三种 tone 的前景/浅底/柔和描边/图标须指向对应设计令牌。
import { describe, it, expect } from '@ohos/hypium'
import {
  NoticeBannerTone,
  noticeBannerBorderColor,
  noticeBannerSoftBgColor,
  noticeBannerSymbol,
  noticeBannerTextColor
} from '../../../../main/ets/components/NoticeBanner'

/** 取资源 id；非 Resource 返回 -1。 */
function resourceIdOf(value: ResourceColor): number {
  if (typeof value === 'object') {
    let resource: Resource = value;
    return resource.id;
  }
  return -1;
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
  })
}
