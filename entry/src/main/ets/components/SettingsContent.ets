import { DesignTokens } from '../common/DesignTokens';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { SettingGroupDescriptor } from '../model/transfer/Registries';
import { listSettingsGroups } from '../service/transfer/SettingsGroupRegistry';
import { SettingsViewModel } from '../viewmodel/SettingsViewModel';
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
  // 滚动控制器由壳层下传：壳层需将它绑定到导航组件（驱动标题栏滚动模糊）与页签控制器
  @Require @Param scroller: Scroller
  // 滚动内容内层左右留白（vp）：壳层按内容限宽居中偏移 + 页边距 + 16vp 下发，Scroll 本体铺满可用宽度
  @Param contentSidePadding: number = DesignTokens.space.md
  // 壳层触发的服务器重启（待生效卡片）：用于设置页状态行同步显示重启动画
  @Param externalRestarting: boolean = false
  @Event onScrollDelta: (deltaY: number, absY: number) => void = (_deltaY: number, _absY: number) => {
  }
  // 打开诊断日志页意图：本组件不持有导航栈，继续上抛由壳层执行
  @Event onOpenDiagnosticLogs: () => void = () => {
  }

  aboutToAppear(): void {
    this.viewModel.loadInitialData();
    this.viewModel.subscribe();
  }

  aboutToDisappear(): void {
    this.viewModel.unsubscribe();
  }

  /** 分组标题（标题由注册表描述符提供）。 */
  @Builder
  groupTitle(title: ResourceStr) {
    Text(title)
      .fontSize(DesignTokens.font.subtitleM)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.text_primary'))
      .width('100%')
      .margin({ top: DesignTokens.space.lg })
  }

  /** 按分组键装配对应分区组件（未注册分区组件的分组不渲染内容，支持桩协议扩展验证）。 */
  @Builder
  groupSections(descriptor: SettingGroupDescriptor) {
    if (descriptor.sectionKey === 'general') {
      GeneralSettingsSection({ viewModel: this.viewModel })
    } else if (descriptor.sectionKey === 'localsend') {
      // LocalSend 分组：单卡片（服务器状态 / 请求确认 / 下载请求 / 高级设置）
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
        // 分组顺序与组成由设置分组注册表驱动；分组标题是否渲染同样由描述符能力决定
        // （首分组不渲染标题，其卡片直接作为内容区首元素）
        Repeat(listSettingsGroups()).each((ri: RepeatItem<SettingGroupDescriptor>) => {
          if (ri.item.showTitle !== false) {
            this.groupTitle(ri.item.title)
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
