import { deviceInfo } from '@kit.BasicServicesKit';
import {
  DesignTokens
} from '../../common/DesignTokens';
import { getPageMargin } from '../../common/Breakpoints';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import {
  DialogWidthKind,
  getDialogMaxWidthVp,
  getSheetLayout,
  SheetLayout,
  useFitContentSheetHeight
} from '../../common/PopupLayout';
import { isWidescreenSideBarActive } from '../../common/PageLayout';
import {
  SettingsViewModel
} from '../../viewmodel/SettingsViewModel';
import {
  AlertDialogV2,
  CustomContentDialogV2,
  AdvancedDialogV2Button,
  promptAction,
  uiObserver,
  window
} from '@kit.ArkUI';
import { DEFAULT_AUTO_CONFIRM_MODE } from '../../model/SettingsDefaults';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { OptionHelpIcon } from '../../components/settings/OptionHelpIcon';
import {
  a11yFocusBoxStyle,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

interface AutoConfirmOption {
  value: string
  label: Resource
  // 选项行为说明，含文本消息的自动复制行为
  desc: Resource
}

// 自动确认模式选项：顺序即弹窗列表顺序
const AUTO_CONFIRM_OPTIONS: Array<AutoConfirmOption> = [
  {
    value: 'off',
    label: $r('app.string.auto_confirm_off'),
    desc: $r('app.string.auto_confirm_off_desc')
  },
  {
    value: 'paired',
    label: $r('app.string.auto_confirm_favorites'),
    desc: $r('app.string.auto_confirm_favorites_desc')
  },
  {
    value: 'on',
    label: $r('app.string.auto_confirm_on'),
    desc: $r('app.string.auto_confirm_on_desc')
  }
];

// LocalSend 接收设置片段（无卡片容器）：自动确认请求与接收 PIN。
// 作为 LocalSend 卡片内容嵌入；自动确认说明位于选择弹层，PIN 说明以标题后问号气泡展示。
// 数据经 @Param 绑定父组件 VM，命令直调 VM（View → ViewModel）。

@ComponentV2
export struct ReceiveSettingsSection {
  // 系统宽度断点（随窗口尺寸变化自动刷新，半屏弹窗宽度断点化用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：弹窗宽度按窗口实际尺寸封顶
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param viewModel: SettingsViewModel
  @Local isShowAutoConfirmSheet: boolean = false
  // 待确认的自动确认模式（paired/on），确认后落地
  @Local pendingAutoConfirmMode: string = ''
  // 待编辑的 PIN 值（B 类输入弹窗内容区）
  @Local pendingPinValue: string = ''
  // 当前打开的弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // 弹窗关闭后焦点回归的入口节点 id
  private dialogReturnFocusId: string = 'settings_auto_confirm_entry'
  // 自动确认半屏关闭后将立即弹出警告确认框：此时跳过半屏自身的焦点回归，交由警告弹窗关闭时统一回归
  private suppressSheetFocusReturn: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的弹层
  private overlayCloseCallback: () => void = (): void => {
    // 保留已置位的转场抑制标记（选高风险项先隐藏半屏再弹确认的竞态）
    this.suppressSheetFocusReturn = this.suppressSheetFocusReturn || this.isShowAutoConfirmSheet;
    this.isShowAutoConfirmSheet = false;
    this.closeActiveDialog(false);
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    unsubscribeOverlayClose(this.overlayCloseCallback);
  }

  // 当前自动确认模式的显示名
  private getAutoConfirmLabel(): ResourceStr {
    for (let i = 0; i < AUTO_CONFIRM_OPTIONS.length; i++) {
      if (AUTO_CONFIRM_OPTIONS[i].value === this.viewModel.autoConfirmMode) {
        return AUTO_CONFIRM_OPTIONS[i].label;
      }
    }
    // 回退项由默认值常量驱动（常量未登记时取首项，与首个选项一致）
    for (let i = 0; i < AUTO_CONFIRM_OPTIONS.length; i++) {
      if (AUTO_CONFIRM_OPTIONS[i].value === DEFAULT_AUTO_CONFIRM_MODE as string) {
        return AUTO_CONFIRM_OPTIONS[i].label;
      }
    }
    return AUTO_CONFIRM_OPTIONS[0].label;
  }

  private selectAutoConfirmOption(value: string): void {
    // 先收起弹窗：高风险的 paired/on 随后弹出确认框，取消时保持原值；普通选择复位残留抑制标记
    this.isShowAutoConfirmSheet = false;
    this.suppressSheetFocusReturn = false;
    this.applyAutoConfirm(value);
  }

  // 切换自动确认模式：off 直接生效；paired/on 需先弹确认
  private applyAutoConfirm(next: string): void {
    if (next === this.viewModel.autoConfirmMode) {
      return;
    }
    if (next === 'off') {
      this.viewModel.setAutoConfirmMode('off');
      return;
    }
    // paired / on：先弹确认，确认回调里才落地
    this.pendingAutoConfirmMode = next;
    this.suppressSheetFocusReturn = true;
    this.openAutoConfirmDialog();
  }

  // 自动确认请求半屏弹窗：系统标题 + 卡片列表，选中项仅文字高亮
  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowSize.width,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  @Builder
  autoConfirmSheetBuilder(): void {
    Column() {
      // 卡片容器：列表项 + Divider 分隔线
      Column() {
        List({ space: 0 }) {
          ForEach(AUTO_CONFIRM_OPTIONS, (item: AutoConfirmOption, index: number) => {
            ListItem() {
              Column() {
                Column({ space: DesignTokens.space.tiny }) {
                  Text(item.label)
                    .fontSize(DesignTokens.font.bodyM)
                    .fontColor(this.viewModel.autoConfirmMode === item.value ? $r('app.color.brand_text') :
                      $r('app.color.text_primary'))
                    .fontWeight(
                      this.viewModel.autoConfirmMode === item.value ? FontWeight.Bold : FontWeight.Normal)

                  Text(item.desc)
                    .fontSize(DesignTokens.font.bodyS)
                    .fontColor($r('app.color.text_secondary'))
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
                .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilitySelected(this.viewModel.autoConfirmMode === item.value)
                .focusBox(a11yFocusBoxStyle())
                .onKeyEvent((event: KeyEvent): void => {
                  handleKeyboardActivation(event, this, 'settings_auto_confirm_option_' + item.value, (): void => {
                    this.selectAutoConfirmOption(item.value);
                  });
                })
                .onClick(() => {
                  this.selectAutoConfirmOption(item.value);
                })
                .focusable(true)
                .id('settings_auto_confirm_option')

                if (index < AUTO_CONFIRM_OPTIONS.length - 1) {
                  Divider().color($r('app.color.border_light'))
                }
              }
              .width('100%')
            }
          }, (item: AutoConfirmOption) => item.value)
        }
        .width('100%')
        .scrollBar(getPageScrollBarState())
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
  }

  // ── DialogV2 弹窗：自动确认警告（A 类 ConfirmDialogV2） ──

  private openAutoConfirmDialog(): void {
    this.dialogReturnFocusId = 'settings_auto_confirm_entry';
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.autoConfirmWarningDialog();
      },
      onDidDisappear: (): void => {
        this.handleDialogDismissed();
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.activeDialogId = id;
      })
      .catch(() => {
        // 弹窗打开失败：复位转场抑制标记并安排入口焦点，避免残留或丢失回归
        this.suppressSheetFocusReturn = false;
        requestFocusAfterLayout(this, 'settings_auto_confirm_entry', 150);
      });
  }

  private handleDialogDismissed(): void {
    if (this.activeDialogId >= 0) {
      this.activeDialogId = -1;
      requestFocusAfterLayout(this, this.dialogReturnFocusId, 150);
    }
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (restoreFocus) {
        requestFocusAfterLayout(this, this.dialogReturnFocusId, 150);
      }
    }
  }

  @Builder
  autoConfirmWarningDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.auto_confirm_title'),
      content: this.pendingAutoConfirmMode === 'paired' ? $r('app.string.auto_confirm_paired_warning') :
        $r('app.string.auto_confirm_on_warning'),
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.closeActiveDialog();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          this.viewModel.setAutoConfirmMode(this.pendingAutoConfirmMode);
          this.closeActiveDialog();
        }
      })
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  // ── DialogV2 弹窗：PIN 输入（B 类 CustomContentDialogV2） ──

  private openPinInputDialog(): void {
    this.pendingPinValue = this.viewModel.receivePin;
    this.dialogReturnFocusId = 'settings_pin_entry';
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.pinInputDialog();
      },
      onDidDisappear: (): void => {
        this.handleDialogDismissed();
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.activeDialogId = id;
      })
      .catch(() => {
      });
  }

  @Builder
  pinInputDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.receive_pin_label'),
      contentBuilder: () => {
        this.pinInputContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_cancel'),
          action: () => {
            this.closeActiveDialog();
          }
        }),
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_confirm'),
          action: () => {
            this.viewModel.setReceivePinValue(this.pendingPinValue);
            this.closeActiveDialog();
          }
        })
      ]
    })
    // 宽屏下限制弹窗最大宽度，避免铺满过宽
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.STANDARD, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  @Builder
  pinInputContent() {
    Column({ space: DesignTokens.space.sm }) {
      TextInput({ placeholder: $r('app.string.receive_pin_placeholder'), text: this.pendingPinValue })
        .borderRadius(DesignTokens.radius.max)
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .defaultFocus(true)
        .accessibilityText($r('app.string.receive_pin_label'))
        .id('settings_pin_input')
        .onChange((value: string) => {
          this.pendingPinValue = value;
        })
    }
    .width('100%')
  }

  build() {
    Column() {
      // 自动确认请求入口（半屏弹窗三选一）
      Row() {
        Text($r('app.string.auto_confirm_title'))
          .fontSize(DesignTokens.font.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Row() {
          Text(this.getAutoConfirmLabel())
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.End)
            .layoutWeight(1)
            .margin({ right: DesignTokens.space.xxs })
          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.font.subtitleL)
            .fontColor([$r('app.color.text_secondary')])
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'settings_auto_confirm_entry', (): void => {
          this.isShowAutoConfirmSheet = true;
        });
      })
      .onClick(() => {
        this.isShowAutoConfirmSheet = true;
      })
      .focusable(true)
      .id('settings_auto_confirm_entry')
      .bindSheet($$this.isShowAutoConfirmSheet, this.autoConfirmSheetBuilder(), {
        // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 避免内容少时弹层过矮
        height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
          SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
        width: this.sheetLayout().width,
        preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
        blurStyle: BlurStyle.Regular,
        title: {
          title: $r('app.string.auto_confirm_title'),
          subtitle: ''
        },
        showClose: true,
        onDisappear: (): void => {
          if (this.suppressSheetFocusReturn) {
            this.suppressSheetFocusReturn = false;
            return;
          }
          requestFocusAfterLayout(this, 'settings_auto_confirm_entry', 150);
        }
      })

      Divider().color($r('app.color.border_light'))

      // PIN
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.receive_pin_label'))
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_primary'))

          OptionHelpIcon({ text: $r('app.string.receive_pin_desc') })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Row({ space: DesignTokens.space.xxs }) {
          if (this.viewModel.receivePin.length > 0) {
            Text('****')
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
          } else {
            Text($r('app.string.pin_not_set_label'))
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
          }

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.font.subtitleL)
            .fontColor([$r('app.color.text_secondary')])
        }
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'settings_pin_entry', (): void => {
          this.openPinInputDialog();
        }, false);
      })
      .onClick(() => {
        this.openPinInputDialog();
      })
      .focusable(true)
      .tabStop(true)
      .id('settings_pin_entry')
    }
    .width('100%')
  }
}
