/**
 * NoticeBanner.ets — 统一警告 / 错误 / 信息横幅
 *
 * 提供两种排版形态，按操作结构自动切换：
 * - 紧凑形态（无关闭、无次要操作；可无操作或仅一个主操作）：左侧图标 + 标题 / 说明，图标相对
 *   整块文本垂直居中，右侧可带主操作，不额外占底栏，避免短内容卡片出现空白；
 * - 三段式形态（有右上角关闭图标或次要操作）：标题行（图标 + 标题 + 右上角 × 关闭）→
 *   说明行（缩进到标题左缘）→ 操作行（卡片右下角右对齐）。
 *
 * 图标使用语义前景色符号、无背景块：两种形态均采用固定图标尺寸并限制字体缩放
 * （紧凑形态 font.iconInline，三段式 size.iconXs），与标题或紧凑行文本垂直居中。
 * 置于自定义弹窗背板上时传 ownSurface=false，由弹窗外壳绘制底色、描边、圆角与阴影；
 * 页面内浮层卡片传 elevated=true 自带阴影，内嵌横幅保持无阴影。
 */

import { DesignTokens } from '../common/DesignTokens';
import { buttonLabelStyle } from '../common/Typography';
import {
  a11yExpandedTouchRegion,
  a11yFocusBoxStyle,
  announceForAccessibility,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../utils/AccessibilityUtil';
import { resolveTextSync } from '../utils/ResourceUtil';

/** 横幅语义：警告（待处理/待确认）、错误（危险/失败）、信息（中性/禁用引导）。 */
export enum NoticeBannerTone {
  warning,
  danger,
  info
}

// 操作按钮采用紧凑胶囊视觉高度，热区向卡片留白与操作行间距扩展
const NOTICE_ACTION_TOUCH_HEIGHT: number = 44;
const NOTICE_ACTION_TOUCH_WIDTH: number = 40;
const NOTICE_ACTION_SINGLE_TOUCH_WIDTH: number = DesignTokens.size.thumbSm;
// 双操作并排时操作行间隔 8vp，单侧最多外扩 3vp 以保留 2vp 热区间隔
const NOTICE_ACTION_DUAL_MAX_EXPAND_X: number = 3;
// 三段式无正文时操作行紧邻标题行，只向下借卡片底部留白，不向上侵入关闭按钮热区
const NOTICE_ACTION_NO_BODY_BOTTOM_EXPAND: number = 8;

/** 计算横幅操作按钮的居中/非对称热区：无正文三段式限制上扩，双操作限制横向扩展。 */
export function resolveNoticeActionTouchRegion(visualWidth: number, visualHeight: number,
  hasBody: boolean, compactLayout: boolean, dualActions: boolean): Rectangle {
  let expandX: number = 0;
  if (dualActions) {
    expandX = Math.min(NOTICE_ACTION_DUAL_MAX_EXPAND_X,
      Math.max(0, (NOTICE_ACTION_TOUCH_WIDTH - visualWidth) / 2));
  } else {
    expandX = Math.max(0, (NOTICE_ACTION_SINGLE_TOUCH_WIDTH - visualWidth) / 2);
  }
  let expandTop: number = 0;
  let expandBottom: number = 0;
  let desiredVertical: number = Math.max(0, NOTICE_ACTION_TOUCH_HEIGHT - visualHeight);
  if (!hasBody && !compactLayout) {
    expandBottom = Math.min(NOTICE_ACTION_NO_BODY_BOTTOM_EXPAND, desiredVertical);
  } else {
    expandTop = desiredVertical / 2;
    expandBottom = desiredVertical / 2;
  }
  return a11yExpandedTouchRegion(visualWidth, visualHeight, expandX, expandTop, expandBottom);
}

// 稳定 key 的已播记录：同一持久警告 episode 集中在一个可见横幅播报；
// 由调用方在警告条件真正消失时显式结束 episode，避免 UI 重建/多实例导致重复或漏抑制
const lastAnnouncedByKey: Map<string, string> = new Map<string, string>();

/** 警告条件真正消失时由调用方结束 episode，使同一警告后续复发可再次播报。 */
export function endNoticeEpisode(key: string): void {
  if (key.length > 0) {
    lastAnnouncedByKey.delete(key);
  }
}

/** 语义前景色：图标、次要文字动作与主按钮文字。 */
export function noticeBannerTextColor(tone: NoticeBannerTone): ResourceColor {
  if (tone === NoticeBannerTone.danger) {
    return $r('app.color.danger_text');
  }
  if (tone === NoticeBannerTone.info) {
    return $r('app.color.brand_text');
  }
  return $r('app.color.warning_text');
}

/** 语义浅底色：主按钮底。 */
export function noticeBannerSoftBgColor(tone: NoticeBannerTone): ResourceColor {
  if (tone === NoticeBannerTone.danger) {
    return $r('app.color.danger_bg');
  }
  if (tone === NoticeBannerTone.info) {
    return $r('app.color.brand_soft_bg');
  }
  return $r('app.color.warning_bg');
}

/** 语义柔和描边色。 */
export function noticeBannerBorderColor(tone: NoticeBannerTone): ResourceColor {
  if (tone === NoticeBannerTone.danger) {
    return $r('app.color.danger_border');
  }
  if (tone === NoticeBannerTone.info) {
    return $r('app.color.brand_border');
  }
  return $r('app.color.warning_border');
}

/** 语义图标：警告与错误用感叹号三角，信息用信息圆环。 */
export function noticeBannerSymbol(tone: NoticeBannerTone): Resource {
  if (tone === NoticeBannerTone.info) {
    return $r('sys.symbol.info_circle');
  }
  return $r('sys.symbol.exclamationmark_triangle');
}

@ComponentV2
export struct NoticeBanner {
  /** 语义色调（必填） */
  @Require @Param tone: NoticeBannerTone
  /** 标题文案（必填；长文案自然换行，不截断） */
  @Require @Param title: ResourceStr
  /** 正文说明（可缺省） */
  @Param bodyText: ResourceStr | undefined = undefined
  /** 补充说明 / 风险提示（可缺省） */
  @Param hintText: ResourceStr | undefined = undefined
  /** 主操作文案（可缺省；缺省且未在加载时不渲染主操作） */
  @Param primaryText: ResourceStr | undefined = undefined
  /** 主操作水平内边距（可缺省；短文案需要更宽胶囊时传入） */
  @Param primaryHorizontalPadding: number = DesignTokens.space.tiny
  /** 主操作是否显示加载态（加载中替代主按钮渲染） */
  @Param primaryLoading: boolean = false
  /** 主操作点击回调 */
  @Event onPrimary: () => void = () => {
  }
  /** 次要文字动作文案（可缺省，如「刷新设备列表」） */
  @Param secondaryText: ResourceStr | undefined = undefined
  /** 次要文字动作点击回调 */
  @Event onSecondary: () => void = () => {
  }
  /** 是否显示右上角 × 关闭图标 */
  @Param dismissible: boolean = false
  /** 关闭动作点击回调 */
  @Event onDismiss: () => void = () => {
  }
  /** 是否由本组件绘制卡片表面（底色/描边/圆角）；弹窗背板承载时传 false 仅负责排版 */
  @Param ownSurface: boolean = true
  /** 是否带浮层阴影（仅 ownSurface=true 时生效） */
  @Param elevated: boolean = false
  /** 主操作节点 id（沿用既有定位标识，可缺省） */
  @Param primaryId: string = ''
  /** 次要文字动作节点 id */
  @Param secondaryId: string = ''
  /** 关闭动作节点 id */
  @Param dismissId: string = ''
  /** 主操作加载态节点 id */
  @Param loadingId: string = ''
  /** 可见且出现时是否主动播报标题/说明（仅用于动态出现的失败/警告/待处理横幅） */
  @Param announceOnAppear: boolean = false
  /** 稳定 episode key（可选）：同一持久警告在多个可见入口/实例间只播报一次，条件消失由调用方结束 episode */
  @Param announceKey: string = ''
  // 当前横幅是否处于可见区域：隐藏页签不播报，切到可见页签时再补播一次
  @Local private isBannerVisible: boolean = false
  // 本实例上次播报内容签名：同一实例内容重复触发/文本不变时不重复
  @Local private lastAnnouncedText: string = ''
  // 主/次按钮实测视觉尺寸（vp）：随大字体增长时动态扩大热区，避免固定热区缩小可点范围
  @Local private primaryButtonWidth: number = 0
  @Local private primaryButtonHeight: number = 0
  @Local private secondaryButtonWidth: number = 0
  @Local private secondaryButtonHeight: number = 0

  @Monitor('title', 'bodyText', 'hintText', 'announceOnAppear', 'announceKey')
  onAnnounceInputsChanged(): void {
    this.announceIfVisible();
  }

  /** 拼接当前横幅完整播报文本。 */
  private announceText(): string {
    let parts: Array<string> = [];
    let title: string = resolveTextSync(this.getUIContext(), this.title);
    if (title.length > 0) {
      parts.push(title);
    }
    if (this.bodyText !== undefined) {
      let body: string = resolveTextSync(this.getUIContext(), this.bodyText);
      if (body.length > 0) {
        parts.push(body);
      }
    }
    if (this.hintText !== undefined) {
      let hint: string = resolveTextSync(this.getUIContext(), this.hintText);
      if (hint.length > 0) {
        parts.push(hint);
      }
    }
    return parts.join(resolveTextSync(this.getUIContext(), $r('app.string.a11y_sentence_separator')));
  }

  /** 仅横幅可见时播报完整标题/说明；同实例按上次文本去重，跨实例按稳定 episode key 去重。 */
  private announceIfVisible(): void {
    if (!this.announceOnAppear || !this.isBannerVisible) {
      return;
    }
    let text: string = this.announceText();
    if (text.length === 0 || this.lastAnnouncedText === text) {
      return;
    }
    if (this.announceKey.length > 0) {
      let keyedRecord: string | undefined = lastAnnouncedByKey.get(this.announceKey);
      // 同一 episode 的相同文本已在另一可见横幅播报：同步本实例文本基准，不重复播报
      if (keyedRecord !== undefined && keyedRecord === text) {
        this.lastAnnouncedText = text;
        return;
      }
      lastAnnouncedByKey.set(this.announceKey, text);
    }
    this.lastAnnouncedText = text;
    announceForAccessibility(text);
  }

  /** 是否存在底部操作行内容（关闭图标归标题行，不计入底部操作）。 */
  private hasActions(): boolean {
    return this.secondaryText !== undefined || this.primaryText !== undefined || this.primaryLoading;
  }

  /** 正文行是否为空。 */
  private hasBody(): boolean {
    return this.bodyText !== undefined || this.hintText !== undefined;
  }

  /** 无关闭且无次要操作时用紧凑内容布局（信息在左；至多一个主操作在右）。 */
  private useCompactLayout(): boolean {
    return !this.dismissible && this.secondaryText === undefined;
  }

  /** 标题行图标容器最小高度（vp）：适配系统字体增长，避免固定行高裁切。 */
  private noticeTitleMinHeight(): number {
    return DesignTokens.font.iconInline;
  }

  /** 说明行缩进到标题左缘：固定图标宽度 + 图标与标题间距。 */
  private noticeTextIndent(): number {
    return DesignTokens.size.iconXs + DesignTokens.space.inner;
  }

  /** 操作按钮热区：按实测尺寸扩展，并适配单/双操作与有无正文的安全留白。 */
  private actionTouchRegion(buttonWidth: number, buttonHeight: number): Rectangle {
    let dualActions: boolean = this.secondaryText !== undefined && this.primaryText !== undefined;
    return resolveNoticeActionTouchRegion(buttonWidth, buttonHeight, this.hasBody(),
      this.useCompactLayout(), dualActions);
  }

  /** 三段式标题行图标：固定图标尺寸，不随标题字号分档或系统字体缩放，在标题行高内居中。 */
  @Builder
  iconSymbol() {
    Row() {
      SymbolGlyph(noticeBannerSymbol(this.tone))
        .fontSize(DesignTokens.size.iconXs)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([noticeBannerTextColor(this.tone)])
        .accessibilityLevel('no')
    }
    .constraintSize({ minHeight: this.noticeTitleMinHeight() })
    .alignItems(VerticalAlign.Center)
    .justifyContent(FlexAlign.Center)
  }

  /** 紧凑布局图标：适当放大，在标题行最小高度内居中并与文本块居中。 */
  @Builder
  compactIconSymbol() {
    Row() {
      SymbolGlyph(noticeBannerSymbol(this.tone))
        .fontSize(DesignTokens.font.iconInline)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([noticeBannerTextColor(this.tone)])
        .accessibilityLevel('no')
    }
    .constraintSize({ minHeight: this.noticeTitleMinHeight() })
    .alignItems(VerticalAlign.Center)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  bodyTextLine() {
    if (this.bodyText !== undefined) {
      Text(this.bodyText)
        .fontSize(DesignTokens.font.bodyS)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(5)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
  }

  @Builder
  hintTextLine() {
    if (this.hintText !== undefined) {
      Text(this.hintText)
        .fontSize(DesignTokens.font.bodyS)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
  }

  /**
   * 标题行右侧关闭图标：视觉尺寸固定；热区向左与卡片上内边距扩展，
   * 底部不越过标题行，避免与下方操作按钮热区重叠。
   */
  @Builder
  closeAction() {
    SymbolGlyph($r('sys.symbol.xmark'))
      .fontSize(DesignTokens.font.iconInline)
      .minFontScale(1)
      .maxFontScale(1)
      .fontColor([$r('app.color.text_secondary')])
      .responseRegion({
        x: -16,
        y: -12,
        width: DesignTokens.size.thumbSm,
        height: 32
      })
      .accessibilityText($r('app.string.close'))
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'notice_dismiss', (): void => {
          this.onDismiss();
        });
      })
      .onClick(() => {
        this.onDismiss();
      })
      .focusable(true)
      .id(this.dismissId)
  }

  /** 次要文字动作（如「刷新设备列表」）：语义前景色，无底色，紧凑文字动作样式。 */
  @Builder
  secondaryAction() {
    if (this.secondaryText !== undefined) {
      Button(this.secondaryText)
        .controlSize(ControlSize.SMALL)
        .labelStyle(buttonLabelStyle(DesignTokens.font.bodyS))
        .constraintSize({
          minHeight: DesignTokens.size.inlineButton,
          minWidth: DesignTokens.size.inlineButton
        })
        .fontColor(noticeBannerTextColor(this.tone))
        .backgroundColor(Color.Transparent)
        .borderRadius(0)
        .padding({
          left: DesignTokens.space.tiny,
          right: DesignTokens.space.tiny,
          top: DesignTokens.space.xxs,
          bottom: DesignTokens.space.xxs
        })
        .responseRegion(this.actionTouchRegion(this.secondaryButtonWidth, this.secondaryButtonHeight))
        .onAreaChange((_oldValue: Area, newValue: Area) => {
          if (typeof newValue.width === 'number' && typeof newValue.height === 'number') {
            if (this.secondaryButtonWidth !== newValue.width) {
              this.secondaryButtonWidth = newValue.width;
            }
            if (this.secondaryButtonHeight !== newValue.height) {
              this.secondaryButtonHeight = newValue.height;
            }
          }
        })
        .accessibilityText(this.secondaryText !== undefined ?
          resolveTextSync(this.getUIContext(), this.secondaryText) : '')
        .onClick(() => {
          this.onSecondary();
        })
        .id(this.secondaryId)
    }
  }

  /** 主操作：语义浅底胶囊 + 语义前景字，热区利用周围留白外扩。 */
  @Builder
  primaryAction() {
    if (this.primaryText !== undefined) {
      Button(this.primaryText)
        .controlSize(ControlSize.SMALL)
        .labelStyle(buttonLabelStyle(DesignTokens.font.bodyS))
        .constraintSize({
          minHeight: DesignTokens.size.inlineButton,
          minWidth: DesignTokens.size.inlineButton
        })
        .fontColor(noticeBannerTextColor(this.tone))
        .backgroundColor(noticeBannerSoftBgColor(this.tone))
        .borderRadius(DesignTokens.radius.max)
        .padding({
          left: this.primaryHorizontalPadding,
          right: this.primaryHorizontalPadding,
          top: DesignTokens.space.xxs,
          bottom: DesignTokens.space.xxs
        })
        .responseRegion(this.actionTouchRegion(this.primaryButtonWidth, this.primaryButtonHeight))
        .onAreaChange((_oldValue: Area, newValue: Area) => {
          if (typeof newValue.width === 'number' && typeof newValue.height === 'number') {
            if (this.primaryButtonWidth !== newValue.width) {
              this.primaryButtonWidth = newValue.width;
            }
            if (this.primaryButtonHeight !== newValue.height) {
              this.primaryButtonHeight = newValue.height;
            }
          }
        })
        .accessibilityText(this.primaryText !== undefined ?
          resolveTextSync(this.getUIContext(), this.primaryText) : '')
        .onClick(() => {
          this.onPrimary();
        })
        .id(this.primaryId)
    }
  }

  @Builder
  loadingAction() {
    LoadingProgress()
      .width(DesignTokens.font.iconInline)
      .height(DesignTokens.font.iconInline)
      .color(noticeBannerTextColor(this.tone))
      .accessibilityText($r('app.string.a11y_loading'))
      .id(this.loadingId)
  }

  /** 底部操作项按「次要文字动作 → 加载／主操作」固定顺序输出。 */
  @Builder
  actionItems() {
    if (this.secondaryText !== undefined) {
      this.secondaryAction()
    }
    if (this.primaryLoading) {
      this.loadingAction()
    } else if (this.primaryText !== undefined) {
      this.primaryAction()
    }
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    Column() {
      if (this.useCompactLayout()) {
        // 紧凑布局：信息在左、可带一个主操作在右并垂直居中（无关闭 / 次要操作时）
        Row({ space: DesignTokens.space.sm }) {
          Row({ space: DesignTokens.space.inner }) {
            this.compactIconSymbol()
            Column({ space: DesignTokens.space.mini }) {
              Text(this.title)
                .fontSize(DesignTokens.font.bodyM)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
                .width('100%')
              this.bodyTextLine()
              this.hintTextLine()
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          if (this.primaryLoading) {
            this.loadingAction()
          } else if (this.primaryText !== undefined) {
            this.primaryAction()
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else {
        // 三段式：标题行（图标 + 标题 + 可选关闭）→ 说明行 → 右下操作行
        Row({ space: DesignTokens.space.inner }) {
          this.iconSymbol()
          Text(this.title)
            .fontSize(DesignTokens.font.bodyM)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          if (this.dismissible) {
            this.closeAction()
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.hasBody()) {
          Row() {
            Column({ space: DesignTokens.space.mini }) {
              this.bodyTextLine()
              this.hintTextLine()
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .padding({ left: this.noticeTextIndent() })
          .margin({ top: DesignTokens.space.tiny })
        }

        if (this.hasActions()) {
          Row({ space: DesignTokens.space.tiny }) {
            this.actionItems()
          }
          .width('100%')
          .justifyContent(FlexAlign.End)
          .alignItems(VerticalAlign.Center)
          // 操作按钮胶囊内部上下已有留白，外间距取小值使文字间距视觉均衡
          .margin({ top: DesignTokens.space.mini })
        }
      }
    }
    .width('100%')
    .padding({
      left: DesignTokens.space.md,
      right: DesignTokens.space.md,
      top: DesignTokens.space.sm,
      bottom: DesignTokens.space.sm
    })
    .backgroundColor(this.ownSurface ? $r('app.color.card_background') : Color.Transparent)
    .borderRadius(this.ownSurface ? DesignTokens.radius.lg : 0)
    .border(this.ownSurface ? {
      width: DesignTokens.component.borderSlim,
      color: noticeBannerBorderColor(this.tone)
    } : { width: 0, color: Color.Transparent })
    .shadow(this.elevated && this.ownSurface ? {
      radius: 12,
      color: $r('app.color.shadow_color'),
      offsetY: 4
    } : { radius: 0, color: Color.Transparent, offsetY: 0 })
    .alignItems(HorizontalAlign.Start)
    .onVisibleAreaChange([0.0, 0.01], (_isExpanding: boolean, currentRatio: number): void => {
      this.isBannerVisible = currentRatio > 0;
      if (this.isBannerVisible) {
        // 仅无障碍事件发送/构造失败等异常 catch 分支记录日志，正常路径无高频日志输出
        // eslint-disable-next-line @performance/high-frequency-log-check
        this.announceIfVisible();
      }
    })
  }
}
