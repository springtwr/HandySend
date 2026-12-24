import { deviceInfo } from '@kit.BasicServicesKit';
import { DesignTokens } from '../../common/DesignTokens';
import { buttonLabelStyle } from '../../common/Typography';
import { getPageMargin } from '../../common/Breakpoints';
import { SettingsViewModel } from '../../viewmodel/SettingsViewModel';
import { WebPortError, isEligibleWebInterface } from '../../model/WebAddress';
import { DEFAULT_WEB_PORT } from '../../model/SettingsDefaults';
import { NetworkInterface, NetworkType } from '../../model/Types';
import { networkTypeLabel, networkTypeSymbol } from '../../utils/NetworkPresentation';
import { networkSettingsViewModel } from '../../viewmodel/NetworkSettingsViewModel';
import {
  DialogWidthKind,
  getDialogMaxWidthVp,
  getSheetLayout,
  SheetLayout,
  useFitContentSheetHeight
} from '../../common/PopupLayout';
import { isWidescreenSideBarActive } from '../../common/PageLayout';
import { EmptyState } from '../../components/EmptyState';
import {
  AdvancedDialogV2Button,
  CustomContentDialogV2,
  promptAction,
  uiObserver,
  window
} from '@kit.ArkUI';
import { getStringSync } from '../../utils/ResourceUtil';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { OptionHelpIcon } from '../../components/settings/OptionHelpIcon';
import {
  a11yFocusBoxStyle,
  announceForAccessibility,
  announceResource,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

/**
 * WebSettingsSection.ets — 网页传输设置分组详情态：允许上传 + 高级设置折叠
 * （网页独立的加密传输、端口与网络接口）；访问码在分享面板展示。
 *
 * 网页传输总开关已迁至传输方式总览分组；两方向开关与面板内启停按钮、发送页菜单勾选双向同步；
 * 加密/密码/端口变更需要重启网页服务，有活跃网页会话时先二次确认；
 * 接口筛选只影响地址展示，不重启服务。
 * 数据经 @Param 绑定父组件 VM，命令直调 VM（View → ViewModel）。
 */

@ComponentV2
export struct WebSettingsSection {
  @Require @Param viewModel: SettingsViewModel
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：弹窗宽度按窗口实际尺寸封顶
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Local private isShowInterfaceSheet: boolean = false
  // 网络接口半屏是否由 overlay 关闭触发：抑制其 onDisappear 的焦点回归
  private suppressSheetFocusReturn: boolean = false
  @Local private sheetInterfaces: Array<NetworkInterface> = []
  // 弹窗内编辑的白/黑名单：黑名单优先，未列出的接口按类型取默认
  @Local private localWhitelist: Array<string> = []
  @Local private localBlacklist: Array<string> = []
  // 高级设置展开状态（加密传输 / 端口 / 网络接口）
  @Local private isAdvancedExpanded: boolean = false
  @Local private pendingPort: string = ''
  // 当前端口输入是否可提交（非空非法时禁用确定并显示行内错误）
  @Local private portInputValid: boolean = true
  // 非空非法时的行内错误文案
  @Local private portErrorText: string = ''
  private activeDialogId: number = -1
  // 网络接口弹层退出确认是否在场：避免多条新请求连续触发时叠加确认框
  private interfaceClosePending: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的弹层
  private overlayCloseCallback: () => void = (): void => {
    this.suppressSheetFocusReturn = this.isShowInterfaceSheet;
    this.requestCloseInterfaceSheet();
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

  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowSize.width,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  // ── 端口弹窗 ──

  private openPortDialog(): void {
    this.pendingPort = String(this.viewModel.webPort);
    this.refreshPortValidity();
    let options: promptAction.CustomDialogOptions = {
      builder: () => {
        this.portDialog();
      },
      onDidDisappear: (): void => {
        this.handleDialogDismissed();
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(options)
      .then((id: number) => {
        this.activeDialogId = id;
      })
      .catch(() => {
      });
  }

  private showPortError(error: WebPortError): void {
    let message: Resource = error === WebPortError.conflict ?
      $r('app.string.web_port_conflict') : $r('app.string.web_port_invalid');
    this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
    announceResource(this.getUIContext(), message);
  }

  private normalizePendingPort(): string {
    let trimmed: string = this.pendingPort.trim();
    return trimmed.length > 0 ? trimmed : DEFAULT_WEB_PORT.toString();
  }

  private refreshPortValidity(): void {
    let previousError: string = this.portErrorText;
    let error: WebPortError = this.viewModel.validateWebPortValue(this.normalizePendingPort());
    this.portInputValid = error === WebPortError.none;
    if (error === WebPortError.none) {
      this.portErrorText = '';
    } else if (error === WebPortError.conflict) {
      this.portErrorText = getStringSync(this.getUIContext(), $r('app.string.web_port_conflict'));
    } else {
      this.portErrorText = getStringSync(this.getUIContext(), $r('app.string.web_port_invalid'));
    }
    if (this.portErrorText.length > 0 && this.portErrorText !== previousError) {
      announceForAccessibility(this.portErrorText);
    }
  }

  @Builder
  portDialog() {
    // 自带 buttons 点击后会自动关闭弹窗：非空非法时禁用确定并显示行内错误，保持弹窗打开
    CustomContentDialogV2({
      primaryTitle: $r('app.string.web_port_label'),
      contentBuilder: () => {
        this.portContent();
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
          enabled: this.portInputValid,
          action: () => {
            let raw: string = this.normalizePendingPort();
            this.closeActiveDialog();
            if (!this.viewModel.setWebPortValue(raw)) {
              this.showPortError(WebPortError.invalid);
            }
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.STANDARD, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  @Builder
  portContent() {
    Column({ space: DesignTokens.space.xxs }) {
      TextInput({ placeholder: DEFAULT_WEB_PORT.toString(), text: this.pendingPort })
        .type(InputType.Number)
        .borderRadius(DesignTokens.radius.max)
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .defaultFocus(true)
        .accessibilityText($r('app.string.web_port_label'))
        .accessibilityDescription(this.portErrorText.length > 0 ? this.portErrorText : '')
        .id('settings_web_port_input')
        .onChange((value: string) => {
          this.pendingPort = value;
          this.refreshPortValidity();
        })

      if (this.portErrorText.length > 0) {
        Text(this.portErrorText)
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.danger_text'))
          .width('100%')
          .id('settings_web_port_error')
      }
    }
    .width('100%')
  }

  private handleDialogDismissed(): void {
    if (this.activeDialogId >= 0) {
      this.activeDialogId = -1;
      requestFocusAfterLayout(this, 'settings_web_port_entry', 150);
    }
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (restoreFocus) {
        requestFocusAfterLayout(this, 'settings_web_port_entry', 150);
      }
    }
  }

  /** 请求关闭网络接口弹层：无未保存修改直接关闭；有修改走既有丢弃确认。 */
  private requestCloseInterfaceSheet(): void {
    if (!this.isShowInterfaceSheet || this.interfaceClosePending) {
      return;
    }
    if (!this.hasUnsavedInterfaceChanges()) {
      this.isShowInterfaceSheet = false;
      return;
    }
    this.interfaceClosePending = true;
    this.confirmDiscardInterfaceChanges((): void => {
      this.interfaceClosePending = false;
      this.isShowInterfaceSheet = false;
    }, (): void => {
      this.interfaceClosePending = false;
      this.suppressSheetFocusReturn = false;
    });
  }

  /** 未保存修改的丢弃确认；afterClose 在用户选择丢弃后执行。 */
  private confirmDiscardInterfaceChanges(afterClose: () => void, onCancel: () => void): void {
    this.getUIContext().showAlertDialog({
      message: $r('app.string.unsaved_changes_message'),
      autoCancel: true,
      alignment: DialogAlignment.Bottom,
      cancel: onCancel,
      primaryButton: {
        value: $r('app.string.dialog_cancel'),
        action: onCancel
      },
      secondaryButton: {
        enabled: true,
        defaultFocus: true,
        style: DialogButtonStyle.HIGHLIGHT,
        value: $r('app.string.discard'),
        action: afterClose
      }
    });
  }

  // ── 网络接口多选弹窗 ──

  // 当前可配置的网页接口：具备可用 IPv4，同一接口多 IP 只保留一行
  private buildSheetInterfaces(): Array<NetworkInterface> {
    let sorted: Array<NetworkInterface> = networkSettingsViewModel.sortInterfaces(
      this.viewModel.getLocalInterfacesList());
    let result: Array<NetworkInterface> = [];
    for (let i = 0; i < sorted.length; i++) {
      if (!isEligibleWebInterface(sorted[i])) {
        continue;
      }
      let exists: boolean = false;
      for (let k = 0; k < result.length; k++) {
        if (result[k].name === sorted[i].name) {
          exists = true;
          break;
        }
      }
      if (!exists) {
        result.push(sorted[i]);
      }
    }
    return result;
  }

  private openInterfaceSheet(): void {
    this.suppressSheetFocusReturn = false;
    // VPN/隧道接口变化不触发系统网络事件：打开前主动枚举一次
    this.viewModel.refreshLocalInterfaces();
    this.sheetInterfaces = this.buildSheetInterfaces();
    this.localWhitelist = this.viewModel.webInterfaceNames.slice();
    this.localBlacklist = this.viewModel.webInterfaceBlacklistNames.slice();
    this.isShowInterfaceSheet = true;
  }

  // 判断接口当前是否启用：黑名单优先，其次白名单，两者都未列出时按类型取默认
  private isInterfaceEnabled(name: string, type: NetworkType): boolean {
    return networkSettingsViewModel.isInterfaceEnabled(name, type, this.localWhitelist, this.localBlacklist);
  }

  // 开关与 LocalSend 同口径：开=从黑名单移除并写白名单；关=从白名单移除并写黑名单
  private setInterfaceEnabled(name: string, enabled: boolean): void {
    if (enabled) {
      this.localBlacklist = networkSettingsViewModel.removeFromList(this.localBlacklist, name);
      if (!networkSettingsViewModel.isInList(name, this.localWhitelist)) {
        this.localWhitelist.push(name);
      }
    } else {
      this.localWhitelist = networkSettingsViewModel.removeFromList(this.localWhitelist, name);
      if (!networkSettingsViewModel.isInList(name, this.localBlacklist)) {
        this.localBlacklist.push(name);
      }
    }
  }

  // 刷新接口列表：保留弹窗内未保存的白/黑名单，新接口按类型取默认
  private refreshWebInterfaces(): void {
    this.viewModel.refreshLocalInterfaces();
    this.sheetInterfaces = this.buildSheetInterfaces();
  }

  private enabledInterfaceCount(): number {
    let count: number = 0;
    for (let i = 0; i < this.sheetInterfaces.length; i++) {
      if (this.isInterfaceEnabled(this.sheetInterfaces[i].name, this.sheetInterfaces[i].type)) {
        count++;
      }
    }
    return count;
  }

  // 按生效状态比较（忽略默认项是否被显式写进白/黑名单）
  private hasUnsavedInterfaceChanges(): boolean {
    for (let i = 0; i < this.sheetInterfaces.length; i++) {
      let netIf = this.sheetInterfaces[i];
      let current: boolean = this.isInterfaceEnabled(netIf.name, netIf.type);
      let saved: boolean = networkSettingsViewModel.isInterfaceEnabled(netIf.name, netIf.type,
        this.viewModel.webInterfaceNames, this.viewModel.webInterfaceBlacklistNames);
      if (current !== saved) {
        return true;
      }
    }
    return false;
  }

  @Builder
  interfaceSheetBuilder() {
    Column() {
      // 接口列表卡片（与 LocalSend 网络接口弹窗同款布局）
      if (this.sheetInterfaces.length === 0) {
        EmptyState({
          mainText: $r('app.string.network_interface_empty'),
          useCard: true
        })
      } else {
        Column() {
          ForEach(this.sheetInterfaces, (netIf: NetworkInterface, index: number) => {
            Column() {
              Row({ space: DesignTokens.space.sm }) {
                // 网络类型图标
                SymbolGlyph(networkTypeSymbol(netIf.type))
                  .accessibilityLevel('no')
                  .fontSize(DesignTokens.size.iconSm)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([$r('app.color.text_primary')])

                // 接口名 + IP 地址 + 网络类型标签
                Column({ space: 2 }) {
                  Text(netIf.name.length > 0 ? netIf.name : netIf.ip)
                    .fontSize(DesignTokens.regularFont.bodyM)
                    .fontColor($r('app.color.text_primary'))
                    .fontWeight(FontWeight.Medium)

                  if (netIf.name.length > 0) {
                    Text(netIf.ip)
                      .fontSize(DesignTokens.regularFont.captionM)
                      .fontColor($r('app.color.text_secondary'))
                  }

                  Row({ space: DesignTokens.space.xxs }) {
                    Text(networkTypeLabel(netIf.type))
                      .fontSize(DesignTokens.regularFont.captionM)
                      .fontColor($r('app.color.text_tertiary'))

                    // 默认网络徽标只对启用的接口展示，与开关状态保持同口径
                    if (netIf.isDefault && this.isInterfaceEnabled(netIf.name, netIf.type)) {
                      Text($r('app.string.network_default_indicator'))
                        .fontSize(DesignTokens.regularFont.captionM)
                        .fontColor($r('app.color.brand_text'))
                    }
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Toggle({ type: ToggleType.Switch, isOn: this.isInterfaceEnabled(netIf.name, netIf.type) })
                  .responseRegion({
                    x: -8,
                    y: -14,
                    width: 52,
                    height: DesignTokens.size.thumbSm
                  })
                  .onChange((isOn: boolean) => {
                    this.setInterfaceEnabled(netIf.name, isOn);
                  })
                  .id('settings_web_interface_toggle_' + index)
              }
              .width('100%')
              .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
              .constraintSize({ minHeight: DesignTokens.size.thumbSm })
              .alignItems(VerticalAlign.Center)
              .accessibilityGroup(true, {
                stateControllerId: 'settings_web_interface_toggle_' + index,
                actionControllerId: 'settings_web_interface_toggle_' + index
              })

              if (index < this.sheetInterfaces.length - 1) {
                Divider().color($r('app.color.border_light'))
              }
            }
            .width('100%')
          }, (netIf: NetworkInterface) => netIf.name + netIf.ip)
        }
        .width('100%')
        .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
        .backgroundColor($r('app.color.card_background'))
        .borderRadius(DesignTokens.radius.lg)
        .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
      }

      // 底部操作区：次要操作「刷新」与主操作「保存」并排胶囊按钮
      Row({ space: DesignTokens.space.sm }) {
        Button($r('app.string.refresh'))
          .layoutWeight(1)
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .type(ButtonType.Normal)
          .accessibilityText($r('app.string.refresh'))
          .fontColor($r('app.color.brand_text'))
          .backgroundColor($r('app.color.brand_soft_bg'))
          .borderRadius(DesignTokens.radius.max)
          .onClick(() => {
            this.refreshWebInterfaces();
          })
          .id('settings_web_interface_refresh_btn')

        Button($r('app.string.save'))
          .layoutWeight(1)
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .type(ButtonType.Normal)
          .accessibilityText($r('app.string.save'))
          .backgroundColor($r('app.color.brand_solid'))
          .fontColor($r('app.color.text_on_color'))
          .borderRadius(DesignTokens.radius.max)
          .onClick(() => {
            if (this.sheetInterfaces.length > 0 && this.enabledInterfaceCount() === 0) {
              this.getUIContext().getPromptAction().showToast({
                message: $r('app.string.web_interface_none'),
                duration: 2000
              });
              announceResource(this.getUIContext(), $r('app.string.web_interface_none'));
              return;
            }
            this.viewModel.setWebInterfacesValue(this.localWhitelist, this.localBlacklist);
            this.isShowInterfaceSheet = false;
          })
          .id('settings_web_interface_save_btn')
      }
      .width('100%')
      .margin({ top: DesignTokens.space.md })
    }
    .width('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
  }

  // ── 行内展示文案 ──

  private portDescText(): ResourceStr {
    if (!this.viewModel.webPortFallback || this.viewModel.webActualPort <= 0) {
      return $r('app.string.web_port_desc');
    }
    return getStringSync(this.getUIContext(), $r('app.string.web_port_fallback_value'))
      .replace('%d', String(this.viewModel.webActualPort))
      .replace('%d', String(this.viewModel.webPort));
  }

  build() {
    Column() {
      // 卡片（标题由设置分组统一渲染）
      Column() {
        // 允许对方上传：网页传输分组仅在总开关开启时显示，开关无需再按总开关置灰
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.web_receive_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_primary'))
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          Toggle({ type: ToggleType.Switch, isOn: this.viewModel.webReceiveAllowed })
            .responseRegion({
              x: -8,
              y: -14,
              width: 52,
              height: DesignTokens.size.thumbSm
            })
            .onChange((isOn: boolean) => {
              this.viewModel.setWebReceiveAllowedValue(isOn);
            })
            .id('settings_web_receive_toggle')
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true, {
          stateControllerId: 'settings_web_receive_toggle',
          actionControllerId: 'settings_web_receive_toggle'
        })

        Divider().color($r('app.color.border_light'))

        // 高级设置（可展开列表：点击标题行展开/收起）
        Row() {
          Text($r('app.string.advanced_settings_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          // 复用同一向右箭头并旋转 90°，避免不同符号字形大小不一致
          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
            .rotate({ angle: this.isAdvancedExpanded ? 90 : 0 })
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityStateDescription(this.isAdvancedExpanded ?
          $r('app.string.a11y_expanded') : $r('app.string.a11y_collapsed'))
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_web_advanced_entry', (): void => {
            this.getUIContext().animateTo({ duration: 300, curve: Curve.FastOutSlowIn }, () => {
              this.isAdvancedExpanded = !this.isAdvancedExpanded;
            });
          });
        })
        .onClick(() => {
          this.getUIContext().animateTo({ duration: 300, curve: Curve.FastOutSlowIn }, () => {
            this.isAdvancedExpanded = !this.isAdvancedExpanded;
          });
        })
        .focusable(true)
        .id('settings_web_advanced_entry')

        if (this.isAdvancedExpanded) {
          Divider().color($r('app.color.border_light'))

          // 加密传输：独立于 LocalSend 的加密传输
          Row() {
            Text($r('app.string.web_https_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)

            Toggle({ type: ToggleType.Switch, isOn: this.viewModel.webHttpsEnabled })
              .responseRegion({
                x: -8,
                y: -14,
                width: 52,
                height: DesignTokens.size.thumbSm
              })
              .onChange((isOn: boolean) => {
                this.viewModel.setWebHttpsEnabledValue(isOn);
              })
              .id('settings_web_https_toggle')
          }
          .width('100%')
          .padding({
            left: DesignTokens.space.md,
            top: DesignTokens.space.tiny,
            bottom: DesignTokens.space.tiny
          })
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true, {
            stateControllerId: 'settings_web_https_toggle',
            actionControllerId: 'settings_web_https_toggle'
          })

          Divider().color($r('app.color.border_light'))

          // 端口：默认 53310，可自定义；被占用时回退临时端口并提示
          // 整行入口与行内帮助图标动作不同，需保留独立焦点
          // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
          Row() {
            Row({ space: DesignTokens.space.xxs }) {
              Text($r('app.string.web_port_label'))
                .fontSize(DesignTokens.regularFont.bodyM)
                .fontColor($r('app.color.text_primary'))

              OptionHelpIcon({ text: this.portDescText() })
            }
            .layoutWeight(1)
            .alignItems(VerticalAlign.Center)

            Row({ space: DesignTokens.space.xxs }) {
              Text(String(this.viewModel.webPort))
                .fontSize(DesignTokens.regularFont.bodyM)
                .fontColor($r('app.color.text_tertiary'))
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
          .padding({
            left: DesignTokens.space.md,
            top: DesignTokens.space.tiny,
            bottom: DesignTokens.space.tiny
          })
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'settings_web_port_entry', (): void => {
              this.openPortDialog();
            }, false);
          })
          .onClick(() => {
            this.openPortDialog();
          })
          .focusable(true)
          .tabStop(true)
          .id('settings_web_port_entry')

          Divider().color($r('app.color.border_light'))

          // 网络接口：多选，只影响地址展示（说明在弹层标题副标题内展示）
          Row() {
            Text($r('app.string.web_interface_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.size.iconMd)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_secondary')])
          }
          .width('100%')
          .padding({
            left: DesignTokens.space.md,
            top: DesignTokens.space.tiny,
            bottom: DesignTokens.space.tiny
          })
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'settings_web_interface_entry', (): void => {
              this.openInterfaceSheet();
            });
          })
          .onClick(() => {
            this.openInterfaceSheet();
          })
          .focusable(true)
          .id('settings_web_interface_entry')
        }
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
    .bindSheet($$this.isShowInterfaceSheet, this.interfaceSheetBuilder(), {
      // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 避免内容少时弹层过矮
      height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
        SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
      width: this.sheetLayout().width,
      preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
      blurStyle: BlurStyle.Regular,
      title: {
        title: $r('app.string.web_interface_label'),
        subtitle: $r('app.string.web_interface_desc')
      },
      showClose: true,
      // 注册 onWillDismiss 后下拉关闭默认会先回弹再关闭（观感像重新弹出一次）：
      // 需要二次确认时回弹保持面板位置，无需确认时直接关闭
      onWillSpringBackWhenDismiss: (springBackAction: SpringBackAction) => {
        if (this.hasUnsavedInterfaceChanges()) {
          springBackAction.springBack();
        }
      },
      onWillDismiss: (dismissSheetAction: DismissSheetAction) => {
        if (this.hasUnsavedInterfaceChanges()) {
          // 有未保存修改时，弹窗确认是否丢弃；取消则面板保持打开
          this.confirmDiscardInterfaceChanges((): void => {
            dismissSheetAction.dismiss();
          }, (): void => {
          });
        } else {
          dismissSheetAction.dismiss();
        }
      },
      onDisappear: (): void => {
        if (this.suppressSheetFocusReturn) {
          this.suppressSheetFocusReturn = false;
          return;
        }
        requestFocusAfterLayout(this, 'settings_web_interface_entry', 150);
      }
    })
  }
}
