import { uiObserver, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { DesignTokens } from '../common/DesignTokens';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { getPageMargin, PageTitlePadding } from '../common/Breakpoints';
import {
  getSubPageContentMaxWidth,
  getSubPageSidebarInsetVp,
  getSubPageTitlePaddingVp
} from '../common/PageLayout';
import { getPort } from '../service/AppService';
import { resolveTextSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../utils/AccessibilityUtil';

// 附加文本的样式：warning 为橙色警告（默认），highlight 为蓝色高亮
type FaqExtraTone = 'warning' | 'highlight';

// FAQ 条目数据结构
interface FaqItem {
  titleRes: ResourceStr;
  descRes: ResourceStr;

  // 非空表示：描述后追加一段附加文本（警告或高亮结论）
  extraRes?: ResourceStr;
  extraTone?: FaqExtraTone;

  // 非空表示：在该条目之前渲染一个分组标题（用于「通用 / LocalSend / MTA」分组）
  groupTitleRes?: ResourceStr;

  // 描述中含 {port} 占位符，需替换为当前配置端口
  needPortSubst?: boolean;
}

@ComponentV2
export struct TroubleshootPage {
  // 系统宽度断点（随窗口尺寸变化自动刷新，宽屏限宽用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：宽屏侧边栏右侧列内容居中偏移与标题栏对齐用
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  // 内容滚动控制器：绑定到子页面容器以驱动标题栏滚动模糊
  private scroller: Scroller = new Scroller()
  // 各 FAQ 条目的展开状态，默认全部折叠（与 faqItems 一一对应）
  @Local expandedItems: boolean[] = [
    false, false, false, false, false,
    false, false, false, false, false,
    false,
    false, false, false, false
  ];
  // FAQ 条目数据数组：按「通用问题 / LocalSend 专属 / MTA 专属 / 网页专属」四组排列，
  // 每组首条的 groupTitleRes 非空，渲染时在该条之前显示分组标题
  private faqItems: FaqItem[] = [
    // ── 通用问题（各传输方式共有的症状） ──
    {
      groupTitleRes: $r('app.string.troubleshoot_group_general'),
      titleRes: $r('app.string.troubleshoot_discovery_title'),
      descRes: $r('app.string.troubleshoot_discovery_desc'),
      extraRes: $r('app.string.troubleshoot_discovery_service_hint')
    },
    {
      titleRes: $r('app.string.troubleshoot_slow_transfer_title'),
      descRes: $r('app.string.troubleshoot_slow_transfer_desc'),
      extraRes: $r('app.string.troubleshoot_slow_transfer_highlight'),
      extraTone: 'highlight'
    },
    {
      titleRes: $r('app.string.troubleshoot_duplicate_title'),
      descRes: $r('app.string.troubleshoot_duplicate_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_transfer_interrupt_title'),
      descRes: $r('app.string.troubleshoot_transfer_interrupt_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_offline_title'),
      descRes: $r('app.string.troubleshoot_offline_desc')
    },
    {
      // ── LocalSend 专属（仅局域网协议机制才会有） ──
      groupTitleRes: $r('app.string.troubleshoot_group_localsend'),
      titleRes: $r('app.string.troubleshoot_firewall_title'),
      descRes: $r('app.string.troubleshoot_firewall_desc'),
      needPortSubst: true
    },
    {
      titleRes: $r('app.string.troubleshoot_connection_title'),
      descRes: $r('app.string.troubleshoot_connection_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_protocol_title'),
      descRes: $r('app.string.troubleshoot_protocol_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_multi_interface_title'),
      descRes: $r('app.string.troubleshoot_multi_interface_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_remote_title'),
      descRes: $r('app.string.troubleshoot_remote_desc')
    },
    {
      // ── MTA 专属（仅互传联盟机制才会有） ──
      groupTitleRes: $r('app.string.troubleshoot_group_mta'),
      titleRes: $r('app.string.troubleshoot_mta_transfer_title'),
      descRes: $r('app.string.troubleshoot_mta_transfer_desc'),
      extraRes: $r('app.string.troubleshoot_mta_transfer_hint')
    },
    {
      // ── 网页专属（仅网页传输机制才会有） ──
      groupTitleRes: $r('app.string.troubleshoot_group_web'),
      titleRes: $r('app.string.troubleshoot_web_usage_title'),
      descRes: $r('app.string.troubleshoot_web_usage_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_web_unreachable_title'),
      descRes: $r('app.string.troubleshoot_web_unreachable_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_web_encryption_title'),
      descRes: $r('app.string.troubleshoot_web_encryption_desc')
    },
    {
      titleRes: $r('app.string.troubleshoot_web_background_title'),
      descRes: $r('app.string.troubleshoot_web_background_desc')
    },
  ];

  /** FAQ 标题的无障碍文案：解析资源为当前语言字符串。 */
  private faqTitleText(title: ResourceStr): string {
    return resolveTextSync(this.getUIContext(), title);
  }

  // 内容最大宽度：仅宽屏侧边栏右侧列限宽，其余形态全宽
  private getContentMaxWidth(): Length {
    return getSubPageContentMaxWidth(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
  }

  // 宽屏侧边栏形态下内容列左侧让出的侧边栏宽度
  private getSidebarInsetVp(): number {
    return getSubPageSidebarInsetVp(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
  }

  // 标题栏左右内边距：触摸贴边、指针跟随内容居中偏移
  private getTitlePadding(): PageTitlePadding {
    return getSubPageTitlePaddingVp(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType, this.windowSize.width);
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    HdsNavDestination() {
      // 垂直主轴容器：Scroll 经 layoutWeight 撑满高度（内容从顶部排列），alignItems 水平居中限宽内容
      Column() {
        Scroll(this.scroller) {
          Column({ space: DesignTokens.space.md }) {
            // FAQ 手风琴列表
            ForEach(this.faqItems, (item: FaqItem, index: number) => {
              Column() {
                // 分组标题：仅在该组首条之前渲染；非首组额外留出与上一组的间距
                // 不加水平 padding：与卡片左边缘对齐（卡片自身的 padding 是内边距）
                if (item.groupTitleRes !== undefined) {
                  Text(item.groupTitleRes)
                    .fontSize(DesignTokens.regularFont.subtitleM)
                    .fontWeight(FontWeight.Bold)
                    .fontColor($r('app.color.text_primary'))
                    .width('100%')
                    .margin({
                      top: index === 0 ? 0 : DesignTokens.space.md,
                      bottom: DesignTokens.space.md
                    })
                }

                // 条目卡片
                Column() {
                  // 标题行（可点击）
                  Row() {
                    Text(item.titleRes)
                      .fontSize(DesignTokens.regularFont.subtitleM)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_primary'))
                      .layoutWeight(1)

                    SymbolGlyph(this.expandedItems[index] ?
                      $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
                      .fontSize(DesignTokens.size.iconXs)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([$r('app.color.text_secondary')])
                      .accessibilityLevel('no')
                  }
                  .width('100%')
                  .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                  .alignItems(VerticalAlign.Center)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilityText(this.faqTitleText(item.titleRes))
                  .accessibilityStateDescription(this.expandedItems[index] ?
                    $r('app.string.a11y_expanded') : $r('app.string.a11y_collapsed'))
                  .focusBox(a11yFocusBoxStyle())
                  .onKeyEvent((event: KeyEvent): void => {
                    handleKeyboardActivation(event, this, 'troubleshoot_faq_' + index, (): void => {
                      this.toggleItem(index);
                    });
                  })
                  .onClick(() => {
                    this.toggleItem(index);
                  })
                  .focusable(true)

                  // 展开内容
                  if (this.expandedItems[index]) {
                    Column() {
                      Text(item.needPortSubst ? this.resolveDescWithPort(item.descRes) : item.descRes)
                        .fontSize(DesignTokens.regularFont.bodyM)
                        .fontColor($r('app.color.text_secondary'))
                        .margin({ top: DesignTokens.space.tiny })
                        .width('100%')

                      // 可选的附加文本（警告或高亮结论）
                      if (item.extraRes !== undefined) {
                        Text(item.extraRes)
                          .fontSize(DesignTokens.regularFont.bodyM)
                          .fontWeight(item.extraTone === 'highlight' ?
                            FontWeight.Medium : FontWeight.Normal)
                          .fontColor(item.extraTone === 'highlight' ?
                            $r('app.color.brand_text') : $r('app.color.warning_text'))
                          .margin({ top: DesignTokens.space.tiny })
                          .width('100%')
                      }
                    }
                  }
                }
                .width('100%')
                .padding({
                  left: DesignTokens.space.md,
                  right: DesignTokens.space.md,
                  top: DesignTokens.space.xxs,
                  bottom: this.expandedItems[index] ? DesignTokens.space.md : DesignTokens.space.xxs
                })
                .backgroundColor($r('app.color.card_background'))
                .borderRadius(DesignTokens.radius.lg)
                .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
              }
              .width('100%')
            }, (item: FaqItem, index: number) => `${index}`)
          }
          // 页面左右页边距按断点取值，与其它子页面及主页面同一口径；卡片内部水平内边距固定 16vp
          .padding({
            left: getPageMargin(this.breakpointInfo.widthBreakpoint),
            right: getPageMargin(this.breakpointInfo.widthBreakpoint),
            top: DesignTokens.space.md,
            bottom: DesignTokens.space.md
          })
        }
        .layoutWeight(1)
        .width('100%')
        .constraintSize({ maxWidth: this.getContentMaxWidth() })
        .scrollBar(getPageScrollBarState())
        .edgeEffect(EdgeEffect.Spring)
        // 滚动容器不裁剪：滚动中的内容可绘制到标题栏区域内，使毛玻璃背板有内容可透出
        .clip(false)
        // Scroll 设置高度限制后内容较少时默认居中，显式顶部对齐（FAQ：Scroll layoutWeight 顶部对齐）
        .align(Alignment.Top)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      // 水平居中（Scroll 限宽后居中），垂直方向由 layoutWeight 撑满，内容始终从顶部排列
      .alignItems(HorizontalAlign.Center)
      .padding({ left: this.getSidebarInsetVp() })
      .backgroundColor($r('app.color.page_background'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    // 子页面容器背景覆盖至标题栏区域：无内容经过时标题栏底色与页面背景一致，不露出系统默认底色
    .backgroundColor($r('app.color.page_background'))
    .titleBar(buildImmersiveTitleBar({
      title: $r('app.string.troubleshoot_title'),
      startPaddingVp: this.getTitlePadding().start,
      endPaddingVp: this.getTitlePadding().end
    }))
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  // 切换 FAQ 条目的展开/折叠状态，使用 animateTo 包裹实现平滑动画
  private toggleItem(index: number): void {
    this.getUIContext().animateTo({
      duration: DesignTokens.animation.durationNormal,
      curve: Curve.FastOutSlowIn
    }, () => {
      this.expandedItems[index] = !this.expandedItems[index];
    });
  }

  // 读取资源字符串并将 {port} 占位符替换为当前配置端口
  private resolveDescWithPort(descRes: ResourceStr): string {
    let ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return '';
    }
    try {
      if (typeof descRes === 'string') {
        return descRes.replace('{port}', String(getPort()));
      }
      let raw = ctx.resourceManager.getStringSync(descRes.id);
      return raw.replace('{port}', String(getPort()));
    } catch (_e) {
      return '';
    }
  }
}

// 路由表引用：TroubleshootPageBuilder(name, param)
@Builder
export function TroubleshootPageBuilder(_name: string, _param: Object) {
  TroubleshootPage()
}
