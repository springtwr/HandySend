import { DesignTokens } from '../common/DesignTokens';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { SettingGroupDescriptor, SettingsGroupVisibilityState } from '../model/transfer/Registries';
import { filterVisibleSettingsGroups, listSettingsGroups } from '../service/transfer/SettingsGroupRegistry';
import { SettingsViewModel } from '../viewmodel/SettingsViewModel';
import { BaseSettingsSection } from '../views/settings/BaseSettingsSection';
import { TransferModeOverviewSection } from '../views/settings/TransferModeOverviewSection';
import { GeneralSettingsSection } from '../views/settings/GeneralSettingsSection';
import { MtaSettingsSection } from '../views/settings/MtaSettingsSection';
import { WebSettingsSection } from '../views/settings/WebSettingsSection';
import { AppearanceSettingsSection } from '../views/settings/AppearanceSettingsSection';
import { NetworkSettingsSection } from '../views/settings/NetworkSettingsSection';
import { MoreSettingsSection } from '../views/settings/MoreSettingsSection';

/**
 * 设置页：分组顺序与组成由设置分组注册表驱动（`listSettingsGroups()`）。
 *
 * 分组标题统一在此渲染（分区组件只提供卡片内容），因此调整分组顺序或新增协议分组
 * 无需改动页面结构。协议差异仅通过「分组键 → 分区组件」的装配映射表达。
 */
@ComponentV2
export struct SettingsContent {
  @Local viewModel: SettingsViewModel = new SettingsViewModel();
  // 滚动控制器由应用外壳下传：应用外壳需将它绑定到导航组件（驱动标题栏滚动模糊）与页签控制器
  @Require @Param scroller: Scroller
  // 滚动内容内层左右留白（vp）：应用外壳按内容限宽居中偏移 + 断点页边距下发，Scroll 本体铺满可用宽度
  @Param contentSidePadding: number = DesignTokens.space.md
  // 应用外壳触发的服务器重启（待生效卡片）：用于设置页状态行同步显示重启动画
  @Param externalRestarting: boolean = false
  @Event onScrollDelta: (deltaY: number, absY: number) => void = (_deltaY: number, _absY: number) => {
  }
  // 打开诊断日志页意图：本组件不持有导航栈，继续上抛由应用外壳执行
  @Event onOpenDiagnosticLogs: () => void = () => {
  }

  aboutToAppear(): void {
    this.viewModel.loadInitialData();
    this.viewModel.subscribe();
  }

  aboutToDisappear(): void {
    this.viewModel.unsubscribe();
  }

  /**
   * 按协议总开关过滤设置分组：关闭某传输方式时隐藏对应协议分组，总览开关仍保留以便重新开启。
   * 读取 ViewModel 的 @Trace 总开关以建立响应依赖，切换后分组列表随之刷新。
   */
  private visibleSettingsGroups(): Array<SettingGroupDescriptor> {
    let state: SettingsGroupVisibilityState = {
      localSendEnabled: this.viewModel.localSendEnabled,
      mtaEnabled: this.viewModel.mtaEnabled,
      webSendAllowed: this.viewModel.webSendAllowed
    };
    return filterVisibleSettingsGroups(listSettingsGroups(), state);
  }

  /** 分组标题（标题由注册表描述符提供；首组顶部间距由内容区统一提供）。 */
  @Builder
  groupTitle(title: ResourceStr, isFirst: boolean) {
    Text(title)
      .fontSize(DesignTokens.regularFont.subtitleS)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .margin({ top: isFirst ? 0 : DesignTokens.space.lg, bottom: DesignTokens.space.tiny })
  }

  /** 按分组键装配对应分区组件（未注册分区组件的分组不渲染内容，支持桩协议扩展验证）。 */
  @Builder
  groupSections(descriptor: SettingGroupDescriptor) {
    if (descriptor.sectionKey === 'base') {
      // 本机分组：昵称与文件保存目录
      BaseSettingsSection({ viewModel: this.viewModel })
    } else if (descriptor.sectionKey === 'transfer_modes') {
      // 传输方式总览：LocalSend / 互传 / 网页传输三个总开关
      TransferModeOverviewSection({ viewModel: this.viewModel })
    } else if (descriptor.sectionKey === 'general') {
      // 接收与发送分组：接收、发送与权限
      GeneralSettingsSection({ viewModel: this.viewModel })
    } else if (descriptor.sectionKey === 'localsend') {
      // LocalSend 分组：单卡片（服务器状态 / 自动确认与 PIN / 高级设置）
      NetworkSettingsSection({ viewModel: this.viewModel, externalRestarting: this.externalRestarting })
    } else if (descriptor.sectionKey === 'mta') {
      MtaSettingsSection({ viewModel: this.viewModel })
    } else if (descriptor.sectionKey === 'web') {
      WebSettingsSection({ viewModel: this.viewModel })
    } else if (descriptor.sectionKey === 'appearance') {
      AppearanceSettingsSection({ viewModel: this.viewModel })
    } else if (descriptor.sectionKey === 'more') {
      MoreSettingsSection({
        viewModel: this.viewModel,
        onOpenDiagnosticLogs: () => {
          this.onOpenDiagnosticLogs();
        }
      })
    }
  }

  build() {
    Scroll(this.scroller) {
      Column() {
        // 分组顺序与组成由设置分组注册表驱动；默认所有分组都渲染标题，
        // 动态注册分组仍可通过 showTitle 关闭标题渲染；协议分组随总开关过滤
        Repeat(this.visibleSettingsGroups()).each((ri: RepeatItem<SettingGroupDescriptor>) => {
          if (ri.item.showTitle !== false) {
            this.groupTitle(ri.item.title, ri.index === 0)
          }
          this.groupSections(ri.item)
        }).key((item: SettingGroupDescriptor) => item.key)
      }
      .width('100%')
      // 顶部间距与发送页、任务内容区首元素一致
      .padding({
        left: this.contentSidePadding,
        right: this.contentSidePadding,
        top: DesignTokens.space.md,
        bottom: DesignTokens.size.tabBarClearance
      })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .backgroundColor($r('app.color.page_background'))
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(getPageScrollBarState())
    .edgeEffect(EdgeEffect.Spring)
    // 滚动容器不裁剪：滚动中的内容可绘制到标题栏区域内，使毛玻璃背板有内容可透出
    .clip(false)
    // 内容根节点即滚动容器：延伸至系统状态栏与导航条区域，页面背景铺满屏幕
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onDidScroll((_xOffset: number, yOffset: number) => {
      let offset = this.scroller.currentOffset();
      this.onScrollDelta(yOffset, offset.yOffset);
    })
    .onScrollEdge((edge: Edge) => {
      if (edge === Edge.Top) {
        this.onScrollDelta(-999, 0);
      }
    })
  }
}
