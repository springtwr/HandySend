/**
 * OptionHelpIcon.ets — 设置选项说明入口
 *
 * 位于选项文字后方，点击后以文字气泡展示原选项描述；支持可选操作按钮，
 * 通过 bindPopup 自定义内容构建，后续可继续扩展气泡内容；
 * 发送原图说明不走本组件气泡，仍由调用方打开既有弹窗。
 */
import { uiObserver, window } from '@kit.ArkUI';
import { DesignTokens } from '../../common/DesignTokens';
import { getHelpPopupWidthVp } from '../../common/PopupLayout';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../../utils/AccessibilityUtil';

@ComponentV2
export struct OptionHelpIcon {
  // 系统宽度断点（用于宽屏气泡宽度适配）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：气泡宽度按窗口宽度封顶
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  // 气泡内展示的选项描述
  @Require @Param text: ResourceStr
  // 气泡内可选操作按钮文案（不传则仅展示文字气泡）
  @Param actionText: ResourceStr | undefined = undefined
  // 操作按钮点击回调；执行后自动收起气泡
  @Event onAction: () => void = () => {
  }
  // 操作按钮节点 id（供页面测试/定位使用）
  @Param actionId: string = 'settings_option_help_action'
  @Local isShowPopup: boolean = false

  @Builder
  helpPopupContent() {
    Column({ space: DesignTokens.space.xxs }) {
      Text(this.text)
        .fontSize(DesignTokens.font.bodyM)
        .fontColor($r('app.color.text_primary'))
        .width('100%')

      if (this.actionText !== undefined) {
        Row() {
          Button(this.actionText)
            .constraintSize({
              minHeight: DesignTokens.size.thumbSm,
              minWidth: DesignTokens.size.thumbSm
            })
            .labelStyle({ maxLines: 2 })
            .type(ButtonType.Normal)
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.brand_text'))
            .backgroundColor(Color.Transparent)
            .borderRadius(0)
            .padding({
              left: DesignTokens.space.tiny,
              right: DesignTokens.space.tiny,
              top: DesignTokens.space.xxs,
              bottom: DesignTokens.space.xxs
            })
            .onClick(() => {
              this.isShowPopup = false;
              this.onAction();
            })
            .id(this.actionId)
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
      }
    }
    .width('100%')
    .padding(DesignTokens.space.sm)
    .alignItems(HorizontalAlign.Start)
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    SymbolGlyph($r('sys.symbol.questionmark_circle'))
      .fontSize(DesignTokens.font.subtitleM)
      .fontColor([$r('app.color.text_secondary')])
      // 图标本体较小，扩大可点击热区到 48vp；不设置 Block，避免阻断祖先 Scroll 命中测试导致无法起手滑动
      .responseRegion({
        x: -16,
        y: -16,
        width: DesignTokens.size.thumbSm,
        height: DesignTokens.size.thumbSm
      })
      .accessibilityText($r('app.string.portal_help'))
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityLevel('yes')
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'option_help', (): void => {
          // 子组件点击手势优先于外层选项行，点按只切换说明气泡、不触发外层行动作
          this.isShowPopup = !this.isShowPopup;
        });
      })
      .onClick(() => {
        // 子组件点击手势优先于外层选项行，点按只切换说明气泡、不触发外层行动作
        this.isShowPopup = !this.isShowPopup;
      })
      .focusable(true)
      .bindPopup(this.isShowPopup, {
        builder: () => {
          this.helpPopupContent();
        },
        // 向上弹出，避免手指点击问号后遮挡气泡文字
        placement: Placement.Top,
        width: getHelpPopupWidthVp(this.breakpointInfo.widthBreakpoint, this.windowSize.width),
        radius: DesignTokens.radius.lg,
        popupColor: $r('app.color.card_background'),
        enableArrow: true,
        autoCancel: true,
        offset: { x: 0, y: -4 },
        // 点空白收起时同步复位，保证再次点击可重新弹出
        onStateChange: (event: PopupStateChangeParam) => {
          this.isShowPopup = event.isVisible;
        }
      })
  }
}
