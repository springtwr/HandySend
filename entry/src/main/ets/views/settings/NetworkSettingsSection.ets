import { deviceInfo } from '@kit.BasicServicesKit';
import {
  DesignTokens
} from '../../common/DesignTokens';
import { getPageMargin } from '../../common/Breakpoints';
import { EmptyState } from '../../components/EmptyState';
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
  NetworkInterface, NetworkType
} from '../../viewmodel/SettingsViewModel';
import { getLogger } from '../../utils/Logger';
import { LogDomains } from '../../common/LogDomains';
import { networkTypeLabel, networkTypeSymbol } from '../../utils/NetworkPresentation';
import { networkSettingsViewModel } from '../../viewmodel/NetworkSettingsViewModel';
import { DEFAULT_PORT, DEFAULT_MULTICAST_GROUP, DEFAULT_DISCOVERY_TIMEOUT } from '../../model/SettingsDefaults';
import { isValidMulticastGroup } from '../../utils/IPValidator';
import { ReceiveSettingsSection } from './ReceiveSettingsSection';
import {
  AlertDialogV2,
  CustomContentDialogV2,
  AdvancedDialogV2Button,
  promptAction,
  uiObserver,
  window
} from '@kit.ArkUI';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { OptionHelpIcon } from '../../components/settings/OptionHelpIcon';
import { NoticeBanner, NoticeBannerTone, endNoticeEpisode } from '../../components/NoticeBanner';
import {
  a11yFocusBoxStyle,
  announceForAccessibility,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

const logger = getLogger(LogDomains.NETWORK, 'HandySend:NetworkSettings', '网络设置');

// LocalSend 协议设置分组（单卡片详情态）：服务器状态 → 自动确认请求 → 接收 PIN 码 →
// 高级设置折叠（加密传输/创建校验和/端口/组播组/发现超时/网络接口）。
// LocalSend 总开关已迁至传输方式总览分组；网络警告横幅仍位于本卡片上方。
// 接口排序/比较、白名单编辑、脏状态检测等业务逻辑已下沉至 networkSettingsViewModel。

@ComponentV2
export struct NetworkSettingsSection {
  // 系统宽度断点（随窗口尺寸变化自动刷新，半屏弹窗宽度断点化用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：弹窗宽度按窗口实际尺寸封顶
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param viewModel: SettingsViewModel
  // 壳层待生效卡片触发的重启：与本地服务器操作共用加载态，避免状态行短暂闪成离线
  @Param externalRestarting: boolean = false
  @Local isRestarting: boolean = false
  @Local isShowNetworkInterfaceSheet: boolean = false
  // 网络接口半屏是否由 overlay 关闭触发：抑制其 onDisappear 的焦点回归
  private suppressSheetFocusReturn: boolean = false
  @Local localWhitelist: Array<string> = []
  @Local localBlacklist: Array<string> = []
  @Local localInterfaces: Array<NetworkInterface> = []
  // 高级设置展开状态（可展开列表：点击标题行展开/收起）
  @Local isAdvancedExpanded: boolean = false
  // 通用输入弹窗（B 类 CustomContentDialogV2）状态
  @Local inputDialogTitle: string = ''
  @Local inputDialogValue: string = ''
  // 输入框空态占位提示（显示对应设置项的默认值）
  @Local inputDialogPlaceholder: string = ''
  // 当前输入是否可提交（非空非法时禁用确定并显示行内错误）
  @Local inputDialogValid: boolean = true
  // 非空非法时的行内错误资源（空串表示合法）
  @Local inputDialogError: ResourceStr = ''
  // 通用输入校验与提交回调（打开时暂存）
  private inputDialogValidate: (value: string) => ResourceStr = (_value: string): ResourceStr => '';
  private inputDialogApply: (value: string) => void = (_value: string): void => {
  };
  // 当前打开的弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // 弹窗关闭后焦点回归的入口节点 id
  private dialogReturnFocusId: string = ''
  // 网络接口弹层退出确认是否在场：避免多条新请求连续触发时叠加确认框
  private networkInterfaceClosePending: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的弹层
  private overlayCloseCallback: () => void = (): void => {
    this.suppressSheetFocusReturn = this.isShowNetworkInterfaceSheet;
    this.requestCloseNetworkInterfaceSheet();
    this.closeActiveDialog(false);
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
    this.syncNetworkWarningEpisode();
  }

  @Monitor('viewModel.noWifiWarning', 'viewModel.allInterfacesDisabled', 'viewModel.serverReady')
  onNetworkWarningStateChange(): void {
    this.syncNetworkWarningEpisode();
  }

  // 当前网络警告 episode key（无警告时返回空串）
  private currentNetworkWarningKey(): string {
    if (this.viewModel.noWifiWarning && this.viewModel.serverReady) {
      return 'network_no_wifi';
    }
    if (this.viewModel.allInterfacesDisabled && this.viewModel.serverReady) {
      return 'network_all_interfaces_disabled';
    }
    return '';
  }

  // 按当前有效展示 key 结束非当前共享 episode（含页面关闭期间发生切换后的首次挂载）
  private syncNetworkWarningEpisode(): void {
    let currentKey: string = this.currentNetworkWarningKey();
    if (currentKey !== 'network_no_wifi') {
      endNoticeEpisode('network_no_wifi');
    }
    if (currentKey !== 'network_all_interfaces_disabled') {
      endNoticeEpisode('network_all_interfaces_disabled');
    }
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    unsubscribeOverlayClose(this.overlayCloseCallback);
  }

  /**
   * 请求关闭网络接口弹层：无未保存修改直接关闭；有修改走既有丢弃确认。
   * 取消确认时弹层保持打开，待用户后续自行关闭。
   */
  private requestCloseNetworkInterfaceSheet(): void {
    if (!this.isShowNetworkInterfaceSheet || this.networkInterfaceClosePending) {
      return;
    }
    if (!this.hasUnsavedChanges()) {
      this.isShowNetworkInterfaceSheet = false;
      return;
    }
    this.networkInterfaceClosePending = true;
    this.confirmDiscardNetworkChanges((): void => {
      this.networkInterfaceClosePending = false;
      this.isShowNetworkInterfaceSheet = false;
    }, (): void => {
      this.networkInterfaceClosePending = false;
      this.suppressSheetFocusReturn = false;
    });
  }

  /** 未保存修改的丢弃确认；afterClose 在用户选择丢弃后执行。 */
  private confirmDiscardNetworkChanges(afterClose: () => void, onCancel: () => void): void {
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

  // 监听接口列表版本变化，弹窗开着时自动刷新。
  // 仅在接口数据实际变化时刷新，避免 notifyChange 触发的 interfaceListVersion 递增
  // （可能源于设备发现、传输进度等与接口无关的变化）导致无意义重刷。
  @Monitor('viewModel.interfaceListVersion')
  onInterfaceListVersionChange(): void {
    if (this.isShowNetworkInterfaceSheet) {
      let currentInterfaces = networkSettingsViewModel.sortInterfaces(this.viewModel.getLocalInterfacesList());
      if (!this.interfacesEqual(this.localInterfaces, currentInterfaces)) {
        this.applySheetInterfaces(currentInterfaces);
      }
    }
  }

  // 比较两组接口是否相同（按排序后顺序逐项比较 name+ip+type+isDefault）
  private interfacesEqual(a: Array<NetworkInterface>, b: Array<NetworkInterface>): boolean {
    return networkSettingsViewModel.interfacesEqual(a, b);
  }

  // 刷新弹窗中的接口列表：重新枚举接口 + 处理新接口默认 Toggle 状态。
  // 注意：不清理消失接口——保留在白/黑名单中，接口回来时自动恢复状态；
  // hasUnsavedChanges 的 activeListsEqual 只比较活跃接口，不会因消失接口误报。
  private refreshSheetInterfaces(): void {
    // 重新枚举接口（VPN/隧道接口变化不触发系统网络事件，
    // 需要用户点击刷新按钮才能捕获）。
    this.viewModel.refreshLocalInterfaces();
    let newInterfaces = networkSettingsViewModel.sortInterfaces(this.viewModel.getLocalInterfacesList());
    this.applySheetInterfaces(newInterfaces);
  }

  // 将排序后的接口列表应用到弹窗状态。
  // 新出现的接口不写入白/黑名单：未列出即按类型取默认状态，无需替用户改配置。
  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowSize.width,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  private applySheetInterfaces(newInterfaces: Array<NetworkInterface>): void {
    logger.debug('刷新后接口：[' +
      newInterfaces.map((i: NetworkInterface) => i.name + '(' + i.ip + ')').join(', ') + ']');

    this.localInterfaces = newInterfaces;
    logger.debug('白名单：[' + this.localWhitelist.join(', ') + '] 黑名单：[' +
      this.localBlacklist.join(', ') + ']');
  }

  private showEncryptionNotice(): void {
    this.dialogReturnFocusId = 'settings_encryption_entry';
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.encryptionNoticeDialog();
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

  // ── DialogV2 弹窗：加密传输关闭确认（A 类 AlertDialogV2） ──

  @Builder
  encryptionNoticeDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.encryption_notice_title'),
      content: $r('app.string.encryption_notice_message'),
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.closeActiveDialog();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          this.viewModel.setEncryptionEnabled(false);
          this.closeActiveDialog();
        }
      })
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  // ── DialogV2 弹窗：通用输入（B 类 CustomContentDialogV2） ──

  private openInputDialog(title: ResourceStr, defaultValue: string, placeholder: string,
    validate: (value: string) => ResourceStr, apply: (value: string) => void): void {
    // 将 Resource 标题解析为字符串（CustomContentDialogV2 primaryTitle 支持 ResourceStr，直接透传）
    this.inputDialogTitle = typeof title === 'string' ? title : this.resolveTitleString(title);
    this.inputDialogValue = defaultValue;
    this.inputDialogPlaceholder = placeholder;
    this.inputDialogValidate = validate;
    this.inputDialogApply = apply;
    this.refreshInputDialogValidity(defaultValue);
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

  private handleDialogDismissed(): void {
    if (this.activeDialogId >= 0) {
      this.activeDialogId = -1;
      if (this.dialogReturnFocusId.length > 0) {
        requestFocusAfterLayout(this, this.dialogReturnFocusId, 150);
      }
      this.dialogReturnFocusId = '';
    }
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (restoreFocus && this.dialogReturnFocusId.length > 0) {
        requestFocusAfterLayout(this, this.dialogReturnFocusId, 150);
      }
      this.dialogReturnFocusId = '';
    }
  }

  private refreshInputDialogValidity(value: string): void {
    let previousError: string = this.inputDialogErrorText();
    let error: ResourceStr = this.inputDialogValidate(value);
    this.inputDialogError = error;
    // 合法时返回空串（string），非法时返回 Resource：与文案解析是否成功解耦
    this.inputDialogValid = typeof error === 'string';
    let nextError: string = this.inputDialogErrorText();
    if (nextError.length > 0 && nextError !== previousError) {
      announceForAccessibility(nextError);
    }
  }

  @Builder
  inputDialog() {
    // 自带 buttons 点击后会自动关闭弹窗：非空非法时禁用确定并显示行内错误，保持弹窗打开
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
          enabled: this.inputDialogValid,
          action: () => {
            this.inputDialogApply(this.inputDialogValue);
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

  /** 输入校验错误文案：把 ResourceStr 解析为字符串，供无障碍说明使用。 */
  private inputDialogErrorText(): string {
    if (this.inputDialogValid) {
      return '';
    }
    let value: ResourceStr = this.inputDialogError;
    if (typeof value === 'string') {
      return value;
    }
    return this.resolveTitleString(value);
  }

  @Builder
  inputDialogContent() {
    Column({ space: DesignTokens.space.xxs }) {
      TextInput({ placeholder: this.inputDialogPlaceholder, text: this.inputDialogValue })
        .borderRadius(DesignTokens.radius.max)
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .defaultFocus(true)
        .accessibilityText(this.inputDialogTitle)
        .accessibilityDescription(this.inputDialogErrorText())
        .id('settings_input_dialog_input')
        .onChange((value: string) => {
          this.inputDialogValue = value;
          this.refreshInputDialogValidity(value);
        })

      if (!this.inputDialogValid) {
        Text(this.inputDialogError)
          .fontSize(DesignTokens.font.bodyS)
          .fontColor($r('app.color.danger_text'))
          .width('100%')
          .id('settings_input_dialog_error')
      }
    }
    .width('100%')
  }

  private validatePortInput(value: string): ResourceStr {
    let trimmed: string = value.trim();
    let raw: string = trimmed.length > 0 ? trimmed : DEFAULT_PORT.toString();
    let p: number = Number(raw);
    if (!Number.isInteger(p) || p <= 0 || p > 65535) {
      return $r('app.string.port_invalid');
    }
    return '';
  }

  private validateMulticastInput(value: string): ResourceStr {
    let trimmed: string = value.trim();
    let raw: string = trimmed.length > 0 ? trimmed : DEFAULT_MULTICAST_GROUP;
    return isValidMulticastGroup(raw) ? '' : $r('app.string.multicast_group_invalid');
  }

  private validateDiscoveryTimeoutInput(value: string): ResourceStr {
    let trimmed: string = value.trim();
    let raw: string = trimmed.length > 0 ? trimmed : DEFAULT_DISCOVERY_TIMEOUT.toString();
    let t: number = Number(raw);
    if (!Number.isInteger(t) || t <= 0) {
      return $r('app.string.discovery_timeout_invalid');
    }
    return '';
  }

  // 运行异步服务器操作，附带至少 800ms 的加载动画
  private runServerAction(action: () => Promise<string | void>): void {
    this.isRestarting = true;
    let startTime = Date.now();
    action().then(() => {
      let remaining = 800 - (Date.now() - startTime);
      if (remaining > 0) {
        setTimeout(() => {
          this.isRestarting = false;
        }, remaining);
      } else {
        this.isRestarting = false;
      }
    }).catch(() => {
      this.isRestarting = false;
    });
  }

  /** 服务器操作进行中（含壳层卡片触发的重启）：状态行显示加载动画并禁用操作按钮。 */
  private serverActionBusy(): boolean {
    return this.isRestarting || this.externalRestarting;
  }

  // 解析逗号分隔文本为字符串数组
  private parseList(text: string): Array<string> {
    return networkSettingsViewModel.parseList(text);
  }

  // 检查弹窗内容是否有未保存的修改（业务逻辑在 NetworkSettingsViewModel）
  private hasUnsavedChanges(): boolean {
    return networkSettingsViewModel.hasUnsavedChanges(this.viewModel.networkWhitelist,
      this.viewModel.networkBlacklist, this.localWhitelist, this.localBlacklist, this.localInterfaces);
  }

  // 判断接口是否启用（开关状态）：黑名单优先，其次白名单，两者都未列出时按类型取默认
  private isInterfaceEnabled(name: string, type: NetworkType): boolean {
    return networkSettingsViewModel.isInterfaceEnabled(name, type, this.localWhitelist, this.localBlacklist);
  }

  // 判断接口名是否存在于指定列表
  private isInList(name: string, list: Array<string>): boolean {
    return networkSettingsViewModel.isInList(name, list);
  }

  // 从数组中移除指定元素
  private removeFromList(list: Array<string>, item: string): Array<string> {
    return networkSettingsViewModel.removeFromList(list, item);
  }

  // 判断接口列表是否为空（无接口或仅有 0.0.0.0）
  private isInterfaceListEmpty(): boolean {
    return networkSettingsViewModel.isInterfaceListEmpty(this.localInterfaces);
  }

  // 网络接口半屏弹窗：接口列表卡片 + Toggle 开关 + 底部刷新/保存操作
  @Builder
  networkInterfaceSheetBuilder(): void {
    Column() {
      // 接口列表卡片
      if (this.isInterfaceListEmpty()) {
        // 空状态：与接口条目并列的列表行级空态，套用同款卡片
        EmptyState({
          mainText: $r('app.string.network_interface_empty'),
          useCard: true
        })
      } else {
        Column() {
          ForEach(this.localInterfaces, (netIf: NetworkInterface, index: number) => {
            Column() {
              Row({ space: DesignTokens.space.sm }) {
                // 网络类型图标
                SymbolGlyph(networkTypeSymbol(netIf.type))
                  .accessibilityLevel('no')
                  .fontSize(DesignTokens.size.iconSm)
                  .fontColor([$r('app.color.text_primary')])

                // 接口名 + IP 地址 + 网络类型标签
                Column({ space: 2 }) {
                  Text(netIf.name.length > 0 ? netIf.name : netIf.ip)
                    .fontSize(DesignTokens.font.bodyM)
                    .fontColor($r('app.color.text_primary'))
                    .fontWeight(FontWeight.Medium)

                  if (netIf.name.length > 0) {
                    Text(netIf.ip)
                      .fontSize(DesignTokens.font.captionM)
                      .fontColor($r('app.color.text_secondary'))
                  }

                  Row({ space: DesignTokens.space.xxs }) {
                    Text(networkTypeLabel(netIf.type))
                      .fontSize(DesignTokens.font.captionM)
                      .fontColor($r('app.color.text_tertiary'))

                    // 默认网络徽标只对启用的接口展示：未启用的接口不参与扫描与传输，
                    // 标出系统默认路由只会与关闭状态的开关相互矛盾
                    if (netIf.isDefault && this.isInterfaceEnabled(netIf.name, netIf.type)) {
                      Text($r('app.string.network_default_indicator'))
                        .fontSize(DesignTokens.font.captionM)
                        .fontColor($r('app.color.brand_text'))
                    }
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                // Toggle 开关：开=允许扫描（白名单，或按类型默认放行），关=不扫描（黑名单）
                // 每个接口独立控制
                Toggle({ type: ToggleType.Switch, isOn: this.isInterfaceEnabled(netIf.name, netIf.type) })
                  .responseRegion({
                    x: -8,
                    y: -14,
                    width: 52,
                    height: DesignTokens.size.thumbSm
                  })
                  .onChange((isOn: boolean) => {
                    let name = netIf.name;
                    logger.debug('网络接口 ' + name + (isOn ? ' 加入白名单' : ' 移入黑名单'));
                    if (isOn) {
                      // 打开：从黑名单移到白名单
                      this.localBlacklist = this.removeFromList(this.localBlacklist, name);
                      if (!this.isInList(name, this.localWhitelist)) {
                        this.localWhitelist.push(name);
                      }
                    } else {
                      // 关闭：从白名单移到黑名单
                      this.localWhitelist = this.removeFromList(this.localWhitelist, name);
                      if (!this.isInList(name, this.localBlacklist)) {
                        this.localBlacklist.push(name);
                      }
                    }
                    logger.debug('白名单：[' + this.localWhitelist.join(', ') + '] 黑名单：[' +
                      this.localBlacklist.join(', ') + ']');
                  })
                  .id('settings_interface_toggle_' + index)
              }
              .width('100%')
              .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
              .constraintSize({ minHeight: DesignTokens.size.thumbSm })
              .alignItems(VerticalAlign.Center)
              .accessibilityGroup(true, {
                stateControllerId: 'settings_interface_toggle_' + index,
                actionControllerId: 'settings_interface_toggle_' + index
              })

              if (index < this.localInterfaces.length - 1) {
                Divider().color($r('app.color.border_light'))
              }
            }
            .width('100%')
          }, (netIf: NetworkInterface) => netIf.ip + netIf.name)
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
          .labelStyle({ maxLines: 2 })
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .type(ButtonType.Normal)
          .accessibilityText($r('app.string.refresh'))
          .fontSize(DesignTokens.font.bodyM)
          .fontColor($r('app.color.brand_text'))
          .backgroundColor($r('app.color.brand_soft_bg'))
          .borderRadius(DesignTokens.radius.max)
          .onClick(() => {
            logger.debug('手动刷新接口列表');
            this.refreshSheetInterfaces();
          })
          .id('settings_interface_refresh_btn')

        Button($r('app.string.save'))
          .layoutWeight(1)
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .labelStyle({ maxLines: 2 })
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .type(ButtonType.Normal)
          .accessibilityText($r('app.string.save'))
          .fontSize(DesignTokens.font.bodyM)
          .backgroundColor($r('app.color.brand_solid'))
          .fontColor($r('app.color.text_on_color'))
          .borderRadius(DesignTokens.radius.max)
          .onClick(() => {
            // 白名单/黑名单存储接口名（如 wlan0,eth0），而非精确 IP
            // 保存后自动重启 discovery，无需手动重启服务器
            logger.debug(
              '白名单：[' + this.localWhitelist.join(', ') + '] 黑名单：[' + this.localBlacklist.join(', ') + ']');
            this.viewModel.saveNetworkListsAndApply(this.localWhitelist.join(','), this.localBlacklist.join(','));
            this.isShowNetworkInterfaceSheet = false;
          })
          .id('settings_interface_save_btn')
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

  /** 高级设置展开/收起（点击与键盘确认共用）。 */
  private toggleAdvancedExpanded(): void {
    this.getUIContext().animateTo({ duration: 300, curve: Curve.FastOutSlowIn }, () => {
      this.isAdvancedExpanded = !this.isAdvancedExpanded;
    });
  }

  /** 加密传输入口：当前开启先提示确认，关闭时直接开启。 */
  private activateEncryptionEntry(): void {
    if (this.viewModel.encryptedTransfer) {
      // 当前开启：关闭前显示确认
      this.showEncryptionNotice();
    } else {
      // 当前关闭：直接打开
      this.viewModel.setEncryptionEnabled(true);
    }
  }

  private openPortInputDialog(): void {
    this.dialogReturnFocusId = 'settings_port_entry';
    this.openInputDialog($r('app.string.port_label'), this.viewModel.port.toString(), DEFAULT_PORT.toString(),
      (value: string): ResourceStr => this.validatePortInput(value),
      (value: string): void => {
        let trimmed: string = value.trim();
        let raw: string = trimmed.length > 0 ? trimmed : DEFAULT_PORT.toString();
        this.viewModel.setPortValue(raw);
      });
  }

  private openMulticastInputDialog(): void {
    this.dialogReturnFocusId = 'settings_multicast_entry';
    this.openInputDialog($r('app.string.multicast_group_label'), this.viewModel.multicastGroup,
      DEFAULT_MULTICAST_GROUP, (value: string): ResourceStr => this.validateMulticastInput(value),
      (value: string): void => {
        let trimmed: string = value.trim();
        let raw: string = trimmed.length > 0 ? trimmed : DEFAULT_MULTICAST_GROUP;
        this.viewModel.setMulticastGroupValue(raw);
      });
  }

  private openDiscoveryTimeoutInputDialog(): void {
    this.dialogReturnFocusId = 'settings_discovery_timeout_entry';
    this.openInputDialog($r('app.string.discovery_timeout_label'), this.viewModel.discoveryTimeout.toString(),
      DEFAULT_DISCOVERY_TIMEOUT.toString(),
      (value: string): ResourceStr => this.validateDiscoveryTimeoutInput(value),
      (value: string): void => {
        let trimmed: string = value.trim();
        let raw: string = trimmed.length > 0 ? trimmed : DEFAULT_DISCOVERY_TIMEOUT.toString();
        this.viewModel.setDiscoveryTimeoutValue(raw);
      });
  }

  private openNetworkInterfaceSheet(): void {
    this.suppressSheetFocusReturn = false;
    // 打开弹窗前刷新接口列表——VPN/隧道等接口变化不会触发系统网络事件，
    // 必须在用户查看时主动枚举才能保证列表最新
    this.viewModel.refreshLocalInterfaces();
    // 将本地临时状态初始化为当前保存值
    this.localInterfaces = networkSettingsViewModel.sortInterfaces(this.viewModel.getLocalInterfacesList());
    let savedWhitelist: Array<string> = this.parseList(this.viewModel.networkWhitelist);
    let savedBlacklist: Array<string> = this.parseList(this.viewModel.networkBlacklist);
    logger.debug('接口：[' +
      this.localInterfaces.map((i: NetworkInterface) => i.name + '(' + i.ip + ')').join(', ') + ']');
    logger.debug(
      '存储白名单：[' + savedWhitelist.join(', ') + '] 黑名单：[' + savedBlacklist.join(', ') +
        ']');
    // 恢复保存的白/黑名单，再统一调用 applySheetInterfaces 将不在保存值中的活跃接口
    // 按默认规则纳入本地列表（wifi/ethernet → 白名单，其他 → 黑名单，空名接口跳过）。
    // 由此本地列表与 hasUnsavedChanges() 计算的期望状态对称，未做任何修改直接关闭时不再误报。
    this.localWhitelist = savedWhitelist;
    this.localBlacklist = savedBlacklist;
    this.applySheetInterfaces(this.localInterfaces);
    this.isShowNetworkInterfaceSheet = true;
  }

  build() {
    Column() {
      // 网络警告横幅（服务器运行中时显示；LocalSend 总开关关闭时分组已隐藏）
      // 没有网络连接优先级高于接口关闭
      if (this.viewModel.noWifiWarning && this.viewModel.serverReady) {
        NoticeBanner({
          tone: NoticeBannerTone.warning,
          title: $r('app.string.no_wifi_warning'),
          bodyText: $r('app.string.no_wifi_warning_desc'),
          announceOnAppear: true,
          // 与发送页同语义本地网络警告共享 episode key：当前可见页签的横幅只播一次，隐藏页签不播
          announceKey: 'network_no_wifi'
        })
          .margin({ top: DesignTokens.space.md })
      } else if (this.viewModel.allInterfacesDisabled && this.viewModel.serverReady) {
        NoticeBanner({
          tone: NoticeBannerTone.warning,
          title: $r('app.string.all_interfaces_disabled_warning'),
          bodyText: $r('app.string.all_interfaces_disabled_warning_desc'),
          announceOnAppear: true,
          announceKey: 'network_all_interfaces_disabled'
        })
          .margin({ top: DesignTokens.space.md })
      }

      // 卡片（标题由设置分组统一渲染）
      Column() {
        // 服务器状态：运行中 / 离线（LocalSend 总开关关闭时整个分组隐藏，无「已禁用」态）
        Row() {
          Text(this.viewModel.serverReady ?
            $r('app.string.server_status_running') : $r('app.string.server_status_offline'))
            .fontSize(DesignTokens.font.bodyM)
            .fontColor(this.viewModel.serverReady ?
              $r('app.color.success_text') : $r('app.color.text_secondary'))
            .layoutWeight(1)
            .id('settings_server_status')

          Row({ space: DesignTokens.space.tiny }) {
            if (this.serverActionBusy()) {
              LoadingProgress()
                .width(DesignTokens.size.iconXs)
                .height(DesignTokens.size.iconXs)
                .color($r('app.color.text_secondary'))
                .accessibilityText($r('app.string.a11y_loading'))
            }
            if (!this.viewModel.serverReady) {
              Button($r('app.string.start_server'))
                .fontSize(DesignTokens.font.bodyS)
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .labelStyle({ maxLines: 2 })
                .padding({
                  left: DesignTokens.space.tiny,
                  right: DesignTokens.space.tiny,
                  top: DesignTokens.space.xxs,
                  bottom: DesignTokens.space.xxs
                })
                .fontColor($r('app.color.text_on_color'))
                .backgroundColor($r('app.color.brand_solid'))
                .borderRadius(DesignTokens.radius.max)
                .enabled(!this.serverActionBusy())
                .onClick(() => {
                  this.runServerAction(() => this.viewModel.startServer());
                })
                .accessibilityText($r('app.string.start_server'))
                .id('settings_server_start_btn')
            } else {
              Button($r('app.string.restart_server_short'))
                .fontSize(DesignTokens.font.bodyS)
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .labelStyle({ maxLines: 2 })
                .padding({
                  left: DesignTokens.space.tiny,
                  right: DesignTokens.space.tiny,
                  top: DesignTokens.space.xxs,
                  bottom: DesignTokens.space.xxs
                })
                .fontColor($r('app.color.text_on_color'))
                .backgroundColor($r('app.color.brand_solid'))
                .borderRadius(DesignTokens.radius.max)
                .enabled(!this.serverActionBusy())
                .onClick(() => {
                  this.runServerAction(() => this.viewModel.restartServer());
                })
                .accessibilityText($r('app.string.restart_server_short'))
                .id('settings_server_restart_btn')

              Button($r('app.string.stop_server'))
                .fontSize(DesignTokens.font.bodyS)
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .labelStyle({ maxLines: 2 })
                .padding({
                  left: DesignTokens.space.tiny,
                  right: DesignTokens.space.tiny,
                  top: DesignTokens.space.xxs,
                  bottom: DesignTokens.space.xxs
                })
                .fontColor($r('app.color.text_on_color'))
                .backgroundColor($r('app.color.danger_solid'))
                .borderRadius(DesignTokens.radius.max)
                .enabled(!this.serverActionBusy())
                .onClick(() => {
                  this.runServerAction(() => this.viewModel.stopServer());
                })
                .accessibilityText($r('app.string.stop_server'))
                .id('settings_server_stop_btn')
            }
          }
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)

        Divider().color($r('app.color.border_light'))

        // 请求确认（自动确认请求三选一 + 接收 PIN 码）
        ReceiveSettingsSection({ viewModel: this.viewModel })

        Divider().color($r('app.color.border_light'))

        // 高级设置（可展开列表：点击标题行展开/收起）
        Row() {
          Text($r('app.string.advanced_settings_label'))
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          // 复用同一向右箭头并旋转 90°，避免不同符号字形大小不一致
          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.font.subtitleL)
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
          handleKeyboardActivation(event, this, 'settings_advanced_entry', (): void => {
            this.toggleAdvancedExpanded();
          });
        })
        .onClick(() => {
          this.toggleAdvancedExpanded();
        })
        .focusable(true)
        .id('settings_advanced_entry')

        // 高级设置项（展开时显示）
        if (this.isAdvancedExpanded) {
          Divider().color($r('app.color.border_light'))

          // 加密传输（高级设置首项，关闭时保留确认弹窗）
          Row() {
            Text($r('app.string.encrypted_transfer'))
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)

            Toggle({ type: ToggleType.Switch, isOn: this.viewModel.encryptedTransfer })
              .hitTestBehavior(HitTestMode.None)
              .focusable(false)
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
          .accessibilityRole(AccessibilityRoleType.SWITCH)
          .accessibilityStateDescription(this.viewModel.encryptedTransfer ?
            $r('app.string.a11y_state_on') : $r('app.string.a11y_state_off'))
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'settings_encryption_entry', (): void => {
              this.activateEncryptionEntry();
            });
          })
          .onClick(() => {
            this.activateEncryptionEntry();
          })
          .focusable(true)
          .id('settings_encryption_entry')

          Divider().color($r('app.color.border_light'))

          // 创建校验和（发送前计算校验和，创建与校验联动，单一开关）
          Row() {
            Row({ space: DesignTokens.space.xxs }) {
              Text($r('app.string.create_checksums_label'))
                .fontSize(DesignTokens.font.bodyM)
                .fontColor($r('app.color.text_primary'))

              OptionHelpIcon({ text: $r('app.string.checksum_create_desc') })
            }
            .layoutWeight(1)
            .alignItems(VerticalAlign.Center)

            Toggle({ type: ToggleType.Switch, isOn: this.viewModel.createChecksums })
              .responseRegion({
                x: -8,
                y: -14,
                width: 52,
                height: DesignTokens.size.thumbSm
              })
              .onChange((isOn: boolean) => {
                this.viewModel.setChecksumsEnabled(isOn);
              })
              .id('settings_checksums_toggle')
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
            stateControllerId: 'settings_checksums_toggle',
            actionControllerId: 'settings_checksums_toggle'
          })

          Divider().color($r('app.color.border_light'))

          // 端口
          Row() {
            Row({ space: DesignTokens.space.xxs }) {
              Text($r('app.string.port_label'))
                .fontSize(DesignTokens.font.bodyM)
                .fontColor($r('app.color.text_primary'))

              if (this.viewModel.port !== DEFAULT_PORT) {
                OptionHelpIcon({ text: $r('app.string.port_warning') })
              }
            }
            .layoutWeight(1)
            .alignItems(VerticalAlign.Center)

            Text(this.viewModel.port.toString())
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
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
            handleKeyboardActivation(event, this, 'settings_port_entry', (): void => {
              this.openPortInputDialog();
            }, this.viewModel.port === DEFAULT_PORT);
          })
          .onClick(() => {
            this.openPortInputDialog();
          })
          .focusable(true)
          .tabStop(this.viewModel.port !== DEFAULT_PORT)
          .id('settings_port_entry')

          Divider().color($r('app.color.border_light'))

          // 组播组
          Row() {
            Row({ space: DesignTokens.space.xxs }) {
              Text($r('app.string.multicast_group_label'))
                .fontSize(DesignTokens.font.bodyM)
                .fontColor($r('app.color.text_primary'))

              if (this.viewModel.multicastGroup !== DEFAULT_MULTICAST_GROUP) {
                OptionHelpIcon({ text: $r('app.string.multicast_warning') })
              }
            }
            .layoutWeight(1)
            .alignItems(VerticalAlign.Center)

            Text(this.viewModel.multicastGroup)
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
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
            handleKeyboardActivation(event, this, 'settings_multicast_entry', (): void => {
              this.openMulticastInputDialog();
            }, this.viewModel.multicastGroup === DEFAULT_MULTICAST_GROUP);
          })
          .onClick(() => {
            this.openMulticastInputDialog();
          })
          .focusable(true)
          .tabStop(this.viewModel.multicastGroup !== DEFAULT_MULTICAST_GROUP)
          .id('settings_multicast_entry')

          Divider().color($r('app.color.border_light'))

          // 发现超时
          Row() {
            Text($r('app.string.discovery_timeout_label'))
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)

            Text(this.viewModel.discoveryTimeout.toString())
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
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
            handleKeyboardActivation(event, this, 'settings_discovery_timeout_entry', (): void => {
              this.openDiscoveryTimeoutInputDialog();
            });
          })
          .onClick(() => {
            this.openDiscoveryTimeoutInputDialog();
          })
          .focusable(true)
          .id('settings_discovery_timeout_entry')

          Divider().color($r('app.color.border_light'))

          // 网络接口（点击弹出半屏弹窗）
          Row() {
            Text($r('app.string.network_interface_label'))
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.font.subtitleL)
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
            handleKeyboardActivation(event, this, 'settings_network_interface_entry', (): void => {
              this.openNetworkInterfaceSheet();
            });
          })
          .onClick(() => {
            this.openNetworkInterfaceSheet();
          })
          .focusable(true)
          .id('settings_network_interface_entry')
          .bindSheet($$this.isShowNetworkInterfaceSheet, this.networkInterfaceSheetBuilder(), {
            // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 避免内容少时弹层过矮
            height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
              SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
            width: this.sheetLayout().width,
            preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
            blurStyle: BlurStyle.Regular,
            title: {
              title: $r('app.string.network_interface_label'),
              subtitle: $r('app.string.network_interface_desc')
            },
            showClose: true,
            keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_SCROLL,
            // 注册 onWillDismiss 后下拉关闭默认会先回弹再关闭（观感像重新弹出一次）：
            // 需要二次确认时回弹保持面板位置，无需确认时直接关闭
            onWillSpringBackWhenDismiss: (springBackAction: SpringBackAction) => {
              if (this.hasUnsavedChanges()) {
                springBackAction.springBack();
              }
            },
            onWillDismiss: (dismissSheetAction: DismissSheetAction) => {
              if (this.hasUnsavedChanges()) {
                // 有未保存修改时，弹窗确认是否丢弃；取消则面板保持打开
                this.confirmDiscardNetworkChanges((): void => {
                  dismissSheetAction.dismiss();
                }, (): void => {
                });
              } else {
                // 无修改，直接关闭
                dismissSheetAction.dismiss();
              }
            },
            onDisappear: (): void => {
              if (this.suppressSheetFocusReturn) {
                this.suppressSheetFocusReturn = false;
                return;
              }
              requestFocusAfterLayout(this, 'settings_network_interface_entry', 150);
            }
          })
        }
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
