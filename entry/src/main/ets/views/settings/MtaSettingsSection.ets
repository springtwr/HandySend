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

// MTA 自动确认模式选项：顺序即弹窗列表顺序（标签复用 LocalSend 同名项，描述为互传专属）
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

// 互传联盟（MTA）设置分组详情态：允许接收 + 自动确认请求 + 显示互传提醒 + 模拟品牌选择。
// MTA 总开关已迁至传输方式总览分组；数据经 @Param 绑定父组件 VM，命令直调 VM（View → ViewModel）。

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
  // 当前打开的确认弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // 自动确认半屏关闭后立即弹出警告确认框：跳过半屏焦点回归，交由弹窗关闭时统一回归
  private suppressSheetFocusReturn: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的弹层
  private overlayCloseCallback: () => void = (): void => {
    // 保留已置位的转场抑制标记（选高风险项先隐藏半屏再弹确认的竞态）
    this.suppressSheetFocusReturn = this.suppressSheetFocusReturn ||
      this.isShowBrandSheet || this.isShowAutoConfirmSheet;
    this.isShowBrandSheet = false;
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
  // 可模拟品牌清单（构造时取一次，保证顺序稳定且避免重复计算）
  private brandOptions: Array<MtaSelectableBrand> = mtaSelectableBrands()

  // ── 自动确认请求（半屏三选一 + 高风险确认弹窗） ──

  private selectMtaAutoConfirmOption(value: string): void {
    // 先收起弹窗：高风险的 paired/on 随后弹出确认框，取消时保持原值；普通选择复位残留抑制标记
    this.isShowAutoConfirmSheet = false;
    this.suppressSheetFocusReturn = false;
    this.applyMtaAutoConfirm(value);
  }

  private selectMtaBrandOption(value: number): void {
    this.viewModel.setMtaSimulatedBrandValue(value);
    this.suppressSheetFocusReturn = false;
    this.isShowBrandSheet = false;
  }

  private getMtaAutoConfirmLabel(): ResourceStr {
    for (let i = 0; i < MTA_AUTO_CONFIRM_OPTIONS.length; i++) {
      if (MTA_AUTO_CONFIRM_OPTIONS[i].value === this.viewModel.mtaAutoConfirmMode) {
        return MTA_AUTO_CONFIRM_OPTIONS[i].label;
      }
    }
    return MTA_AUTO_CONFIRM_OPTIONS[0].label;
  }

  // 切换自动确认模式：off 直接生效；paired/on 需先弹确认
  private applyMtaAutoConfirm(next: string): void {
    if (next === this.viewModel.mtaAutoConfirmMode) {
      return;
    }
    if (next === 'off') {
      this.viewModel.setMtaAutoConfirmModeValue('off');
      return;
    }
    this.pendingMtaAutoConfirmMode = next;
    this.suppressSheetFocusReturn = true;
    this.openMtaAutoConfirmDialog();
  }

  private openMtaAutoConfirmDialog(): void {
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.mtaAutoConfirmWarningDialog();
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
        requestFocusAfterLayout(this, 'settings_mta_auto_confirm_entry', 150);
      });
  }

  private handleDialogDismissed(): void {
    if (this.activeDialogId >= 0) {
      this.activeDialogId = -1;
      requestFocusAfterLayout(this, 'settings_mta_auto_confirm_entry', 150);
    }
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (restoreFocus) {
        requestFocusAfterLayout(this, 'settings_mta_auto_confirm_entry', 150);
      }
    }
  }

  @Builder
  mtaAutoConfirmWarningDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.auto_confirm_title'),
      content: this.pendingMtaAutoConfirmMode === 'paired' ?
        $r('app.string.mta_auto_confirm_paired_warning') : $r('app.string.mta_auto_confirm_on_warning'),
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.closeActiveDialog();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          this.viewModel.setMtaAutoConfirmModeValue(this.pendingMtaAutoConfirmMode);
          this.closeActiveDialog();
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
                    .fontSize(DesignTokens.font.bodyM)
                    .fontColor(this.viewModel.mtaAutoConfirmMode === item.value ?
                      $r('app.color.brand_text') : $r('app.color.text_primary'))
                    .fontWeight(this.viewModel.mtaAutoConfirmMode === item.value ?
                      FontWeight.Bold : FontWeight.Normal)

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
                    .fontSize(DesignTokens.font.bodyM)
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
        // 互传分组仅在总开关开启时显示，开关无需再按总开关置灰
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.mta_receive_enabled_label'))
              .fontSize(DesignTokens.font.bodyM)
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

        // 自动确认请求（三选一）：与 LocalSend 同口径；互传分组仅在总开关开启时显示
        Row() {
          Text($r('app.string.auto_confirm_title'))
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row() {
            Text(this.getMtaAutoConfirmLabel())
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
          handleKeyboardActivation(event, this, 'settings_mta_auto_confirm_entry', (): void => {
            this.isShowAutoConfirmSheet = true;
          });
        })
        .onClick(() => {
          this.isShowAutoConfirmSheet = true;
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
              return;
            }
            requestFocusAfterLayout(this, 'settings_mta_auto_confirm_entry', 150);
          }
        })

        Divider().color($r('app.color.border_light'))

        // 显示互传提醒（默认开启）：关闭后发送页不再显示互传相关的蓝牙/WLAN 警告横幅
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.mta_connection_warnings_label'))
              .fontSize(DesignTokens.font.bodyM)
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
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.mta_simulated_brand_label'))
              .fontSize(DesignTokens.font.bodyM)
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
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ right: DesignTokens.space.xxs })

            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.font.subtitleL)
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
            this.isShowBrandSheet = true;
          }, false);
        })
        .onClick(() => {
          this.isShowBrandSheet = true;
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
            if (this.suppressSheetFocusReturn) {
              this.suppressSheetFocusReturn = false;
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
