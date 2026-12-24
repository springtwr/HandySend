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
  // 自动确认半屏关闭后弹出警告确认框：此时跳过半屏自身的焦点回归，交由警告弹窗关闭时统一回归
  private suppressSheetFocusReturn: boolean = false
  // 自动确认警告框的目标档位快照（仅 paired/on），避免关闭动画或空值写入错误档位
  private autoDialogTargetMode: string = ''
  // 自动确认警告框异步打开结果与当前代数：被取消/销毁后到达的弹窗 id 立即关闭
  private autoDialogId: number = -1
  private autoDialogOpenPending: boolean = false
  private autoDialogToken: number = 0
  // overlay 已请求收起切页：关闭动画期间跳过半屏/弹窗的焦点回归
  private overlayDismissed: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的弹层
  private overlayCloseCallback: () => void = (): void => {
    // 保留已置位的转场抑制标记（选高风险项先隐藏半屏再弹确认的竞态）
    this.overlayDismissed = true;
    this.suppressSheetFocusReturn = this.suppressSheetFocusReturn || this.isShowAutoConfirmSheet;
    this.pendingAutoConfirmMode = '';
    this.isShowAutoConfirmSheet = false;
    this.closeActiveDialog(false);
    this.closeAutoConfirmDialog(false);
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
  }

  aboutToDisappear(): void {
    this.overlayDismissed = true;
    this.pendingAutoConfirmMode = '';
    this.suppressSheetFocusReturn = false;
    this.isShowAutoConfirmSheet = false;
    this.closeActiveDialog(false);
    this.closeAutoConfirmDialog(false);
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

  /** 只接受 paired / on 作为需二次确认的高风险档位。 */
  private isAutoConfirmTarget(mode: string): boolean {
    return mode === 'paired' || mode === 'on';
  }

  /** 打开自动确认半屏前复位 overlay 收起标记与上次残留的待确认状态。 */
  private openAutoConfirmSheet(): void {
    this.overlayDismissed = false;
    this.pendingAutoConfirmMode = '';
    this.isShowAutoConfirmSheet = true;
  }

  private selectAutoConfirmOption(value: string): void {
    // 先收起半屏：off 直接生效；高风险 paired/on 等半屏完全关闭后再弹确认框，
    // 避免两个模态层重叠导致无障碍焦点丢失
    this.isShowAutoConfirmSheet = false;
    if (value === this.viewModel.autoConfirmMode) {
      this.pendingAutoConfirmMode = '';
      this.suppressSheetFocusReturn = false;
      return;
    }
    if (value === 'off') {
      this.pendingAutoConfirmMode = '';
      this.suppressSheetFocusReturn = false;
      this.viewModel.setAutoConfirmMode('off');
      return;
    }
    if (!this.isAutoConfirmTarget(value)) {
      this.pendingAutoConfirmMode = '';
      this.suppressSheetFocusReturn = false;
      return;
    }
    this.pendingAutoConfirmMode = value;
    this.suppressSheetFocusReturn = true;
  }

  /** 自动确认相关弹层关闭后归一焦点回归；overlay 切页时跳过。 */
  private restoreAutoConfirmFocus(): void {
    if (this.overlayDismissed) {
      return;
    }
    requestFocusAfterLayout(this, 'settings_auto_confirm_entry', 150);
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
                    .fontSize(DesignTokens.regularFont.bodyM)
                    .fontColor(this.viewModel.autoConfirmMode === item.value ? $r('app.color.brand_text') :
                      $r('app.color.text_primary'))
                    .fontWeight(
                      this.viewModel.autoConfirmMode === item.value ? FontWeight.Bold : FontWeight.Normal)

                  Text(item.desc)
                    .fontSize(DesignTokens.regularFont.bodyS)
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
    let target: string = this.pendingAutoConfirmMode;
    this.pendingAutoConfirmMode = '';
    if (!this.isAutoConfirmTarget(target)) {
      this.suppressSheetFocusReturn = false;
      this.restoreAutoConfirmFocus();
      return;
    }
    this.autoDialogTargetMode = target;
    this.overlayDismissed = false;
    let seq: number = ++this.autoDialogToken;
    this.autoDialogOpenPending = true;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.autoConfirmWarningDialog();
      },
      onDidDisappear: (): void => {
        this.handleAutoDialogDismissed(seq);
      }
    };
    // 打开前捕获上下文与 PromptAction，避免异步回调期间组件上下文失效
    let uiContext: UIContext = this.getUIContext();
    let prompt = uiContext.getPromptAction();
    prompt.openCustomDialog(dialogOptions)
      .then((id: number) => {
        if (seq !== this.autoDialogToken || !this.autoDialogOpenPending) {
          // 已在打开期间被取消/页面收起：立即关闭异步到达的弹窗
          try {
            prompt.closeCustomDialog(id);
          } catch (_e) {
          }
          return;
        }
        this.autoDialogOpenPending = false;
        this.autoDialogId = id;
      })
      .catch(() => {
        if (seq !== this.autoDialogToken) {
          return;
        }
        this.autoDialogOpenPending = false;
        this.autoDialogId = -1;
        this.autoDialogTargetMode = '';
        this.suppressSheetFocusReturn = false;
        this.autoDialogToken++;
        this.restoreAutoConfirmFocus();
      });
  }

  private handleAutoDialogDismissed(seq: number): void {
    if (seq !== this.autoDialogToken) {
      return;
    }
    this.autoDialogId = -1;
    this.autoDialogOpenPending = false;
    this.autoDialogTargetMode = '';
    this.autoDialogToken++;
    this.restoreAutoConfirmFocus();
  }

  private closeAutoConfirmDialog(restoreFocus: boolean = true): void {
    let hadDialog: boolean = this.autoDialogId >= 0 || this.autoDialogOpenPending;
    let dialogId: number = this.autoDialogId;
    this.autoDialogId = -1;
    this.autoDialogOpenPending = false;
    this.autoDialogToken++;
    this.autoDialogTargetMode = '';
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_e) {
      }
    }
    if (restoreFocus && hadDialog) {
      this.restoreAutoConfirmFocus();
    }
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

  /** 警告正文：目标被清空或非法时显示中性失效文案，不回退为“开”档警告。 */
  private autoConfirmWarningText(): ResourceStr {
    if (this.autoDialogTargetMode === 'paired') {
      return $r('app.string.auto_confirm_paired_warning');
    }
    if (this.autoDialogTargetMode === 'on') {
      return $r('app.string.auto_confirm_on_warning');
    }
    return $r('app.string.auto_confirm_unavailable');
  }

  @Builder
  autoConfirmWarningDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.auto_confirm_title'),
      content: this.autoConfirmWarningText(),
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.closeAutoConfirmDialog();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          let target: string = this.autoDialogTargetMode;
          if (this.isAutoConfirmTarget(target)) {
            this.viewModel.setAutoConfirmMode(target);
          }
          this.closeAutoConfirmDialog();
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
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Row() {
          Text(this.getAutoConfirmLabel())
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.End)
            .layoutWeight(1)
            .margin({ right: DesignTokens.space.xxs })
          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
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
          this.openAutoConfirmSheet();
        });
      })
      .onClick(() => {
        this.openAutoConfirmSheet();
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
            if (!this.overlayDismissed) {
              this.openAutoConfirmDialog();
            } else {
              this.pendingAutoConfirmMode = '';
            }
            return;
          }
          this.pendingAutoConfirmMode = '';
          if (this.overlayDismissed) {
            this.overlayDismissed = false;
            return;
          }
          requestFocusAfterLayout(this, 'settings_auto_confirm_entry', 150);
        }
      })

      Divider().color($r('app.color.border_light'))

      // PIN；整行入口与行内帮助图标动作不同，需保留独立焦点
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.receive_pin_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))

          OptionHelpIcon({ text: $r('app.string.receive_pin_desc') })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Row({ space: DesignTokens.space.xxs }) {
          if (this.viewModel.receivePin.length > 0) {
            Text('****')
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_tertiary'))
          } else {
            Text($r('app.string.pin_not_set_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_tertiary'))
          }

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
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
