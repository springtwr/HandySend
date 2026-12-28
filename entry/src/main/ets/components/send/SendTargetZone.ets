/**
 * SendTargetZone.ets — 发送页目标区
 *
 * 设备来源由注册表驱动通用渲染（来源数为 1 不显示标签、≥2 以官方分段标签展示）；
 * 点击设备即发送（无单/多目标模式差异）；设备条目只承担发现与选择，
 * 不内联展示传输进度与状态；空态与条件化引导由来源描述符提供。
 */

import { TabSegmentButtonV2, SegmentButtonV2Items, SegmentButtonV2ItemOptions } from '@kit.ArkUI';
import { Want } from '@kit.AbilityKit';
import { DesignTokens } from '../../common/DesignTokens';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import { LogDomains } from '../../common/LogDomains';
import { EmptyState } from '../EmptyState';
import { DeviceSourceDescriptor } from '../../model/transfer/Registries';
import { MtaBluetoothStatus } from '../../model/mta/MtaDiscoveryModels';
import {
  COMBINED_EMPTY_SECTION_KEY_WEB,
  combinedEmptyStateSectionKeys,
  resolveSourceEmptyStateActionText,
  resolveSourceEmptyStateHint
} from '../../model/transfer/SourceEmptyStateModels';
import {
  DiscoveredDevice,
  EmptyStateLink,
  EmptyStateSection,
  EmptyStateSectionAction,
  EmptyStateSectionIconKind
} from '../../model/Types';
import { filterEnabledDeviceSources, listSources } from '../../service/transfer/DeviceSourceRegistry';
import { getAppContext } from '../../service/repository/AppCore';
import { getLogger } from '../../utils/Logger';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../../utils/AccessibilityUtil';
import { SendViewModel } from '../../viewmodel/SendViewModel';
import { DeviceItemViewModel } from '../../viewmodel/DeviceItemViewModel';
import { DeviceListItem } from '../../views/DeviceListItem';
import { SendMethodZone } from './SendMethodZone';
import { deviceGridColumnCount } from '../../model/SendPageLayout';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SendTargetZone', '发送目标');

@ComponentV2
export struct SendTargetZone {
  @Require @Param viewModel: SendViewModel
  // 宽屏两栏工作台右栏形态：区标题外置、设备区固定单列并在栏内独立滚动
  @Param wideLayout: boolean = false
  // 宽屏 0 文件落地形态：占满内容宽度、设备网格多列、空态按内容收高
  @Param wideLanding: boolean = false
  // 内容区实际可用宽度（vp）：设备网格按内容宽度与最小卡片宽计算列数
  @Param contentWidthVp: number = 0
  @Event onSend: (device: DiscoveredDevice) => void = (_device: DiscoveredDevice) => {
  }
  @Event onInfo: (device: DiscoveredDevice) => void = (_device: DiscoveredDevice) => {
  }
  @Event onRefresh: () => void = () => {
  }
  // 点击网页图标：直接进入统一的「网页传输」面板
  @Event onOpenWeb: () => void = () => {
  }
  // 点击云图标：进入「远程传输」站点导航页
  @Event onOpenPortal: () => void = () => {
  }
  // 当前选中的来源下标（而非来源键）：官方分段标签按「下标」持有选中态。
  // -1 表示自动：从未手动选择时优先显示首个有设备的来源；用户点击标签后固定为该下标，
  // 之后即使该来源设备归零也保持（便于查看来源空态与排查引导）。
  @Local private selectedSourceIndexValue: number = -1
  // 官方分段标签选项集合：集合引用保持稳定，仅在协议开关变化时就地重建
  // （官方标注 items 为只读 @Param，整体替换在组件侧不被保证生效）
  @Local private sourceItemsValue: SegmentButtonV2Items = new SegmentButtonV2Items([])
  // 已构建选项对应的来源键签名（变化时才重建集合）
  private sourceKeySignature: string = ''
  // 当前可见来源集合（响应式镜像）：来源键集合变化时整体替换。
  // 空态文案与标签栏显隐都按可见来源派生；若每次渲染都读协议开关的实时值，
  // ArkUI 无法感知开关变化，开关重开后仍可能保留上一来源的文案。
  @Local private visibleSourcesValue: Array<DeviceSourceDescriptor> = []

  aboutToAppear(): void {
    this.syncSourceItems();
  }

  /** 协议开关变化时刷新可见来源镜像并重建分段标签选项（来源集合按开关常显，不随发现结果变化）。 */
  @Monitor('viewModel.localSendEnabled', 'viewModel.mtaEnabled')
  onSourceToggleChanged(): void {
    this.syncSourceItems();
  }

  private syncSourceItems(): void {
    let sources: Array<DeviceSourceDescriptor> = filterEnabledDeviceSources(listSources());
    let signature: string = '';
    for (let i = 0; i < sources.length; i++) {
      signature = signature + sources[i].key + '|';
    }
    // 手动下标越界时回退到首个来源；-1（自动模式）保持不变，由 selectedSourceIndex 决定展示哪个来源
    if (this.selectedSourceIndexValue >= sources.length) {
      this.selectedSourceIndexValue = 0;
    }
    if (signature === this.sourceKeySignature) {
      return;
    }
    this.sourceKeySignature = signature;
    // 先替换可见来源镜像，使空态文案在开关变化后随新集合重新求值
    this.visibleSourcesValue = sources;
    let options: Array<SegmentButtonV2ItemOptions> = [];
    for (let i = 0; i < sources.length; i++) {
      options.push({ text: sources[i].label });
    }
    this.sourceItemsValue = new SegmentButtonV2Items(options);
  }

  /** 可见来源：来源键集合变化时由 syncSourceItems 更新的响应式镜像（注册表顺序）。 */
  private visibleSources(): Array<DeviceSourceDescriptor> {
    return this.visibleSourcesValue;
  }

  /** 当前选中来源（按选中下标派生；集合为空时返回 undefined）。 */
  private currentSource(): DeviceSourceDescriptor | undefined {
    let sources = this.visibleSources();
    if (sources.length === 0) {
      return undefined;
    }
    return sources[this.selectedSourceIndex()];
  }

  /**
   * 当前选中来源下标：手动选择（>=0）优先；自动模式（-1）选首个有设备的来源，
   * 都无设备时回退首个。标签隐藏时仍按同一口径派生当前来源。
   */
  private selectedSourceIndex(): number {
    let sources: Array<DeviceSourceDescriptor> = this.visibleSources();
    if (sources.length === 0) {
      return 0;
    }
    if (this.selectedSourceIndexValue >= 0 && this.selectedSourceIndexValue < sources.length) {
      return this.selectedSourceIndexValue;
    }
    for (let i = 0; i < sources.length; i++) {
      if (this.devicesOf(sources[i]).length > 0) {
        return i;
      }
    }
    return 0;
  }

  /**
   * 某来源的待渲染设备项。
   * 数据源接线：优先复用 ViewModel 的响应式设备项数组（其键与来源注册表描述符一致），
   * 未接入映射的来源回退到注册表发现数据源。
   */
  private devicesOf(descriptor: DeviceSourceDescriptor): Array<DeviceItemViewModel> {
    let mapped: Array<DeviceItemViewModel> = this.viewModel.deviceItemsForSource(descriptor.key);
    if (mapped.length > 0) {
      return mapped;
    }
    let devices: Array<DiscoveredDevice> = descriptor.discoveryProvider();
    let result: Array<DeviceItemViewModel> = [];
    for (let i = 0; i < devices.length; i++) {
      result.push(new DeviceItemViewModel(devices[i]));
    }
    return result;
  }

  /** 当前选中来源的待渲染设备项（每次渲染按响应式状态求值）。 */
  private currentDeviceItems(): Array<DeviceItemViewModel> {
    let descriptor = this.currentSource();
    if (descriptor === undefined) {
      return [];
    }
    return this.devicesOf(descriptor);
  }

  /** 任一可见来源是否存在设备：决定标签栏是否出现、是否回退总空态。 */
  private hasAnyDevice(): boolean {
    let sources: Array<DeviceSourceDescriptor> = this.visibleSources();
    for (let i = 0; i < sources.length; i++) {
      if (this.devicesOf(sources[i]).length > 0) {
        return true;
      }
    }
    return false;
  }

  /** 来源数 ≥2 且至少一个有设备时才显示标签栏；全部为空时回退总空态，不展示空标签。 */
  private shouldShowSourceTabs(): boolean {
    return this.visibleSources().length >= 2 && this.hasAnyDevice();
  }

  /**
   * 是否回退总空态：无任何已启用来源，或两个及以上来源全部无设备。
   * 仅一个来源时保留该来源自己的空态与引导（比总空态更具体）。
   */
  private showCombinedEmptyState(): boolean {
    let sources: Array<DeviceSourceDescriptor> = this.visibleSources();
    return sources.length === 0 || (sources.length >= 2 && !this.hasAnyDevice());
  }

  /** 空态主文案：来源描述符提供，缺失时回退默认空态。 */
  private emptyText(): ResourceStr {
    let descriptor = this.currentSource();
    if (descriptor === undefined) {
      return $r('app.string.no_devices_found');
    }
    return descriptor.emptyState.text;
  }

  /** 空态条件化引导是否展示。 */
  private emptyHintVisible(): boolean {
    let descriptor = this.currentSource();
    return descriptor !== undefined && descriptor.emptyState.hintVisible();
  }

  /** 互传蓝牙是否确认关闭（响应式镜像）：作为提示求值入参并建立蓝牙状态变化依赖。 */
  private mtaBluetoothOff(): boolean {
    return this.viewModel.mtaBluetoothStatus === MtaBluetoothStatus.DISABLED;
  }

  private hintTextOf(descriptor: DeviceSourceDescriptor): ResourceStr {
    return resolveSourceEmptyStateHint(descriptor, this.viewModel.mtaBluetoothPermissionGranted,
      this.mtaBluetoothOff());
  }

  private emptyHint(): ResourceStr {
    let descriptor = this.currentSource();
    if (descriptor === undefined) {
      return '';
    }
    return this.hintTextOf(descriptor);
  }

  /** 来源空态主操作文案：来源描述符按当前状态返回，未声明或无需操作时隐藏。 */
  private actionTextOf(descriptor: DeviceSourceDescriptor): ResourceStr | undefined {
    return resolveSourceEmptyStateActionText(descriptor, this.viewModel.mtaBluetoothPermissionGranted);
  }

  private currentActionText(): ResourceStr | undefined {
    let descriptor = this.currentSource();
    return descriptor !== undefined ? this.actionTextOf(descriptor) : undefined;
  }

  private currentActionIcon(): Resource | undefined {
    let descriptor = this.currentSource();
    return descriptor !== undefined ? descriptor.emptyState.actionIcon : undefined;
  }

  private triggerActionOf(descriptor: DeviceSourceDescriptor): void {
    if (descriptor.emptyState.action !== undefined) {
      descriptor.emptyState.action();
    }
  }

  private triggerCurrentAction(): void {
    let descriptor = this.currentSource();
    if (descriptor !== undefined) {
      this.triggerActionOf(descriptor);
    }
  }

  /** 可见设备来源的键列表（按注册表顺序），用于生成合并空态分区序列。 */
  private visibleSourceKeys(): Array<string> {
    let sources: Array<DeviceSourceDescriptor> = this.visibleSources();
    let keys: Array<string> = [];
    for (let i = 0; i < sources.length; i++) {
      keys.push(sources[i].key);
    }
    return keys;
  }

  private sourceByKey(key: string): DeviceSourceDescriptor | undefined {
    let sources: Array<DeviceSourceDescriptor> = this.visibleSources();
    for (let i = 0; i < sources.length; i++) {
      if (sources[i].key === key) {
        return sources[i];
      }
    }
    return undefined;
  }

  // 合并空态固定展示网页传输、LocalSend、互传联盟三种传输方式：标题与图标按来源键映射，
  // 属于发送页视觉元数据的受控例外，不扩展来源描述符契约。
  /** 合并空态分区标题：互传联盟使用协议全称，其余沿用来源标签。 */
  private combinedSectionTitle(descriptor: DeviceSourceDescriptor): ResourceStr {
    return descriptor.key === 'mta' ? $r('app.string.mta_enabled_label') : descriptor.label;
  }

  /** 合并空态分区图标类型：互传联盟使用系统符号，LocalSend 与其他来源使用图片资源。 */
  private combinedSectionIconKind(descriptor: DeviceSourceDescriptor): EmptyStateSectionIconKind {
    return descriptor.key === 'mta' ? EmptyStateSectionIconKind.symbol : EmptyStateSectionIconKind.image;
  }

  /** 合并空态分区图标：网页/互传用系统符号与单色 LocalSend 标志，统一品牌蓝着色；其余回退来源图标。 */
  private combinedSectionIcon(descriptor: DeviceSourceDescriptor): Resource {
    if (descriptor.key === 'localsend') {
      return $r('app.media.ic_method_localsend');
    }
    if (descriptor.key === 'mta') {
      return $r('sys.symbol.dot_radiowaves_left_and_right');
    }
    return descriptor.icon;
  }

  /** 来源级合并空态分区：复用来源空态描述符的动态提示、主操作与地址入口。 */
  private sourceCombinedSection(descriptor: DeviceSourceDescriptor): EmptyStateSection {
    let hint: ResourceStr | undefined = descriptor.emptyState.hintVisible() ?
      resolveSourceEmptyStateHint(descriptor, this.viewModel.mtaBluetoothPermissionGranted,
        this.mtaBluetoothOff()) : undefined;
    let actionText: ResourceStr | undefined =
      resolveSourceEmptyStateActionText(descriptor, this.viewModel.mtaBluetoothPermissionGranted);
    let action: EmptyStateSectionAction | undefined = undefined;
    if (actionText !== undefined) {
      action = {
        text: actionText,
        onAction: (): void => {
          this.triggerActionOf(descriptor);
        }
      };
    }
    return {
      key: descriptor.key,
      title: this.combinedSectionTitle(descriptor),
      iconKind: this.combinedSectionIconKind(descriptor),
      icon: this.combinedSectionIcon(descriptor),
      hint: hint,
      action: action,
      links: descriptor.emptyState.links
    };
  }

  /** 网页传输分区：不依赖设备发现，作为多来源全空时的首个兜底入口。 */
  private webCombinedSection(): EmptyStateSection {
    let action: EmptyStateSectionAction = {
      text: $r('app.string.discovery_source_web'),
      onAction: (): void => {
        this.onOpenWeb();
      }
    };
    return {
      key: COMBINED_EMPTY_SECTION_KEY_WEB,
      title: $r('app.string.discovery_source_web'),
      iconKind: EmptyStateSectionIconKind.symbol,
      icon: $r('sys.symbol.worldclock'),
      hint: $r('app.string.send_no_source_web_hint'),
      action: action
    };
  }

  /** 多来源全空总空态分区：网页传输固定第一段，其余按可见设备来源顺序逐段展示。 */
  private combinedSections(): Array<EmptyStateSection> {
    let sections: Array<EmptyStateSection> = [];
    let keys: Array<string> = combinedEmptyStateSectionKeys(this.visibleSourceKeys());
    for (let i = 0; i < keys.length; i++) {
      let key: string = keys[i];
      if (key === COMBINED_EMPTY_SECTION_KEY_WEB) {
        sections.push(this.webCombinedSection());
        continue;
      }
      let descriptor: DeviceSourceDescriptor | undefined = this.sourceByKey(key);
      if (descriptor !== undefined) {
        sections.push(this.sourceCombinedSection(descriptor));
      }
    }
    return sections;
  }

  /** 单来源空态附带的地址入口：取来源描述符配置。 */
  private emptyLinks(): Array<EmptyStateLink> | undefined {
    let descriptor = this.currentSource();
    return descriptor !== undefined ? descriptor.emptyState.links : undefined;
  }

  /** 地址区上方的说明文案：来源描述符提供。 */
  private emptyLinksHint(): ResourceStr | undefined {
    let descriptor = this.currentSource();
    return descriptor !== undefined ? descriptor.emptyState.linksHint : undefined;
  }

  /** 交给系统浏览器打开地址。 */
  private openEmptyStateLink(url: string): void {
    let context = getAppContext();
    if (context === undefined) {
      logger.warn('打开空态地址失败：应用上下文不可用');
      return;
    }
    let want: Want = {
      action: 'ohos.want.action.viewData',
      uri: url
    };
    context.startAbility(want).catch((e: Error): void => {
      logger.warn('打开空态地址失败：' + String(e));
    });
  }

  private openDeviceDetails(device: DiscoveredDevice): void {
    this.onInfo(device);
  }

  @Builder
  sourceTabs() {
    TabSegmentButtonV2({
      items: this.sourceItemsValue,
      selectedIndex: this.selectedSourceIndex(),
      $selectedIndex: (index: number) => {
        // 用户点击后固定为具体下标、退出自动选择；集合变化时由 syncSourceItems 夹取
        this.selectedSourceIndexValue = index;
      },
      enableStateAnimation: true
    })
      .width('100%')
      .margin({ top: DesignTokens.space.sm })
      .id('send_source_tabs')
  }

  /** 设备网格列数：工作台右栏固定单列；其余按内容宽度与最小卡片宽计算（宽度未测得时按单列兜底）。 */
  private deviceColumns(): number {
    if (this.wideLayout && !this.wideLanding) {
      return 1;
    }
    let columns: number = deviceGridColumnCount(this.contentWidthVp);
    return columns > 0 ? columns : 1;
  }

  @Builder
  deviceGrid() {
    GridRow({
      // 宽屏工作台右栏固定单列通栏卡片；窄屏与宽屏落地页按内容宽度取 1 / 2 / 3 列
      columns: {
        xs: this.deviceColumns(),
        sm: this.deviceColumns(),
        md: this.deviceColumns(),
        lg: this.deviceColumns(),
        xl: this.deviceColumns()
      },
      gutter: { x: DesignTokens.space.inner, y: DesignTokens.space.inner },
      breakpoints: {
        value: ['320vp', '600vp', '840vp', '1440vp']
      }
    }) {
      Repeat(this.currentDeviceItems()).each((ri: RepeatItem<DeviceItemViewModel>) => {
        GridCol() {
          DeviceListItem({
            device: ri.item,
            viewModel: this.viewModel,
            onSend: (vm: DeviceItemViewModel) => {
              this.onSend(vm.item);
            },
            onInfo: (vm: DeviceItemViewModel) => {
              this.openDeviceDetails(vm.item);
            }
          })
        }
      }).key((item: DeviceItemViewModel) =>
      // 身份取稳定键（MTA 为发送者 ID），但 MTA 的 BLE 地址/品牌/5GHz 是发送目标的一部分，
      // 必须纳入 key；Repeat 全量加载模式下 key 不变时即使数据更新也不会刷新。
      // LocalSend 与 MTA 的真实广播昵称由 keyAlias 参与；MTA 地址回退别名不重复参与。
      item.identityKey + '|' + item.keyAlias + '|' + item.keyMta + '|' + item.ip + ':' + item.item.port +
        '|' + item.deviceModel + '|' + item.deviceType + '|' + item.item.version + '|' + item.item.protocol)
    }
    .width('100%')
  }

  /**
   * 设备区空态卡片：沿用任务页、接收历史页的卡片模式（面板最小高度 120vp），
   * 为整区提供明确边界；同页条目也是卡片，卡片外观（背景/圆角/边框）与设备卡同款。
   */
  @Builder
  emptyCard() {
    if (this.showCombinedEmptyState()) {
      if (this.visibleSources().length === 0) {
        // 无任何已启用设备来源：副提示与顶部禁用提示同义或互补，网页传输不依赖设备发现仍给入口
        EmptyState({
          mainText: $r('app.string.send_no_source_title'),
          hintText: $r('app.string.send_no_source_disabled_hint'),
          actionText: $r('app.string.discovery_source_web'),
          actionIcon: $r('sys.symbol.worldclock'),
          onAction: () => {
            this.onOpenWeb();
          },
          useCard: true
        })
          .id('send_no_source')
      } else {
        // 多来源全部无设备：按传输方式分区说明，各入口互不挤占
        EmptyState({
          mainText: $r('app.string.send_no_source_title'),
          sections: this.combinedSections(),
          onLinkClick: (url: string) => {
            this.openEmptyStateLink(url);
          },
          useCard: true
        })
          .id('send_no_source')
      }
    } else {
      EmptyState({
        mainText: this.emptyText(),
        hintText: this.emptyHintVisible() ? this.emptyHint() : undefined,
        actionText: this.currentActionText(),
        actionIcon: this.currentActionIcon(),
        onAction: () => {
          this.triggerCurrentAction();
        },
        links: this.emptyLinks(),
        linksHint: this.emptyLinksHint(),
        onLinkClick: (url: string) => {
          this.openEmptyStateLink(url);
        },
        useCard: true
      })
        .id('send_no_devices')
    }
  }

  /**
   * 宽屏设备区空态：整栏用同款卡片表面承接并垂直居中，避免右栏出现大片无边界空白。
   * 卡片外壳由本组件绘制，EmptyState 关闭自身卡片（useCard:false）并占满高度居中。
   */
  @Builder
  wideEmptyCard() {
    Column() {
      if (this.showCombinedEmptyState()) {
        if (this.visibleSources().length === 0) {
          EmptyState({
            mainText: $r('app.string.send_no_source_title'),
            hintText: $r('app.string.send_no_source_disabled_hint'),
            actionText: $r('app.string.discovery_source_web'),
            actionIcon: $r('sys.symbol.worldclock'),
            onAction: () => {
              this.onOpenWeb();
            },
            useCard: false,
            fillHeight: true
          })
            .id('send_no_source_wide')
        } else {
          EmptyState({
            mainText: $r('app.string.send_no_source_title'),
            sections: this.combinedSections(),
            onLinkClick: (url: string) => {
              this.openEmptyStateLink(url);
            },
            useCard: false,
            fillHeight: true
          })
            .id('send_no_source_wide')
        }
      } else {
        EmptyState({
          mainText: this.emptyText(),
          hintText: this.emptyHintVisible() ? this.emptyHint() : undefined,
          actionText: this.currentActionText(),
          actionIcon: this.currentActionIcon(),
          onAction: () => {
            this.triggerCurrentAction();
          },
          links: this.emptyLinks(),
          linksHint: this.emptyLinksHint(),
          onLinkClick: (url: string) => {
            this.openEmptyStateLink(url);
          },
          useCard: false,
          fillHeight: true
        })
          .id('send_no_devices_wide')
      }
    }
    .width('100%')
    .height('100%')
    .padding({
      left: DesignTokens.space.md,
      right: DesignTokens.space.md,
      top: DesignTokens.space.lg,
      bottom: DesignTokens.space.lg
    })
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
  }

  @Builder
  deviceSection() {
    if (this.showCombinedEmptyState() || this.currentDeviceItems().length === 0) {
      this.emptyCard()
    } else {
      this.deviceGrid()
    }
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    Column() {
      // ── 目标区标题行（自定义区标题 + 方式区图标菜单 + 刷新） ──
      Row({ space: DesignTokens.space.md }) {
        Column() {
          Text($r('app.string.send_zone_target_title'))
            .fontSize(DesignTokens.font.titleS)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        // 方式区：网页图标直接进入网页传输面板；其它方式保留菜单
        SendMethodZone({
          isWebActive: this.viewModel.webServiceActive,
          onOpenWeb: () => {
            this.onOpenWeb();
          },
          onOpenPortal: () => {
            this.onOpenPortal();
          }
        })

        if (this.viewModel.isScanning || this.viewModel.isRefreshing) {
          LoadingProgress()
            .width(24)
            .height(24)
            .color($r('app.color.brand_solid'))
            .responseRegion({
              x: -12,
              y: -12,
              width: 48,
              height: 48
            })
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText($r('app.string.a11y_scanning_refresh'))
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'send_refresh_loading', (): void => {
                this.onRefresh();
              });
            })
            .onClick(() => {
              this.onRefresh();
            })
            .focusable(true)
            .id('send_refresh_loading')
        } else {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(DesignTokens.size.iconSm)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_primary')])
            .rotate({ angle: this.viewModel.refreshAngle })
            .responseRegion({
              x: -12,
              y: -12,
              width: 48,
              height: 48
            })
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText($r('app.string.a11y_refresh_devices'))
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'send_refresh_btn', (): void => {
                this.onRefresh();
              });
            })
            .onClick(() => {
              this.onRefresh();
            })
            .focusable(true)
            .id('send_refresh_btn')
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.End)

      // ── 来源标签（已启用来源 ≥2 且至少一个有设备时展示；全空时回退总空态） ──
      if (this.shouldShowSourceTabs()) {
        this.sourceTabs()
      }

      // ── 设备区：窄屏随页面滚动；宽屏工作台右栏独立滚动（整栏空态卡）；宽屏落地页随页面滚动、设备多列 ──
      if (this.wideLayout && !this.wideLanding) {
        Column() {
          if (this.showCombinedEmptyState() || this.currentDeviceItems().length === 0) {
            this.wideEmptyCard()
          } else {
            Scroll() {
              Column() {
                this.deviceGrid()
              }
              .width('100%')
              .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.md })
            }
            .width('100%')
            .layoutWeight(1)
            .align(Alignment.Top)
            .scrollable(ScrollDirection.Vertical)
            .scrollBar(getPageScrollBarState())
            .edgeEffect(EdgeEffect.Spring)
          }
        }
        .width('100%')
        .layoutWeight(1)
        .margin({ top: DesignTokens.space.sm })
      } else {
        Column() {
          this.deviceSection()
        }
        .width('100%')
        .margin({ top: DesignTokens.space.sm })
      }
    }
    .width('100%')
    .height(this.wideLayout && !this.wideLanding ? '100%' : 'auto')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: this.wideLayout && !this.wideLanding ? 0 : DesignTokens.space.lg })
    .id('send_target_zone')
  }
}
