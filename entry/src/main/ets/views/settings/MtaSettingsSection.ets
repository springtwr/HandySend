import { deviceInfo } from '@kit.BasicServicesKit';
import { DesignTokens } from '../../common/DesignTokens';
import { getPageMargin } from '../../common/Breakpoints';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import { SettingsViewModel } from '../../viewmodel/SettingsViewModel';
import {
  MtaSelectableBrand,
  mtaSelectableBrands,
  resolveMtaBrandDisplayName,
  resolveMtaBrandIcon
} from '../../model/mta/MtaBrandRegistry';
import {
  DialogWidthKind,
  getDialogMaxWidthVp,
  getSheetLayout,
  SheetLayout,
  useFitContentSheetHeight
} from '../../common/PopupLayout';
import { isWidescreenSideBarActive } from '../../common/PageLayout';
import {
  AdvancedDialogV2Button,
  AlertDialogV2,
  promptAction,
  uiObserver,
  window
} from '@kit.ArkUI';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { OptionHelpIcon } from '../../components/settings/OptionHelpIcon';
import {
  a11yFocusBoxStyle,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

interface MtaAutoConfirmOption {
  value: string
  label: Resource
  desc: Resource
}

// MTA 自动确认模式选项：顺序即弹窗列表顺序（标签复用 LocalSend 同名项，描述为 MTA 专属）
const MTA_AUTO_CONFIRM_OPTIONS: Array<MtaAutoConfirmOption> = [
  {
    value: 'off',
    label: $r('app.string.auto_confirm_off'),
    desc: $r('app.string.mta_auto_confirm_off_desc')
  },
  {
    value: 'paired',
    label: $r('app.string.auto_confirm_favorites'),
    desc: $r('app.string.mta_auto_confirm_favorites_desc')
  },
  {
    value: 'on',
    label: $r('app.string.auto_confirm_on'),
    desc: $r('app.string.mta_auto_confirm_on_desc')
  }
];

// MTA（互传联盟）设置分组详情态：允许接收 + 自动确认请求 + 显示互传提醒 + 模拟品牌选择。
// MTA 总开关由传输方式总览分组承载；数据经 @Param 绑定父组件 VM，命令直调 VM（View → ViewModel）。

@ComponentV2
export struct MtaSettingsSection {
  // 系统宽度断点（随窗口尺寸变化自动刷新，半屏弹窗宽度断点化用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：弹窗宽度按窗口实际尺寸封顶
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param viewModel: SettingsViewModel
  // 是否展示模拟品牌半屏弹窗
  @Local isShowBrandSheet: boolean = false
  // 是否展示自动确认模式半屏弹窗
  @Local isShowAutoConfirmSheet: boolean = false
  // 待确认的自动确认模式（paired/on），确认后落地
  @Local pendingMtaAutoConfirmMode: string = ''
  // 自动确认警告框的目标档位快照（仅 paired/on），避免关闭动画或空值写入错误档位
  private autoDialogTargetMode: string = ''
  // 自动确认警告框异步打开结果与当前代数：被取消/销毁后到达的弹窗 id 立即关闭
  private autoDialogId: number = -1
  private autoDialogOpenPending: boolean = false
  private autoDialogToken: number = 0
  // 自动确认半屏关闭后弹出警告确认框：跳过半屏焦点回归，交由弹窗关闭时统一回归
  private suppressSheetFocusReturn: boolean = false
  // overlay 已请求收起切页：关闭动画期间跳过半屏/弹窗的焦点回归
  private overlayDismissed: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的弹层
  private overlayCloseCallback: () => void = (): void => {
    // 保留已置位的转场抑制标记（选高风险项先隐藏半屏再弹确认的竞态）
    this.overlayDismissed = true;
    // 品牌半屏由 overlayDismissed 独立跳过回归，不占用自动确认的 suppress 标记
    this.suppressSheetFocusReturn = this.suppressSheetFocusReturn || this.isShowAutoConfirmSheet;
    this.pendingMtaAutoConfirmMode = '';
    this.isShowBrandSheet = false;
    this.isShowAutoConfirmSheet = false;
    this.closeAutoConfirmDialog(false);
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
  }

  aboutToDisappear(): void {
    this.overlayDismissed = true;
    this.pendingMtaAutoConfirmMode = '';
    this.suppressSheetFocusReturn = false;
    this.isShowBrandSheet = false;
    this.isShowAutoConfirmSheet = false;
    this.closeAutoConfirmDialog(false);
    clearComponentAccessibilityState(this);
    unsubscribeOverlayClose(this.overlayCloseCallback);
  }
  // 可模拟品牌清单（构造时取一次，保证顺序稳定且避免重复计算）
  private brandOptions: Array<MtaSelectableBrand> = mtaSelectableBrands()

  // ── 自动确认请求（半屏三选一 + 高风险确认弹窗） ──

  /** 只接受 paired / on 作为需二次确认的高风险档位。 */
  private isMtaAutoConfirmTarget(mode: string): boolean {
    return mode === 'paired' || mode === 'on';
  }

  /** 打开自动确认半屏前复位 overlay 收起标记、抑制标记与上次残留的待确认状态。 */
  private openMtaAutoConfirmSheet(): void {
    this.overlayDismissed = false;
    this.suppressSheetFocusReturn = false;
    this.pendingMtaAutoConfirmMode = '';
    this.isShowAutoConfirmSheet = true;
  }

  /** 打开模拟品牌半屏前复位 overlay 收起标记与抑制标记。 */
  private openMtaBrandSheet(): void {
    this.overlayDismissed = false;
    this.suppressSheetFocusReturn = false;
    this.isShowBrandSheet = true;
  }

  private selectMtaAutoConfirmOption(value: string): void {
    // 先收起半屏：off 直接生效；高风险 paired/on 等半屏完全关闭后再弹确认框，
    // 避免两个模态层重叠导致无障碍焦点丢失
    this.isShowAutoConfirmSheet = false;
    if (value === this.viewModel.mtaAutoConfirmMode) {
      this.pendingMtaAutoConfirmMode = '';
      this.suppressSheetFocusReturn = false;
      return;
    }
    if (value === 'off') {
      this.pendingMtaAutoConfirmMode = '';
      this.suppressSheetFocusReturn = false;
      this.viewModel.setMtaAutoConfirmModeValue('off');
      return;
    }
    if (!this.isMtaAutoConfirmTarget(value)) {
      this.pendingMtaAutoConfirmMode = '';
      this.suppressSheetFocusReturn = false;
      return;
    }
    this.pendingMtaAutoConfirmMode = value;
    this.suppressSheetFocusReturn = true;
  }

  private selectMtaBrandOption(value: number): void {
    this.viewModel.setMtaSimulatedBrandValue(value);
    this.suppressSheetFocusReturn = false;
    this.isShowBrandSheet = false;
  }

  /** 自动确认弹窗关闭后归一焦点回归；overlay 切页时跳过。 */
  private restoreMtaAutoConfirmFocus(): void {
    if (this.overlayDismissed) {
      return;
    }
    requestFocusAfterLayout(this, 'settings_mta_auto_confirm_entry', 150);
  }

  private getMtaAutoConfirmLabel(): ResourceStr {
    for (let i = 0; i < MTA_AUTO_CONFIRM_OPTIONS.length; i++) {
      if (MTA_AUTO_CONFIRM_OPTIONS[i].value === this.viewModel.mtaAutoConfirmMode) {
        return MTA_AUTO_CONFIRM_OPTIONS[i].label;
      }
    }
    return MTA_AUTO_CONFIRM_OPTIONS[0].label;
  }

  private openMtaAutoConfirmDialog(): void {
    let target: string = this.pendingMtaAutoConfirmMode;
    this.pendingMtaAutoConfirmMode = '';
    if (!this.isMtaAutoConfirmTarget(target)) {
      this.suppressSheetFocusReturn = false;
      this.restoreMtaAutoConfirmFocus();
      return;
    }
    this.autoDialogTargetMode = target;
    this.overlayDismissed = false;
    let seq: number = ++this.autoDialogToken;
    this.autoDialogOpenPending = true;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.mtaAutoConfirmWarningDialog();
      },
      onDidDisappear: (): void => {
        this.handleMtaAutoDialogDismissed(seq);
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
        this.restoreMtaAutoConfirmFocus();
      });
  }

  private handleMtaAutoDialogDismissed(seq: number): void {
    if (seq !== this.autoDialogToken) {
      return;
    }
    this.autoDialogId = -1;
    this.autoDialogOpenPending = false;
    this.autoDialogTargetMode = '';
    this.autoDialogToken++;
    this.restoreMtaAutoConfirmFocus();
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
      this.restoreMtaAutoConfirmFocus();
    }
  }

  /** 警告正文：目标被清空或非法时显示中性失效文案，不回退为“开”档警告。 */
  private mtaAutoConfirmWarningText(): ResourceStr {
    if (this.autoDialogTargetMode === 'paired') {
      return $r('app.string.mta_auto_confirm_paired_warning');
    }
    if (this.autoDialogTargetMode === 'on') {
      return $r('app.string.mta_auto_confirm_on_warning');
    }
    return $r('app.string.auto_confirm_unavailable');
  }

  @Builder
  mtaAutoConfirmWarningDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.auto_confirm_title'),
      content: this.mtaAutoConfirmWarningText(),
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
          if (this.isMtaAutoConfirmTarget(target)) {
            this.viewModel.setMtaAutoConfirmModeValue(target);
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

  // 自动确认模式半屏弹窗：系统标题 + 卡片列表，选中项仅文字高亮
  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowSize.width,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  @Builder
  autoConfirmSheetBuilder(): void {
    Column() {
      Column() {
        List({ space: 0 }) {
          ForEach(MTA_AUTO_CONFIRM_OPTIONS, (item: MtaAutoConfirmOption, index: number) => {
            ListItem() {
              Column() {
                Column({ space: DesignTokens.space.tiny }) {
                  Text(item.label)
                    .fontSize(DesignTokens.regularFont.bodyM)
                    .fontColor(this.viewModel.mtaAutoConfirmMode === item.value ?
                      $r('app.color.brand_text') : $r('app.color.text_primary'))
                    .fontWeight(this.viewModel.mtaAutoConfirmMode === item.value ?
                      FontWeight.Bold : FontWeight.Normal)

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
                .accessibilitySelected(this.viewModel.mtaAutoConfirmMode === item.value)
                .focusBox(a11yFocusBoxStyle())
                .onKeyEvent((event: KeyEvent): void => {
                  handleKeyboardActivation(event, this, 'settings_mta_auto_confirm_option_' + item.value, (): void => {
                    this.selectMtaAutoConfirmOption(item.value);
                  });
                })
                .onClick(() => {
                  this.selectMtaAutoConfirmOption(item.value);
                })
                .focusable(true)
                .id('settings_mta_auto_confirm_option')

                if (index < MTA_AUTO_CONFIRM_OPTIONS.length - 1) {
                  Divider().color($r('app.color.border_light'))
                }
              }
              .width('100%')
            }
          }, (item: MtaAutoConfirmOption) => item.value)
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

  // 模拟品牌半屏弹窗：列表项 = 品牌图标 + 本地化显示名，点选即写入并关闭
  @Builder
  brandSheetBuilder(): void {
    Column() {
      // 卡片容器：列表项 + Divider 分隔线
      Column() {
        List({ space: 0 }) {
          ForEach(this.brandOptions, (item: MtaSelectableBrand, index: number) => {
            ListItem() {
              Column() {
                Row({ space: DesignTokens.space.sm }) {
                  Image(item.iconRes)
                    .accessibilityLevel('no')
                    .width(DesignTokens.size.iconSm)
                    .height(DesignTokens.size.iconSm)

                  Text(item.displayNameRes)
                    .fontSize(DesignTokens.regularFont.bodyM)
                    .fontColor(this.viewModel.mtaSimulatedBrandId === item.canonical ? $r('app.color.brand_text') :
                      $r('app.color.text_primary'))
                    .fontWeight(
                      this.viewModel.mtaSimulatedBrandId === item.canonical ? FontWeight.Bold : FontWeight.Normal)
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .alignItems(VerticalAlign.Center)
                .borderRadius(DesignTokens.radius.md)
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilityText(item.displayNameRes)
                .accessibilitySelected(this.viewModel.mtaSimulatedBrandId === item.canonical)
                .focusBox(a11yFocusBoxStyle())
                .onKeyEvent((event: KeyEvent): void => {
                  handleKeyboardActivation(event, this, 'settings_mta_brand_option_' + item.canonical, (): void => {
                    this.selectMtaBrandOption(item.canonical);
                  });
                })
                .onClick(() => {
                  this.selectMtaBrandOption(item.canonical);
                })
                .focusable(true)
                .id('settings_mta_brand_option')

                if (index < this.brandOptions.length - 1) {
                  Divider().color($r('app.color.border_light'))
                }
              }
              .width('100%')
            }
          }, (item: MtaSelectableBrand) => `${item.canonical}`)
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

  build() {
    Column() {
      // 卡片（标题由设置分组统一渲染）
      Column() {
        // 允许接收（默认开启）：应用在前台时以互传联盟身份接收附近设备传输；
        // MTA 分组仅在总开关开启时显示，开关无需再按总开关置灰
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.mta_receive_enabled_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_primary'))
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          Toggle({ type: ToggleType.Switch, isOn: this.viewModel.mtaReceiveEnabled })
            .responseRegion({
              x: -8,
              y: -14,
              width: 52,
              height: DesignTokens.size.thumbSm
            })
            .onChange((isOn: boolean) => {
              this.viewModel.setMtaReceiveEnabledValue(isOn);
            })
            .id('settings_mta_receive_toggle')
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true, {
          stateControllerId: 'settings_mta_receive_toggle',
          actionControllerId: 'settings_mta_receive_toggle'
        })

        Divider().color($r('app.color.border_light'))

        // 自动确认请求（三选一）：与 LocalSend 同规则；MTA 分组仅在总开关开启时显示
        Row() {
          Text($r('app.string.auto_confirm_title'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row() {
            Text(this.getMtaAutoConfirmLabel())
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
          handleKeyboardActivation(event, this, 'settings_mta_auto_confirm_entry', (): void => {
            this.openMtaAutoConfirmSheet();
          });
        })
        .onClick(() => {
          this.openMtaAutoConfirmSheet();
        })
        .focusable(true)
        .id('settings_mta_auto_confirm_entry')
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
                this.openMtaAutoConfirmDialog();
              } else {
                this.pendingMtaAutoConfirmMode = '';
              }
              return;
            }
            this.pendingMtaAutoConfirmMode = '';
            if (this.overlayDismissed) {
              this.overlayDismissed = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_mta_auto_confirm_entry', 150);
          }
        })

        Divider().color($r('app.color.border_light'))

        // 显示互传提醒（默认开启）：关闭后发送页不再显示 MTA 相关的蓝牙/WLAN 警告横幅
        // 开关行由分组承载标签/状态，帮助图标需保留独立焦点，属有意嵌套操作
        // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.mta_connection_warnings_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_primary'))

            OptionHelpIcon({ text: $r('app.string.mta_connection_warnings_desc') })
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          Toggle({ type: ToggleType.Switch, isOn: this.viewModel.mtaConnectionWarnings })
            .responseRegion({
              x: -8,
              y: -14,
              width: 52,
              height: DesignTokens.size.thumbSm
            })
            .onChange((isOn: boolean) => {
              this.viewModel.setMtaConnectionWarningsValue(isOn);
            })
            .id('settings_mta_connection_warnings_toggle')
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true, {
          stateControllerId: 'settings_mta_connection_warnings_toggle',
          actionControllerId: 'settings_mta_connection_warnings_toggle'
        })

        Divider().color($r('app.color.border_light'))

        // 模拟品牌：显示当前品牌图标 + 本地化显示名，点击打开半屏选择弹窗
        // 整行入口与行内帮助图标动作不同，需保留独立焦点
        // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.mta_simulated_brand_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_primary'))

            OptionHelpIcon({ text: $r('app.string.mta_simulated_brand_desc') })
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          Row() {
            Image(resolveMtaBrandIcon(this.viewModel.mtaSimulatedBrandId))
              .accessibilityLevel('no')
              .width(DesignTokens.size.iconSm)
              .height(DesignTokens.size.iconSm)
              // 图标与品牌名之间保留较大间距，文字与箭头统一为 4vp
              .margin({ right: DesignTokens.space.tiny })

            Text(resolveMtaBrandDisplayName(this.viewModel.mtaSimulatedBrandId))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ right: DesignTokens.space.xxs })

            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.size.iconMd)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_secondary')])
          }
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_mta_simulated_brand_entry', (): void => {
            this.openMtaBrandSheet();
          }, false);
        })
        .onClick(() => {
          this.openMtaBrandSheet();
        })
        .focusable(true)
        .tabStop(true)
        .id('settings_mta_simulated_brand_entry')
        .bindSheet($$this.isShowBrandSheet, this.brandSheetBuilder(), {
          // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 供长列表滚动
          height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
            SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
          width: this.sheetLayout().width,
          preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.mta_brand_picker_title'),
            subtitle: ''
          },
          showClose: true,
          onDisappear: (): void => {
            if (this.overlayDismissed) {
              this.overlayDismissed = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_mta_simulated_brand_entry', 150);
          }
        })
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .borderRadius(DesignTokens.radius.lg)
      .backgroundColor($r('app.color.card_background'))
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
  }
}
