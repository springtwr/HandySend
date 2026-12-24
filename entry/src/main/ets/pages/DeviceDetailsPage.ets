import { uiObserver, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { DesignTokens } from '../common/DesignTokens';
import { buttonLabelStyle } from '../common/Typography';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { getPageMargin, PageTitlePadding } from '../common/Breakpoints';
import {
  getSubPageContentMaxWidth,
  getSubPageSidebarInsetVp,
  getSubPageTitlePaddingVp
} from '../common/PageLayout';
import { DeviceDetailsViewModel } from '../viewmodel/DeviceDetailsViewModel';
import { ipShortCode } from '../utils/NetworkPresentation';
import { VerifyPageParams } from '../model/Types';
import { getStringSync, resolveTextSync } from '../utils/ResourceUtil';
import { formatKeyValueAccessibilityText } from '../utils/AccessibilityUtil';

@ComponentV2
export struct DeviceDetailsPage {
  // 系统宽度断点（随窗口尺寸变化自动刷新，宽屏限宽用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：宽屏侧边栏右侧列内容居中偏移与标题栏对齐用
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Local viewModel: DeviceDetailsViewModel = new DeviceDetailsViewModel();
  // 路由参数（经 DeviceDetailsPageBuilder 传入，结构与旧 pushUrl params 一致）
  @Param pageParam: Object = new Object()
  // NavDestination 返回栈（onReady 注入）
  private pathStack: NavPathStack = new NavPathStack()
  // 内容滚动控制器：绑定到子页面容器以驱动标题栏滚动模糊
  private scroller: Scroller = new Scroller()

  aboutToAppear(): void {
    let params: Record<string, string | number | boolean> = this.pageParam as Record<string, string | number | boolean>;
    if (params !== undefined) {
      const alias: string = params['alias'] as string;
      const ip: string = params['ip'] as string;
      const port: number = params['port'] as number;
      const fingerprint: string = params['fingerprint'] as string;
      const version: string = params['version'] as string;
      const deviceModel: string = params['deviceModel'] as string;
      const deviceType: string = params['deviceType'] as string;
      const protocol: string = params['protocol'] as string;
      this.viewModel.loadDevice(alias, ip, port, fingerprint, version, deviceModel, deviceType, protocol,
        readStringParam(params, 'source', 'localsend'),
        readStringParam(params, 'mtaSenderIdHex', ''),
        readStringParam(params, 'mtaBleAddress', ''),
        readNumberParam(params, 'mtaBrandId', -1),
        readStringParam(params, 'mtaBrandName', ''));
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

  // 操作按钮朗读文本：解析资源为字符串，避免无障碍文本与 Button 资源名重复触发控件类型冗余检查
  private verifyActionLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.verify_device_button'));
  }

  private favoriteActionLabel(): string {
    return getStringSync(this.getUIContext(), this.viewModel.isFavoriteDevice ?
      $r('app.string.remove_favorite_button') : $r('app.string.add_favorite_button'));
  }

  build() {
    HdsNavDestination() {
      Row() {
        Scroll(this.scroller) {
          Column() {
            // 设备信息卡片
            Column() {
              if (this.viewModel.isMtaDevice) {
                // MTA：品牌图标、别名与来源/品牌徽标整体居中，与 LocalSend 头部布局一致
                Column({ space: DesignTokens.space.tiny }) {
                  Image(this.viewModel.mtaBrandIcon)
                    .width(DesignTokens.size.iconLg)
                    .height(DesignTokens.size.iconLg)
                    .accessibilityLevel('no')

                  Text(this.viewModel.deviceAlias)
                    .fontSize(DesignTokens.regularFont.titleM)
                    .fontWeight(FontWeight.Bold)
                    .fontColor($r('app.color.text_primary'))
                    .width('100%')
                    .textAlign(TextAlign.Center)
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  Row({ space: DesignTokens.space.tiny }) {
                    Text($r('app.string.mta_source_badge'))
                      .fontSize(DesignTokens.regularFont.bodyS)
                      .fontColor($r('app.color.brand_text'))
                      .backgroundColor($r('app.color.brand_soft_bg'))
                      .padding({
                        left: DesignTokens.space.tiny,
                        right: DesignTokens.space.tiny,
                        top: DesignTokens.space.mini,
                        bottom: DesignTokens.space.mini
                      })
                      .borderRadius(DesignTokens.radius.sm)

                    Text(this.viewModel.mtaBrandBadge)
                      .fontSize(DesignTokens.regularFont.bodyS)
                      .fontColor($r('app.color.brand_text'))
                      .backgroundColor($r('app.color.brand_soft_bg'))
                      .padding({
                        left: DesignTokens.space.tiny,
                        right: DesignTokens.space.tiny,
                        top: DesignTokens.space.mini,
                        bottom: DesignTokens.space.mini
                      })
                      .borderRadius(DesignTokens.radius.sm)
                  }
                  .width('100%')
                  .justifyContent(FlexAlign.Center)
                }
                .width('100%')
              } else {
                Text(this.viewModel.deviceAlias)
                  .fontSize(DesignTokens.regularFont.titleM)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_primary'))

                Row({ space: DesignTokens.space.tiny }) {
                  Text(ipShortCode(this.viewModel.deviceIp))
                    .fontSize(DesignTokens.regularFont.bodyS)
                    .fontColor($r('app.color.brand_text'))
                    .backgroundColor($r('app.color.brand_soft_bg'))
                    .padding({
                      left: DesignTokens.space.tiny,
                      right: DesignTokens.space.tiny,
                      top: DesignTokens.space.mini,
                      bottom: DesignTokens.space.mini
                    })
                    .borderRadius(DesignTokens.radius.sm)

                  Text(this.viewModel.deviceModel)
                    .fontSize(DesignTokens.regularFont.bodyS)
                    .fontColor($r('app.color.brand_text'))
                    .backgroundColor($r('app.color.brand_soft_bg'))
                    .padding({
                      left: DesignTokens.space.tiny,
                      right: DesignTokens.space.tiny,
                      top: DesignTokens.space.mini,
                      bottom: DesignTokens.space.mini
                    })
                    .borderRadius(DesignTokens.radius.sm)
                }
                .margin({ top: DesignTokens.space.tiny })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
            .padding(DesignTokens.space.xl)

            // 信息详情
            Column() {
              this.infoRow($r('app.string.device_alias_label'), this.viewModel.deviceAlias)
              if (this.viewModel.isMtaDevice) {
                this.infoRow($r('app.string.device_source_label'), $r('app.string.mta_source_badge'))
                this.infoRow($r('app.string.mta_brand_label'), this.viewModel.mtaBrandBadge)
                this.infoRow($r('app.string.mta_peer_device_id_label'), this.viewModel.mtaSenderIdHex)
              } else {
                this.infoRow($r('app.string.device_ip_label'), this.viewModel.deviceIp)
                this.infoRow($r('app.string.device_port_label'), this.viewModel.devicePort.toString())
                this.infoRow($r('app.string.device_version_label'), this.viewModel.deviceVersion)
                this.infoRow($r('app.string.device_protocol_label'), this.viewModel.deviceProtocol)
                this.infoRow($r('app.string.device_fingerprint_label'),
                  this.viewModel.deviceFingerprint)
              }
            }
            .width('100%')
            .padding(DesignTokens.space.md)
            .backgroundColor($r('app.color.card_background'))
            .borderRadius(DesignTokens.radius.lg)
            .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
            .margin({ top: DesignTokens.space.md })

            // 操作按钮
            Column({ space: DesignTokens.space.sm }) {
              // 验证按钮：仅 LocalSend 设备支持指纹验证，MTA 无该能力
              if (!this.viewModel.isMtaDevice) {
                Button($r('app.string.verify_device_button'))
                  .width('100%')
                  .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                  .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
                  .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
                  .accessibilityText(this.verifyActionLabel())
                  .backgroundColor($r('app.color.brand_solid'))
                  .fontColor($r('app.color.text_on_color'))
                  .borderRadius(DesignTokens.radius.md)
                  .onClick(() => {
                    let verifyParams: VerifyPageParams = {
                      localFingerprint: this.viewModel.localFingerprint,
                      remoteFingerprint: this.viewModel.deviceFingerprint
                    };
                    this.pathStack.pushPathByName('VerifyPage', verifyParams);
                  })
              }

              // 收藏切换按钮
              Button(this.viewModel.isFavoriteDevice ? $r('app.string.remove_favorite_button') :
                $r('app.string.add_favorite_button'))
                .width('100%')
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
                .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
                .accessibilityText(this.favoriteActionLabel())
                .enabled(this.viewModel.canFavoriteDevice)
                .opacity(this.viewModel.canFavoriteDevice ? 1 : 0.4)
                // 次要按钮使用品牌浅底 + 品牌文字：浅色页面灰底上能与背景明确区分，且与其它页面的次要操作一致
                .backgroundColor(
                  this.viewModel.isFavoriteDevice ? $r('app.color.danger_solid') : $r('app.color.brand_soft_bg'))
                .fontColor(
                  this.viewModel.isFavoriteDevice ? $r('app.color.text_on_color') : $r('app.color.brand_text'))
                .border({
                  width: DesignTokens.component.borderSlim,
                  color: this.viewModel.isFavoriteDevice ? $r('app.color.danger_solid') : $r('app.color.brand_soft_bg')
                })
                .borderRadius(DesignTokens.radius.md)
                .accessibilityDescription(this.favoriteUnavailableDescription())
                .onClick(() => {
                  this.viewModel.toggleFavorite();
                })
            }
            .width('100%')
            .margin({ top: DesignTokens.space.lg })
          }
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
      title: $r('app.string.device_details_title'),
      startPaddingVp: this.getTitlePadding().start,
      endPaddingVp: this.getTitlePadding().end
    }))
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onReady((ctx: NavDestinationContext) => {
      this.pathStack = ctx.pathStack;
    })
  }

  /** 收藏按钮不可用时的原因说明（可用时为空串，不附加说明）。 */
  private favoriteUnavailableDescription(): string {
    if (this.viewModel.canFavoriteDevice) {
      return '';
    }
    return getStringSync(this.getUIContext(), $r('app.string.a11y_favorite_unavailable'));
  }

  @Builder
  infoRow(label: ResourceStr, value: ResourceStr): void {
    Row() {
      Text(label)
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_secondary'))
        .width('40%')
        .accessibilityLevel('no')

      Text(value)
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
        .textAlign(TextAlign.End)
        // 指纹等 hex 长串强制断行，避免溢出
        .wordBreak(WordBreak.BREAK_ALL)
        .accessibilityLevel('no')
    }
    .width('100%')
    .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .accessibilityGroup(true)
    .accessibilityLevel('yes')
    .accessibilityText(formatKeyValueAccessibilityText(this.getUIContext(), label,
      resolveTextSync(this.getUIContext(), value)))
  }
}

// 路由表引用：DeviceDetailsPageBuilder(name, param)
@Builder
export function DeviceDetailsPageBuilder(name: string, param: Object) {
  DeviceDetailsPage({ pageParam: param })
}

/** 读取字符串路由参数（类型不符/缺省时返回回退值；避免新增类型断言） */
function readStringParam(params: Record<string, string | number | boolean>, key: string,
  fallback: string): string {
  let value: string | number | boolean = params[key];
  return typeof value === 'string' ? value : fallback;
}

/** 读取数字路由参数（类型不符/缺省时返回回退值） */
function readNumberParam(params: Record<string, string | number | boolean>, key: string,
  fallback: number): number {
  let value: string | number | boolean = params[key];
  return typeof value === 'number' ? value : fallback;
}
