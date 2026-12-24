import { DesignTokens } from '../../common/DesignTokens';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import { SettingsViewModel } from '../../viewmodel/SettingsViewModel';
import { CustomContentDialogV2, AdvancedDialogV2Button, promptAction, uiObserver, window } from '@kit.ArkUI';
import { DialogWidthKind, getDialogMaxWidthVp } from '../../common/PopupLayout';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { OptionHelpIcon } from '../../components/settings/OptionHelpIcon';
import {
  a11yFocusBoxStyle,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

// 接收与发送设置分组（单卡片）：允许后台接收 / 保存到图库 / 发送原图 /
// 自动进入任务详情 / 自动清空选中文件 / 通知与「设备发现和连接」权限。
// 行间使用分隔线，选项说明以问号图标气泡呈现；发送原图说明仍走既有弹窗。

@ComponentV2
export struct GeneralSettingsSection {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param viewModel: SettingsViewModel
  // 发送原图说明弹窗内容（静态文本，打开时填充）
  @Local helpDialogTitle: string = ''
  @Local helpDialogBody: string = ''
  // 当前打开的弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // 新传输直达详情前的弹层收起：本组件只处理发送原图说明弹窗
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

  private handleDialogDismissed(): void {
    if (this.activeDialogId >= 0) {
      this.activeDialogId = -1;
      requestFocusAfterLayout(this, 'settings_send_original_help', 150);
    }
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (restoreFocus) {
        requestFocusAfterLayout(this, 'settings_send_original_help', 150);
      }
    }
  }

  // 发送原图说明：标题后问号图标打开既有弹窗，完整限制说明放在弹窗内
  private showSendOriginalHelp(): void {
    this.helpDialogTitle = this.resolveTitleString($r('app.string.send_original_label'));
    this.helpDialogBody = this.resolveTitleString($r('app.string.send_original_help_body'));
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.sendOriginalHelpDialog();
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
  sendOriginalHelpDialog() {
    CustomContentDialogV2({
      primaryTitle: this.helpDialogTitle,
      contentBuilder: () => {
        this.sendOriginalHelpContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_confirm'),
          action: () => {
            this.closeActiveDialog();
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  @Builder
  sendOriginalHelpContent() {
    Scroll() {
      Text(this.helpDialogBody)
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
    }
    .width('100%')
    .constraintSize({ maxHeight: 420 })
    .scrollBar(getPageScrollBarState())
  }

  build() {
    Column() {
      // 允许后台接收：仅控制无传输时的 5 分钟空闲保活，传输中始终保活；
      // 通知权限未开启时置灰（后台长时任务无法建立）
      // 开关行由分组承载标签/状态，帮助图标需保留独立焦点，属有意嵌套操作
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.background_receive_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor(this.viewModel.notificationGranted ? $r('app.color.text_primary') :
              $r('app.color.text_tertiary'))

          OptionHelpIcon({
            text: this.viewModel.notificationGranted ? $r('app.string.background_receive_desc_short') :
              $r('app.string.background_receive_desc_notification_required')
          })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.backgroundReceive })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .enabled(this.viewModel.notificationGranted)
          .opacity(this.viewModel.notificationGranted ? 1 : 0.4)
          .onChange((isOn: boolean) => {
            this.viewModel.setBackgroundReceiveValue(isOn);
          })
          .id('settings_background_receive_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_background_receive_toggle',
        actionControllerId: 'settings_background_receive_toggle'
      })

      Divider().color($r('app.color.border_light'))

      // 保存到图库
      // 开关行由分组承载标签/状态，帮助图标需保留独立焦点，属有意嵌套操作
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.save_to_gallery_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))

          OptionHelpIcon({ text: $r('app.string.save_to_gallery_desc') })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.saveToGallery })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .onChange((isOn: boolean) => {
            this.viewModel.setGallerySaveEnabled(isOn);
          })
          .id('settings_gallery_save_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_gallery_save_toggle',
        actionControllerId: 'settings_gallery_save_toggle'
      })

      Divider().color($r('app.color.border_light'))

      // 发送原图：仅影响之后从图库选择的图片/视频；说明由问号图标打开既有弹窗
      // 开关行由分组承载标签/状态，帮助图标需保留独立焦点，属有意嵌套操作
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.send_original_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))

          SymbolGlyph($r('sys.symbol.questionmark_circle'))
            .fontSize(DesignTokens.size.iconXs)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
            .responseRegion({
              x: -16,
              y: -16,
              width: DesignTokens.size.thumbSm,
              height: DesignTokens.size.thumbSm
            })
            .accessibilityText($r('app.string.portal_help'))
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityLevel('yes')
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'settings_send_original_help', (): void => {
                this.showSendOriginalHelp();
              });
            })
            .onClick(() => {
              this.showSendOriginalHelp();
            })
            .focusable(true)
            .id('settings_send_original_help')
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.sendOriginal })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .onChange((isOn: boolean) => {
            this.viewModel.setSendOriginalValue(isOn);
          })
          .id('settings_send_original_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_send_original_toggle',
        actionControllerId: 'settings_send_original_toggle'
      })

      Divider().color($r('app.color.border_light'))

      // 自动进入任务详情：点击设备发起发送后打开该会话详情
      // 开关行由分组承载标签/状态，帮助图标需保留独立焦点，属有意嵌套操作
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.auto_open_session_detail_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))

          OptionHelpIcon({ text: $r('app.string.auto_open_session_detail_desc') })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.autoOpenSessionDetail })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .onChange((isOn: boolean) => {
            this.viewModel.setAutoOpenSessionDetailEnabled(isOn);
          })
          .id('settings_auto_open_session_detail_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_auto_open_session_detail_toggle',
        actionControllerId: 'settings_auto_open_session_detail_toggle'
      })

      Divider().color($r('app.color.border_light'))

      // 自动清空选中文件
      // 开关行由分组承载标签/状态，帮助图标需保留独立焦点，属有意嵌套操作
      // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
      Row() {
        Row({ space: DesignTokens.space.xxs }) {
          Text($r('app.string.auto_clear_staged_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))

          OptionHelpIcon({ text: $r('app.string.auto_clear_staged_desc') })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.autoClearStaged })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .onChange((isOn: boolean) => {
            this.viewModel.setAutoClearStagedAfterSendEnabled(isOn);
          })
          .id('settings_auto_clear_staged_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_auto_clear_staged_toggle',
        actionControllerId: 'settings_auto_clear_staged_toggle'
      })

      Divider().color($r('app.color.border_light'))

      // 通知权限：展示系统授权状态，未开启时点击申请，被拒后引导到系统通知设置
      Row() {
        Text($r('app.string.permission_notification_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Row({ space: DesignTokens.space.xxs }) {
          Text(this.viewModel.notificationGranted ? $r('app.string.permission_status_granted') :
            $r('app.string.permission_status_not_granted'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor(this.viewModel.notificationGranted ? $r('app.color.success_text') :
              $r('app.color.warning_text'))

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
        handleKeyboardActivation(event, this, 'settings_notification_permission_entry', (): void => {
          this.viewModel.applyNotificationPermission();
        });
      })
      .onClick(() => {
        this.viewModel.applyNotificationPermission();
      })
      .focusable(true)
      .id('settings_notification_permission_entry')

      Divider().color($r('app.color.border_light'))

      // 设备发现和连接（蓝牙权限）：展示系统授权状态，未授予时点击申请，被拒后引导到系统权限设置，
      // 已授予时跳转系统设置的本应用详情页以便关闭
      Row() {
        Text($r('app.string.permission_bluetooth_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Row({ space: DesignTokens.space.xxs }) {
          Text(this.viewModel.bluetoothGranted ? $r('app.string.permission_status_granted') :
            $r('app.string.permission_status_not_granted'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor(this.viewModel.bluetoothGranted ? $r('app.color.success_text') :
              $r('app.color.warning_text'))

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
        handleKeyboardActivation(event, this, 'settings_bluetooth_permission_entry', (): void => {
          this.viewModel.applyBluetoothPermission();
        });
      })
      .onClick(() => {
        this.viewModel.applyBluetoothPermission();
      })
      .focusable(true)
      .id('settings_bluetooth_permission_entry')
    }
    .width('100%')
    .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
  }
}
