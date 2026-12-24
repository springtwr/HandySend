/**
 * SingleLineValueRow.ets — 单行缩略值行（跨页公用组件）
 *
 * 单行展示「标签 + 值」，宽度不足时按中间省略；整行点击弹出完整值弹窗
 * （内容区由 SingleValueDialogContent 承载，文本可自由选择复制、单行居中多行左对齐、超高可滚动）；
 * 整行长按复制完整值并提示成功 / 失败。值为空时不渲染整行、也不触发任何交互。
 * 会话详情页传输详情区块（协议会话 ID / 统一会话标识）等跨页信息行共用本组件。
 */

import { AdvancedDialogV2Button, CustomContentDialogV2, promptAction, uiObserver, window } from '@kit.ArkUI';
import { DesignTokens } from '../common/DesignTokens';
import { WidthBreakpointType } from '../common/Breakpoints';
import { DialogWidthKind, getDialogMaxWidthVp } from '../common/PopupLayout';
import { copyText } from '../utils/ClipboardUtil';
import {
  a11yFocusBoxStyle,
  announceResource,
  clearComponentAccessibilityState,
  formatKeyValueAccessibilityText,
  handleKeyboardActivation
} from '../utils/AccessibilityUtil';
import { SingleValueDialogContent } from './SingleValueDialogContent';

// 标签列与值列的间距：窄屏紧凑，平板/宽屏逐档放宽，避免超长值紧贴项目名
const LABEL_VALUE_GAP: WidthBreakpointType<number> =
  new WidthBreakpointType<number>(DesignTokens.space.tiny, DesignTokens.space.lg,
    DesignTokens.space.xl, DesignTokens.space.xl + DesignTokens.space.md);

@ComponentV2
export struct SingleLineValueRow {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param label: ResourceStr
  @Require @Param value: string
  /** 是否启用行内长按复制（复制完整值并提示成功 / 失败） */
  @Param enableCopy: boolean = true
  /** 值是否靠右对齐（详情页信息行靠右；文件清单行随标签顺排） */
  @Param valueAlignEnd: boolean = true
  /** 行内字号（0 表示随当前常规档辅助信息字号；需要与主信息行同号时由调用方覆盖） */
  @Param rowFontSize: number = 0
  /** 标签列最小宽度（vp）：同组信息行传同一基准值以对齐标签列、值列占剩余宽度；0 表示按标签自然宽度 */
  @Param labelWidth: number = 0
  /** 行最小高度（vp）：0 表示紧凑信息行（热区即行边界，不与相邻行重叠）；48 用于独立设置项行 */
  @Param minRowHeight: number = 0
  private dialogId: number = -1

  /** 当前行内字号：未指定时读取当前响应式字号，随字号档同步更新。 */
  private valueFontSize(): number {
    return this.rowFontSize > 0 ? this.rowFontSize : DesignTokens.regularFont.bodyS;
  }

  /** 行内值对齐方式。 */
  private valueTextAlign(): TextAlign {
    return this.valueAlignEnd ? TextAlign.End : TextAlign.Start;
  }

  /** 标签列与值列间距：按当前窗口宽度断点取档。 */
  private labelValueGap(): number {
    return LABEL_VALUE_GAP.getValue(this.breakpointInfo.widthBreakpoint);
  }

  /** 复制完整值并给出成功 / 失败提示（值为空或未启用复制时不触发）。 */
  private copyValue(): void {
    if (!this.enableCopy || this.value.length === 0) {
      return;
    }
    if (copyText(this.value)) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.copy_success'),
        duration: 2000
      });
      announceResource(this.getUIContext(), $r('app.string.copy_success'));
    } else {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.copy_failed'),
        duration: 2000
      });
      announceResource(this.getUIContext(), $r('app.string.copy_failed'));
    }
  }

  private closeDialog(): void {
    if (this.dialogId >= 0) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.dialogId);
      this.dialogId = -1;
    }
  }

  /** 点击整行：弹出完整值弹窗（弹窗文本可长按自由选择复制）。 */
  private openDialog(): void {
    if (this.value.length === 0) {
      return;
    }
    let options: promptAction.CustomDialogOptions = {
      builder: () => {
        this.valueDialog();
      },
      onDidDisappear: () => {
        this.dialogId = -1;
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(options)
      .then((id: number) => {
        this.dialogId = id;
      })
      .catch(() => {
      });
  }

  /** 完整值弹窗（内容区由公共组件承载，文本可长按自由选择复制）。 */
  @Builder
  valueDialog() {
    CustomContentDialogV2({
      primaryTitle: this.label,
      contentBuilder: () => {
        this.valueDialogContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.close'),
          action: () => {
            this.closeDialog();
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  /** 整行获焦时的完整朗读文本：标签 + 当前值。 */
  private valueAccessibilityText(): string {
    return formatKeyValueAccessibilityText(this.getUIContext(), this.label, this.value);
  }

  /** 弹窗内容区：组件实例必须在 @Builder 上下文中创建（不能在普通回调里直接调用）。 */
  @Builder
  valueDialogContent() {
    SingleValueDialogContent({ value: this.value })
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    // 值为空：不渲染该行，也不产生任何可点击 / 长按区域
    if (this.value.length > 0) {
      Row({ space: this.labelValueGap() }) {
        // 标签列最小宽度取传入的基准值（单行省略，标签更长时按内容撑开），值列占据剩余宽度并右对齐；
        // 基准由分组标题渲染宽度决定而非值长度，列间余量随窗口宽度断点放大，长值不紧贴项目名。
        Text(this.label)
          .fontSize(this.valueFontSize())
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ minWidth: this.labelWidth })
          .accessibilityLevel('no')
        Text(this.value)
          .fontSize(this.valueFontSize())
          .fontColor($r('app.color.text_primary'))
          .textAlign(this.valueTextAlign())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(EllipsisMode.CENTER)
          .layoutWeight(1)
          .accessibilityLevel('no')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.mini, bottom: DesignTokens.space.mini })
      .constraintSize({ minHeight: this.minRowHeight })
      .alignItems(VerticalAlign.Center)
      // 紧凑信息行热区收敛到行自身边界，避免与相邻行纵向重叠；设置项长值行以 minRowHeight 保持 48vp
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityText(this.valueAccessibilityText())
      .accessibilityDescription($r('app.string.a11y_view_full_value'))
      .focusBox(a11yFocusBoxStyle())
      .gesture(
        LongPressGesture()
          .onAction(() => {
            this.copyValue();
          })
      )
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'single_line_value_row', (): void => {
          this.openDialog();
        });
      })
      .onClick(() => {
        this.openDialog();
      })
      .focusable(true)
      .id('single_line_value_row')
    }
  }
}
