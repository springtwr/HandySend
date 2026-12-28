/**
 * EmptyState.ets — 公共空态
 *
 * 统一承载「列表/内容为空」的提示：主标题与副提示的字号、颜色、间距与水平居中由本组件固定，
 * 调用点只传文案、开关（是否套卡片、是否占满可用高度并垂直居中）
 * 与可选的操作入口、地址入口或分区列表，样式统一由本组件维护。
 *
 * 卡片按该页条目形态跟随：条目是卡片的页面由调用点开启 useCard，条目非卡片的页面、页面背景上的整段
 * 空态与已被卡片包裹的空态保持关闭，避免出现第二层卡片与双重内边距。卡片左右内边距与条目文字对齐（16vp），
 * 上下内边距取 32vp；卡片型空态的面板最小高度统一取 `DesignTokens.size.emptyStateMinHeight`，
 * 使高度不随文案行数与窗口宽度变化。
 */

import { DesignTokens } from '../common/DesignTokens';
import { emptyStateLinkFontSize } from '../common/Typography';
import { currentTypographyTier } from '../common/TypographyStore';
import {
  EmptyStateLink,
  EmptyStateSection,
  EmptyStateSectionAction,
  EmptyStateSectionIconKind
} from '../model/Types';
import { getStringSync, resolveTextSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../utils/AccessibilityUtil';

/** 空态分区条目：独立子组件确保 @Param 对象更新时分区内容随重建刷新。 */
@ComponentV2
struct EmptyStateSectionItem {
  @Require @Param section: EmptyStateSection
  @Event onLinkClick: (url: string) => void = (_url: string) => {
  }

  private linkItems(): Array<EmptyStateLink> {
    return this.section.links ?? [];
  }

  private linkTextFontSize(): number {
    return emptyStateLinkFontSize(DesignTokens.regularFont.bodyS, currentTypographyTier());
  }

  private linkAccessibilityText(link: EmptyStateLink): string {
    let label: string = resolveTextSync(this.getUIContext(), link.label);
    if (label.length === 0) {
      return link.url;
    }
    let separator: string = resolveTextSync(this.getUIContext(), $r('app.string.a11y_sentence_separator'));
    return label + separator + link.url;
  }

  private hasHint(): boolean {
    return this.section.hint !== undefined;
  }

  private hintText(): ResourceStr {
    let hint: ResourceStr | undefined = this.section.hint;
    return hint !== undefined ? hint : '';
  }

  private hasAction(): boolean {
    return this.section.action !== undefined;
  }

  private actionText(): ResourceStr {
    let action: EmptyStateSectionAction | undefined = this.section.action;
    return action !== undefined ? action.text : '';
  }

  private actionLabel(): string {
    let action: EmptyStateSectionAction | undefined = this.section.action;
    return action !== undefined ? resolveTextSync(this.getUIContext(), action.text) : '';
  }

  private triggerAction(): void {
    let action: EmptyStateSectionAction | undefined = this.section.action;
    if (action !== undefined) {
      action.onAction();
    }
  }

  build() {
    Column({ space: DesignTokens.space.xxs }) {
      Row({ space: DesignTokens.space.xxs }) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.section.iconKind === EmptyStateSectionIconKind.image) {
            Image(this.section.icon)
              .width(DesignTokens.size.iconXxs)
              .height(DesignTokens.size.iconXxs)
              .fillColor($r('app.color.brand_text'))
              .accessibilityLevel('no')
          } else {
            SymbolGlyph(this.section.icon)
              .fontSize(DesignTokens.size.iconXxs)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.brand_text')])
              .accessibilityLevel('no')
          }
        }
        .width(DesignTokens.size.iconSm)
        .height(DesignTokens.size.iconSm)
        .borderRadius(DesignTokens.radius.max)
        .backgroundColor($r('app.color.brand_soft_bg'))

        Text(this.section.title)
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
      }
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Center)

      if (this.hasHint()) {
        Text(this.hintText())
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .textAlign(TextAlign.Center)
      }

      if (this.hasAction()) {
        Button() {
          Text(this.actionText())
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.brand_text'))
        }
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .padding({
          left: DesignTokens.space.md,
          right: DesignTokens.space.md,
          top: DesignTokens.space.xxs,
          bottom: DesignTokens.space.xxs
        })
        .backgroundColor($r('app.color.brand_soft_bg'))
        .borderRadius(DesignTokens.radius.max)
        .margin({ top: DesignTokens.space.xxs })
        .accessibilityText(this.actionLabel())
        .onClick(() => {
          this.triggerAction();
        })
      }

      if (this.linkItems().length > 0) {
        Column({ space: DesignTokens.space.mini }) {
          ForEach(this.linkItems(), (link: EmptyStateLink, index: number) => {
            Column({ space: DesignTokens.space.mini }) {
              Text(link.label)
                .fontSize(this.linkTextFontSize())
                .fontColor($r('app.color.text_tertiary'))
                .width('100%')
                .textAlign(TextAlign.Center)
              Text(link.url)
                .fontSize(this.linkTextFontSize())
                .fontColor($r('app.color.brand_text'))
                .width('100%')
                .textAlign(TextAlign.Center)
                .wordBreak(WordBreak.BREAK_ALL)
            }
            .width('100%')
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .padding({ bottom: DesignTokens.space.xxs })
            .accessibilityGroup(true)
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText(this.linkAccessibilityText(link))
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this,
                'empty_state_section_link_' + this.section.key + '_' + index, (): void => {
                  this.onLinkClick(link.url);
                });
            })
            .onClick(() => {
              this.onLinkClick(link.url);
            })
            .focusable(true)
            .id('empty_state_section_link_' + this.section.key + '_' + index)
          }, (link: EmptyStateLink) => link.url)
        }
        .width('100%')
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .padding({
      top: DesignTokens.space.sm,
      bottom: DesignTokens.space.sm
    })
  }
}

@ComponentV2
export struct EmptyState {
  /** 主标题文案（必填） */
  @Require @Param mainText: ResourceStr
  /** 副提示文案（可缺省，缺省时不渲染副提示） */
  @Param hintText: ResourceStr | undefined = undefined
  /** 副提示语义色（可缺省，缺省取二级文字色） */
  @Param hintColor: ResourceColor | undefined = undefined
  /** 操作入口文案（可缺省，缺省时不渲染操作入口） */
  @Param actionText: ResourceStr | undefined = undefined
  /** 操作入口图标（可缺省，缺省时不渲染图标） */
  @Param actionIcon: Resource | undefined = undefined
  /** 操作入口点击回调 */
  @Event onAction: () => void = () => {
  }
  /** 可点击地址列表（可缺省，缺省时不渲染地址区） */
  @Param links: Array<EmptyStateLink> | undefined = undefined
  /** 地址区上方的说明文案（可缺省） */
  @Param linksHint: ResourceStr | undefined = undefined
  /** 地址点击回调（携带被点击的 url，由调用点决定打开方式） */
  @Event onLinkClick: (url: string) => void = (_url: string) => {
  }
  /** 是否套用与同页条目同款的卡片（同页条目是卡片的空态开启） */
  @Param useCard: boolean = false
  /** 是否占满可用高度并垂直居中（整页空态开启） */
  @Param fillHeight: boolean = false
  /** 焦点重定位目标 id：传入时标题节点可获焦并汇总主副提示文本 */
  @Param focusId: string = ''
  /** 可选分区列表：设置后替代单区 hint/action/links，按分区分别展示图标、说明、操作与地址入口 */
  @Param sections: Array<EmptyStateSection> | undefined = undefined

  /** 地址列表（缺省时为空数组，便于渲染条件判断）。 */
  private linkItems(): Array<EmptyStateLink> {
    return this.links ?? [];
  }

  /** 分区列表（缺省时为空数组，便于渲染条件判断）。 */
  private sectionItems(): Array<EmptyStateSection> {
    return this.sections ?? [];
  }

  /** 分区渲染键：纳入图标、动态标题/提示/操作文案与链接，状态变化时重建分区节点。 */
  private sectionRenderKey(section: EmptyStateSection): string {
    let title: string = resolveTextSync(this.getUIContext(), section.title);
    let hint: string = '';
    if (section.hint !== undefined) {
      hint = resolveTextSync(this.getUIContext(), section.hint);
    }
    let action: string = '';
    if (section.action !== undefined) {
      action = resolveTextSync(this.getUIContext(), section.action.text);
    }
    let linksKey: string = '';
    let links: Array<EmptyStateLink> | undefined = section.links;
    if (links !== undefined) {
      for (let i = 0; i < links.length; i++) {
        linksKey = linksKey + '|' + resolveTextSync(this.getUIContext(), links[i].label) + '|' + links[i].url;
      }
    }
    return section.key + '|' + section.iconKind + '|' + section.icon.id + '|' + title + '|' + hint + '|' + action +
      linksKey;
  }

  /**
   * 链接区标签与地址字号：手机档较常规辅助字号小 1fp，避免长地址末尾折行。
   * 响应链：模板读取 DesignTokens.regularFont.bodyS 建立 token 依赖；跨档时 TypographyStore 先更新
   * appliedTier 再 apply 字号 token，三档 bodyS 取值互异会触发重建，重建时重新读取当前档位。
   * 若后续相邻档 bodyS 同值或调整刷新机制，需改为响应式档位来源，避免本方法不重算。
   */
  private linkTextFontSize(): number {
    return emptyStateLinkFontSize(DesignTokens.regularFont.bodyS, currentTypographyTier());
  }

  /** 标题节点朗读文本：需要承接焦点时合并主副提示，避免只读出半句。 */
  private titleAnnouncement(): string {
    let main: string = resolveTextSync(this.getUIContext(), this.mainText);
    if (this.focusId.length === 0 || this.hintText === undefined) {
      return main;
    }
    let hint: string = resolveTextSync(this.getUIContext(), this.hintText);
    if (hint.length === 0) {
      return main;
    }
    let separator: string = resolveTextSync(this.getUIContext(), $r('app.string.a11y_sentence_separator'));
    return main + separator + hint;
  }

  /** 地址链接朗读文本：合并说明名与完整地址，分隔符取统一句子分隔资源。 */
  private linkAccessibilityText(link: EmptyStateLink): string {
    let label: string = resolveTextSync(this.getUIContext(), link.label);
    if (label.length === 0) {
      return link.url;
    }
    let separator: string = resolveTextSync(this.getUIContext(), $r('app.string.a11y_sentence_separator'));
    return label + separator + link.url;
  }

  /** 操作入口按钮的无障碍名称：解析 ResourceStr 为字符串以适配 accessibilityText 重载。 */
  private actionLabel(): string {
    let text: ResourceStr | undefined = this.actionText;
    if (text === undefined) {
      return '';
    }
    if (typeof text === 'string') {
      return text;
    }
    return getStringSync(this.getUIContext(), text);
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    // 外层只负责占位与居中：卡片装饰落在内层，避免 fillHeight 开启时卡片被拉伸成整页高的面板
    Column() {
      Column({ space: DesignTokens.space.tiny }) {
        if (this.focusId.length > 0) {
          Text(this.mainText)
            .fontSize(DesignTokens.regularFont.subtitleM)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .accessibilityGroup(true)
            .accessibilityText(this.titleAnnouncement())
            .accessibilityLevel('yes')
            .focusable(true)
            .focusBox(a11yFocusBoxStyle())
            .id(this.focusId)
        } else {
          Text(this.mainText)
            .fontSize(DesignTokens.regularFont.subtitleM)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .width('100%')
            .textAlign(TextAlign.Center)
        }

        if (this.sectionItems().length > 0) {
          Column() {
            ForEach(this.sectionItems(), (section: EmptyStateSection, index: number) => {
              Column() {
                if (index > 0) {
                  Divider().color($r('app.color.border_light'))
                }
                EmptyStateSectionItem({
                  section: section,
                  onLinkClick: (url: string): void => {
                    this.onLinkClick(url);
                  }
                })
              }
              .width('100%')
            }, (section: EmptyStateSection) => this.sectionRenderKey(section))
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        } else {
          if (this.hintText !== undefined) {
            Text(this.hintText)
              .fontSize(DesignTokens.regularFont.bodyS)
              .fontColor(this.hintColor ?? $r('app.color.text_secondary'))
              .width('100%')
              .textAlign(TextAlign.Center)
              .accessibilityLevel(this.focusId.length > 0 ? 'no' : 'auto')
          }

          // 可选操作入口：浅蓝底胶囊 + 蓝色图标文字，与页面内的次级按钮同款；
          // 视觉高度取最小热区，随两行文案增高，不再用固定响应区覆盖
          if (this.actionText !== undefined) {
            Button() {
              Row({ space: DesignTokens.space.xxs }) {
                if (this.actionIcon !== undefined) {
                  SymbolGlyph(this.actionIcon)
                    .accessibilityLevel('no')
                    .fontSize(DesignTokens.size.iconXs)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([$r('app.color.brand_text')])
                }
                Text(this.actionText)
                  .fontSize(DesignTokens.regularFont.bodyM)
                  .fontColor($r('app.color.brand_text'))
              }
              .alignItems(VerticalAlign.Center)
              .justifyContent(FlexAlign.Center)
            }
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .padding({
              left: DesignTokens.space.md,
              right: DesignTokens.space.md,
              top: DesignTokens.space.xxs,
              bottom: DesignTokens.space.xxs
            })
            .backgroundColor($r('app.color.brand_soft_bg'))
            .borderRadius(DesignTokens.radius.max)
            .margin({ top: DesignTokens.space.xxs })
            .accessibilityText(this.actionLabel())
            .onClick(() => {
              this.onAction();
            })
          }

          // 可选地址区：说明文案在上，每条地址以名称在上、完整地址在下两行展示，整块可点击；
          // 说明与地址之间取极小间距，使安装提示与下载地址紧邻；长地址允许在任意字符处折行，窄屏不溢出
          if (this.linkItems().length > 0) {
            Column({ space: DesignTokens.space.mini }) {
              if (this.linksHint !== undefined) {
                Text(this.linksHint)
                  .fontSize(DesignTokens.regularFont.bodyS)
                  .fontColor($r('app.color.text_tertiary'))
                  .width('100%')
                  .textAlign(TextAlign.Center)
              }

              ForEach(this.linkItems(), (link: EmptyStateLink, index: number) => {
                Column({ space: DesignTokens.space.mini }) {
                  Text(link.label)
                    .fontSize(this.linkTextFontSize())
                    .fontColor($r('app.color.text_tertiary'))
                    .width('100%')
                    .textAlign(TextAlign.Center)
                  Text(link.url)
                    .fontSize(this.linkTextFontSize())
                    .fontColor($r('app.color.brand_text'))
                    .width('100%')
                    .textAlign(TextAlign.Center)
                    .wordBreak(WordBreak.BREAK_ALL)
                }
                .width('100%')
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .justifyContent(FlexAlign.Center)
                .alignItems(HorizontalAlign.Center)
                // 底部留少量内边距扩大点按范围；顶部不额外留白，使地址标签与上方文案的间距同主/副提示间距
                .padding({ bottom: DesignTokens.space.xxs })
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilityText(this.linkAccessibilityText(link))
                .focusBox(a11yFocusBoxStyle())
                .onKeyEvent((event: KeyEvent): void => {
                  handleKeyboardActivation(event, this, 'empty_state_link_' + index, (): void => {
                    this.onLinkClick(link.url);
                  });
                })
                .onClick(() => {
                  this.onLinkClick(link.url);
                })
                .focusable(true)
                .id('empty_state_link_' + index)
              }, (link: EmptyStateLink) => link.url)
            }
            .width('100%')
          }
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      // 面板最小高度：卡片型取统一值，非卡片型不设下限（由所在容器决定），
      // 使卡片型空态面板同高，不因文案行数（窄屏折行）或有无副提示而变化
      .constraintSize({ minHeight: this.useCard ? DesignTokens.size.emptyStateMinHeight : 0 })
      .justifyContent(FlexAlign.Center)
      // 卡片内边距：左右与同页条目文字对齐（16vp），上下取 32vp；卡片高度另由上方最小高度兜底
      .padding({
        left: this.useCard ? DesignTokens.space.md : 0,
        right: this.useCard ? DesignTokens.space.md : 0,
        top: this.useCard ? DesignTokens.space.xl : 0,
        bottom: this.useCard ? DesignTokens.space.xl : 0
      })
      .backgroundColor(this.useCard ? $r('app.color.card_background') : Color.Transparent)
      .borderRadius(this.useCard ? DesignTokens.radius.lg : 0)
      .border({ width: this.useCard ? DesignTokens.component.borderSlim : 0, color: $r('app.color.border_light') })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .justifyContent(this.fillHeight ? FlexAlign.Center : FlexAlign.Start)
    // 占满可用高度：布局权重适用于自定义组件直接参与容器主轴分配的场景，
    // 最小高度百分比覆盖组件被通用属性包装后布局权重不参与分配的场景
    .layoutWeight(this.fillHeight ? 1 : 0)
    .constraintSize({ minHeight: this.fillHeight ? '100%' : 0 })
  }
}
