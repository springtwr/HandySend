/**
 * SessionActions.ets — 详情页底部动作区
 *
 * 同一时刻只呈现一组动作，不堆叠多行：
 * - 待确认文件会话：两键「拒绝」+「确认」
 * - 文本消息会话：仅待确认时两键「关闭」+「复制」（关闭＝直接接受，复制＝写剪贴板后接受）；其余阶段不渲染动作
 * - 进行中：单键「取消传输」（红色，约 60% 宽）
 * - 终态：不渲染按钮（返回由系统手势与标题栏承担，不占用底部动作位）。
 * 指纹验证与保存到相册不在此常驻，分别经详情页标题栏菜单与弹窗入口提供。
 */

import { DesignTokens } from '../../common/DesignTokens';

@ComponentV2
export struct SessionActions {
  @Param canConfirm: boolean = false
  @Param canDecline: boolean = false
  @Param canCancel: boolean = false
  // 是否为文本消息会话（与当前阶段无关；由父页面按展示描述符判定）
  @Param isTextSession: boolean = false
  @Event onConfirm: () => void = () => {
  }
  @Event onDecline: () => void = () => {
  }
  @Event onCancel: () => void = () => {
  }
  @Event onCopyText: () => void = () => {
  }

  /** 待确认：拒绝键（次要样式，红色描边）。 */
  @Builder
  declineButton() {
    Button() {
      Row({ space: DesignTokens.space.tiny }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .accessibilityLevel('no')
          .fontSize(DesignTokens.size.iconMd)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('app.color.danger_text')])
        Text($r('app.string.session_detail_decline'))
          .fontSize(DesignTokens.regularFont.subtitleM)
          .fontColor($r('app.color.danger_text'))
      }
      .justifyContent(FlexAlign.Center)
    }
    .layoutWeight(1)
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
    .backgroundColor($r('app.color.card_background'))
    .border({
      width: DesignTokens.component.borderSlim,
      color: $r('app.color.danger_text'),
      style: BorderStyle.Solid
    })
    .borderRadius(DesignTokens.radius.max)
    .onClick(() => {
      this.onDecline();
    })
    .id('session_detail_decline_btn')
  }

  /** 待确认：确认键（主样式）。 */
  @Builder
  confirmButton() {
    Button() {
      Row({ space: DesignTokens.space.tiny }) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .accessibilityLevel('no')
          .fontSize(DesignTokens.size.iconMd)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('app.color.text_on_color')])
        Text($r('app.string.session_detail_confirm'))
          .fontSize(DesignTokens.regularFont.subtitleM)
          .fontColor($r('app.color.text_on_color'))
      }
      .justifyContent(FlexAlign.Center)
    }
    .layoutWeight(1)
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
    .backgroundColor($r('app.color.brand_solid'))
    .borderRadius(DesignTokens.radius.max)
    .onClick(() => {
      this.onConfirm();
    })
    .id('session_detail_positive_btn')
  }

  /** 文本消息：关闭键（次要样式，中性描边；直接按接受收尾）。 */
  @Builder
  closeButton() {
    Button() {
      Row({ space: DesignTokens.space.tiny }) {
        Text($r('app.string.close'))
          .fontSize(DesignTokens.regularFont.subtitleM)
          .fontColor($r('app.color.text_secondary'))
      }
      .justifyContent(FlexAlign.Center)
    }
    .layoutWeight(1)
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
    .backgroundColor($r('app.color.card_background'))
    .border({
      width: DesignTokens.component.borderSlim,
      color: $r('app.color.border_light'),
      style: BorderStyle.Solid
    })
    .borderRadius(DesignTokens.radius.max)
    .onClick(() => {
      this.onConfirm();
    })
    .id('session_detail_close_btn')
  }

  /** 文本消息：复制键（主样式；写剪贴板成功后按接受收尾）。 */
  @Builder
  copyButton() {
    Button() {
      Row({ space: DesignTokens.space.tiny }) {
        Text($r('app.string.copy'))
          .fontSize(DesignTokens.regularFont.subtitleM)
          .fontColor($r('app.color.text_on_color'))
      }
      .justifyContent(FlexAlign.Center)
    }
    .layoutWeight(1)
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
    .backgroundColor($r('app.color.brand_solid'))
    .borderRadius(DesignTokens.radius.max)
    .onClick(() => {
      this.onCopyText();
    })
    .id('session_detail_copy_btn')
  }

  /** 进行中：取消传输。 */
  @Builder
  cancelButton() {
    Button() {
      Row({ space: DesignTokens.space.tiny }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .accessibilityLevel('no')
          .fontSize(DesignTokens.size.iconMd)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('app.color.text_on_color')])
        Text($r('app.string.session_detail_cancel'))
          .fontSize(DesignTokens.regularFont.subtitleM)
          .fontColor($r('app.color.text_on_color'))
      }
      .justifyContent(FlexAlign.Center)
    }
    .width('60%')
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
    .backgroundColor($r('app.color.danger_solid'))
    .borderRadius(DesignTokens.radius.max)
    .onClick(() => {
      this.onCancel();
    })
    .id('session_detail_cancel_btn')
  }

  build() {
    Column() {
      if (this.isTextSession) {
        // ── 文本消息会话：仅待确认（canConfirm）时呈现两键「关闭」+「复制」 ──
        // 与阶段解耦，接受过程中不落入取消分支，从根上杜绝「取消传输」按钮闪现
        if (this.canConfirm) {
          Row({ space: DesignTokens.space.md }) {
            this.closeButton()
            this.copyButton()
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
        } else if (this.canCancel) {
          this.cancelButton()
        }
      } else if (this.canDecline || this.canConfirm) {
        // ── 待确认文件会话：两键「拒绝」+「确认」 ──
        Row({ space: DesignTokens.space.md }) {
          if (this.canDecline) {
            this.declineButton()
          }
          if (this.canConfirm) {
            this.confirmButton()
          }
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
      } else if (this.canCancel) {
        this.cancelButton()
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .id('session_detail_actions')
  }
}
