import { DesignTokens } from '../common/DesignTokens'
import { WEB_QR_CARD_PADDING_VP } from '../model/WebShareLayout'
import { a11yFocusBoxStyle } from '../utils/AccessibilityUtil'

/**
 * WebQrCodeCard — 矮窗紧凑布局的二维码白底卡片：二维码与扫码提示同在卡片内。
 *
 * 二维码前景/背板固定黑白两态同值：不随深浅模式变化，避免深色主题 token 导致二维码发白不可扫；
 * 提示文字同样沿用固定前景色加透明度，不随深浅主题变化，保证白底上可读。
 * 卡片尺寸 = 二维码边长 + 四周白边内边距，边长由调用方按可用区域反算；
 * 常规布局仍由 WebAccessEntryCard 内原有二维码组展示。
 */
@ComponentV2
export struct WebQrCodeCard {
  @Param url: string = ''
  // 二维码边长（vp）
  @Param qrSize: number = DesignTokens.size.qrCodeSize

  build() {
    Column({ space: DesignTokens.space.sm }) {
      QRCode(this.url)
        .width(this.qrSize)
        .height(this.qrSize)
        .color($r('app.color.qr_code_foreground'))
        .backgroundColor($r('app.color.qr_code_background'))
        .accessibilityLevel('no')

      // 提示最多两行，与 WEB_QR_HINT_RESERVED_VP 的两行预留一致，避免长英文或大字体撑破卡片高度预算
      Text($r('app.string.share_link_qr_hint'))
        .fontSize(DesignTokens.regularFont.bodyS)
        .fontColor($r('app.color.qr_code_foreground'))
        .opacity(0.6)
        .textAlign(TextAlign.Center)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .accessibilityLevel('no')
    }
    .width(this.qrSize + WEB_QR_CARD_PADDING_VP * 2)
    .padding(WEB_QR_CARD_PADDING_VP)
    .backgroundColor($r('app.color.qr_code_background'))
    .borderRadius(DesignTokens.radius.lg)
    .alignItems(HorizontalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.QRCODE)
    .accessibilityLevel('yes')
    .accessibilityText($r('app.string.a11y_web_qr_code'))
    .focusBox(a11yFocusBoxStyle())
    .focusable(true)
    .id('web_compact_qr')
  }
}
