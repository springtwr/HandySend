import { DesignTokens } from '../common/DesignTokens';
import { getPageMargin, PageTitlePadding } from '../common/Breakpoints';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import {
  getSubPageContentMaxWidth,
  getSubPageSidebarInsetVp,
  getSubPageTitlePaddingVp
} from '../common/PageLayout';
import { deviceInfo } from '@kit.BasicServicesKit';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { VerifyViewModel } from '../viewmodel/VerifyViewModel';
import { TabSegmentButtonV2, SegmentButtonV2Items, uiObserver, window } from '@kit.ArkUI';

@ComponentV2
export struct VerifyPage {
  // 系统宽度断点（随窗口尺寸变化自动刷新，宽屏限宽用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：宽屏侧边栏右侧列内容居中偏移与标题栏对齐用
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Local viewModel: VerifyViewModel = new VerifyViewModel();
  @Local selectedIndex: number = 0;
  // 路由参数（经 VerifyPageBuilder 传入，结构与旧 pushUrl params 一致）
  @Param pageParam: Object = new Object()
  private swiperController: SwiperController = new SwiperController();
  // 内容滚动控制器：矮窗（手机横屏等）下纵向滚动查看，并驱动标题栏滚动模糊
  private scroller: Scroller = new Scroller();
  // 验证区最小高度：与图标模式自然高度对齐（4 行图标网格 + 卡片内边距），
  // 文本模式内容不足时撑到该高度、内容超过时才自适应，避免两页高度悬殊
  private readonly verifyAreaMinHeight: number =
    DesignTokens.regularFont.displayS * 4 + DesignTokens.space.tiny * 8 + DesignTokens.space.md * 2;
  // 官方分段按钮（TabSegmentButtonV2）选项集合：图标 / 文本 两种验证视图
  // 官方示例写法：SegmentButtonV2Items 直接以选项字面量数组构造
  private segmentItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.verify_icon_mode') },
    { text: $r('app.string.verify_hex_mode') }
  ]);

  // NavDestination 返回栈（onReady 注入）

  aboutToAppear(): void {
    // MaterialIcons 字体已在 EntryAbility 中全局注册——此处无需再注册

    let params: Record<string, string> = this.pageParam as Record<string, string>;
    if (params !== undefined) {
      const localFingerprint: string =
        params['localFingerprint'] !== undefined ? params['localFingerprint'] as string : '';
      const remoteFingerprint: string =
        params['remoteFingerprint'] !== undefined ? params['remoteFingerprint'] as string : '';
      this.viewModel.loadFingerprints(localFingerprint, remoteFingerprint);
    }
  }

  // 内容最大宽度：仅宽屏侧边栏右侧列限宽，其余形态全宽
  private getContentMaxWidth(): Length {
    return getSubPageContentMaxWidth(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
  }

  // 宽屏侧边栏形态下内容列左侧让出的侧边栏宽度
  private getSidebarInsetVp(): number {
    return getSubPageSidebarInsetVp(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
  }

  // 标题栏左右内边距：触摸贴边、指针跟随内容居中偏移
  private getTitlePadding(): PageTitlePadding {
    return getSubPageTitlePaddingVp(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType, this.windowSize.width);
  }

  build() {
    HdsNavDestination() {
      Row() {
        // 内容区：矮窗（手机横屏等）下可纵向滚动；Swiper 仅负责图标 / 文本两页横向切换
        Scroll(this.scroller) {
          Column() {
            // 胶囊分段选择器（图标 / 文本），紧凑不占满宽
            // 采用官方 SegmentButtonV2（TabSegmentButtonV2）：华为标准"内容区切换"分段控件
            TabSegmentButtonV2({
              items: this.segmentItems,
              selectedIndex: this.selectedIndex,
              $selectedIndex: (index: number) => {
                // 立即同步高亮（不等 Swiper 动画播完），并驱动 Swiper 滑动切换
                this.selectedIndex = index;
                this.swiperController.changeIndex(index, true);
              },
              enableStateAnimation: true
            })
              .width(164)
              .alignSelf(ItemAlign.Center)

            // 描述性文本（居中）
            Text($r('app.string.verify_instruction'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: DesignTokens.space.sm, bottom: DesignTokens.space.lg })

            // 验证区域：图标 / 文本，Swiper 提供滑动切换与转场动画。
            // 不设 layoutWeight/height('100%')：高度自适应内容，避免卡片被拉满整页导致下方大片空白
            Swiper(this.swiperController) {
              // 图标模式
              Column() {
                Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center }) {
                  Repeat(this.viewModel.combinedIcons).each((ri: RepeatItem<string>) => {
                    Text(ri.item)
                      .fontSize(DesignTokens.regularFont.displayS)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontFamily('MaterialIcons')
                      .fontColor($r('app.color.text_primary'))
                      .width('25%')
                      .textAlign(TextAlign.Center)
                      .padding(DesignTokens.space.tiny)
                  }).key((item: string, index: number) => index.toString())
                }
                .width('100%')
              }
              .width('100%')
              .constraintSize({ minHeight: this.verifyAreaMinHeight })
              .justifyContent(FlexAlign.Center)
              .padding(DesignTokens.space.md)
              .backgroundColor($r('app.color.card_background'))
              .borderRadius(DesignTokens.radius.lg)
              .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
              // 图标验证码为图形字符，读屏无意义；需验证时由分段控件切换到文本模式读取指纹
              .accessibilityLevel('no-hide-descendants')

              // 文本模式
              Column() {
                Text(this.viewModel.combinedFingerprint)
                  .fontSize(DesignTokens.regularFont.bodyM)
                  .fontColor($r('app.color.text_primary'))
                  .fontFamily('monospace')
                  .wordBreak(WordBreak.BREAK_ALL)
                  .textAlign(TextAlign.Center)
                  .copyOption(CopyOptions.LocalDevice)
                  .width('100%')
              }
              .width('100%')
              .constraintSize({ minHeight: this.verifyAreaMinHeight })
              .justifyContent(FlexAlign.Center)
              .padding(DesignTokens.space.md)
              .backgroundColor($r('app.color.card_background'))
              .borderRadius(DesignTokens.radius.lg)
              .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
            }
            // 关闭循环滑动（loop 默认开启，会导致标签可无限循环切换）
            .loop(false)
            // 滑动动画开始时即同步标签高亮（onChange 要等动画播完才回调，造成延时）
            .onAnimationStart((_index: number, targetIndex: number) => {
              this.selectedIndex = targetIndex;
            })
            .onChange((index: number) => {
              this.selectedIndex = index;
            })
            .indicator(false)
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({
            left: getPageMargin(this.breakpointInfo.widthBreakpoint),
            right: getPageMargin(this.breakpointInfo.widthBreakpoint),
            bottom: DesignTokens.space.xl
          })
        }
        .layoutWeight(1)
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(getPageScrollBarState())
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: this.getContentMaxWidth() })
        .edgeEffect(EdgeEffect.Spring)
        // 滚动容器不裁剪：滚动中的内容可绘制到标题栏区域内，使毛玻璃背板有内容可透出
        .clip(false)
        // Scroll 设置高度限制后内容较少时默认居中，显式顶部对齐
        .align(Alignment.Top)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      // 内容从顶部排列，避免内容不满一屏时被交叉轴默认居中
      .alignItems(VerticalAlign.Top)
      .padding({ left: this.getSidebarInsetVp() })
      .backgroundColor($r('app.color.page_background'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    // 子页面容器背景覆盖至标题栏区域：无内容经过时标题栏底色与页面背景一致，不露出系统默认底色
    .backgroundColor($r('app.color.page_background'))
    .titleBar(buildImmersiveTitleBar({
      title: $r('app.string.verify_title'),
      startPaddingVp: this.getTitlePadding().start,
      endPaddingVp: this.getTitlePadding().end
    }))
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}

// 路由表引用：VerifyPageBuilder(name, param)
@Builder
export function VerifyPageBuilder(name: string, param: Object) {
  VerifyPage({ pageParam: param })
}
