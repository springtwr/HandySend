/**
 * PermissionGuideSheet.ets — 首次启动权限引导半屏弹窗内容
 *
 * 由主页面以 bindSheet 半模态承载：向用户说明通知与蓝牙权限的用途，
 * 并提供「开启所需权限」手动触发系统权限申请，以及「暂不开启」跳过入口。
 * 弹窗仅能通过两个按钮关闭，本组件只负责展示与回调，权限申请与状态持久化由宿主页面编排。
 */

import { uiObserver, window } from '@kit.ArkUI';
import { DesignTokens } from '../common/DesignTokens';
import { buttonLabelStyle } from '../common/Typography';
import { getPageMargin } from '../common/Breakpoints';
import { getSheetLayout, SheetLayout } from '../common/PopupLayout';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { getStringSync } from '../utils/ResourceUtil';
import { clearComponentAccessibilityState } from '../utils/AccessibilityUtil';

/** 首次启动权限引导半屏弹窗参数：高度按内容自适应，宽度与呈现类型沿用半屏跨设备规则 */
export function buildPermissionGuideSheetOptions(widthBp: WidthBreakpoint, windowWidthVp: number,
  sidebarActive: boolean = false, onAppear?: () => void): SheetOptions {
  let layout: SheetLayout = getSheetLayout(widthBp, windowWidthVp, sidebarActive);
  let options: SheetOptions = {
    height: SheetSize.FIT_CONTENT,
    width: layout.width,
    preferType: layout.preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
    blurStyle: BlurStyle.Regular,
    title: {
      title: $r('app.string.permission_guide_title'),
      subtitle: ''
    },
    showClose: false,
    dragBar: false,
    // 开屏引导仅能通过两个按钮关闭：屏蔽点击遮罩、系统返回等交互关闭
    onWillDismiss: (_dismissSheetAction: DismissSheetAction): void => {
    },
    // 下拉手势不关闭，回弹保持展开
    onWillSpringBackWhenDismiss: (springBackAction: SpringBackAction): void => {
      springBackAction.springBack();
    }
  };
  if (onAppear !== undefined) {
    options.onAppear = onAppear;
  }
  return options;
}

@ComponentV2
export struct PermissionGuideSheet {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  // 权限申请进行中：禁用按钮，避免重复触发系统权限弹窗
  @Param busy: boolean = false
  // 点击「开启所需权限」
  @Event onEnable: () => void = (): void => {
  }
  // 点击「暂不开启」
  @Event onLater: () => void = (): void => {
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }

  /** 按钮朗读文本：解析资源为字符串，避免无障碍文本与 Button 资源名重复触发控件类型冗余检查 */
  private laterButtonLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.permission_guide_later'));
  }

  private enableButtonLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.permission_guide_enable'));
  }

  /** 半屏内容滚动视口最大高度（vp）：预留标题栏与系统安全区，不限制弹窗本身按内容自适应高度 */
  private sheetContentMaxHeightVp(): number {
    if (this.windowSize.height <= 0) {
      return 560;
    }
    return Math.max(160, this.windowSize.height - 160);
  }

  build() {
    // 外层 Scroll 保障极端窗口高度或大字号下内容超出半屏高度时仍可滚动到达，保证说明与按钮始终可达
    Scroll() {
      Column({ space: DesignTokens.space.md }) {
        Text($r('app.string.permission_guide_description'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')

        // 权限用途说明卡片：每项权限名称 + 用途
        Column() {
          Column({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.permission_notification_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
            Text($r('app.string.permission_guide_notification_reason'))
              .fontSize(DesignTokens.regularFont.bodyS)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })

          Divider().color($r('app.color.border_light'))

          Column({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.permission_bluetooth_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
            Text($r('app.string.permission_bluetooth_reason'))
              .fontSize(DesignTokens.regularFont.bodyS)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
        }
        .width('100%')
        .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
        .backgroundColor($r('app.color.card_background'))
        .borderRadius(DesignTokens.radius.lg)
        .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })

        // 底部操作区：次要操作「暂不开启」在前（左），主操作「开启所需权限」在后（右），与设置页网络接口弹窗一致
        Row({ space: DesignTokens.space.sm }) {
          Button($r('app.string.permission_guide_later'))
            .layoutWeight(1)
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .type(ButtonType.Normal)
            .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
            .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
            .fontColor($r('app.color.brand_text'))
            .backgroundColor($r('app.color.brand_soft_bg'))
            .borderRadius(DesignTokens.radius.max)
            .enabled(!this.busy)
            .accessibilityText(this.laterButtonLabel())
            .onClick(() => {
              this.onLater();
            })
            .id('permission_guide_later_button')

          Button($r('app.string.permission_guide_enable'))
            .layoutWeight(1)
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .type(ButtonType.Normal)
            .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
            .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
            .fontColor($r('app.color.text_on_color'))
            .backgroundColor($r('app.color.brand_solid'))
            .borderRadius(DesignTokens.radius.max)
            .enabled(!this.busy)
            .accessibilityText(this.enableButtonLabel())
            .onClick(() => {
              this.onEnable();
            })
            .id('permission_guide_enable_button')
        }
        .width('100%')
      }
      .width('100%')
      .padding({
        left: getPageMargin(this.breakpointInfo.widthBreakpoint),
        right: getPageMargin(this.breakpointInfo.widthBreakpoint),
        bottom: DesignTokens.space.lg
      })
    }
    .width('100%')
    .constraintSize({ maxHeight: this.sheetContentMaxHeightVp() })
    .align(Alignment.Top)
    .scrollBar(getPageScrollBarState())
    .edgeEffect(EdgeEffect.Spring)
  }
}
