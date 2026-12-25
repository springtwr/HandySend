import { uiObserver, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { ShareLinkViewModel } from '../viewmodel/ShareLinkViewModel';
import { WebAccessEntryCard } from '../views/WebAccessEntryCard';
import { WebQrCodeCard } from '../views/WebQrCodeCard';
import { DesignTokens } from '../common/DesignTokens';
import { buttonLabelStyle } from '../common/Typography';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { EmptyState } from '../components/EmptyState';
import { NoticeBanner, NoticeBannerTone, endNoticeEpisode } from '../components/NoticeBanner';
import { getPageMargin, isNarrowWidth, PageTitlePadding, WidthBreakpointType } from '../common/Breakpoints';
import { compactQrSize, isCompactWebWindow } from '../model/WebShareLayout';
import {
  getSubPageContentMaxWidth,
  getSubPageSidebarInsetVp,
  getSubPageTitlePaddingVp
} from '../common/PageLayout';
import { WEB_DOWNLOAD_KEY } from '../service/transfer/adapters/WebDownloadAdapter';
import { WEB_UPLOAD_KEY } from '../service/transfer/adapters/WebUploadAdapter';
import { cancelSessions, confirmDisableDirection } from '../service/transfer/ProtocolDisableGuard';
import { TransferSession } from '../model/transfer/TransferSession';
import { getStringSync } from '../utils/ResourceUtil';
import { announceResource } from '../utils/AccessibilityUtil';

// 二维码边长（vp）：sm/md 取设计令牌基准，lg/xl 逐档放大，避免大屏上相对过小
const QR_SIZE_BY_BREAKPOINT: WidthBreakpointType<number> =
  new WidthBreakpointType<number>(DesignTokens.size.qrCodeSize, 240, 280, 320)

/**
 * ShareLinkPage — 网页传输面板（MVVM：View 只做组装与渲染）。
 *
 * 单一页面：总开关控制网页服务；中部出示二维码、访问码与手动访问地址；
 * 底部提供“允许对方上传”、上传免确认与启停按钮。
 * 总开关关闭时中部提示服务已关闭、底部给出开启按钮；
 * 总开关开启时顶部按需给出警告横幅底部给出停止按钮。
 * 矮窗（高度低于阈值）且存在可出示的分享内容时切换卡片式紧凑布局（宽矮窗左右两栏 / 窄矮窗上下排布），其余形态保持常规结构。
 *
 * 进行中的传输由统一会话引擎呈现在任务页与详情页。
 * 关闭面板不停服务：服务由面板内的停止按钮显式停止。
 */
@ComponentV2
export struct ShareLinkPage {
  // 系统宽度断点（随窗口尺寸变化自动刷新，宽屏限用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：宽屏侧边栏右侧列内容居中偏移与标题栏对齐用
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Local viewModel: ShareLinkViewModel = new ShareLinkViewModel();
  @Local private isNavigatingBack: boolean = false;
  // 矮窗紧凑布局二维码可用区域（vp，由内容容器 onAreaChange 获取）：用于按可用高度反算二维码边长
  @Local private compactQrAreaWidthVp: number = 0;
  @Local private compactQrAreaHeightVp: number = 0;
  // NavDestination 返回栈（onReady 注入）
  private pathStack: NavPathStack = new NavPathStack()
  // 内容滚动控制器：绑定到子页面容器以驱动标题栏滚动模糊
  private scroller: Scroller = new Scroller()
  // 当前生效的顶部警告 episode key：条件切换/消失时结束旧 episode
  private activeTopWarningKey: string = ''

  onBackPress(): boolean {
    if (this.isNavigatingBack) {
      return true;
    }
    // 收起面板不停服务：服务由关闭按钮显式关闭
    this.isNavigatingBack = true;
    this.pathStack.pop();
    return true;
  }

  aboutToAppear(): void {
    this.viewModel.loadShareInfo();
    // 总开关开启而服务尚未恢复时补一次启动；关闭时页面只出示已关闭提示
    this.viewModel.ensureWebService();
    this.syncTopWarningEpisode();
  }

  aboutToDisappear(): void {
    // 只退订：服务在面板关闭后继续运行
    this.viewModel.unsubscribeFromRepository();
    // 离开页面时结束当前顶部警告 episode 并复位，重进时同一警告仍存在允许再播一次，避免关闭期间切换残留抑制
    if (this.activeTopWarningKey.length > 0) {
      endNoticeEpisode(this.activeTopWarningKey);
      this.activeTopWarningKey = '';
    }
  }

  // 顶部警告相关状态变化：条件真正切换/消失时结束旧 episode，使同一警告复发可再次播报
  @Monitor('viewModel.webPortFallback', 'viewModel.sendDisabled', 'viewModel.shareUrl',
    'viewModel.sharedFileCount', 'viewModel.suppressNoFileWarning', 'viewModel.showHttpsHint')
  onTopWarningStateChange(): void {
    this.syncTopWarningEpisode();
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

  /** 当前断点下的二维码边长。 */
  private qrSize(): number {
    return QR_SIZE_BY_BREAKPOINT.getValue(this.breakpointInfo.widthBreakpoint);
  }

  /** 是否存在可出示的分享内容（服务开启、有可用接口且已启动）。 */
  private hasShareContent(): boolean {
    return !this.viewModel.sendDisabled && this.viewModel.webAddresses.length > 0 && this.isSendRunning();
  }

  /** 矮窗紧凑布局是否启用：窗口高度低于矮屏阈值且存在可出示的二维码（其余状态维持常规布局）。 */
  private useCompactLayout(): boolean {
    return isCompactWebWindow(this.windowSize.height) && this.hasShareContent();
  }

  /** 紧凑布局是否左右两栏：md 及以上宽度（手机横屏等）；窄屏（阔折叠外屏等）上下排布。 */
  private isCompactSideBySide(): boolean {
    return !isNarrowWidth(this.breakpointInfo.widthBreakpoint);
  }

  /** 记录紧凑布局二维码可用区域尺寸（vp）。 */
  private recordCompactQrArea(area: Area): void {
    if (typeof area.width !== 'number' || typeof area.height !== 'number') {
      return;
    }
    if (this.compactQrAreaWidthVp !== area.width) {
      this.compactQrAreaWidthVp = area.width;
    }
    if (this.compactQrAreaHeightVp !== area.height) {
      this.compactQrAreaHeightVp = area.height;
    }
  }

  /** 紧凑布局二维码边长：按可用区域反算，保证卡片与扫码提示在首屏完整可见。 */
  private compactQrSizeValue(): number {
    let areaHeight: number = this.compactQrAreaHeightVp;
    if (this.isCompactSideBySide()) {
      // 宽矮窗两栏：左栏二维码上下各留出与页面内边距一致的间距
      areaHeight -= DesignTokens.space.sm * 2;
    } else {
      // 窄矮窗单列：滚动内容顶部留出与页面顶部内边距一致的间距
      areaHeight -= DesignTokens.space.md;
    }
    return compactQrSize(this.qrSize(), this.compactQrAreaWidthVp, areaHeight);
  }

  /** 复制地址或访问码：成功后给出轻提示。 */
  private copyToClipboard(text: string): void {
    if (!this.viewModel.copyShareUrl(text)) {
      return;
    }
    try {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.copy_success'), duration: 1500 });
      announceResource(this.getUIContext(), $r('app.string.copy_success'));
    } catch (_e) {
      // 提示展示失败不影响复制结果
    }
  }

  // 发送方向服务是否就绪（地址存在即已启动；未挂载文件时顶部给无文件警告）
  private isSendRunning(): boolean {
    return this.viewModel.shareUrl.length > 0;
  }

  /** 关闭网页传输：有活跃下载/上传（含待确认）时先确认，确认后停止并中断会话。 */
  private closeWebTransfer(): void {
    let label: string = getStringSync(this.getUIContext(), $r('app.string.web_settings'));
    confirmDisableDirection(label, [WEB_DOWNLOAD_KEY, WEB_UPLOAD_KEY],
      (sessions: Array<TransferSession>) => {
        this.viewModel.stopWebTransfer().catch((_e: Error) => {
        });
        cancelSessions(sessions);
      });
  }

  /** 本次挂载的上传免确认开关。 */
  @Builder
  autoAcceptUploadRow() {
    Row() {
      Column({ space: DesignTokens.space.xxs }) {
        Text($r('app.string.web_access_auto_accept_upload_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .width('100%')

        Text($r('app.string.web_access_auto_accept_upload_desc'))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Toggle({ type: ToggleType.Switch, isOn: this.viewModel.autoAcceptUpload })
        .responseRegion({
          x: -8,
          y: -14,
          width: 52,
          height: DesignTokens.size.thumbSm
        })
        .onChange((isOn: boolean) => {
          this.viewModel.setAutoAcceptUpload(isOn);
        })
        .id('web_access_auto_accept_upload_toggle')
    }
    .width('100%')
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true, {
      stateControllerId: 'web_access_auto_accept_upload_toggle',
      actionControllerId: 'web_access_auto_accept_upload_toggle'
    })
  }

  /** 方向关闭按钮（红色胶囊，通栏沉底）。 */
  @Builder
  stopButton(label: Resource, action: () => void, id: string) {
    Button(label)
      .width('100%')
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
      .accessibilityText(label)
      .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
      .fontColor($r('app.color.text_on_color'))
      .backgroundColor($r('app.color.danger_solid'))
      .borderRadius(DesignTokens.radius.max)
      .onClick(action)
      .id(id)
  }

  /** 段内主操作按钮（蓝色胶囊，通栏沉底）。 */
  @Builder
  primaryButton(label: Resource, action: () => void, id: string) {
    Button(label)
      .width('100%')
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
      .accessibilityText(label)
      .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
      .fontColor($r('app.color.text_on_color'))
      .backgroundColor($r('app.color.brand_solid'))
      .borderRadius(DesignTokens.radius.max)
      .onClick(action)
      .id(id)
  }

  /** 当前顶部警告的 episode key（无警告时返回空串）：端口回退优先，其次是无文件/证书提示。 */
  private topWarningKey(): string {
    if (this.viewModel.webPortFallback) {
      return 'share_port_fallback';
    }
    if (this.viewModel.sendDisabled || !this.isSendRunning()) {
      return '';
    }
    if (this.viewModel.shouldShowNoFileWarning()) {
      return 'share_no_file';
    }
    if (this.viewModel.showHttpsHint) {
      return 'share_https_hint';
    }
    return '';
  }

  /** 顶部是否会出现警告横幅：端口回退优先，其次是无文件/证书提示。 */
  private hasTopWarning(): boolean {
    return this.topWarningKey().length > 0;
  }

  // 仅在顶部警告条件真正切换/消失时结束旧 episode，避免页面重建/切换导致重复或漏抑制
  private syncTopWarningEpisode(): void {
    let nextKey: string = this.topWarningKey();
    if (this.activeTopWarningKey.length > 0 && this.activeTopWarningKey !== nextKey) {
      endNoticeEpisode(this.activeTopWarningKey);
    }
    this.activeTopWarningKey = nextKey;
  }

  /** 端口回退标题：默认端口被占用。 */
  private portFallbackTitle(): string {
    let template: string = getStringSync(this.getUIContext(),
      $r('app.string.web_port_fallback_title'));
    return template.replace('%d', String(this.viewModel.webPreferredPort));
  }

  /** 端口回退说明：实际改用端口与更换入口。 */
  private portFallbackBody(): string {
    let template: string = getStringSync(this.getUIContext(),
      $r('app.string.web_port_fallback_warning'));
    return template.replace('%d', String(this.viewModel.webActualPort));
  }

  /**
   * 顶部警告：端口回退优先；再按无文件 / 加密证书提示互斥展示。
   */
  @Builder
  buildTopWarning() {
    if (this.viewModel.webPortFallback) {
      NoticeBanner({
        tone: NoticeBannerTone.warning,
        title: this.portFallbackTitle(),
        bodyText: this.portFallbackBody(),
        announceOnAppear: true,
        announceKey: 'share_port_fallback'
      })
    } else if (!this.viewModel.sendDisabled && this.isSendRunning()) {
      if (this.viewModel.shouldShowNoFileWarning()) {
        NoticeBanner({
          tone: NoticeBannerTone.warning,
          title: $r('app.string.web_access_no_file_warning'),
          announceOnAppear: true,
          announceKey: 'share_no_file'
        })
      } else if (this.viewModel.showHttpsHint) {
        NoticeBanner({
          tone: NoticeBannerTone.warning,
          title: $r('app.string.web_share_https_title'),
          bodyText: $r('app.string.web_share_https_hint'),
          announceOnAppear: true,
          announceKey: 'share_https_hint'
        })
      }
    }
  }

  /** 网页传输中部：二维码、访问码与手动访问地址。 */
  @Builder
  buildWebMiddle() {
    if (this.viewModel.sendDisabled) {
      EmptyState({
        mainText: $r('app.string.share_link_disabled_hint'),
        useCard: false
      })
    } else if (this.viewModel.webAddresses.length === 0) {
      EmptyState({
        mainText: $r('app.string.web_access_no_interface'),
        useCard: false
      })
    } else if (!this.isSendRunning()) {
      EmptyState({
        mainText: $r('app.string.web_access_unavailable'),
        useCard: false
      })
    } else {
      WebAccessEntryCard({
        url: this.viewModel.shareUrl,
        accessCode: this.viewModel.accessCode,
        qrSize: this.qrSize(),
        addresses: this.viewModel.webAddresses,
        selectedAddressIp: this.viewModel.selectedAddressIp,
        onCopy: (url: string) => {
          this.copyToClipboard(url);
        },
        onCopyAccessCode: (code: string) => {
          this.copyToClipboard(code);
        },
        onSelectAddress: (ip: string) => {
          this.viewModel.selectWebAddress(ip);
        }
      })
    }
  }

  /** 允许对方上传：总开关开启时展示。 */
  @Builder
  uploadAllowRow() {
    Row() {
      Column({ space: DesignTokens.space.xxs }) {
        Text($r('app.string.web_receive_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .width('100%')

        Text($r('app.string.web_receive_desc'))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Toggle({ type: ToggleType.Switch, isOn: this.viewModel.uploadAllowed })
        .responseRegion({
          x: -8,
          y: -14,
          width: 52,
          height: DesignTokens.size.thumbSm
        })
        .onChange((isOn: boolean) => {
          this.viewModel.setUploadAllowed(isOn).catch((_e: Error) => {
          });
        })
        .id('web_access_allow_upload_toggle')
    }
    .width('100%')
    .constraintSize({ minHeight: DesignTokens.size.thumbSm })
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true, {
      stateControllerId: 'web_access_allow_upload_toggle',
      actionControllerId: 'web_access_allow_upload_toggle'
    })
  }

  /** 网页传输底栏：允许上传、上传免确认与启停按钮。 */
  @Builder
  buildWebActions() {
    if (this.viewModel.sendDisabled) {
      this.primaryButton($r('app.string.web_access_start_send'),
        () => {
          this.viewModel.enableWebTransfer();
        }, 'web_access_enable_send_btn')
    } else {
      Column() {
        this.uploadAllowRow()
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      if (this.viewModel.uploadAllowed) {
        Column() {
          this.autoAcceptUploadRow()
        }
        .width('100%')
        .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      }
      this.stopButton($r('app.string.web_access_stop'),
        () => {
          this.closeWebTransfer();
        }, 'web_access_stop_share_btn')
    }
  }

  /** 紧凑布局设置卡片：允许上传与上传免确认开关行（复用底栏行，卡片自身提供统一内边距）。 */
  @Builder
  compactSettingsCard() {
    Column() {
      this.uploadAllowRow()
      if (this.viewModel.uploadAllowed) {
        Divider()
          .color($r('app.color.border_light'))
          .margin({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
        this.autoAcceptUploadRow()
      }
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(DesignTokens.radius.lg)
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
  }

  /** 紧凑布局访问信息卡片。 */
  @Builder
  compactAccessCard() {
    WebAccessEntryCard({
      url: this.viewModel.shareUrl,
      accessCode: this.viewModel.accessCode,
      compact: true,
      addresses: this.viewModel.webAddresses,
      selectedAddressIp: this.viewModel.selectedAddressIp,
      onCopy: (url: string) => {
        this.copyToClipboard(url);
      },
      onCopyAccessCode: (code: string) => {
        this.copyToClipboard(code);
      },
      onSelectAddress: (ip: string) => {
        this.viewModel.selectWebAddress(ip);
      }
    })
  }

  /** 紧凑布局停止按钮（通栏红胶囊）。 */
  @Builder
  compactStopButton() {
    this.stopButton($r('app.string.web_access_stop'),
      () => {
        this.closeWebTransfer();
      }, 'web_access_stop_share_btn')
  }

  /** 紧凑布局·窄宽上下排布（阔折叠外屏等）：二维码卡片置于首位并优先保证首屏完整展示，其余卡片在下方同列滚动。 */
  @Builder
  compactNarrowBody() {
    Row() {
      Column() {
        Scroll(this.scroller) {
          Column({ space: DesignTokens.space.md }) {
            WebQrCodeCard({
              url: this.viewModel.shareUrl,
              qrSize: this.compactQrSizeValue()
            })

            if (this.hasTopWarning()) {
              Column() {
                this.buildTopWarning()
              }
              .width('100%')
            }

            this.compactAccessCard()
            this.compactSettingsCard()
            this.compactStopButton()
          }
          .width('100%')
          .padding({
            top: DesignTokens.space.md,
            bottom: DesignTokens.space.xl
          })
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .scrollBar(getPageScrollBarState())
        .clip(true)
        .align(Alignment.Top)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      .onAreaChange((_oldValue: Area, newValue: Area) => {
        this.recordCompactQrArea(newValue);
      })
    }
    .width('100%')
    .height('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint)
    })
  }

  /** 紧凑布局·宽矮窗左右两栏（手机横屏等）：左栏二维码白卡居中，右栏滚动承载信息卡片与操作。 */
  @Builder
  compactWideBody() {
    Row({ space: DesignTokens.space.md }) {
      Column() {
        Scroll() {
          Column() {
            WebQrCodeCard({
              url: this.viewModel.shareUrl,
              qrSize: this.compactQrSizeValue()
            })
              .margin({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
          }
          .width('100%')
          .constraintSize({ minHeight: '100%' })
          .justifyContent(FlexAlign.Center)
        }
        .width('100%')
        .height('100%')
        .scrollBar(getPageScrollBarState())
        .clip(true)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .layoutWeight(1)
      .height('100%')
      .onAreaChange((_oldValue: Area, newValue: Area) => {
        this.recordCompactQrArea(newValue);
      })

      Scroll(this.scroller) {
        Column({ space: DesignTokens.space.md }) {
          if (this.hasTopWarning()) {
            Column() {
              this.buildTopWarning()
            }
            .width('100%')
          }

          this.compactAccessCard()
          this.compactSettingsCard()
          this.compactStopButton()
        }
        .width('100%')
        .padding({
          top: DesignTokens.space.sm,
          bottom: DesignTokens.space.sm
        })
      }
      .layoutWeight(1)
      .height('100%')
      .scrollBar(getPageScrollBarState())
      .clip(true)
      .align(Alignment.Top)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    .width('100%')
    .height('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint)
    })
  }

  /** 常规布局：与原页面保持一致（顶部警告与居中展示区、底栏常驻操作区）。 */
  @Builder
  regularBody() {
    Column() {
      // 顶部区：警告横幅、访问码组与二维码组
      Column() {
        if (this.hasTopWarning()) {
          Column() {
            this.buildTopWarning()
          }
          .width('100%')
          .padding({
            left: getPageMargin(this.breakpointInfo.widthBreakpoint),
            right: getPageMargin(this.breakpointInfo.widthBreakpoint),
            top: DesignTokens.space.md
          })
        }

        Scroll(this.scroller) {
          Column() {
            this.buildWebMiddle()
          }
          .width('100%')
          .constraintSize({ minHeight: '100%' })
          .justifyContent(FlexAlign.Center)
          .padding({
            left: getPageMargin(this.breakpointInfo.widthBreakpoint),
            right: getPageMargin(this.breakpointInfo.widthBreakpoint),
            top: DesignTokens.space.md,
            bottom: DesignTokens.space.md
          })
        }
        .layoutWeight(1)
        .scrollBar(getPageScrollBarState())
        // 顶部已有警告横幅：裁剪滚动内容，避免访问码/二维码滚过横幅与标题栏
        .clip(true)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .layoutWeight(1)

      // 底栏：允许上传 / 上传免确认 + 启停按钮（常驻底部，不随内容滚动）
      Column({ space: DesignTokens.space.md }) {
        this.buildWebActions()
      }
      .width('100%')
      .padding({
        left: getPageMargin(this.breakpointInfo.widthBreakpoint),
        right: getPageMargin(this.breakpointInfo.widthBreakpoint),
        bottom: DesignTokens.space.md
      })
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .width('100%')
    .height('100%')
  }

  build() {
    HdsNavDestination() {
      Row() {
        Column() {
          if (this.useCompactLayout()) {
            if (this.isCompactSideBySide()) {
              this.compactWideBody()
            } else {
              this.compactNarrowBody()
            }
          } else {
            this.regularBody()
          }
        }
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: this.getContentMaxWidth() })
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
      title: $r('app.string.web_settings'),
      startPaddingVp: this.getTitlePadding().start,
      endPaddingVp: this.getTitlePadding().end
    }))
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onBackPressed(() => {
      return this.onBackPress();
    })
    .onReady((ctx: NavDestinationContext) => {
      this.pathStack = ctx.pathStack;
    })
  }
}

// 路由表引用：ShareLinkPageBuilder(name, param)
@Builder
export function ShareLinkPageBuilder(name: string, param: Object) {
  ShareLinkPage()
}
