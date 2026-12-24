/**
 * SendMethodZone.ets — 发送页方式区
 *
 * 网页图标直接进入「网页传输」面板；
 * 「其它方式」保留菜单入口（指定 IP 等）。
 * 网页服务运行中时网页图标右上角叠绿点（overlay 不占纵向空间）。
 */

import { DesignTokens } from '../../common/DesignTokens';
import { TransferMethodDescriptor, TransferMethodGroup } from '../../model/transfer/Registries';
import { listMethodsByGroup } from '../../service/transfer/TransferMethodRegistry';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../../utils/AccessibilityUtil';

/** 方式菜单项：单个入口的可点击条目。 */
@Builder
function methodItem(descriptor: TransferMethodDescriptor) {
  MenuItem({
    content: descriptor.label
  })
  .enabled(descriptor.available())
  .onClick(() => {
    descriptor.action();
  })
}

/** 「其它方式」组菜单（指定 IP 等）。 */
@Builder
function otherMenu() {
  Menu() {
    Repeat(listMethodsByGroup(TransferMethodGroup.other))
      .each((ri: RepeatItem<TransferMethodDescriptor>) => {
        methodItem(ri.item)
      })
      .key((item: TransferMethodDescriptor) => item.key)
  }
}

/** 发送页方式区：网页 / 远程传输两个图标入口 + 「其它方式」菜单入口（调用方同行等距）。 */
@ComponentV2
export struct SendMethodZone {
  // 网页服务运行中：网页入口图标右上角叠绿点
  @Param isWebActive: boolean = false
  @Event onOpenWeb: () => void = () => {
  }
  @Event onOpenPortal: () => void = () => {
  }
  // 「其它方式」菜单显隐（键盘/读屏激活与点击共用，菜单收起时复位）
  @Local otherMenuShown: boolean = false


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    // 两个方式入口与刷新按钮使用同一间距（space.md），使右侧图标行整体等距对齐
    Row({ space: DesignTokens.space.md }) {
      // 网页方式入口：点击直接进入网页传输面板；服务运行时图标右上角叠绿点
      Stack() {
        SymbolGlyph($r('sys.symbol.worldclock'))
          .accessibilityLevel('no')
          .fontSize(DesignTokens.size.iconSm)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('app.color.text_primary')])

        Circle({ width: DesignTokens.size.badgeDot, height: DesignTokens.size.badgeDot })
          .accessibilityLevel('no')
          .fill($r('app.color.success_text'))
          .stroke($r('app.color.page_background'))
          .strokeWidth(DesignTokens.size.badgeRing)
          .offset({ x: DesignTokens.space.tiny, y: -DesignTokens.space.tiny })
          .opacity(this.isWebActive ? 1 : 0)
      }
      .responseRegion({
        x: -12,
        y: -12,
        width: 48,
        height: 48
      })
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'send_method_web', (): void => {
          this.onOpenWeb();
        });
      })
      .onClick(() => {
        this.onOpenWeb();
      })
      .focusable(true)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityText($r('app.string.discovery_source_web'))
      .id('send_method_web')

      // 远程传输入口：进入站点导航页
      Stack() {
        SymbolGlyph($r('sys.symbol.icloud'))
          .accessibilityLevel('no')
          .fontSize(DesignTokens.size.iconSm)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('app.color.text_primary')])
      }
      .responseRegion({
        x: -12,
        y: -12,
        width: 48,
        height: 48
      })
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'send_method_portal', (): void => {
          this.onOpenPortal();
        });
      })
      .onClick(() => {
        this.onOpenPortal();
      })
      .focusable(true)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityText($r('app.string.portal_title'))
      .id('send_method_portal')

      // 其它方式入口：图标 + 指定 IP 等菜单；键盘/点击均以显隐状态打开菜单
      SymbolGlyph($r('sys.symbol.ellipsis_circle'))
        .fontSize(DesignTokens.size.iconSm)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([$r('app.color.text_primary')])
        .responseRegion({
          x: -12,
          y: -12,
          width: 48,
          height: 48
        })
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'send_method_entry', (): void => {
            this.otherMenuShown = true;
          });
        })
        .onClick(() => {
          this.otherMenuShown = true;
        })
        .focusable(true)
        .bindMenu(this.otherMenuShown, otherMenu, {
          onDisappear: () => {
            this.otherMenuShown = false;
          }
        })
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityText($r('app.string.a11y_more_methods'))
        .id('send_method_entry')
    }
    .alignItems(VerticalAlign.Center)
  }
}
