import { DesignTokens } from '../../common/DesignTokens';
import { SettingsViewModel } from '../../viewmodel/SettingsViewModel';
import { getSystemDeviceName } from '../../utils/AliasGenerator';
import { CustomContentDialogV2, AdvancedDialogV2Button, promptAction, uiObserver, window } from '@kit.ArkUI';
import { DialogWidthKind, getDialogMaxWidthVp } from '../../common/PopupLayout';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { OptionHelpIcon } from '../../components/settings/OptionHelpIcon';
import {
  a11yFocusBoxStyle,
  announceResource,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

// 本机设置分组（单卡片）：昵称与文件保存目录。
// 当前昵称左侧提供随机名称 / 系统名称图标按钮，整行点击打开输入弹窗；
// 目录行默认无说明，自定义或受限时以标题后问号气泡展示说明，自定义目录的恢复默认操作位于气泡内。

@ComponentV2
export struct BaseSettingsSection {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param viewModel: SettingsViewModel
  // 设备名称输入弹窗（B 类 CustomContentDialogV2）状态
  @Local inputDialogTitle: string = ''
  @Local inputDialogValue: string = ''
  // 输入确认回调（打开弹窗时暂存，确认时执行）
  private inputDialogCallback: (value: string) => void = (_value: string) => {
  }
  // 当前打开的弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // 新传输直达详情前的弹层收起：本组件只处理昵称输入弹窗
  private overlayCloseCallback: () => void = (): void => {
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

  private getDefaultAlias(): string {
    return getSystemDeviceName();
  }

  private showAliasDialog(): void {
    this.openInputDialog($r('app.string.input_alias_title'), this.viewModel.customAlias, (value: string) => {
      // 清空确认时保存系统设备名，保持与占位默认值一致，避免下次启动生成随机昵称
      let alias: string = value.trim().length > 0 ? value : this.getDefaultAlias();
      this.viewModel.setAlias(alias);
    });
  }

  // 当前保存目录的展示值：自定义目录显示目录名，默认目录显示应用名（资源绑定，随语言刷新）
  private getReceiveDirectoryValue(): ResourceStr {
    if (this.viewModel.receiveDirectoryUri.length > 0) {
      return this.viewModel.getReceiveDirectoryDisplayName();
    }
    return $r('app.string.app_name');
  }

  // 保存目录说明：低版本提示不支持；自定义目录显示用户可见路径
  private getReceiveDirectoryDesc(): ResourceStr {
    if (!this.viewModel.receiveDirectorySupported) {
      return $r('app.string.receive_directory_unsupported');
    }
    return this.viewModel.getReceiveDirectoryUserPath();
  }

  // 是否展示目录说明：仅自定义目录或设备不支持时展示，默认目录不展示
  private showReceiveDirectoryDesc(): boolean {
    return !this.viewModel.receiveDirectorySupported || this.viewModel.receiveDirectoryUri.length > 0;
  }

  // 选择接收目录：用户取消不提示，失败时给出 Toast 反馈
  private async selectReceiveDirectory(): Promise<void> {
    if (!this.viewModel.receiveDirectorySupported) {
      return;
    }
    let status: string = await this.viewModel.chooseReceiveDirectory();
    if (status === 'failed') {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.receive_directory_pick_failed'),
        duration: 2000
      });
      announceResource(this.getUIContext(), $r('app.string.receive_directory_pick_failed'));
    }
  }

  // ── DialogV2 弹窗：昵称输入（B 类 CustomContentDialogV2） ──

  private openInputDialog(title: ResourceStr, defaultValue: string, callback: (value: string) => void): void {
    this.inputDialogTitle = typeof title === 'string' ? title : this.resolveTitleString(title);
    this.inputDialogValue = defaultValue;
    this.inputDialogCallback = callback;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.inputDialog();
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

  private resolveTitleString(res: Resource): string {
    let ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return '';
    }
    try {
      return ctx.resourceManager.getStringSync(res.id);
    } catch (_e) {
      return '';
    }
  }

  // 交互式关闭（遮罩/返回键）时清理 id 并回归入口；按钮关闭已先清零 id，不重复处理
  private handleDialogDismissed(): void {
    if (this.activeDialogId >= 0) {
      this.activeDialogId = -1;
      requestFocusAfterLayout(this, 'settings_alias_entry', 150);
    }
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (restoreFocus) {
        requestFocusAfterLayout(this, 'settings_alias_entry', 150);
      }
    }
  }

  @Builder
  inputDialog() {
    CustomContentDialogV2({
      primaryTitle: this.inputDialogTitle,
      contentBuilder: () => {
        this.inputDialogContent();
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
            this.inputDialogCallback(this.inputDialogValue);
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
  inputDialogContent() {
    Column({ space: DesignTokens.space.sm }) {
      TextInput({ placeholder: this.getDefaultAlias(), text: this.inputDialogValue })
        .borderRadius(DesignTokens.radius.max)
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .defaultFocus(true)
        .accessibilityText($r('app.string.input_alias_title'))
        .id('settings_identity_input_dialog_input')
        .onChange((value: string) => {
          this.inputDialogValue = value;
        })
    }
    .width('100%')
  }

  private randomizeAliasAction(): void {
    this.viewModel.randomizeAlias();
  }

  private useSystemAliasAction(): void {
    this.viewModel.useSystemAlias();
  }

  build() {
    Column() {
      // 设备名称：当前昵称左侧提供随机/系统名称按钮，整行点击打开输入弹窗
      // 整行重命名入口与随机/系统按钮动作不同，需保留独立焦点
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Text($r('app.string.input_alias_title'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Row({ space: DesignTokens.space.sm }) {
          // 图标直接参与布局且固定视觉尺寸；热区以图标为中心向上下行高与左右间隙对称扩展
          SymbolGlyph($r('sys.symbol.shuffle'))
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_primary')])
            .responseRegion({ x: -5, y: -15, width: 28, height: DesignTokens.size.thumbSm })
            .accessibilityText($r('app.string.alias_random_action'))
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityLevel('yes')
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'settings_alias_random_btn', (): void => {
                this.randomizeAliasAction();
              });
            })
            .onClick(() => {
              this.randomizeAliasAction();
            })
            .focusable(true)
            .id('settings_alias_random_btn')

          SymbolGlyph($r('sys.symbol.computer_fill'))
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_primary')])
            .responseRegion({ x: -5, y: -15, width: 28, height: DesignTokens.size.thumbSm })
            .accessibilityText($r('app.string.alias_system_action'))
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityLevel('yes')
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'settings_alias_system_btn', (): void => {
                this.useSystemAliasAction();
              });
            })
            .onClick(() => {
              this.useSystemAliasAction();
            })
            .focusable(true)
            .id('settings_alias_system_btn')

          Row({ space: DesignTokens.space.xxs }) {
            Text(this.viewModel.customAlias || this.getDefaultAlias())
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: '62%' })

            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.size.iconMd)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_secondary')])
          }
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'settings_alias_entry', (): void => {
          this.showAliasDialog();
        }, false);
      })
      .onClick(() => {
        this.showAliasDialog();
      })
      .focusable(true)
      .tabStop(true)
      .id('settings_alias_entry')

      Divider().color($r('app.color.border_light'))

      // 文件保存目录：默认 Download/<包名>（界面显示应用名）；自定义目录需设备具备文件夹选择能力
      // 整行目录入口与帮助图标动作不同，需保留独立焦点
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.receive_directory_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor(this.viewModel.receiveDirectorySupported ? $r('app.color.text_primary') :
              $r('app.color.text_tertiary'))

          if (this.showReceiveDirectoryDesc()) {
            OptionHelpIcon({
              text: this.getReceiveDirectoryDesc(),
              actionText: this.viewModel.receiveDirectorySupported && this.viewModel.receiveDirectoryUri.length > 0 ?
                $r('app.string.receive_directory_reset') : undefined,
              actionId: 'settings_receive_directory_reset',
              onAction: () => {
                this.viewModel.resetReceiveDirectory();
                // 重置后说明气泡（本组件）卸载，焦点由仍存在的目录行入口承接
                requestFocusAfterLayout(this, 'settings_receive_directory_entry', 150);
              }
            })
          }
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Row() {
          Text(this.getReceiveDirectoryValue())
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.End)
            .constraintSize({ maxWidth: '62%' })
            .margin({ right: DesignTokens.space.xxs })

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([this.viewModel.receiveDirectorySupported ? $r('app.color.text_secondary') :
              $r('app.color.text_tertiary')])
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
      // 不对整行 enabled(false)：会连带禁用设备不支持时用于解释原因的问号气泡，点击由 selectReceiveDirectory 提前返回兜底
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'settings_receive_directory_entry', (): void => {
          this.selectReceiveDirectory();
        }, !this.showReceiveDirectoryDesc());
      })
      .onClick(() => {
        this.selectReceiveDirectory();
      })
      .focusable(true)
      .tabStop(this.showReceiveDirectoryDesc())
      .id('settings_receive_directory_entry')
    }
    .width('100%')
    .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
  }
}
