/**
 * LocalDeviceSection.ets — 「本机信息」精简展示
 *
 * 经发送页标题栏「本机信息」入口的 bindSheet 呈现，按本机对外宣告的路径分四段分组：
 * 设备身份（昵称 / 型号 / 应用版本）、LocalSend（服务状态 / 端口 / 加密传输 /
 * 设备指纹 / 网络接口）、互传（服务状态 / 模拟品牌 / 发送者 ID）、
 * 网页（服务状态 / 端口 / 加密传输 / 网络接口）。
 * 服务状态合并协议总开关：未开启显示未启用，开启但服务未运行显示未运行。
 * 网络接口在协议卡片内原位展开接口列表（折叠行对齐设置页风格：右栏启用数摘要 + 旋转箭头；
 * 条目为图标 + 接口名 + IP 与网络类型文字 + 右侧启用状态，不带默认网络标记与复制按钮），
 * 不再进入二级平移页；启用状态按 LocalSend / 网页服务各自白黑名单判定。
 */

import { bundleManager } from '@kit.AbilityKit';
import { uiObserver } from '@kit.ArkUI';
import { DesignTokens } from '../../common/DesignTokens';
import { getPageMargin } from '../../common/Breakpoints';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import {
  subscribe,
  unsubscribe,
  getDeviceAlias,
  getDeviceModel,
  getServerFingerprint,
  getLocalInterfaces,
  updateLocalInterfaces,
  getPort,
  getHttpsEnabled,
  getLocalSendEnabled,
  getMtaEnabled,
  getMtaReceiveSnapshot,
  getNetworkWhitelist,
  getNetworkBlacklist,
  getWebSendAllowed,
  getWebHttpsEnabled,
  getWebAddresses,
  isServerRunning,
  getAllInterfacesDisabled,
  getWebInterfaceNames,
  getWebInterfaceBlacklistNames,
  getWebPort,
  getWebActualPort,
  isWebPortFallback,
  getMtaSimulatedBrand,
  getLocalMtaDeviceIdHex
} from '../../service/AppService';
import { NetworkInterface } from '../../model/Types';
import { networkTypeLabel, networkTypeSymbol } from '../../utils/NetworkPresentation';
import { resolveMtaBrandDisplayName } from '../../model/mta/MtaBrandRegistry';
import { getStringSync } from '../../utils/ResourceUtil';
import { SingleLineValueRow } from '../../components/SingleLineValueRow';
import { networkSettingsViewModel } from '../../viewmodel/NetworkSettingsViewModel';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  formatKeyValueAccessibilityText,
  handleKeyboardActivation
} from '../../utils/AccessibilityUtil';

/** 接口列表项：随刷新快照推进，避免逐项重算启用状态。 */
interface LocalDeviceInterfaceEntry {
  item: NetworkInterface
  enabled: boolean
}

/** 网络接口折叠行：标签 + 右栏启用数摘要 + 旋转箭头。 */

@ComponentV2
struct LocalDeviceInterfaceFoldRow {
  @Param entryId: string = ''
  @Param summary: string = ''
  @Param expanded: boolean = false
  @Event onToggle: () => void = (): void => {
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    Row({ space: DesignTokens.space.tiny }) {
      Text($r('app.string.network_interface_label'))
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      if (this.summary.length > 0) {
        Text(this.summary)
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_tertiary'))
          .maxLines(2)
      }
      SymbolGlyph($r('sys.symbol.chevron_forward'))
        .accessibilityLevel('no')
        .fontSize(DesignTokens.size.iconMd)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([$r('app.color.text_secondary')])
        .rotate({ angle: this.expanded ? 90 : 0 })
    }
    .width('100%')
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .padding({
      top: DesignTokens.space.sm,
      bottom: DesignTokens.space.sm
    })
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .accessibilityStateDescription(this.expanded ?
      $r('app.string.a11y_expanded') : $r('app.string.a11y_collapsed'))
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'local_device_entry_' + this.entryId, (): void => {
        this.onToggle();
      });
    })
    .onClick(() => {
      this.onToggle();
    })
    .focusable(true)
    .id(this.entryId)
  }
}

/** 接口列表项：图标 + 接口名 / IP 与网络类型文字 + 右侧启用状态。 */
@ComponentV2
struct LocalDeviceInterfaceItem {
  @Require @Param item: NetworkInterface
  @Param interfaceEnabled: boolean = false
  @Param webSource: boolean = false

  private statusLabel(): ResourceStr {
    if (this.interfaceEnabled) {
      return $r('app.string.network_interface_status_enabled');
    }
    return this.webSource ? $r('app.string.network_interface_status_not_enabled') :
      $r('app.string.network_interface_status_disabled');
  }

  private interfaceName(): ResourceStr {
    return this.item.name.length > 0 ? this.item.name : $r('app.string.session_detail_placeholder');
  }

  build() {
    Row({ space: DesignTokens.space.sm }) {
      SymbolGlyph(networkTypeSymbol(this.item.type))
        .accessibilityLevel('no')
        .fontSize(DesignTokens.size.iconSm)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([$r('app.color.text_primary')])
      Column({ space: DesignTokens.space.mini }) {
        Text(this.interfaceName())
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Row({ space: DesignTokens.space.xxs }) {
          if (this.item.ip.length > 0) {
            Text(this.item.ip)
              .fontSize(DesignTokens.regularFont.captionM)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('·')
              .fontSize(DesignTokens.regularFont.captionM)
              .fontColor($r('app.color.text_tertiary'))
          }
          Text(networkTypeLabel(this.item.type))
            .fontSize(DesignTokens.regularFont.captionM)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Text(this.statusLabel())
        .fontSize(DesignTokens.regularFont.bodyS)
        .fontColor(this.interfaceEnabled ? $r('app.color.success_text') : $r('app.color.text_tertiary'))
        .maxLines(2)
    }
    .width('100%')
    .padding({
      top: DesignTokens.space.sm,
      bottom: DesignTokens.space.sm
    })
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .alignItems(VerticalAlign.Center)
  }
}

/** 接口列表：按协议启用状态展示（空态为卡片内提示行）。 */
@ComponentV2
struct LocalDeviceInterfaceList {
  @Require @Param entries: Array<LocalDeviceInterfaceEntry>
  @Param webSource: boolean = false

  build() {
    Column() {
      if (this.entries.length === 0) {
        Text($r('app.string.network_interface_empty'))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .padding({
            top: DesignTokens.space.sm,
            bottom: DesignTokens.space.sm
          })
      } else {
        ForEach(this.entries, (entry: LocalDeviceInterfaceEntry, index: number) => {
          Column() {
            LocalDeviceInterfaceItem({
              item: entry.item,
              interfaceEnabled: entry.enabled,
              webSource: this.webSource
            })
            if (index < this.entries.length - 1) {
              Divider().color($r('app.color.border_light'))
            }
          }
          .width('100%')
        }, (entry: LocalDeviceInterfaceEntry) => entry.item.name + entry.item.ip + (entry.enabled ? '1' : '0'))
      }
    }
    .width('100%')
  }
}

/** 通用单行信息（标签 + 值，右对齐）；以 @Param 接收动态值，服务状态等刷新可同步。 */
@ComponentV2
struct LocalDeviceInfoRow {
  @Require @Param label: ResourceStr
  @Require @Param displayValue: string

  /** 整行合并朗读：标签 + 当前值，与长值行保持同一套信息项播报口径。 */
  private infoAccessibilityText(): string {
    let value: string = this.displayValue.length > 0 ? this.displayValue :
      getStringSync(this.getUIContext(), $r('app.string.session_detail_placeholder'));
    return formatKeyValueAccessibilityText(this.getUIContext(), this.label, value);
  }

  build() {
    Row({ space: DesignTokens.space.sm }) {
      Text(this.label)
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_secondary'))
        .layoutWeight(1)
        .accessibilityLevel('no')
      Text(this.displayValue.length > 0 ? this.displayValue : $r('app.string.session_detail_placeholder'))
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_primary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.End)
        .constraintSize({ maxWidth: '62%' })
        .accessibilityLevel('no')
    }
    .width('100%')
    .padding({
      top: DesignTokens.space.sm,
      bottom: DesignTokens.space.sm
    })
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityLevel('yes')
    .accessibilityText(this.infoAccessibilityText())
  }
}

/** 长值行：48vp 最小行高由公共组件承接，与其它信息行齐平；值单行中间省略、点击看全文。 */
@ComponentV2
struct LocalDeviceLongValueRow {
  @Require @Param label: ResourceStr
  @Require @Param displayValue: string

  build() {
    SingleLineValueRow({
      label: this.label,
      value: this.displayValue,
      rowFontSize: DesignTokens.regularFont.bodyM,
      minRowHeight: DesignTokens.size.thumbSm
    })
  }
}

@ComponentV2
export struct LocalDeviceSection {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Local private alias: string = ''
  @Local private deviceModel: string = ''
  @Local private appVersion: string = ''
  @Local private fingerprint: string = ''
  @Local private listenPort: string = ''
  @Local private encryptedText: string = ''
  @Local private localSendStatusText: string = ''
  @Local private webStatusText: string = ''
  @Local private webHttpsText: string = ''
  @Local private webPortText: string = ''
  @Local private mtaStatusText: string = ''
  @Local private mtaBrand: string = ''
  @Local private mtaDeviceId: string = ''
  // ── 网络接口（卡片内原位展开） ──
  @Local private localSendInterfaceEntries: Array<LocalDeviceInterfaceEntry> = []
  @Local private webInterfaceEntries: Array<LocalDeviceInterfaceEntry> = []
  @Local private localSendInterfaceSummary: string = ''
  @Local private webInterfaceSummary: string = ''
  // 两个协议接口列表各自独立展开，可同时打开
  @Local private localSendInterfacesExpanded: boolean = false
  @Local private webInterfacesExpanded: boolean = false
  private refreshCallback: () => void = (): void => {
  }

  aboutToAppear(): void {
    this.appVersion = this.resolveAppVersion();
    this.refreshCallback = (): void => {
      this.refresh();
    };
    subscribe(this.refreshCallback);
    this.refresh();
  }

  aboutToDisappear(): void {
    unsubscribe(this.refreshCallback);
  }

  private refresh(): void {
    this.alias = getDeviceAlias();
    this.deviceModel = getDeviceModel();
    this.fingerprint = getServerFingerprint();
    // 端口与加密传输分两行：前者是端点，后者决定对端是否以 HTTPS 连接
    this.listenPort = String(getPort());
    this.encryptedText = this.onOffText(getHttpsEnabled());

    // 接口列表：打开/刷新时重新枚举，捕获 VPN/隧道等不触发系统网络事件的接口变化
    let interfaces: Array<NetworkInterface> = networkSettingsViewModel.sortInterfaces(getLocalInterfaces());
    let networkWhitelist: Array<string> = networkSettingsViewModel.parseList(getNetworkWhitelist());
    let networkBlacklist: Array<string> = networkSettingsViewModel.parseList(getNetworkBlacklist());
    let webWhitelist: Array<string> = getWebInterfaceNames();
    let webBlacklist: Array<string> = getWebInterfaceBlacklistNames();
    let localSendEntries: Array<LocalDeviceInterfaceEntry> = [];
    let webEntries: Array<LocalDeviceInterfaceEntry> = [];
    let localSendEnabledCount: number = 0;
    let webEnabledCount: number = 0;
    for (let i = 0; i < interfaces.length; i++) {
      let netIf: NetworkInterface = interfaces[i];
      let localSendOn: boolean = networkSettingsViewModel.isInterfaceEnabled(netIf.name, netIf.type,
        networkWhitelist, networkBlacklist);
      let webOn: boolean = networkSettingsViewModel.isInterfaceEnabled(netIf.name, netIf.type,
        webWhitelist, webBlacklist);
      localSendEntries.push({ item: netIf, enabled: localSendOn });
      webEntries.push({ item: netIf, enabled: webOn });
      if (localSendOn) {
        localSendEnabledCount++;
      }
      if (webOn) {
        webEnabledCount++;
      }
    }
    this.localSendInterfaceEntries = localSendEntries;
    this.webInterfaceEntries = webEntries;
    this.localSendInterfaceSummary = this.formatInterfaceCount(localSendEnabledCount);
    this.webInterfaceSummary = this.formatInterfaceCount(webEnabledCount);

    // 协议开关与运行状态合并：未开启 → 未启用；开启后按服务状态区分运行中 / 未运行 / 无可用接口异常
    if (!getLocalSendEnabled()) {
      this.localSendStatusText = this.disabledStatusText();
    } else if (getAllInterfacesDisabled()) {
      this.localSendStatusText = getStringSync(this.getUIContext(),
        $r('app.string.service_status_no_interface'));
    } else {
      this.localSendStatusText = this.runStateText(isServerRunning());
    }

    // 互传服务状态：总开关关闭为未启用；否则按接收对外服务是否运行显示
    if (!getMtaEnabled()) {
      this.mtaStatusText = this.disabledStatusText();
    } else {
      this.mtaStatusText = this.runStateText(getMtaReceiveSnapshot().serviceRunning);
    }

    this.mtaBrand = this.resolveResourceText(resolveMtaBrandDisplayName(getMtaSimulatedBrand()));
    this.mtaDeviceId = getLocalMtaDeviceIdHex();

    // 网页独立服务：总开关关闭为未启用；无可用接口异常；否则按实际端口运行状态展示
    let webRunning: boolean = getWebActualPort() > 0;
    if (!getWebSendAllowed()) {
      this.webStatusText = this.disabledStatusText();
    } else if (getWebAddresses().length === 0) {
      this.webStatusText = getStringSync(this.getUIContext(),
        $r('app.string.service_status_no_interface'));
    } else {
      this.webStatusText = this.runStateText(webRunning);
    }
    this.webHttpsText = this.onOffText(getWebHttpsEnabled());
    let actualPort: number = getWebActualPort();
    if (actualPort > 0 && isWebPortFallback()) {
      this.webPortText = getStringSync(this.getUIContext(), $r('app.string.web_port_fallback_value'))
        .replace('%d', String(actualPort))
        .replace('%d', String(getWebPort()));
    } else {
      this.webPortText = String(actualPort > 0 ? actualPort : getWebPort());
    }
  }

  private resolveAppVersion(): string {
    try {
      let info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      return info.versionName;
    } catch (_e) {
      return '';
    }
  }

  private formatInterfaceCount(count: number): string {
    return getStringSync(this.getUIContext(), $r('app.string.local_device_interfaces_enabled_count'))
      .replace('%d', String(count));
  }

  /** 开关状态文案（复用 LocalSend 加密行的开/关文案）。 */
  private onOffText(on: boolean): string {
    return getStringSync(this.getUIContext(),
      on ? $r('app.string.local_device_encrypted_on') : $r('app.string.local_device_encrypted_off'));
  }

  /** 协议总开关关闭时的统一文案：未启用。 */
  private disabledStatusText(): string {
    return getStringSync(this.getUIContext(), $r('app.string.service_status_disabled'));
  }

  /** 服务运行状态：运行中 / 未运行。 */
  private runStateText(running: boolean): string {
    return getStringSync(this.getUIContext(),
      running ? $r('app.string.service_status_running') : $r('app.string.service_status_stopped'));
  }

  /** 品牌显示名可能是字符串资源或纯文本，统一取当前语言的文本。 */
  private resolveResourceText(value: ResourceStr): string {
    return typeof value === 'string' ? value : getStringSync(this.getUIContext(), value);
  }

  /** 展开/收起 LocalSend 的网络接口列表。 */
  private toggleLocalSendInterfaces(): void {
    this.getUIContext().animateTo({ duration: 300, curve: Curve.FastOutSlowIn }, () => {
      this.localSendInterfacesExpanded = !this.localSendInterfacesExpanded;
    });
  }

  /** 展开/收起网页服务的网络接口列表。 */
  private toggleWebInterfaces(): void {
    this.getUIContext().animateTo({ duration: 300, curve: Curve.FastOutSlowIn }, () => {
      this.webInterfacesExpanded = !this.webInterfacesExpanded;
    });
  }

  /** 分组标题：字号/字重/颜色同设置页分组标题，左右缩进与卡片内文字对齐；与卡片的间隔由卡片上外边距承担。 */
  @Builder
  groupTitle(label: ResourceStr, topSpace: number) {
    Text(label)
      .fontSize(DesignTokens.regularFont.subtitleM)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.text_primary'))
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .margin({ top: topSpace })
  }

  @Builder
  rowDivider() {
    Divider().color($r('app.color.border_light'))
  }

  /** 本机信息页：四段分组，网络接口在协议卡片内原位展开。 */
  @Builder
  infoPage() {
    Scroll() {
      Column() {
        // ── 设备身份：两条路径共用的本机标识 ──
        this.groupTitle($r('app.string.local_device_group_identity'), DesignTokens.space.md)
        Column() {
          LocalDeviceInfoRow({ label: $r('app.string.local_device_alias'), displayValue: this.alias })
          this.rowDivider()
          LocalDeviceInfoRow({ label: $r('app.string.local_device_model'), displayValue: this.deviceModel })
          this.rowDivider()
          LocalDeviceInfoRow({
            label: $r('app.string.local_device_app_version'),
            displayValue: this.appVersion
          })
        }
        .width('100%')
        .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
        .borderRadius(DesignTokens.radius.lg)
        .backgroundColor($r('app.color.card_background'))
        .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
        .margin({ top: DesignTokens.space.sm })

        // ── LocalSend：对端靠组播扫描与 HTTPS 看到的本机 ──
        this.groupTitle($r('app.string.local_device_group_localsend'), DesignTokens.space.lg)
        Column() {
          LocalDeviceInfoRow({
            label: $r('app.string.service_status_label'),
            displayValue: this.localSendStatusText
          })
          this.rowDivider()
          LocalDeviceInfoRow({ label: $r('app.string.local_device_port'), displayValue: this.listenPort })
          this.rowDivider()
          LocalDeviceInfoRow({
            label: $r('app.string.encrypted_transfer'),
            displayValue: this.encryptedText
          })
          this.rowDivider()
          // 指纹为长串十六进制：放在加密传输之后，单行中间省略，点击弹出完整值（可复制）
          if (this.fingerprint.length > 0) {
            LocalDeviceLongValueRow({
              label: $r('app.string.local_device_fingerprint'),
              displayValue: this.fingerprint
            })
            this.rowDivider()
          }
          LocalDeviceInterfaceFoldRow({
            entryId: 'local_device_interface_entry',
            summary: this.localSendInterfaceSummary,
            expanded: this.localSendInterfacesExpanded,
            onToggle: (): void => {
              this.toggleLocalSendInterfaces();
            }
          })
          if (this.localSendInterfacesExpanded) {
            this.rowDivider()
            LocalDeviceInterfaceList({
              entries: this.localSendInterfaceEntries,
              webSource: false
            })
          }
        }
        .width('100%')
        .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
        .borderRadius(DesignTokens.radius.lg)
        .backgroundColor($r('app.color.card_background'))
        .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
        .margin({ top: DesignTokens.space.sm })

        // ── 互传：对端靠 BLE 广播与 GATT 看到的本机 ──
        this.groupTitle($r('app.string.local_device_group_mta'), DesignTokens.space.lg)
        Column() {
          LocalDeviceInfoRow({
            label: $r('app.string.service_status_label'),
            displayValue: this.mtaStatusText
          })
          this.rowDivider()
          LocalDeviceInfoRow({
            label: $r('app.string.mta_simulated_brand_label'),
            displayValue: this.mtaBrand
          })
          // 发送者 ID 同为长串十六进制，交互与指纹行一致
          if (this.mtaDeviceId.length > 0) {
            this.rowDivider()
            LocalDeviceLongValueRow({
              label: $r('app.string.local_device_mta_device_id'),
              displayValue: this.mtaDeviceId
            })
          }
        }
        .width('100%')
        .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
        .borderRadius(DesignTokens.radius.lg)
        .backgroundColor($r('app.color.card_background'))
        .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
        .margin({ top: DesignTokens.space.sm })

        // ── 网页：浏览器通过地址/二维码看到的本机服务 ──
        this.groupTitle($r('app.string.local_device_group_web'), DesignTokens.space.lg)
        Column() {
          LocalDeviceInfoRow({
            label: $r('app.string.service_status_label'),
            displayValue: this.webStatusText
          })
          this.rowDivider()
          LocalDeviceInfoRow({ label: $r('app.string.web_port_label'), displayValue: this.webPortText })
          this.rowDivider()
          LocalDeviceInfoRow({ label: $r('app.string.web_https_label'), displayValue: this.webHttpsText })
          this.rowDivider()
          LocalDeviceInterfaceFoldRow({
            entryId: 'local_device_web_interface_entry',
            summary: this.webInterfaceSummary,
            expanded: this.webInterfacesExpanded,
            onToggle: (): void => {
              this.toggleWebInterfaces();
            }
          })
          if (this.webInterfacesExpanded) {
            this.rowDivider()
            LocalDeviceInterfaceList({
              entries: this.webInterfaceEntries,
              webSource: true
            })
          }
        }
        .width('100%')
        .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
        .borderRadius(DesignTokens.radius.lg)
        .backgroundColor($r('app.color.card_background'))
        .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
        .margin({ top: DesignTokens.space.sm })
      }
      .width('100%')
      .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .scrollBar(getPageScrollBarState())
    .edgeEffect(EdgeEffect.Spring)
    .id('local_device_sheet')
    .onAppear(() => {
      // 进入半模态时重新枚举接口，捕获打开期间新增的 VPN/隧道等接口
      updateLocalInterfaces();
      this.refresh();
    })
  }

  build() {
    this.infoPage()
  }
}
