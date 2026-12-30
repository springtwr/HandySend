/**
 * SessionHeader.ets — 详情页设备卡
 *
 * 由适配器展示描述符驱动（匿名对端使用缺省展示文案），页面外壳不含协议分支；
 * 单层卡片容器（card_background + 圆角 lg + 边框）内直接排布
 * 设备图标 + 对端名称 + 来源/发送方式徽标 + 型号徽标 + 状态徽标；
 * 整卡作为单一焦点，点击后弹出完整设备指纹/标识（无标识时不弹窗）。
 */

import { AdvancedDialogV2Button, CustomContentDialogV2, promptAction, uiObserver, window } from '@kit.ArkUI';
import { DesignTokens } from '../../common/DesignTokens';
import { DialogWidthKind, getDialogMaxWidthVp } from '../../common/PopupLayout';
import { SessionDisplayDescriptor, SessionStage } from '../../model/transfer/TransferSession';
import { getPeerDeviceIconResource } from '../../utils/DeviceIconUtil';
import { hasDisplayText } from '../../service/transfer/adapters/SessionAdapter';
import { abbreviateMiddle } from '../../utils/FormatUtil';
import {
  sessionBadgeText,
  sessionStageBgColor,
  sessionStageColor
} from './SessionStatusBadge';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { getStringSync, resolveTextSync } from '../../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  cancelFocusRequests,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../../utils/AccessibilityUtil';

// 读屏播报中指纹缩略保留的首/尾字符数（中间以省略号连接，避免仅末尾截断丢失尾段信息）
const FINGERPRINT_HEAD_LEN: number = 11;
const FINGERPRINT_TAIL_LEN: number = 8;

@ComponentV2
export struct SessionHeader {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param display: SessionDisplayDescriptor
  @Require @Param stage: SessionStage
  @Param stageText: ResourceStr = ''
  // 来源/发送方式标签（LocalSend / 互传 / 网页等）
  @Param sourceLabel: ResourceStr = ''
  // 对端设备指纹（可为空）：非空时点击卡片弹出完整指纹/标识
  @Param peerFingerprint: string = ''
  // 指纹弹窗内容区可用宽度（vp，由内容文本 onAreaChange 获取，用于判定单行/多行对齐）
  @Local fingerprintContentWidth: number = 0
  private fingerprintDialogId: number = -1
  // 新传输直达详情前的弹层收起：关闭本组件打开的指纹弹窗
  private overlayCloseCallback: () => void = (): void => {
    this.closeFingerprintDialog();
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    unsubscribeOverlayClose(this.overlayCloseCallback);
  }

  /** 徽标统一样式（来源/发送方式 / 型号共用）。 */
  @Builder
  badge(text: ResourceStr) {
    Text(text)
      .fontSize(DesignTokens.regularFont.bodyS)
      .fontColor($r('app.color.brand_text'))
      .backgroundColor($r('app.color.brand_soft_bg'))
      .padding({
        left: DesignTokens.space.tiny,
        right: DesignTokens.space.tiny,
        top: DesignTokens.space.mini,
        bottom: DesignTokens.space.mini
      })
      .borderRadius(DesignTokens.radius.sm)
  }

  /** 弹出完整设备指纹（无标识时不弹窗；自定义内容弹窗，文本可长按自由选择复制）。 */
  private showFullFingerprint(): void {
    if (this.peerFingerprint.length === 0) {
      return;
    }
    let options: promptAction.CustomDialogOptions = {
      builder: () => {
        this.fingerprintDialog();
      },
      onDidDisappear: () => {
        this.fingerprintDialogId = -1;
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(options)
      .then((id: number) => {
        this.fingerprintDialogId = id;
      })
      .catch(() => {
      });
  }

  private closeFingerprintDialog(): void {
    if (this.fingerprintDialogId >= 0) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.fingerprintDialogId);
      this.fingerprintDialogId = -1;
    }
  }

  /**
   * 标识文案标签（弹窗标题与读屏片段共用）：MTA 来源（mtaBrandId 存在）用中性文案（对端为 BLE 设备地址），
   * 其余来源沿用既有「指纹」文案。
   */
  private identifierLabel(): ResourceStr {
    return this.display.mtaBrandId !== undefined ?
      $r('app.string.device_identifier_label') :
      $r('app.string.device_fingerprint_label');
  }

  /** 标识读屏片段：标识类型 + 缩略指纹值 + 查看完整指纹动作。 */
  private identifierAccessibilityText(): string {
    let abbrev: string = abbreviateMiddle(this.peerFingerprint, FINGERPRINT_HEAD_LEN, FINGERPRINT_TAIL_LEN);
    return getStringSync(this.getUIContext(), $r('app.string.a11y_fingerprint_row'))
      .replace('%s', resolveTextSync(this.getUIContext(), this.identifierLabel()))
      .replace('%s', abbrev);
  }

  /** 整卡读屏摘要：对端名称 + 展示状态 + 标识摘要（缺失时明确播报无设备标识）。 */
  private cardAccessibilityText(): string {
    let uiContext = this.getUIContext();
    let peerTitle: ResourceStr = hasDisplayText(this.display.peerTitle) ? this.display.peerTitle : '--';
    let parts: Array<string> = [
      resolveTextSync(uiContext, peerTitle),
      resolveTextSync(uiContext, sessionBadgeText(this.stage, this.stageText))
    ];
    if (this.peerFingerprint.length > 0) {
      parts.push(this.identifierAccessibilityText());
    } else {
      parts.push(getStringSync(uiContext, $r('app.string.a11y_no_device_identifier')));
    }
    return parts.filter((part: string): boolean => part.length > 0)
      .join(getStringSync(uiContext, $r('app.string.a11y_sentence_separator')));
  }

  /** 可换行状态徽标：与来源/型号徽标同行，超长时在剩余宽度内换行。 */
  @Builder
  wrappingStatusBadge() {
    Text(sessionBadgeText(this.stage, this.stageText))
      .fontSize(DesignTokens.font.bodyS)
      .fontColor(sessionStageColor(this.stage))
      .backgroundColor(sessionStageBgColor(this.stage))
      .padding({
        left: DesignTokens.space.tiny,
        right: DesignTokens.space.tiny,
        top: DesignTokens.space.mini,
        bottom: DesignTokens.space.mini
      })
      .borderRadius(DesignTokens.radius.sm)
      .constraintSize({ maxWidth: '100%' })
      .accessibilityLevel('no')
  }

  /** 完整设备指纹弹窗（自定义内容区，文本可长按自由选择复制）。 */
  @Builder
  fingerprintDialog() {
    CustomContentDialogV2({
      primaryTitle: this.identifierLabel(),
      contentBuilder: () => {
        this.fingerprintDialogContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_confirm'),
          action: () => {
            this.closeFingerprintDialog();
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  /** 完整设备指纹弹窗内容区：长按可选中的完整指纹文本（单行居中、多行左对齐）。 */
  @Builder
  fingerprintDialogContent() {
    Text(this.peerFingerprint)
      .width('100%')
      .fontSize(DesignTokens.regularFont.bodyM)
      .fontColor($r('app.color.text_primary'))
      .textAlign(this.fingerprintDialogTextAlign())
      .wordBreak(WordBreak.BREAK_ALL)
      .copyOption(CopyOptions.LocalDevice)
      .onAreaChange((_oldValue: Area, newValue: Area) => {
        // 记录内容区可用宽度（vp），供单行/多行对齐判定
        if (typeof newValue.width === 'number') {
          this.fingerprintContentWidth = newValue.width;
        }
      })
  }

  /** 完整指纹弹窗文本对齐：单行居中、多行左对齐（按单行测量宽度与实际可用宽度比较判定）。 */
  private fingerprintDialogTextAlign(): TextAlign {
    if (this.fingerprintContentWidth <= 0) {
      return TextAlign.Start;
    }
    let singleLineWidthPx: number = this.getUIContext().getMeasureUtils().measureText({
      textContent: this.peerFingerprint,
      fontSize: DesignTokens.regularFont.bodyM
    });
    let availableWidthPx: number = this.getUIContext().vp2px(this.fingerprintContentWidth);
    return singleLineWidthPx <= availableWidthPx ? TextAlign.Center : TextAlign.Start;
  }

  build() {
    Row({ space: DesignTokens.space.sm }) {
      Image(getPeerDeviceIconResource(this.display.deviceType, this.display.mtaBrandId))
        .accessibilityLevel('no')
        .width(DesignTokens.size.iconLg)
        .height(DesignTokens.size.iconLg)
        .fillColor($r('app.color.text_primary'))

      Column() {
        Text(hasDisplayText(this.display.peerTitle) ? this.display.peerTitle : '--')
          .fontSize(DesignTokens.regularFont.subtitleM)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        // 来源/发送方式、型号与状态徽标同行；状态徽标超长时在剩余宽度内换行
        Row({ space: DesignTokens.space.tiny }) {
          if (hasDisplayText(this.sourceLabel)) {
            this.badge(this.sourceLabel)
          }
          Repeat(this.display.badges)
            .each((ri: RepeatItem<string>) => {
              this.badge(ri.item)
            })
            .key((item: string) => item)
          Row() {
            this.wrappingStatusBadge()
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
        }
        .width('100%')
        .margin({ top: DesignTokens.space.tiny })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(DesignTokens.radius.lg)
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.showFullFingerprint();
    })
    .focusable(true)
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'session_detail_header', (): void => {
        this.showFullFingerprint();
      });
    })
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .accessibilityText(this.cardAccessibilityText())
    .id('session_detail_header')
  }
}
