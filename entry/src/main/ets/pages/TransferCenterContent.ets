/**
 * TransferCenterContent.ets — 任务页内容组件
 *
 * 聚合全部会话与任务历史，作为主页「任务」页签的内容使用。
 * 视图模型与滚动控制器均由应用外壳持有并下传；标题栏与「文件接收历史 / 清空任务历史」入口
 * 统一由应用外壳承载。会话详情统一经 SessionDetailPage（按统一会话标识进入）。
 */

import { TransferCenterList } from '../views/transfer/TransferCenterList';
import { TransferCenterViewModel } from '../viewmodel/TransferCenterViewModel';
import { DesignTokens } from '../common/DesignTokens';

@ComponentV2
export struct TransferCenterContent {
  // 视图模型与滚动控制器均由应用外壳持有并下传：标题栏入口与列表共享同一份历史状态与滚动位置
  @Require @Param viewModel: TransferCenterViewModel
  @Require @Param scroller: Scroller
  // 列表内层左右留白（vp）：应用外壳按内容限宽居中偏移 + 断点页边距下发，List 本体铺满可用宽度
  @Param contentSidePadding: number = DesignTokens.space.md
  @Event onNavigateTo: (name: string, param: Object | undefined) => void =
    (_name: string, _param: Object | undefined) => {
    }
  @Event onScrollDelta: (deltaY: number, absY: number) => void = (_deltaY: number, _absY: number) => {
  }
  // 首个可见行下标上抛：供应用外壳判断最新任务行是否仍在视口内
  @Event onFirstVisibleIndexChange: (index: number) => void = (_index: number) => {
  }

  private openSession(sessionId: string): void {
    let params: Record<string, string> = { 'sessionId': sessionId };
    this.onNavigateTo('SessionDetailPage', params);
  }

  build() {
    Column() {
      // 列表为内容区首个子组件：标题栏入口（文件接收历史 / 清空任务历史）与页面标题均由外层标题栏承载，
      // 页内不再提供任何顶部操作行
      TransferCenterList({
        viewModel: this.viewModel,
        scroller: this.scroller,
        contentSidePadding: this.contentSidePadding,
        onOpenSession: (sessionId: string) => {
          this.openSession(sessionId);
        },
        onScrollDelta: (deltaY: number, absY: number) => {
          this.onScrollDelta(deltaY, absY);
        },
        onFirstVisibleIndexChange: (index: number) => {
          this.onFirstVisibleIndexChange(index);
        }
      })
        .layoutWeight(1)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
