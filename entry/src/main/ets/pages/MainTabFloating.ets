import {
  AlertDialogV2,
  AdvancedDialogV2Button,
  ComponentContent,
  curves,
  promptAction,
  uiObserver,
  window
} from '@kit.ArkUI';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { unifiedDataChannel, uniformTypeDescriptor } from '@kit.ArkData';
import {
  HdsAnimationMode,
  HdsNavigation,
  HdsNavigationIconOptions,
  HdsNavigationMenuContentOptions,
  HdsNavigationMenuItemOptions,
  HdsNavigationTitleBarOptions,
  HdsNavigationTitleMode,
  HdsTabs,
  HdsTabsController,
  DividerMode,
  hdsMaterial
} from '@kit.UIDesignKit';
import {
  getPageContentOffsetVp, getPageMargin, getPageTitlePaddingVp, isNarrowWidth, isPointerInput,
  isWidescreenSideBarLayout, PageTitlePadding
} from '../common/Breakpoints';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { DialogWidthKind, getDialogMaxWidthVp } from '../common/PopupLayout';
import { WidescreenSideBar } from '../views/WidescreenSideBar';
import {
  buildLocalDeviceSheetOptions,
  buildTransferCenterMenuContent,
  buildTransferCenterSelectionMenu,
  TransferCenterTitleActions
} from '../views/transfer/TransferCenterTitleActions';
import {
  buildClearHistoryMessage,
  buildDeleteSelectedMessage
} from '../views/transfer/ClearHistoryConfirmDialog';
import { SendContent } from '../components/SendContent';
import { SendFailureCard } from '../components/send/SendFailureCard';
import { SettingsContent } from '../components/SettingsContent';
import { TransferCenterContent } from './TransferCenterContent';
import { LocalDeviceSection } from '../views/settings/LocalDeviceSection';
import { initAllPreferences } from '../utils/PreferencesUtil';
import { common } from '@kit.AbilityKit';
import {
  initAppService,
  startLocalServer,
  stopLocalServer,
  restoreWebService,
  isHideTabBarOnScroll,
  startMtaDiscoveryScan,
  stopMtaDiscoveryScan,
  saveMediaToGallery,
  updateGallerySavedStatus,
  consumeRecvMediaFiles,
  getPendingRecvMediaPaths,
  peekRecvCompleted,
  subscribe,
  unsubscribe,
  consumePendingNavigation,
  refreshWifiWarning,
  startMtaReceiveIfEnabled,
  triggerRefresh,
  PendingNavigation,
  NAV_TARGET_SEND,
} from '../service/AppService';
import {
  isNotificationPermissionGranted,
  isBluetoothPermissionGranted,
  isPrivacyAgreed,
  requestStartupPermissions,
  subscribePrivacyStateChanged,
  unsubscribePrivacyStateChanged,
  StartupPermissionResult
} from '../service/PermissionService';
import { PermissionGuideSheet, buildPermissionGuideSheetOptions } from '../views/PermissionGuideSheet';
import {
  shouldResetUnmountedGuideAfterStartupResolved,
  shouldWaitForPrivacy
} from '../model/PermissionGuideRules';
import { errorText } from '../utils/FormatUtil';
import { getAppContext, isAppForeground } from '../service/repository/AppCore';
import { isDesktopWindowMinimized } from '../service/BackgroundAttentionNotifier';
import { NAV_TARGET_SESSION_DETAIL, NAV_TARGET_TRANSFER_CENTER } from '../utils/WantAgentUtil';
import {
  isSaveToGallery, getLocalSendEnabled, getMtaEnabled,
  getWebSendAllowed, getNotifiedProtocolSignature, setNotifiedProtocolSignature,
  isPermissionGuideShown, setPermissionGuideShown
} from '../service/repository/SettingsRepository';
import {
  querySessions, getSession, getPendingSessionIds, hasSessionOrHistory, subscribeSessions,
  unsubscribeSessions, listActiveSessionsByProtocolKeys
} from '../service/transfer/TransferSessionRegistry';
import { LOCAL_SEND_KEY } from '../service/transfer/adapters/LocalSendSendAdapter';
import { LOCAL_RECEIVE_KEY } from '../service/transfer/adapters/LocalSendReceiveAdapter';
import {
  clearLocalSendRestartConfirmPresenter,
  confirmLocalSendRestart,
  setLocalSendRestartConfirmPresenter
} from '../service/transfer/LocalSendRestartGuard';
import {
  getLastServerStartError,
  getPendingReasonCount,
  isAliasOnlyPending,
  isServerRunning
} from '../service/repository/ServerRepository';
import { SettingsPendingChip } from '../components/settings/SettingsPendingChip';
import { SendFailureCardViewModel } from '../viewmodel/SendFailureCardViewModel';
import { DialogService } from '../service/DialogService';
import {
  SessionFilter,
  SessionStage,
  TransferSession
} from '../model/transfer/TransferSession';
import {
  galleryMediaFilesOf,
  isGallerySaveCandidate,
  parseMediaFilesJson
} from '../viewmodel/SessionDetailViewModel';
import { GallerySaveDialogParams, buildGallerySaveDialog } from '../views/SaveToGalleryDialog';
import { GallerySaveResult, MediaFileInfo } from '../model/Types';
import { DragDropParseResult, fetchDroppedUnifiedData, parseDroppedRecords } from '../model/DragDropParser';
import { DesignTokens } from '../common/DesignTokens';
import { syncTypographyForWindow } from '../common/TypographyStore';
import { MainTabViewModel } from '../viewmodel/MainTabViewModel';
import { TransferCenterViewModel } from '../viewmodel/TransferCenterViewModel';
import { SendViewModel, shouldShowPartialProtocolDisabledHint } from '../viewmodel/SendViewModel';
import { getStringSync } from '../utils/ResourceUtil';
import {
  announceResource,
  cancelFocusRequests,
  clearComponentAccessibilityState,
  requestFocusForAccessibility,
  runAfterLayout
} from '../utils/AccessibilityUtil';
import { endNoticeEpisode } from '../components/NoticeBanner';
import { requestCloseOverlays } from '../utils/OverlayCloseBus';
import { isSessionDetailOpen } from '../utils/SessionDetailStack';
import { getLogger } from '../utils/Logger';
import { LogDomains } from '../common/LogDomains';

const logger = getLogger(LogDomains.GENERAL, 'HandySend:MainTabFloating', '主页');

// 权限引导展示调度：启动准备完成后延迟一小段避开模态窗口收尾；启动准备兜底超时与挂载确认延迟
const PERMISSION_GUIDE_SHOW_DELAY_MS: number = 300;
const STARTUP_PREP_TIMEOUT_MS: number = 3000;
const PERMISSION_GUIDE_MOUNT_CHECK_DELAY_MS: number = 500;
// 隐私签署事件订阅失败后的延迟重试上限与间隔
const PRIVACY_SUBSCRIBE_RETRY_DELAY_MS: number = 1000;
const PRIVACY_SUBSCRIBE_MAX_RETRIES: number = 3;

@Entry
@ComponentV2
struct MainTabFloating {
  // 系统宽度断点（@Env 随窗口尺寸变化自动刷新，宽 320vp~520vp 范围）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Local viewModel: MainTabViewModel = new MainTabViewModel();
  // 发送视图模型：由主入口持有并下传内容组件，窗口跨断点切换页签容器形态时保留暂存列表等状态
  @Local private sendViewModel: SendViewModel = new SendViewModel();
  // 发送失败浮卡状态：发送页写入失败，主页面根 Stack 根浮层渲染（跨页签/子页面保留，随页面树自动跟随主题）
  @Local private sendFailureCardViewModel: SendFailureCardViewModel = new SendFailureCardViewModel();
  // 任务视图模型：由主入口持有并下传内容组件，标题栏入口与列表共享同一份历史状态
  @Local transferViewModel: TransferCenterViewModel = new TransferCenterViewModel();
  // 首帧内容就绪标志：首帧仅构建壳层（标题栏 + 空页签容器），三个页签的重量级内容
  // 在此标志置真后一次性构建；同时作为重量级初始化（应用服务、服务器、订阅、滚动绑定）的
  // 一次性守卫。置真时机：onPageShow 首次触发时（首帧已绘制之后），此后不再重复执行
  @Local private firstFrameContentReady: boolean = false;
  // 壳层设置待生效状态：仅昵称时显示昵称文案；多项时显示聚合数量
  @Local private pendingReasonCount: number = 0;
  @Local private aliasOnlyPending: boolean = false;
  @Local private settingsPendingBusy: boolean = false;
  @Local private settingsRestarting: boolean = false;
  // 重启确认弹窗：回调与弹窗 ID（-1 空闲，-2 打开中）
  private restartConfirmCallback: (confirmed: boolean) => void = (): void => {
  };
  private restartConfirmDialogId: number = -1;
  private hdsController: HdsTabsController = new HdsTabsController();
  // 底部系统导航条避让高度（vp）：>0 表示存在系统导航条。窗口在全屏/小窗/分屏间切换、
  // 旋转或折叠时该值会变化，故监听 avoidAreaChange 动态更新；底部浮动页签栏间距据此条件化
  @Local private naviIndicatorHeight: number = 0;
  // 窗口宽度（vp）：标题栏起止内边距与主内容组件内层左右留白按内容限宽居中偏移 / 指针形态动态对齐，窗口缩放时更新
  @Local private windowWidthVp: number = 0;
  // 窗口高度（vp）：发送页按窗口高宽比选择窄屏暂存槽可见行数（阔直屏用紧凑行数）
  @Local private windowHeightVp: number = 0;
  // 组件存活标记：异步回调/延迟定时器晚于销毁返回时跳过已卸载实例
  private disposed: boolean = false;
  // 启动、页签、重启动画与相册提示重检的延迟定时器句柄（销毁时清理）
  private pendingDetailTimer: number = -1;
  private pageShowStartupTimer: number = -1;
  private settingsRestartingTimer: number = -1;
  private galleryRecheckTimer: number = -1;
  private permissionGuideTimer: number = -1;
  private startupPrepFallbackTimer: number = -1;
  private permissionGuideResetCheckTimer: number = -1;
  private privacyRetryTimer: number = -1;
  // 隐私订阅失败后的延迟重试次数（成功签署或等待状态清理后复位）
  private privacySubscribeRetryCount: number = 0;
  // 由壳层主动收起相册弹窗（导航/拖入）时抑制关闭后的自动复检，避免在子页面叠加新弹窗
  private suppressGalleryRecheck: boolean = false;
  // 窗口监听注册代次：销毁或重新注册时作废旧的在途窗口回调
  private windowRegistrationToken: number = 0;
  private avoidAreaWindow: window.Window | null = null;
  private avoidAreaChangeCallback: (options: window.AvoidAreaOptions) => void =
    (options: window.AvoidAreaOptions): void => {
      if (options.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
        this.applyNaviIndicatorHeight(options.area);
      }
    };
  private windowSizeChangeCallback: (size: window.Size) => void =
    (size: window.Size): void => {
      this.applyWindowSize(size.width, size.height);
    };
  // 各 Tab 的真实滚动控制器（由内容组件接收并使用，主入口据此绑定导航组件与页签控制器）
  private sendScroller: Scroller = new Scroller()
  private transferScroller: Scroller = new Scroller()
  // 任务列表首个可见行下标（0 = 最新任务行仍在视口内）：失败浮卡的抑制判定
  private taskFirstVisibleIndex: number = 0
  private settingsScroller: Scroller = new Scroller()
  // 各 Tab 的滚动位置：页签切换前保存、切换后恢复
  private tabScrollOffsets: number[] = [0, 0, 0]
  // HdsTabs 滚动动画状态
  @Local private isTabHidden: boolean = false
  // 当前激活的主页 Tab 索引（默认发送页 0）：驱动标题栏文案与结束端菜单
  @Local currentTabIndex: number = 0
  // 拖拽悬停状态：驱动全应用高亮遮罩显隐（根容器为拖放目标，onDragEnter 置真 / onDragLeave 复位 / onDrop 处理完毕复位）
  @Local private isDragOver: boolean = false
  // 「部分传输方式已关闭」提示卡的关闭状态：本次会话内有效、不持久化（协议开关变化后复位）；
  // 「所有传输方式均已关闭」提示卡不可关闭，不使用该状态
  @Local protocolHintDismissed: boolean = false
  // 本次启动是否允许显示「部分传输方式已关闭」提示：同一关闭状态只提示一次（见启动评估方法）
  @Local partialProtocolHintVisible: boolean = false
  // 本机信息半模态显隐
  @Local private isShowLocalDeviceSheet: boolean = false
  // 首次启动权限引导半模态显隐
  @Local private isShowPermissionGuideSheet: boolean = false
  // 权限引导申请进行中：禁用弹窗内按钮，避免重复触发系统权限弹窗
  @Local private permissionGuideBusy: boolean = false
  // 启动准备（initAppService）是否已结束：完成后才调度权限引导展示
  private startupPrepSettled: boolean = false
  // 隐私声明未签署时等待签署结果事件，避免重复调度评估
  private permissionGuideWaitingPrivacy: boolean = false
  // 隐私签署结果回调引用（订阅/退订按引用）
  private privacyStateCallback: () => void = (): void => {
    this.handlePrivacyStateChanged();
  }
  // 隐私签署事件订阅不可用：清除等待标记并做有上限的延迟重试
  private privacyUnavailableCallback: () => void = (): void => {
    this.permissionGuideWaitingPrivacy = false;
    if (this.disposed || this.isShowPermissionGuideSheet ||
      this.privacySubscribeRetryCount >= PRIVACY_SUBSCRIBE_MAX_RETRIES) {
      return;
    }
    this.privacySubscribeRetryCount++;
    if (this.privacyRetryTimer >= 0) {
      return;
    }
    this.privacyRetryTimer = setTimeout((): void => {
      this.privacyRetryTimer = -1;
      if (!this.disposed) {
        this.schedulePermissionGuideEvaluation(0);
      }
    }, PRIVACY_SUBSCRIBE_RETRY_DELAY_MS);
  }
  // 权限引导半屏是否已实际触发 onAppear（用于区分超时兜底展示与真实挂载）
  private permissionGuideSheetMounted: boolean = false
  // 清空任务历史确认弹窗的说明文案（打开时构造，关闭时清空）
  @Local private clearHistoryDialogMessage: string = ''
  // 当前打开的确认弹窗 id（关闭时使用）
  private clearHistoryDialogId: number = -1
  // 多选批量删除确认弹窗的说明文案（打开时构造，关闭时清空）
  @Local private deleteSelectedDialogMessage: string = ''
  // 当前打开的批量删除确认弹窗 id（关闭时使用）
  private deleteSelectedDialogId: number = -1
  // 当前打开的拖入可靠性提示弹窗 id（关闭时使用）
  private dropNoticeDialogId: number = -1
  // 点击通知进入前台时已存在的待确认会话：通知已承担提醒，本次前台不再补开详情页
  private suppressedTransferPromptSessionIds: Array<string> = []
  // Navigation 首页栏（Tab 区域）是否可见：推入子页面后为 false；用于互传发现扫描可见性判断（宽屏侧边栏不随之隐藏）
  @Local private navBarVisible: boolean = true
  // Navigation 根容器路由栈
  private pathStack: NavPathStack = new NavPathStack()
  // HDS 侧边栏套件能力探测结果：能力为设备级常量，探测一次后缓存
  private cachedHdsPatternSupported: boolean | undefined = undefined
  // 相册保存自动提示：已提示过的会话标识（同一会话只提示一次；不持久化）
  private galleryPromptedSessionIds: string[] = []
  // 相册保存弹窗 ComponentContent（与 openCustomDialog 使用同一实例，供 closeCustomDialog 关闭）
  private galleryContentNode: ComponentContent<GallerySaveDialogParams> | null = null
  private galleryPromptCallback: () => void = (): void => {
  }

  // 最近一次协议开关签名（LocalSend / 互传 / 网页总开关）：仅在开关实际变化时复位协议提示的关闭状态。
  // 数据总线还会因设备发现等普通刷新触发回调；若按当前开关值无条件复位，
  // 部分关闭场景下提示会被反复复活、无法关闭。
  private protocolToggleSignature: string = ''
  // 设置变化回调：协议开关实际变化时复位提示关闭状态，使提示内容随开关更新
  //（部分关闭提示的已展示签名持久化，同一状态只在下次启动提示一次）。
  private settingsChangedCallback: () => void = (): void => {
    let signature: string =
      `${getLocalSendEnabled()}|${getMtaEnabled()}|${getWebSendAllowed()}`;
    if (signature !== this.protocolToggleSignature) {
      this.protocolToggleSignature = signature;
      this.protocolHintDismissed = false;
      // 关闭状态已变化：本次会话不再沿用上次启动的提示显隐，下次启动重新评估并提示一次
      this.partialProtocolHintVisible = false;
      // 两种方式都开启时清除已提示记录：之后再次关闭应重新提示一次
      if (getLocalSendEnabled() && getMtaEnabled()) {
        setNotifiedProtocolSignature('');
      }
    }
    this.refreshSettingsPendingState();
  }

  // 变更总线回调：通知深链 / 系统分享（热启动经变更总线送达）与回前台补开详情页共用。
  // 真机实测 onPageShow 可能早于 EntryAbility.onForeground（页面先显示、前台标志后更新），
  // 此时 onPageShow 内的补开详情页会因非前台被跳过；onForeground 末尾的 triggerRefresh 再经此处兜底一次。
  private navigationCallback: () => void = (): void => {
    this.handlePendingNavigation();
    this.tryOpenPendingSessionDetail();
    this.refreshSettingsPendingState();
    // 回前台事件在后、页面显示在前时先标记非前台被跳过：此处按前台状态再补调度
    if (this.firstFrameContentReady && this.startupPrepSettled && !this.isShowPermissionGuideSheet &&
      !isPermissionGuideShown()) {
      this.schedulePermissionGuideEvaluation();
    }
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.clearLifecycleTimers();
    this.unregisterAvoidAreaListener();
    let context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 偏好读取保留在首帧路径：首帧布局形态与设置值依赖它
    initAllPreferences(context);

    // 相册保存自动提示回调：订阅本身延后到首帧之后，但回调字段须在订阅前完成赋值
    this.galleryPromptCallback = (): void => {
      this.detectAutoGalleryPrompt();
      this.refreshSettingsPendingState();
    };

    // 冷启动导航信号：onCreate 阶段可能已置位，此处首次消费（onPageShow 与首帧初始化亦会兜底，消费即清空不重复）
    this.handlePendingNavigation();

    // 重启确认弹窗由壳层组件打开：DialogV2 的 builder 必须绑定组件上下文
    setLocalSendRestartConfirmPresenter((onResult: (confirmed: boolean) => void): void => {
      this.showLocalSendRestartConfirm(onResult);
    });

    // 底部页签栏间距依赖系统导航条避让高度：注册避让区监听（同时完成初始取值）
    this.registerAvoidAreaListener();
  }

  /**
   * 启动时评估「部分传输方式已关闭」提示：持久化已提示的关闭状态签名，
   * 同一状态只在状态变化后的首次启动提示一次；之后即使重启也不再提示，
   * 避免对特意关闭某种方式的用户反复打扰。
   */
  private evaluateProtocolHintOnStartup(): void {
    let localSendEnabled: boolean = getLocalSendEnabled();
    let mtaEnabled: boolean = getMtaEnabled();
    let webSendEnabled: boolean = getWebSendAllowed();
    let enabledSignature: string = `${localSendEnabled}|${mtaEnabled}`;
    this.protocolToggleSignature = `${enabledSignature}|${webSendEnabled}`;
    // 两种方式都开启时清除已提示记录：之后再次关闭属于新的状态变化，应重新提示一次
    if (localSendEnabled && mtaEnabled) {
      if (getNotifiedProtocolSignature().length > 0) {
        setNotifiedProtocolSignature('');
      }
      this.partialProtocolHintVisible = false;
      return;
    }
    let shouldShow: boolean = shouldShowPartialProtocolDisabledHint(localSendEnabled, mtaEnabled,
      webSendEnabled, false);
    if (shouldShow && enabledSignature !== getNotifiedProtocolSignature()) {
      this.partialProtocolHintVisible = true;
      // 展示即记录：即使本次未手动关闭，后续启动也不再重复提示
      setNotifiedProtocolSignature(enabledSignature);
    } else {
      this.partialProtocolHintVisible = false;
    }
  }

  /**
   * 首次启动评估权限引导：仅展示一次，且仅在通知或蓝牙权限有缺失时弹出；
   * 权限已齐全时直接记录跳过；隐私声明未签署时等待签署结果事件后再评估。
   * 展示标记在 bindSheet 的 onAppear 中写入，避免挂载失败或提前退后台消耗标记。
   */
  private evaluatePermissionGuideOnStartup(): void {
    if (this.disposed || this.isShowPermissionGuideSheet || isPermissionGuideShown() || !isAppForeground()) {
      return;
    }
    let privacyAgreed: boolean = isPrivacyAgreed();
    if (shouldWaitForPrivacy(privacyAgreed)) {
      this.permissionGuideWaitingPrivacy = true;
      logger.info('隐私声明尚未签署，等待用户同意后展示权限引导');
      subscribePrivacyStateChanged(this.privacyStateCallback, this.privacyUnavailableCallback);
      return;
    }
    if (isNotificationPermissionGranted() && isBluetoothPermissionGranted()) {
      logger.debug('首次启动权限已齐全，不展示权限引导');
      setPermissionGuideShown(true);
      return;
    }
    logger.info('首次启动展示权限引导半屏弹窗');
    if (this.permissionGuideResetCheckTimer >= 0) {
      clearTimeout(this.permissionGuideResetCheckTimer);
      this.permissionGuideResetCheckTimer = -1;
    }
    this.permissionGuideSheetMounted = false;
    this.isShowPermissionGuideSheet = true;
  }

  /** 隐私签署结果回调：用户同意后取消等待并重新调度权限引导评估 */
  private handlePrivacyStateChanged(): void {
    if (this.disposed || !isPrivacyAgreed()) {
      return;
    }
    this.permissionGuideWaitingPrivacy = false;
    this.privacySubscribeRetryCount = 0;
    unsubscribePrivacyStateChanged();
    this.schedulePermissionGuideEvaluation();
  }

  /** 启动准备完成（或超时兜底）后调度权限引导评估；已调度、等待隐私或引导展示中时幂等返回 */
  private schedulePermissionGuideEvaluation(delayMs: number = PERMISSION_GUIDE_SHOW_DELAY_MS): void {
    if (this.disposed || !this.startupPrepSettled || this.isShowPermissionGuideSheet ||
      isPermissionGuideShown() || !isAppForeground()) {
      return;
    }
    // 等待隐私期间：已签署则清理等待并继续；仍未签署则重试订阅（覆盖订阅创建失败/事件漏收）
    if (this.permissionGuideWaitingPrivacy) {
      if (!isPrivacyAgreed()) {
        subscribePrivacyStateChanged(this.privacyStateCallback, this.privacyUnavailableCallback);
        return;
      }
      this.permissionGuideWaitingPrivacy = false;
      this.privacySubscribeRetryCount = 0;
      unsubscribePrivacyStateChanged();
    }
    if (this.permissionGuideTimer >= 0) {
      return;
    }
    this.permissionGuideTimer = setTimeout((): void => {
      this.permissionGuideTimer = -1;
      this.evaluatePermissionGuideOnStartup();
    }, delayMs);
  }

  /** 启动准备超时兜底：清理兜底定时器并开始权限引导评估调度 */
  private markStartupPrepSettled(): void {
    if (this.startupPrepSettled) {
      return;
    }
    this.startupPrepSettled = true;
    if (this.startupPrepFallbackTimer >= 0) {
      clearTimeout(this.startupPrepFallbackTimer);
      this.startupPrepFallbackTimer = -1;
    }
    this.schedulePermissionGuideEvaluation();
  }

  /**
   * 启动准备 Promise 真实落定（resolve 或异常处理完成）：
   * 1) 若超时兜底已开始等待延迟评估但尚未展示，清除旧定时器并按真实落定时间重新计时；
   * 2) 若已尝试展示但半屏未触发 onAppear，延迟确认挂载动画结果后再复位/重调度，
   *    避免 picker 未退出时挂载失败后状态永久为真阻塞后续导航，也避免误取消正在挂载的半屏。
   */
  private handleStartupPrepResolved(): void {
    if (!this.startupPrepSettled) {
      this.markStartupPrepSettled();
      return;
    }
    if (this.permissionGuideTimer >= 0) {
      clearTimeout(this.permissionGuideTimer);
      this.permissionGuideTimer = -1;
      this.schedulePermissionGuideEvaluation();
      return;
    }
    if (shouldResetUnmountedGuideAfterStartupResolved(this.isShowPermissionGuideSheet,
      this.permissionGuideSheetMounted)) {
      this.scheduleUnmountedGuideResetCheck();
    }
  }

  /** 延迟确认超时兜底尝试的半屏是否实际挂载；未挂载则复位并重新调度 */
  private scheduleUnmountedGuideResetCheck(): void {
    if (this.permissionGuideResetCheckTimer >= 0) {
      return;
    }
    this.permissionGuideResetCheckTimer = setTimeout((): void => {
      this.permissionGuideResetCheckTimer = -1;
      if (this.disposed) {
        return;
      }
      if (shouldResetUnmountedGuideAfterStartupResolved(this.isShowPermissionGuideSheet,
        this.permissionGuideSheetMounted)) {
        logger.debug('启动准备在引导半屏挂载前完成，重新调度权限引导展示');
        this.isShowPermissionGuideSheet = false;
        this.schedulePermissionGuideEvaluation();
      }
    }, PERMISSION_GUIDE_MOUNT_CHECK_DELAY_MS);
  }

  /** bindSheet onAppear：半屏实际展示后才记录首次引导标记，避免挂载失败或提前退后台消耗标记 */
  private markPermissionGuideShown(): void {
    if (this.permissionGuideResetCheckTimer >= 0) {
      clearTimeout(this.permissionGuideResetCheckTimer);
      this.permissionGuideResetCheckTimer = -1;
    }
    if (!this.isShowPermissionGuideSheet) {
      return;
    }
    this.permissionGuideSheetMounted = true;
    if (isPermissionGuideShown()) {
      return;
    }
    logger.debug('权限引导半屏已展示，记录首次引导标记');
    setPermissionGuideShown(true);
  }

  /** 程序化关闭权限引导半屏，并在关闭后补办被引导暂缓的导航与待确认会话详情 */
  private closePermissionGuideSheet(): void {
    if (this.permissionGuideResetCheckTimer >= 0) {
      clearTimeout(this.permissionGuideResetCheckTimer);
      this.permissionGuideResetCheckTimer = -1;
    }
    this.permissionGuideSheetMounted = false;
    this.isShowPermissionGuideSheet = false;
    this.handlePendingNavigation();
    this.tryOpenPendingSessionDetail();
  }

  /**
   * 权限引导「开启所需权限」：仅在用户点击后才依次申请通知与蓝牙权限，
   * 蓝牙授权后补启启动阶段因未授权跳过的 MTA 接收服务；隐私未签署时保留半屏等待。
   */
  private async handlePermissionGuideEnable(): Promise<void> {
    if (this.permissionGuideBusy) {
      return;
    }
    let context: common.UIAbilityContext | undefined = getAppContext();
    if (context === undefined) {
      logger.warn('缺少应用上下文，无法申请启动权限');
      return;
    }
    this.permissionGuideBusy = true;
    try {
      let result: StartupPermissionResult = await requestStartupPermissions(context);
      if (this.disposed) {
        return;
      }
      if (!result.privacyAgreed) {
        logger.warn('隐私声明未签署，保留权限引导半屏');
        this.permissionGuideWaitingPrivacy = true;
        subscribePrivacyStateChanged(this.privacyStateCallback, this.privacyUnavailableCallback);
        return;
      }
      if (result.bluetoothGranted) {
        startMtaReceiveIfEnabled(context);
      }
      // 权限状态可能变化：通知设置页等订阅方重新查询
      triggerRefresh();
      this.closePermissionGuideSheet();
    } catch (e) {
      logger.warn('权限引导申请异常：' + errorText(e));
    } finally {
      if (!this.disposed) {
        this.permissionGuideBusy = false;
      }
    }
  }

  /**
   * 首帧之后一次性执行的重量级初始化：应用服务、接收服务器、视图模型订阅与页签滚动绑定。
   * 由 onPageShow 首次触发（一次性守卫），执行完毕置真首帧内容就绪标志，
   * 三处页签的重量级内容随之构建。保持原 aboutToAppear 内的相互顺序：
   * 先 initAppService，再启动服务器与订阅，最后绑定滚动控制器。
   */
  private runDeferredStartup(): void {
    if (this.disposed || this.firstFrameContentReady) {
      return;
    }
    let context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 首次启动权限引导：启动清扫会短暂拉起系统目录授权 picker（模态 UIExtension），
    // 期间 overlay 禁止挂载，故等启动准备完成并退出后再调度半屏展示。
    // 启动准备同步抛错、Promise 异常或超时均放行调度，真实 resolve 后再校正超时兜底展示
    let startupPrep: Promise<void>;
    try {
      startupPrep = initAppService(context);
    } catch (e) {
      logger.warn('启动准备同步异常：' + errorText(e));
      startupPrep = Promise.resolve();
    }
    if (this.startupPrepFallbackTimer >= 0) {
      clearTimeout(this.startupPrepFallbackTimer);
    }
    this.startupPrepFallbackTimer = setTimeout((): void => {
      this.startupPrepFallbackTimer = -1;
      if (!this.startupPrepSettled) {
        logger.warn('启动准备超时，继续后续流程');
        this.markStartupPrepSettled();
      }
    }, STARTUP_PREP_TIMEOUT_MS);
    startupPrep.then((): void => {
      this.handleStartupPrepResolved();
    }).catch((e: Error): void => {
      logger.warn('启动准备异常：' + errorText(e));
      this.handleStartupPrepResolved();
    });
    // 设置加载完成后、内容构建前评估协议提示显隐（同一关闭状态只提示一次）
    this.evaluateProtocolHintOnStartup();
    // 网页服务独立于 LocalSend 服务器：按其方向开关在启动流程中自行恢复
    restoreWebService().catch((_e: Error) => {
      // 恢复失败由 AppService 记录日志
    });
    // LocalSend 总开关关闭时不自动启动服务器（关闭状态跨重启保持）
    if (getLocalSendEnabled()) {
      startLocalServer().catch((_e: Error) => {
        // 服务器启动失败由 AppService 记录日志
      });
    } else {
      logger.debug('LocalSend 总开关已关闭，主页出现时不启动服务器');
    }

    // 首帧前的 onPageShow 已按可见性尝试过一次扫描，但那时 initAppService 尚未执行；
    // 此处在其后补一次，恢复「initAppService 先于发现扫描」的原有时序（该状态机幂等，重复调用无副作用）
    this.updateMtaScanByVisibility();

    // 角标刷新订阅统一变更总线（与任务列表同源同时机）；
    // 新的待确认会话经 autoOpenSessionIds 队列（见 onAutoOpenSessionChanged）逐条进入详情页
    this.viewModel.start();
    // 发送页视图模型由页面宿主持有：在此注入上下文并订阅收藏，内容组件重建不改变其生命周期
    this.sendViewModel.init(context);
    this.sendViewModel.subscribeFavorites();
    this.transferViewModel.start();
    this.refreshSettingsPendingState();

    // 相册保存自动提示：接收完成后用户未必停留在详情页，故在壳层订阅统一变更总线触发
    subscribeSessions(this.galleryPromptCallback);
    // 设置变化订阅：用于复位「两个协议均禁用」提示卡的关闭状态（详见回调注释）
    subscribe(this.settingsChangedCallback);
    // 导航信号订阅：热启动时消费通知深链 / 系统分享信号并导航
    subscribe(this.navigationCallback);
    // 订阅后再消费一次：分享数据经异步解析，可能在前方 onPageShow 消费之后、订阅之前置位
    this.handlePendingNavigation();

    // 将内容组件真实使用的滚动控制器绑定到 HdsTabsController 以实现滚动感知动画
    this.hdsController.bindScroller(0, this.sendScroller);
    this.hdsController.bindScroller(1, this.transferScroller);
    this.hdsController.bindScroller(2, this.settingsScroller);

    // 置真首帧内容就绪标志：@Local 赋值触发一次重建，三个页签的重量级内容在同一帧内构建
    this.firstFrameContentReady = true;

    // 启动期间可能已有待确认会话到达：首帧之后再消费，避免和首屏构建抢页面
    this.pendingDetailTimer = setTimeout(() => {
      this.pendingDetailTimer = -1;
      if (this.disposed) {
        return;
      }
      this.tryOpenPendingSessionDetail();
    }, 0);
  }

  private clearLifecycleTimers(): void {
    if (this.pendingDetailTimer >= 0) {
      clearTimeout(this.pendingDetailTimer);
      this.pendingDetailTimer = -1;
    }
    if (this.pageShowStartupTimer >= 0) {
      clearTimeout(this.pageShowStartupTimer);
      this.pageShowStartupTimer = -1;
    }
    if (this.settingsRestartingTimer >= 0) {
      clearTimeout(this.settingsRestartingTimer);
      this.settingsRestartingTimer = -1;
    }
    if (this.galleryRecheckTimer >= 0) {
      clearTimeout(this.galleryRecheckTimer);
      this.galleryRecheckTimer = -1;
    }
    if (this.permissionGuideTimer >= 0) {
      clearTimeout(this.permissionGuideTimer);
      this.permissionGuideTimer = -1;
    }
    if (this.startupPrepFallbackTimer >= 0) {
      clearTimeout(this.startupPrepFallbackTimer);
      this.startupPrepFallbackTimer = -1;
    }
    if (this.permissionGuideResetCheckTimer >= 0) {
      clearTimeout(this.permissionGuideResetCheckTimer);
      this.permissionGuideResetCheckTimer = -1;
    }
    if (this.privacyRetryTimer >= 0) {
      clearTimeout(this.privacyRetryTimer);
      this.privacyRetryTimer = -1;
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    clearComponentAccessibilityState(this);
    this.clearLifecycleTimers();
    unsubscribePrivacyStateChanged();
    this.permissionGuideWaitingPrivacy = false;
    this.closeGallerySaveDialog();
    clearLocalSendRestartConfirmPresenter();
    this.viewModel.stop();
    this.sendViewModel.unsubscribeFavorites();
    this.transferViewModel.stop();
    unsubscribeSessions(this.galleryPromptCallback);
    unsubscribe(this.settingsChangedCallback);
    unsubscribe(this.navigationCallback);
    stopLocalServer();
    this.hdsController.unbindScroller(this.sendScroller);
    this.hdsController.unbindScroller(this.transferScroller);
    this.hdsController.unbindScroller(this.settingsScroller);
    this.unregisterAvoidAreaListener();
  }

  /**
   * 注册系统避让区与窗口尺寸监听并取初值：导航条高度随窗口在全屏/小窗/分屏间切换、旋转或折叠而变化，
   * 窗口宽度用于标题栏内边距与主内容居中留白，须随窗口缩放同步更新（仅启动查一次会滞留旧值）。
   * 取窗口失败时保持回退值（均为 0）：页签间距退回固定值，内容居中偏移按 0 处理。
   */
  private registerAvoidAreaListener(): void {
    let context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    let token: number = this.windowRegistrationToken + 1;
    this.windowRegistrationToken = token;
    window.getLastWindow(context).then((win: window.Window): void => {
      if (this.disposed || token !== this.windowRegistrationToken) {
        return;
      }
      this.avoidAreaWindow = win;
      this.applyNaviIndicatorHeight(win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR));
      let windowRect: window.Rect = win.getWindowProperties().windowRect;
      this.applyWindowSize(windowRect.width, windowRect.height);
      win.on('avoidAreaChange', this.avoidAreaChangeCallback);
      win.on('windowSizeChange', this.windowSizeChangeCallback);
    }).catch((e: BusinessError): void => {
      if (this.disposed || token !== this.windowRegistrationToken) {
        return;
      }
      logger.warn('获取窗口失败，页签底部间距与内容居中偏移沿用回退值：' + JSON.stringify(e));
    });
  }

  private unregisterAvoidAreaListener(): void {
    this.windowRegistrationToken = this.windowRegistrationToken + 1;
    if (this.avoidAreaWindow !== null) {
      this.avoidAreaWindow.off('avoidAreaChange', this.avoidAreaChangeCallback);
      this.avoidAreaWindow.off('windowSizeChange', this.windowSizeChangeCallback);
      this.avoidAreaWindow = null;
    }
  }

  /** 避让区以 px 记录，换算为 vp：>0 表示存在系统导航条 */
  private applyNaviIndicatorHeight(area: window.AvoidArea): void {
    this.naviIndicatorHeight = this.getUIContext().px2vp(area.bottomRect.height);
  }

  /** 窗口宽高以 px 记录，换算为 vp：宽度驱动内容居中留白与宽屏标题栏对齐，高度驱动发送页窄屏紧凑槽位 */
  private applyWindowSize(widthPx: number, heightPx: number): void {
    this.windowWidthVp = this.getUIContext().px2vp(widthPx);
    this.windowHeightVp = this.getUIContext().px2vp(heightPx);
    // 窗口信息异步返回前保持默认手机档；取到实际尺寸后立即同步显示档并刷新字号
    syncTypographyForWindow(deviceInfo.deviceType, this.windowWidthVp, this.windowHeightVp);
  }

  /**
   * 消费导航信号：系统分享回发送页；通知深链中单任务通知直达该任务详情，
   * 其余（多条合并 / 实况进度 / 保活）回任务中心。
   * 两类落点都回到主页根并归零目标页签的滚动位置，保证离开时落在预期落点，
   * 而不是退出时所在页面或旧滚动位置；
   * 从通知进入前台时，点击通知那一刻已存在的待确认请求不再补开详情页（见 tryOpenPendingSessionDetail）；
   * 信号为一次性，消费即清空，重复触发无副作用。
   */
  private handlePendingNavigation(): void {
    // 权限引导半屏展示期间不消费待处理导航，关闭引导后再补办，避免子页面被半屏遮挡
    if (this.isShowPermissionGuideSheet) {
      return;
    }
    let pending: PendingNavigation = consumePendingNavigation();
    if (pending.target === NAV_TARGET_SEND) {
      // 系统分享：与拖入同口径，收起弹层、退出子页面并回到发送页顶部，让新加入的条目可见。
      // 首帧内容就绪前冷启动本就落在发送页，只消费信号，避免向尚未绑定的滚动控制器下发滚动
      if (this.firstFrameContentReady) {
        this.focusSendTabTop();
      }
      return;
    }
    // 通知进入前台（任务中心或详情）：点击时已存在的待确认会话由通知承担提醒，
    // 记录后跳过本次前台的补开；点击之后新到达的请求不在集合内，仍正常进入详情
    if (pending.target.length > 0) {
      this.suppressedTransferPromptSessionIds = getPendingSessionIds();
      // 通知落点页要被推到最前：先收起当前弹层；未保存修改走各自确认
      try {
        this.closeRootOverlays();
      } catch (e) {
        logger.warn('收起主页弹层异常：' + String(e));
      }
      cancelFocusRequests(this);
      requestCloseOverlays();
    }
    if (pending.target === NAV_TARGET_SESSION_DETAIL && pending.sessionId.length > 0) {
      if (!hasSessionOrHistory(pending.sessionId)) {
        // 会话与历史都不存在（如进程重启后残留的待确认通知）：退回任务中心
        this.focusTaskCenterTop();
        return;
      }
      // 与失败浮卡的「查看详情」同源：先回根、切任务页签并归零滚动，再压入该会话详情
      this.focusTaskCenterTop();
      let params: Record<string, string> = { 'sessionId': pending.sessionId };
      this.pathStack.pushPathByName('SessionDetailPage', params);
      return;
    }
    if (pending.target !== NAV_TARGET_TRANSFER_CENTER && pending.target !== NAV_TARGET_SESSION_DETAIL) {
      return;
    }
    // 任务中心；详情目标缺少会话标识时同样回到任务中心（与解析侧口径一致）
    this.focusTaskCenterTop();
  }

  /**
   * 收到新的接收请求（新的待确认会话）：在应用前台且窗口可见时逐条进入这些会话的详情页。
   * 接收任务优先级高于当前页面；后打开的详情页覆盖先打开的页面，用户逐条处理后返回。
   * 消费 autoOpenSessionIds 队列；非前台不消费（保留待回前台补开，见 onPageShow 与变更总线回调）。
   */
  @Monitor('viewModel.autoOpenSessionVersion')
  onAutoOpenSessionChanged(): void {
    this.tryOpenPendingSessionDetail();
  }

  // 设置待生效警告消失时结束 episode，下一次真实出现可再次播报
  @Monitor('pendingReasonCount')
  onPendingReasonCountChange(): void {
    if (this.pendingReasonCount <= 0) {
      endNoticeEpisode('settings_pending');
    }
  }

  /**
   * 尝试进入待确认会话详情页：仅前台、非最小化、队列非空时执行；
   * 队列在导航前消费；通知进入前台的抑制集合只对当前这一批生效。
   */
  private tryOpenPendingSessionDetail(): void {
    // 首帧内容就绪前不导航，避免与首屏构建抢页面；就绪后由启动回调补一次
    if (!this.firstFrameContentReady) {
      return;
    }
    // 权限引导半屏展示期间暂缓自动进入详情页，关闭引导后再补开，避免页面被半屏遮挡
    if (this.isShowPermissionGuideSheet) {
      return;
    }
    // PC 最小化时窗口不可见，不跳转，由后台关注通知/角标承担提醒
    if (!isAppForeground() || isDesktopWindowMinimized()) {
      return;
    }
    let sessionIds: Array<string> = this.viewModel.autoOpenSessionIds;
    if (sessionIds.length === 0) {
      return;
    }
    this.viewModel.autoOpenSessionIds = [];
    // 先筛出仍待确认的会话：整批都已失效时不要无谓关闭用户当前弹层
    let validIds: Array<string> = [];
    for (let i = 0; i < sessionIds.length; i++) {
      let sessionId: string = sessionIds[i];
      if (this.suppressedTransferPromptSessionIds.indexOf(sessionId) >= 0) {
        continue;
      }
      if (isSessionDetailOpen(sessionId)) {
        // 同一会话的详情页已在栈中：不重复推入
        logger.debug('会话详情已打开，跳过重复入栈 session=' + sessionId);
        continue;
      }
      let session = getSession(sessionId);
      if (session === undefined || session.stage !== SessionStage.awaitingConfirmation) {
        // 会话已消失或已不处于待确认（被处理 / 超时 / 已开始）：跳过该条
        logger.debug('待处理会话已不可用，跳过 session=' + sessionId);
        continue;
      }
      validIds.push(sessionId);
    }
    this.suppressedTransferPromptSessionIds = [];
    if (validIds.length === 0) {
      return;
    }
    // 先收起主页自持弹层，再广播给设置页等子组件；带未保存修改的弹层会自行弹确认
    try {
      this.closeRootOverlays();
    } catch (e) {
      logger.warn('收起主页弹层异常：' + String(e));
    }
    cancelFocusRequests(this);
    requestCloseOverlays();
    // 按到达顺序逐条推入：后打开的页面覆盖先打开的页面，用户返回时逐条处理
    for (let i = 0; i < validIds.length; i++) {
      let sessionId: string = validIds[i];
      logger.debug('直接打开新传输详情 session=' + sessionId);
      let params: Record<string, string> = { 'sessionId': sessionId };
      this.pathStack.pushPathByName('SessionDetailPage', params);
    }
  }

  /** 收起主页自持的弹窗/半模态；有未保存修改的弹层由各自组件处理确认。 */
  private closeRootOverlays(): void {
    this.sendFailureCardViewModel.dismiss();
    if (this.isShowLocalDeviceSheet) {
      this.isShowLocalDeviceSheet = false;
    }
    this.closeClearHistoryDialog();
    this.closeDeleteSelectedDialog();
    this.closeGallerySaveDialog(true);
    this.closeDropNoticeDialog();
  }

  // ── 全局拖放 ──

  // 全局拖放处理：任意页签与子页面拖入的内容统一解析后暂存，放下即回到发送页。
  // 结果语义：数据获取失败或整批类型均不支持时反馈失败（不支持时同时提示）；
  // 存在可处理内容即反馈成功，包括内容因重复去重而未新增的拖入（操作已接受、仅未新增条目）。
  private handleDropContent(event: DragEvent): void {
    fetchDroppedUnifiedData(event, (data: unifiedDataChannel.UnifiedData | undefined) => {
      if (data === undefined) {
        this.isDragOver = false;
        event.setResult(DragResult.DRAG_FAILED);
        logger.warn('拖放已拒绝：获取 UDMF 数据失败');
        return;
      }
      let records: Array<unifiedDataChannel.UnifiedRecord> = data.getRecords();
      // 来源类型诊断：输出每条记录的 UTD 类型，便于确认中转站等来源实际拖出的数据类型
      // （如拖出图片是 general.image 还是 general.file）
      let types: Array<string> = [];
      for (let i = 0; i < records.length; i++) {
        types.push(records[i].getType());
      }
      logger.debug('拖放记录：count=' + records.length + ' types=' + types.join(','));
      let result: DragDropParseResult = parseDroppedRecords(records);
      let added: boolean = this.sendViewModel.applyDroppedContent(result);
      // 整批均无任何可处理内容（不支持类型）才算失败；重复内容已走暂存去重、语义上仍是已接受
      let unsupported: boolean = result.uris.length === 0 && result.folders.length === 0 &&
        result.texts.length === 0;
      this.isDragOver = false;
      event.setResult(unsupported ? DragResult.DRAG_FAILED : DragResult.DRAG_SUCCESSFUL);
      logger.debug('拖放已处理：uris=' + result.uris.length + ' folders=' + result.folders.length +
        ' texts=' + result.texts.length + ' addedSync=' + added + ' unsupported=' + unsupported);
      if (unsupported) {
        this.getUIContext()
          .getPromptAction()
          .showToast({ message: $r('app.string.drag_drop_unsupported'), duration: 2000 });
        announceResource(this.getUIContext(), $r('app.string.drag_drop_unsupported'));
        return;
      }
      // 放下即跳转发送页：回到主页根并切到发送页签，让用户看到刚加入的内容
      this.focusSendTabTop();
      // 移动端会话首次拖入含文件或文件夹类内容：弹出可靠性提示（须手动关闭）
      let hasFileRecords: boolean = result.uris.length > 0 || result.folders.length > 0;
      if (this.sendViewModel.shouldShowDropReliabilityHint(hasFileRecords)) {
        this.openDropReliabilityNotice();
      }
    });
  }

  /**
   * 回到发送页并把滚动位置归零：先收起主页自持弹层并广播给子组件，再清空路由栈退出所有子页面，
   * 然后切到发送页签（已在该页签时直接滚到顶部）。新加入的暂存条目位于内容区顶部，归零后可立即看到。
   */
  private focusSendTabTop(): void {
    try {
      this.closeRootOverlays();
    } catch (e) {
      logger.warn('收起主页弹层异常：' + String(e));
    }
    cancelFocusRequests(this);
    requestCloseOverlays();
    // 子页面全部退出（与通知深链一致：先收弹层再清栈，避免残留弹层失去宿主）
    this.pathStack.clear(false);
    this.tabScrollOffsets[0] = 0;
    this.switchToTab(0);
    if (this.currentTabIndex === 0 && this.readTabScrollerOffset(0) !== undefined) {
      this.tabScrollerAt(0).scrollTo({ xOffset: 0, yOffset: 0 });
    }
  }

  // 拖入文件或文件夹类内容的可靠性提示：移动端会话首次拖入时弹出。
  // autoCancel:false 禁止点击外部关闭，必须点击「知道了」手动关闭。
  // 提示缘由：拖入内容的 URI 由来源应用/中转站托管，关闭后可能不可读（文本已写入沙箱不受影响）。
  private openDropReliabilityNotice(): void {
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.dropReliabilityNoticeDialog();
      },
      autoCancel: false,
      // 系统返回键等外部关闭路径同样复位 id，避免后续关闭命中已销毁的弹窗
      onDidDisappear: () => {
        this.dropNoticeDialogId = -1;
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.dropNoticeDialogId = id;
      })
      .catch(() => {
      });
  }

  private closeDropNoticeDialog(): void {
    if (this.dropNoticeDialogId >= 0) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.dropNoticeDialogId);
      this.dropNoticeDialogId = -1;
    }
  }

  @Builder
  dropReliabilityNoticeDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.drag_drop_reliability_title'),
      content: $r('app.string.drag_drop_reliability_message'),
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.drag_drop_reliability_ok'),
        action: () => {
          this.closeDropNoticeDialog();
        }
      })
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowWidthVp)
      })
  }

  // ── 相册保存自动提示（由设置项驱动） ──

  /**
   * 检测新达到成功完成态、具备可保存媒体的接收会话：命中即自动弹出相册保存提示。
   * 设置关闭时不提示；已有弹窗在场时本次不提示；同一会话只提示一次（按会话标识去重）；
   * 文本消息会话不提示。
   */
  private detectAutoGalleryPrompt(): void {
    if (this.disposed || !isSaveToGallery()) {
      return;
    }
    // 已有弹窗在场：本次不弹，且不把命中会话计入去重集合——若此刻再开一个，
    // 既会叠加弹窗，又会覆盖节点引用使前一个弹窗再也关不掉、可能残留；
    // 命中会话留待弹窗关闭后的下一次会话变更事件再检测，提示不会丢失
    if (this.galleryContentNode !== null) {
      return;
    }
    let filter: SessionFilter = { stage: SessionStage.succeeded };
    let succeeded: Array<TransferSession> = querySessions(filter);
    for (let i = 0; i < succeeded.length; i++) {
      let session: TransferSession = succeeded[i];
      if (this.galleryPromptedSessionIds.indexOf(session.id) >= 0) {
        continue;
      }
      if (!isGallerySaveCandidate(session)) {
        continue;
      }
      let mediaFiles: Array<MediaFileInfo> = this.resolveGalleryMediaForSession(session);
      if (mediaFiles.length === 0) {
        continue;
      }
      this.galleryPromptedSessionIds.push(session.id);
      this.openGallerySaveDialog(mediaFiles, session.id, session.protocolSessionId);
      // 同一时刻只提示一个：其余命中会话留待后续会话变更再次检测
      return;
    }
  }

  /**
   * 解析某会话可保存到相册的媒体：协议适配器的媒体能力优先（非破坏性读）；
   * 适配器未实现该能力时，回退到接收侧的一次性媒体信号。
   *
   * 该信号是"最近一次接收完成"的单槽位、读取即清空，故：
   * ① 先以非破坏性方式校验归属（信号记录的会话标识须与当前会话一致，避免与其它会话错配）
   *    与存在性（待处理媒体路径非空）；
   * ② 仅在确认要弹窗时才真正消费该信号取完整媒体列表，避免误清导致后续提示丢失。
   *
   * 注意：接收侧信号以**协议层会话标识**写入，而注册表会话持有的 id 是**统一会话标识**，
   * 两者分属不同的标识空间，故归属校验必须比对会话上承载协议层标识的字段。
   */
  private resolveGalleryMediaForSession(session: TransferSession): Array<MediaFileInfo> {
    let mediaFiles: Array<MediaFileInfo> = galleryMediaFilesOf(session.id, session.protocolKey);
    if (mediaFiles.length > 0) {
      return mediaFiles;
    }
    if (session.protocolSessionId.length === 0) {
      return [];
    }
    if (peekRecvCompleted() !== session.protocolSessionId) {
      return [];
    }
    if (getPendingRecvMediaPaths().length === 0) {
      return [];
    }
    return parseMediaFilesJson(consumeRecvMediaFiles());
  }

  /** 相册保存媒体数量文案（复用既有资源与占位符口径）。 */
  private buildMediaCountText(count: number): string {
    return getStringSync(this.getUIContext(), $r('app.string.gallery_save_media_count')).replace('%d',
      String(count));
  }

  /** 打开相册保存弹窗（复用既有保存弹窗与既有弹窗打开方式，不新造弹窗）。 */
  private openGallerySaveDialog(mediaFiles: Array<MediaFileInfo>, sessionId: string,
    protocolSessionId: string): void {
    let params = new GallerySaveDialogParams();
    params.mediaFiles = mediaFiles;
    params.mediaCountText = this.buildMediaCountText(mediaFiles.length);
    params.onPerformSave = (files: Array<MediaFileInfo>): Promise<GallerySaveResult> => {
      let hostContext = this.getUIContext().getHostContext();
      if (hostContext === undefined) {
        let failed: GallerySaveResult = { successCount: 0, failCount: files.length, errors: ['no context'] };
        return Promise.resolve(failed);
      }
      return saveMediaToGallery(hostContext as common.UIAbilityContext, files);
    };
    params.onSaveComplete = (result: GallerySaveResult): void => {
      this.showGallerySaveResultToast(result);
      // 保存至少一个媒体即回写接收历史的「已保存到相册」标记。接收历史主键随协议而异：
      // LocalSend 按协议会话标识，网页上传按统一会话标识（同浏览器 token 会跨会话复用）；
      // 两处都是前缀匹配，互不命中时为空操作
      if (result.successCount > 0) {
        if (protocolSessionId.length > 0) {
          updateGallerySavedStatus(protocolSessionId, true);
        }
        updateGallerySavedStatus(sessionId, true);
      }
    };
    // 用户跳过：仅复位节点引用（关闭按钮路径经 closeGallerySaveDialog 关闭并复位）；
    // 遮罩/返回关闭由 openCustomDialog 的 onDidDisappear 统一复位并复检后续会话
    params.onDismiss = (): void => {
      if (this.galleryContentNode === contentNode) {
        this.clearGallerySaveDialogNode();
      }
    };
    params.onCloseDialog = (): void => {
      this.closeGallerySaveDialog();
    };
    let contentNode = new ComponentContent(this.getUIContext(), wrapBuilder(buildGallerySaveDialog), params);
    // closeCustomDialog 必须复用与 openCustomDialog 相同的 ComponentContent 实例。
    // 先置引用再打开：上方守卫据此判定「已有弹窗在场」；若改为打开成功后再置引用，
    // 同一轮内的第二次会话变更可能再开一个弹窗，造成叠加与引用覆盖
    this.suppressGalleryRecheck = false;
    this.galleryContentNode = contentNode;
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(contentNode, {
        autoCancel: true,
        alignment: DialogAlignment.Center,
        onDidDisappear: (): void => {
          this.handleGalleryDialogDisappeared(contentNode);
        }
      })
      .catch(() => {
        if (this.galleryContentNode !== contentNode) {
          return;
        }
        // 打开失败：复位节点引用，避免「引用非空但实际未展示」使守卫此后永久拦截弹窗；
        // 同时撤销本次的已提示标记——媒体信号已被消费，若不撤销该会话会永久失去提示机会
        this.clearGallerySaveDialogNode();
        let idx: number = this.galleryPromptedSessionIds.indexOf(sessionId);
        if (idx >= 0) {
          this.galleryPromptedSessionIds.splice(idx, 1);
        }
      });
  }

  private closeGallerySaveDialog(suppressRecheck: boolean = false): void {
    let contentNode: ComponentContent<GallerySaveDialogParams> | null = this.galleryContentNode;
    this.clearGallerySaveDialogNode();
    if (contentNode !== null) {
      if (suppressRecheck) {
        this.suppressGalleryRecheck = true;
      }
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(contentNode).catch(() => {
        });
      } catch (_e) {
      }
    }
  }

  /**
   * 复位相册保存弹窗的节点引用：弹窗关闭（含跳过/关闭按钮）、打开失败等所有退出路径
   * 统一经此复位，避免引用残留导致守卫永久拦截、此后不再弹窗。
   */
  private clearGallerySaveDialogNode(): void {
    this.galleryContentNode = null;
  }

  /** 相册保存弹窗消失（含遮罩/返回关闭）：按需复位节点并延迟一拍复检其它已完成的待提示会话。 */
  private handleGalleryDialogDisappeared(contentNode: ComponentContent<GallerySaveDialogParams>): void {
    if (this.galleryContentNode === contentNode) {
      this.clearGallerySaveDialogNode();
    }
    if (this.suppressGalleryRecheck) {
      this.suppressGalleryRecheck = false;
      return;
    }
    // 已有新弹窗在场（旧弹窗消失晚到）时不抢清新节点、不再叠加复检
    if (this.galleryContentNode !== null || this.disposed || this.galleryRecheckTimer >= 0) {
      return;
    }
    this.galleryRecheckTimer = setTimeout((): void => {
      this.galleryRecheckTimer = -1;
      if (this.disposed) {
        return;
      }
      this.detectAutoGalleryPrompt();
    }, 0);
  }

  private showGallerySaveResultToast(result: GallerySaveResult): void {
    let message: ResourceStr = result.successCount > 0 ? $r('app.string.gallery_save_success') :
      $r('app.string.gallery_save_failed');
    this.getUIContext()
      .getPromptAction()
      .showToast({ message: message, duration: 2000 });
    announceResource(this.getUIContext(), message);
  }

  // 互传发现扫描随发送页可见性启停：仅首页 Tab 区域可见且发送页激活时扫描，其余情况停止。
  // 可见性变化只更新「可见性期望意图」（互传发现的两大意图之一）：可见即设定期望、不可见即清期望；
  // 发送期间的暂停为另一独立意图，由发送流程自行挂起与恢复，不经此处。
  // MTA 总开关关闭时不扫描并清除意图（显式关闭）。
  private updateMtaScanByVisibility(): void {
    if (!getMtaEnabled()) {
      // 总开关关闭时清除期望意图；发送页可见时记录原因，便于与「页面不可见」区分
      if (this.navBarVisible && this.currentTabIndex === 0) {
        logger.debug('MTA 总开关已关闭，不启动发现扫描');
      }
      stopMtaDiscoveryScan();
      return;
    }
    if (this.navBarVisible && this.currentTabIndex === 0) {
      startMtaDiscoveryScan();
    } else {
      stopMtaDiscoveryScan();
    }
  }

  /**
   * 重枚举本地网卡：SoftAP（热点）与次要 STA 不产生网络连接事件，系统的网络变化监听
   * 覆盖不到开关热点，故停留在发送页或设置页时主动刷新一次接口列表与服务状态（本地网络警告仅发送页展示）。
   */
  private refreshLocalInterfacesIfHomeVisible(): void {
    if (!this.firstFrameContentReady || (this.currentTabIndex !== 0 && this.currentTabIndex !== 2)) {
      return;
    }
    refreshWifiWarning();
  }

  onPageShow(): void {
    // 首帧的 build 与布局/绘制在主线程上同步执行，此处异步调度可确保
    // 门控标志在首帧构建之后才置真，使首帧只含壳层（标题栏 + 空页签容器）
    if (this.pageShowStartupTimer >= 0) {
      clearTimeout(this.pageShowStartupTimer);
    }
    this.pageShowStartupTimer = setTimeout(() => {
      this.pageShowStartupTimer = -1;
      if (this.disposed) {
        return;
      }
      this.runDeferredStartup();
      this.refreshLocalInterfacesIfHomeVisible();
    }, 0);
    this.updateMtaScanByVisibility();
    this.refreshSettingsPendingState();
    // 冷启动/热启动兜底：消费可能仍待处理的导航信号（消费即清空，不重复导航）
    this.handlePendingNavigation();
    // 覆盖「待确认请求在后台到达、回到前台」的场景：补开详情页一次（非前台时未消费信号）。
    // 真机实测 onPageShow 可能早于 onForeground，这里被前台判断拦下时由变更总线回调兜底重试。
    this.tryOpenPendingSessionDetail();
    // 回前台后补调度首次启动权限引导（退后台时已取消未触发的展示定时器）
    this.schedulePermissionGuideEvaluation();
  }

  /**
   * 系统返回：任务页多选时作为「取消」退出多选，不离开应用；
   * 其余情况（非任务页 / 非多选 / 已推入子页面）交回默认处理。
   */
  onBackPress(): boolean {
    if (this.pathStack.size() === 0 && this.transferSelectionActive()) {
      this.exitTransferSelectionMode();
      return true;
    }
    return false;
  }

  /** 退出任务多选并播报模式变化，随后把焦点移回列表首项或空态。 */
  private exitTransferSelectionMode(): void {
    this.transferViewModel.exitSelection();
    announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_exited'));
    this.focusFirstTaskRow();
  }

  /** 进入任务多选并播报模式变化，随后把焦点移回列表首项或空态。 */
  private enterTransferSelectionMode(): void {
    this.transferViewModel.enterSelection('');
    announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_entered'));
    this.focusFirstTaskRow();
  }

  /** 记录当前可见窗口内优先保留的会话行（避开即将被删除的勾选项）。 */
  private visibleTaskAnchorId(): string {
    let rows = this.transferViewModel.rows;
    if (rows.length === 0) {
      return '';
    }
    let start: number = Math.max(0, Math.min(this.taskFirstVisibleIndex, rows.length - 1));
    for (let offset = 0; offset <= 4; offset++) {
      let forward: number = start + offset;
      if (forward < rows.length) {
        let row = rows[forward];
        if (row.session !== undefined && !this.transferViewModel.isSelected(row.session.sessionId)) {
          return row.session.sessionId;
        }
      }
      if (offset > 0) {
        let backward: number = start - offset;
        if (backward >= 0) {
          let row = rows[backward];
          if (row.session !== undefined && !this.transferViewModel.isSelected(row.session.sessionId)) {
            return row.session.sessionId;
          }
        }
      }
    }
    return '';
  }

  /** 删除/切换多选后在延迟回调中读取最新可见行并聚焦已挂载窗口内会话行；无会话时回空态。 */
  private focusFirstTaskRow(delayMs: number = 60, preferredSessionId: string = ''): void {
    runAfterLayout(this, (): void => {
      let rows = this.transferViewModel.rows;
      if (rows.length === 0) {
        requestFocusForAccessibility('transfer_center_empty_state');
        return;
      }
      let start: number = Math.max(0, Math.min(this.taskFirstVisibleIndex, rows.length - 1));
      // 只在当前可见/已挂载窗口附近（列表 cachedCount(4)）使用删除前锚点，避免跨屏删除后锚点未挂载
      let windowStart: number = Math.max(0, start - 4);
      let windowEnd: number = Math.min(rows.length - 1, start + 4);
      if (preferredSessionId.length > 0) {
        for (let i = windowStart; i <= windowEnd; i++) {
          let row = rows[i];
          if (row.session !== undefined && row.session.sessionId === preferredSessionId) {
            requestFocusForAccessibility('transfer_center_session_item_' + preferredSessionId);
            return;
          }
        }
      }
      // 只选当前可见/已挂载窗口附近（列表 cachedCount(4)）会话行
      for (let offset = 0; offset <= 4; offset++) {
        let forward: number = start + offset;
        if (forward < rows.length) {
          let row = rows[forward];
          if (row.session !== undefined) {
            requestFocusForAccessibility('transfer_center_session_item_' + row.session.sessionId);
            return;
          }
        }
        if (offset > 0) {
          let backward: number = start - offset;
          if (backward >= 0) {
            let row = rows[backward];
            if (row.session !== undefined) {
              requestFocusForAccessibility('transfer_center_session_item_' + row.session.sessionId);
              return;
            }
          }
        }
      }
      for (let i = 0; i < rows.length; i++) {
        let row = rows[i];
        if (row.session !== undefined) {
          requestFocusForAccessibility('transfer_center_session_item_' + row.session.sessionId);
          return;
        }
      }
      requestFocusForAccessibility('transfer_center_empty_state');
    }, delayMs);
  }

  /** 从服务运行快照刷新壳层待生效状态；会话变化也走这里更新“传输中”。 */
  private refreshSettingsPendingState(): void {
    this.pendingReasonCount = getPendingReasonCount();
    this.aliasOnlyPending = isAliasOnlyPending();
    this.settingsPendingBusy =
      listActiveSessionsByProtocolKeys([LOCAL_SEND_KEY, LOCAL_RECEIVE_KEY]).length > 0;
  }

  /**
   * 壳层设置待生效卡片的“重启服务”动作。
   * 无活跃 LocalSend 传输时直接重启；有传输时先确认，
   * 确认后中断这些传输再重启。
   */
  private restartFromSettingsPending(): void {
    if (this.settingsRestarting) {
      return;
    }
    logger.debug('壳层待生效重启：开始 busy=' + this.settingsPendingBusy.toString() +
      ' aliasOnly=' + this.aliasOnlyPending.toString() + ' pending=' + this.pendingReasonCount);
    confirmLocalSendRestart().then((confirmed: boolean): void => {
      if (!confirmed) {
        logger.debug('壳层待生效重启：用户取消');
        return;
      }
      this.doRestartFromSettingsPending();
    });
  }

  /**
   * 打开 LocalSend 重启确认弹窗（由重启守卫经 presenter 调用）。
   * DialogV2 的 builder 形式必须从组件方法打开，不能放在非 UI 服务里。
   */
  private showLocalSendRestartConfirm(onResult: (confirmed: boolean) => void): void {
    if (this.restartConfirmDialogId !== -1) {
      // 已有确认弹窗在场：本次请求按取消处理，避免覆盖前一次回调
      onResult(false);
      return;
    }
    this.restartConfirmDialogId = -2;
    this.restartConfirmCallback = onResult;
    let options: promptAction.CustomDialogOptions = {
      builder: () => {
        this.localSendRestartConfirmDialog();
      },
      alignment: DialogAlignment.Center,
      onWillDismiss: (action: DismissDialogAction) => {
        this.settleLocalSendRestartConfirm(false);
        action.dismiss();
      }
    };
    this.getUIContext().getPromptAction().openCustomDialog(options).then((id: number) => {
      if (this.restartConfirmDialogId === -2) {
        this.restartConfirmDialogId = id;
        return;
      }
      // 极快点击已在 ID 返回前结算：立即关闭，避免弹窗残留或下一轮被误判为占用
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(id);
      } catch (_e) {
      }
    }).catch((e: BusinessError) => {
      logger.warn('打开重启确认弹窗失败：' + JSON.stringify(e));
      this.restartConfirmDialogId = -1;
      this.settleLocalSendRestartConfirm(false);
    });
  }

  /** 结算重启确认弹窗：关闭弹窗并回调守卫（成功/取消）。 */
  private settleLocalSendRestartConfirm(confirmed: boolean): void {
    let callback = this.restartConfirmCallback;
    this.restartConfirmCallback = (): void => {
    };
    if (this.restartConfirmDialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(this.restartConfirmDialogId);
      } catch (_e) {
      }
    }
    this.restartConfirmDialogId = -1;
    callback(confirmed);
  }

  /** LocalSend 重启确认：与设置页其他简单确认相同的 DialogV2 样式。 */
  @Builder
  localSendRestartConfirmDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.server_restart_confirm_title'),
      content: $r('app.string.server_restart_confirm_message'),
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.settleLocalSendRestartConfirm(false);
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.restart_server'),
        action: () => {
          this.settleLocalSendRestartConfirm(true);
        }
      })
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowWidthVp)
      })
  }

  /** 执行重启并给出成功/失败反馈。 */
  private doRestartFromSettingsPending(): void {
    let startTime = Date.now();
    this.settingsRestarting = true;
    this.sendViewModel.restartServer().then(() => {
      this.finishSettingsRestarting(startTime);
      this.refreshSettingsPendingState();
      if (!isServerRunning() || this.pendingReasonCount > 0) {
        let reason: string = getLastServerStartError();
        logger.warn('壳层待生效重启：未生效 running=' + isServerRunning().toString() +
          ' pending=' + this.pendingReasonCount + ' reason=' + reason);
        DialogService.showCenterToast(reason.length > 0 ? reason :
          $r('app.string.restart_server_failed'), 3000);
        return;
      }
      logger.debug('壳层待生效重启：成功');
      DialogService.showCenterToast($r('app.string.localsend_restarted_toast'), 2000);
    }).catch(() => {
      this.finishSettingsRestarting(startTime);
      this.refreshSettingsPendingState();
      logger.error('壳层待生效重启：Promise 异常 pending=' + this.pendingReasonCount);
      DialogService.showCenterToast($r('app.string.restart_server_failed'), 3000);
    });
  }

  /** 重启加载态至少保留 800ms，与设置页状态行的重启动画保持一致。 */
  private finishSettingsRestarting(startTime: number): void {
    if (this.disposed) {
      return;
    }
    let remaining = 800 - (Date.now() - startTime);
    if (remaining > 0) {
      if (this.settingsRestartingTimer >= 0) {
        clearTimeout(this.settingsRestartingTimer);
      }
      this.settingsRestartingTimer = setTimeout(() => {
        this.settingsRestartingTimer = -1;
        if (!this.disposed) {
          this.settingsRestarting = false;
        }
      }, remaining);
    } else {
      if (this.settingsRestartingTimer >= 0) {
        clearTimeout(this.settingsRestartingTimer);
        this.settingsRestartingTimer = -1;
      }
      this.settingsRestarting = false;
    }
  }

  onPageHide(): void {
    // 显式离开页面：清除可见性期望与发送暂停两个发现意图
    stopMtaDiscoveryScan();
    // 退后台/离开页面时取消尚未触发的权限引导展示，回到前台后由 onPageShow 重新调度
    if (this.permissionGuideTimer >= 0) {
      clearTimeout(this.permissionGuideTimer);
      this.permissionGuideTimer = -1;
    }
  }

  private showTabBar(): void {
    if (this.isTabHidden) {
      this.isTabHidden = false;
      this.hdsController.applyShowAnimation(HdsAnimationMode.SCROLL_ANIMATION);
    }
  }

  private hideTabBar(): void {
    if (!this.isTabHidden) {
      this.isTabHidden = true;
      this.hdsController.applyHideAnimation(HdsAnimationMode.SCROLL_ANIMATION);
    }
  }

  // deltaY：每帧滚动增量；absY：距顶部的绝对滚动偏移
  private handleScrollDelta(deltaY: number, absY: number): void {
    const SCROLL_THRESHOLD: number = 5;
    const MIN_SCROLL_TO_HIDE: number = 20;
    // 宽屏侧边栏形态下页签栏已隐藏（高度归零）：不参与随滚动显隐
    if (this.useWidescreenSideBar()) {
      return;
    }
    // 开关关闭时（默认）页签始终显示，不随滚动隐藏
    if (!isHideTabBarOnScroll()) {
      this.showTabBar();
      return;
    }
    // 位于或接近顶部 → 始终显示，永不隐藏
    if (absY <= MIN_SCROLL_TO_HIDE) {
      this.showTabBar();
      return;
    }
    // 用户动作哨兵值（-999）→ 始终显示
    if (deltaY === -999) {
      this.showTabBar();
      return;
    }
    if (deltaY > SCROLL_THRESHOLD) {
      this.hideTabBar();
    } else if (deltaY < -SCROLL_THRESHOLD) {
      this.showTabBar();
    }
  }

  // ── 滚动控制器链路：取用、绑定与页签切换时的位置保持 ──

  /** 页签索引 → 该页签真实使用的滚动控制器。 */
  private tabScrollerAt(index: number): Scroller {
    if (index === 1) {
      return this.transferScroller;
    }
    if (index === 2) {
      return this.settingsScroller;
    }
    return this.sendScroller;
  }

  /** 当前页签的滚动控制器：导航组件只绑定当前页签，避免多个控制器互相干扰。 */
  private currentTabScroller(): Scroller {
    return this.tabScrollerAt(this.currentTabIndex);
  }

  /**
   * 读取某页签滚动控制器的当前纵向偏移；读数不可用时返回 undefined。
   * 滚动控制器尚未与滚动容器建立绑定（页签容器因断点切换被重建）或已被销毁时，
   * 组件返回空值而非有效偏移，此处统一归一为「无有效位置」。
   */
  private readTabScrollerOffset(index: number): number | undefined {
    let offset: OffsetResult | undefined = this.tabScrollerAt(index).currentOffset();
    if (offset === undefined) {
      return undefined;
    }
    return offset.yOffset;
  }

  /** 页签切走前保存该页签的滚动位置（读数不可用时视为本次无位置可保存）。 */
  private saveTabScroll(index: number): void {
    if (index < 0 || index >= this.tabScrollOffsets.length) {
      return;
    }
    let offset: number | undefined = this.readTabScrollerOffset(index);
    if (offset === undefined) {
      return;
    }
    this.tabScrollOffsets[index] = offset;
  }

  /** 切到目标页签后恢复其滚动位置（首次进入为 0，不产生滚动）。 */
  private restoreTabScroll(index: number): void {
    if (index < 0 || index >= this.tabScrollOffsets.length) {
      return;
    }
    // 控制器尚未绑定滚动容器时不做恢复：此时该页签尚无滚动状态，恢复动作无意义
    if (this.readTabScrollerOffset(index) === undefined) {
      return;
    }
    let options: ScrollOptions = { xOffset: 0, yOffset: this.tabScrollOffsets[index] };
    this.tabScrollerAt(index).scrollTo(options);
  }

  /**
   * 跳到任务区并把最新任务行带进视口：清空路由栈回到根、切到任务页签，
   * 且不沿用旧的滚动位置——失败浮卡与单任务通知的详情落点都要求目标行/返回落点可预期。
   */
  private focusTaskCenterTop(): void {
    this.pathStack.clear(false);
    // 页签切换的滚动恢复读取该值：置 0 才能在动画开始时落到顶部
    this.tabScrollOffsets[1] = 0;
    this.switchToTab(1);
    // 已在该页签时 switchToTab 提前返回，直接滚到顶部
    if (this.currentTabIndex === 1) {
      this.tabScrollerAt(1).scrollTo({ xOffset: 0, yOffset: 0 });
    }
  }

  /** 失败浮卡主操作：单条失败进该会话详情，多条失败进任务页（合并后不替用户选其中一条）。 */
  private openSendFailureCardTarget(): void {
    let multi: boolean = this.sendFailureCardViewModel.count > 1;
    let sessionId: string = this.sendFailureCardViewModel.sessionId;
    this.sendFailureCardViewModel.dismiss();
    this.focusTaskCenterTop();
    if (!multi && sessionId.length > 0) {
      let params: Record<string, string> = { 'sessionId': sessionId };
      this.pathStack.pushPathByName('SessionDetailPage', params);
    }
  }

  /** 失败浮卡「刷新设备列表」入口：关闭浮卡后刷新设备并提示等待扫描完成。 */
  private refreshDevicesFromFailureCard(): void {
    this.sendFailureCardViewModel.dismiss();
    // 扫描中/统一刷新中不累加旋转角度（由 LoadingProgress 或既有扫描反馈呈现）
    if (!this.sendViewModel.isRefreshing && !this.sendViewModel.isScanning) {
      this.getUIContext().animateTo({
        duration: 800,
        curve: curves.springMotion(DesignTokens.animation.springStiffness, DesignTokens.animation.springDamping)
      }, (): void => {
        this.sendViewModel.refreshAngle = this.sendViewModel.refreshAngle + 360;
      });
    }
    this.sendViewModel.refreshAllDevices();
    this.getUIContext().getPromptAction().showToast({
      message: $r('app.string.send_refreshing_devices_toast'),
      duration: 1500
    });
    announceResource(this.getUIContext(), $r('app.string.send_refreshing_devices_toast'));
  }

  /**
   * 切换主页页签：与底部页签栏切换行为一致——先保存当前页签滚动位置，
   * 再切换页签控制器索引（切换动画开始时由 onAnimationStart 恢复目标页签滚动位置），
   * 并同步互传发现扫描的可见性。宽屏侧边栏选中与发送页「去设置」入口共用。
   */
  private switchToTab(index: number): void {
    if (index < 0 || index >= this.tabScrollOffsets.length || index === this.currentTabIndex) {
      return;
    }
    this.saveTabScroll(this.currentTabIndex);
    this.currentTabIndex = index;
    this.hdsController.changeIndex(index);
    this.updateMtaScanByVisibility();
  }

  /**
   * 宽屏侧边栏点击：子页面内点击先清空子页面栈，再切到目标顶级模块；
   * 点击当前模块时回到当前模块根页面（弹空子页面栈）。
   */
  private handleSideBarSelect(index: number): void {
    if (this.pathStack.size() > 0) {
      this.pathStack.clear(false);
    }
    if (index !== this.currentTabIndex) {
      this.switchToTab(index);
    }
  }

  // ── 标题栏内容与入口 ──

  /** 标题栏文案随页签索引变化（复用既有页签文案资源）。 */
  private currentTabTitle(): ResourceStr {
    if (this.currentTabIndex === 1) {
      return $r('app.string.tab_transfer_center');
    }
    if (this.currentTabIndex === 2) {
      return $r('app.string.tab_settings');
    }
    return $r('app.string.tab_send');
  }

  /** 任务标题栏入口动作：与路由外壳共用同一套装配。 */
  private transferCenterTitleActions(): TransferCenterTitleActions {
    return {
      onOpenFileHistory: () => {
        this.pathStack.pushPathByName('ReceiveHistoryPage', undefined);
      },
      onClearSessionHistory: () => {
        // 先弹二次确认，确认后才执行清空（取消不产生任何效果）
        this.openClearHistoryConfirmDialog();
      },
      onEnterSelection: () => {
        this.enterTransferSelectionMode();
      }
    };
  }

  /** 打开「清空任务历史」确认弹窗：确认才执行清空，取消 / 点遮罩 / 返回键均不产生效果。 */
  private openClearHistoryConfirmDialog(): void {
    // 打开时构造说明文案（含可清除条数），关闭时在 onDidDisappear 中复位
    this.clearHistoryDialogMessage = buildClearHistoryMessage(this.getUIContext());
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.clearHistoryConfirmDialog();
      },
      onDidDisappear: () => {
        // 取消 / 点击弹窗外区域 / 返回键关闭同样经此复位，不触发清除
        this.clearHistoryDialogMessage = '';
        this.clearHistoryDialogId = -1;
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.clearHistoryDialogId = id;
      })
      .catch(() => {
      });
  }

  /** 关闭确认弹窗并复位弹窗 id（弹窗 id 尚未就绪时为空操作）。 */
  private closeClearHistoryDialog(): void {
    if (this.clearHistoryDialogId >= 0) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.clearHistoryDialogId);
      this.clearHistoryDialogId = -1;
    }
  }

  /**
   * 打开多选批量删除确认弹窗：确认才执行删除，取消 / 点遮罩 / 返回键均不产生效果。
   * 说明文案含勾选条数，与「清空任务历史」弹窗同样在打开时构造、关闭时复位。
   */
  private openDeleteSelectedConfirmDialog(): void {
    if (this.transferViewModel.selectedCount === 0) {
      return;
    }
    this.deleteSelectedDialogMessage =
      buildDeleteSelectedMessage(this.getUIContext(), this.transferViewModel.selectedCount);
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.deleteSelectedConfirmDialog();
      },
      onDidDisappear: () => {
        this.deleteSelectedDialogMessage = '';
        this.deleteSelectedDialogId = -1;
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.deleteSelectedDialogId = id;
      })
      .catch(() => {
      });
  }

  /** 关闭批量删除确认弹窗并复位弹窗 id（弹窗 id 尚未就绪时为空操作）。 */
  private closeDeleteSelectedDialog(): void {
    if (this.deleteSelectedDialogId >= 0) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.deleteSelectedDialogId);
      this.deleteSelectedDialogId = -1;
    }
  }

  /** 多选批量删除二次确认弹窗（取消 / 删除两键）。 */
  @Builder
  deleteSelectedConfirmDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.transfer_center_delete_selected_title'),
      content: this.deleteSelectedDialogMessage,
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.closeDeleteSelectedDialog();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          // 先记录删除前可见锚点，再关闭弹窗执行删除，避免刷新与弹窗关闭竞争
          let anchorId: string = this.visibleTaskAnchorId();
          this.closeDeleteSelectedDialog();
          this.transferViewModel.deleteSelected();
          announceResource(this.getUIContext(), $r('app.string.a11y_history_deleted'));
          this.focusFirstTaskRow(150, anchorId);
        }
      })
    })
    // 宽屏下限制弹窗最大宽度，避免铺满过宽（与项目既有弹窗一致）
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowWidthVp)
      })
  }

  /** 「清空任务历史」二次确认弹窗（取消 / 确定两键）。 */
  @Builder
  clearHistoryConfirmDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.transfer_center_clear_history_title'),
      content: this.clearHistoryDialogMessage,
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.closeClearHistoryDialog();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          // 先记录清空前可见锚点，再关闭弹窗执行清空，避免刷新与弹窗关闭竞争
          let anchorId: string = this.visibleTaskAnchorId();
          this.closeClearHistoryDialog();
          this.transferViewModel.clearHistory();
          announceResource(this.getUIContext(), $r('app.string.a11y_history_deleted'));
          this.focusFirstTaskRow(150, anchorId);
        }
      })
    })
    // 宽屏下限制弹窗最大宽度，避免铺满过宽（与项目既有弹窗一致）
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowWidthVp)
      })
      .id('main_tab_clear_history_dialog')
  }

  /**
   * 标题栏结束端菜单随页签变化：发送=本机信息/常见问题/诊断日志（全部收进「更多」溢出菜单）；
   * 任务=文字型「多选」常驻标题栏，文件接收历史/清空任务历史收进「更多」溢出菜单。
   * 设置页无入口，显式下发空菜单（而非省略菜单字段），确保切页签后不残留上一页签的「更多」入口。
   */
  private currentTabMenu(): HdsNavigationMenuContentOptions {
    if (this.currentTabIndex === 0) {
      // 发送页入口：「本机信息」与求助入口「常见问题」「诊断日志」三项均收进自动生成的「更多」溢出菜单。
      // maxCount 取 1：自动生成的「更多」入口自身占一个槽位，取 1 时「更多」占满槽位，
      // 三项全进原生溢出菜单，标题栏只呈现单个「⋯」；「本机信息」为菜单首项。
      let localDeviceItem: HdsNavigationMenuItemOptions = {
        content: {
          icon: $r('sys.symbol.info_circle'),
          label: $r('app.string.settings_group_local_device'),
          action: () => {
            this.isShowLocalDeviceSheet = true;
          }
        }
      };
      let troubleshootItem: HdsNavigationMenuItemOptions = {
        content: {
          icon: $r('sys.symbol.questionmark_circle'),
          label: $r('app.string.troubleshoot_title'),
          action: () => {
            this.pathStack.pushPathByName('TroubleshootPage', undefined);
          }
        }
      };
      let diagnosticLogsItem: HdsNavigationMenuItemOptions = {
        content: {
          icon: $r('sys.symbol.doc_text'),
          label: $r('app.string.diagnostic_logs_title'),
          action: () => {
            this.pathStack.pushPathByName('HttpLogsPage', undefined);
          }
        }
      };
      let items: Array<HdsNavigationMenuItemOptions> = [localDeviceItem, troubleshootItem, diagnosticLogsItem];
      return { value: items, maxCount: 1 };
    }
    if (this.currentTabIndex === 1) {
      // 多选时标题栏菜单换成「全选」（全部勾选后为「取消全选」）与「删除」，取消由系统返回承担
      if (this.transferViewModel.selectionMode) {
        return buildTransferCenterSelectionMenu(this.getUIContext(), this.transferViewModel.selectedCount,
          this.transferViewModel.allSelected, {
          onSelectAll: () => {
            this.transferViewModel.toggleSelectAll();
            announceResource(this.getUIContext(),
              $r('app.string.multi_select_count', this.transferViewModel.selectedCount));
          },
          onDeleteSelected: () => {
            this.openDeleteSelectedConfirmDialog();
          }
        });
      }
      return buildTransferCenterMenuContent(this.getUIContext(), this.transferViewModel.clearableCount,
        this.transferCenterTitleActions());
    }
    return { value: [] };
  }

  /** 任务页是否处于多选状态（决定标题、菜单与返回按钮的形态）。 */
  private transferSelectionActive(): boolean {
    return this.currentTabIndex === 1 && this.transferViewModel.selectionMode;
  }

  /**
   * 内容限宽居中偏移（vp）：宽屏侧边栏右侧内容列超过最大容器宽度时居中限宽；
   * 非侧边栏形态内容全宽、不做整页居中限宽。
   */
  private contentCenterOffsetVp(): number {
    return getPageContentOffsetVp(this.windowWidthVp, this.useWidescreenSideBar(),
      DesignTokens.size.widescreenSideBarWidth);
  }

  /**
   * 主内容组件 Scroll/List 内层的左右留白（vp）：内容居中偏移 + 断点页边距，与子页面同一口径。
   * 下传各主内容组件后，滚动容器本体铺满可用宽度（整列响应鼠标滚轮、滚动条贴列右缘），
   * 仅内容按最大宽度居中，避免宽窗口下指针位于内容两侧留白处时滚轮无响应。
   */
  private getContentSidePaddingVp(): number {
    return this.contentCenterOffsetVp() + getPageMargin(this.breakpointInfo.widthBreakpoint);
  }

  /**
   * 主页面标题栏配置：按窗口形态取值。
   * 触摸设备标题栏贴可用区域边缘（宽屏侧边栏形态贴侧边栏右侧固定边距），指针设备跟随内容居中偏移；
   * 宽屏下内容区不再自动避让标题栏（改由右侧内容列自行预留顶部避让，见 navigationContent），
   * 其余形态保持组件级安全区避让。
   */
  private mainTitleBarOptions(): HdsNavigationTitleBarOptions {
    // 任务页多选时标题换成选择状态（未选择 / 已选择 n 项），返回按钮与系统返回作为「取消」
    let selectionActive: boolean = this.transferSelectionActive();
    let title: ResourceStr = selectionActive ? this.transferSelectionTitle() : this.currentTabTitle();
    let menu: HdsNavigationMenuContentOptions = this.currentTabMenu();
    let backIcon: HdsNavigationIconOptions | undefined = undefined;
    if (selectionActive) {
      backIcon = {
        icon: $r('sys.symbol.chevron_backward'),
        label: $r('app.string.multi_select_cancel'),
        action: () => {
          this.exitTransferSelectionMode();
        }
      };
    }
    let useWidescreenSideBar: boolean = this.useWidescreenSideBar();
    let titlePadding: PageTitlePadding = getPageTitlePaddingVp(this.windowWidthVp, useWidescreenSideBar,
      isPointerInput(deviceInfo.deviceType), this.breakpointInfo.widthBreakpoint,
      DesignTokens.size.widescreenSideBarWidth);
    return buildImmersiveTitleBar({
      title: title,
      menu: menu,
      backIcon: backIcon,
      // 宽屏侧边栏形态关闭组件级安全区避让，其余形态保持默认避让
      enableComponentSafeArea: !useWidescreenSideBar,
      startPaddingVp: titlePadding.start,
      endPaddingVp: titlePadding.end
    });
  }

  /** 任务页多选标题文案：未选择 / 已选择 n 项。 */
  private transferSelectionTitle(): string {
    let count: number = this.transferViewModel.selectedCount;
    if (count <= 0) {
      return getStringSync(this.getUIContext(), $r('app.string.multi_select_none'));
    }
    return getStringSync(this.getUIContext(), $r('app.string.multi_select_count'))
      .replace('%d', String(count));
  }

  /** 本机信息精简弹窗内容（设备身份 / LocalSend / 互传 / 网页）。 */
  @Builder
  localDeviceSheet() {
    LocalDeviceSection()
  }

  /** 首次启动权限引导半屏内容：应用内说明 + 用户手动触发系统权限申请。 */
  @Builder
  permissionGuideSheet() {
    PermissionGuideSheet({
      busy: this.permissionGuideBusy,
      onEnable: (): void => {
        this.handlePermissionGuideEnable();
      },
      onLater: (): void => {
        this.closePermissionGuideSheet();
      }
    })
  }

  /**
   * 侧边栏菜单套件能力探测：HdsSideMenu 所属系统能力与在用的
   * HdsNavigation / HdsTabs（HDSComponent.Core）不同，部分设备可能不具备；
   * 能力缺失时回退到改造前的形态，保证低能力设备仍可正常进入宽屏界面。
   */
  private supportsHdsPattern(): boolean {
    if (this.cachedHdsPatternSupported === undefined) {
      this.cachedHdsPatternSupported = canIUse('SystemCapability.UIDesign.HDSPattern.Standard');
    }
    return this.cachedHdsPatternSupported;
  }

  /**
   * 宽屏侧边栏形态判定：宽度 lg/xl（13 寸等大平板竖屏同样适用），且侧边栏套件能力可用。
   * 为 true 时主界面以常驻宽侧边栏承载导航、内容区单栏；为 false 时沿用底部浮动页签栏形态。
   */
  private useWidescreenSideBar(): boolean {
    if (!this.supportsHdsPattern()) {
      return false;
    }
    return isWidescreenSideBarLayout(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
  }

  @Builder
  sendTab() {
    TabContent() {
      Row() {
        // 首帧只保留空的页签容器：发送页重量级内容在首帧之后构建
        if (this.firstFrameContentReady) {
          SendContent({
            viewModel: this.sendViewModel,
            sendFailureCard: this.sendFailureCardViewModel,
            scroller: this.sendScroller,
            contentSidePadding: this.getContentSidePaddingVp(),
            windowWidthVp: this.windowWidthVp,
            windowHeightVp: this.windowHeightVp,
            onScrollDelta: (deltaY: number, absY: number) => {
              this.handleScrollDelta(deltaY, absY)
            },
            onNavigateTo: (name: string, param: Object | undefined) => {
              this.pathStack.pushPathByName(name, param);
            },
            protocolHintDismissed: this.protocolHintDismissed,
            partialProtocolHintVisible: this.partialProtocolHintVisible,
            onDismissProtocolHint: () => {
              this.protocolHintDismissed = true;
            },
            onOpenSettings: () => {
              // 仅切换页签，不直接改动开关（不存在一键启用捷径）
              this.switchToTab(2);
            },
            onOpenSessionDetail: (sessionId: string) => {
              // 与「查看任务」同源：先回根并切到任务页签，再叠详情页，
              // 使返回时落在任务列表顶部而不是发送页；clear(false) 避免「弹出栈 + 压入」两段动画
              this.focusTaskCenterTop();
              let params: Record<string, string> = { 'sessionId': sessionId };
              this.pathStack.pushPathByName('SessionDetailPage', params);
            },
            shouldShowSendFailureCard: (): boolean => {
              // 后台：结果由系统通知与任务列表承载，回前台不再补一张过期的卡
              if (!isAppForeground()) {
                return false;
              }
              // 仅「任务列表正可见且最新任务行仍在视口内」才抑制：失败行就在第一行。
              // 已滚动到下一条之后、或停在任意子页面时照常弹卡
              let listVisible: boolean = this.currentTabIndex === 1 && this.pathStack.size() === 0;
              if (!listVisible) {
                return true;
              }
              return this.taskFirstVisibleIndex > 0;
            }
          })
            .width('100%')
            .height('100%')
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    .tabBar(this.tabBarStyle($r('app.media.ic_tab_send'), $r('app.string.tab_send')))
    .id('tab_send')
    // 页签内容不裁剪：允许滚动内容绘制到页签边界之外（标题栏区域），配合滚动容器不裁剪实现内容穿透
    .clip(false)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    // 切走前保存滚动位置，供切回时恢复
    .onWillHide(() => {
      cancelFocusRequests(this);
      this.saveTabScroll(0);
    })
  }

  // 页签栏统一样式：选中色取品牌文字色（深色下比 brand_solid 更亮、满足文字对比度）；
  // 未选中态沿用系统默认，保持与原有图标/文字灰阶一致
  private tabBarStyle(icon: ResourceStr, label: ResourceStr): BottomTabBarStyle {
    return new BottomTabBarStyle(icon, label)
      .labelStyle({ selectedColor: $r('app.color.brand_text') })
      .iconStyle({ selectedColor: $r('app.color.brand_text') });
  }

  // 任务页签标签：存在活跃会话时附带数量角标
  private transferTabLabel(): string {
    let label: string = getStringSync(this.getUIContext(), $r('app.string.tab_transfer_center'));
    if (this.viewModel.activeTransferCount > 0) {
      return label + ' (' + this.viewModel.activeTransferCount + ')';
    }
    return label;
  }

  @Builder
  transferTab() {
    TabContent() {
      Row() {
        // 首帧只保留空的页签容器：任务页重量级内容在首帧之后构建
        if (this.firstFrameContentReady) {
          TransferCenterContent({
            viewModel: this.transferViewModel,
            scroller: this.transferScroller,
            contentSidePadding: this.getContentSidePaddingVp(),
            onScrollDelta: (deltaY: number, absY: number) => {
              this.handleScrollDelta(deltaY, absY)
            },
            onNavigateTo: (name: string, param: Object | undefined) => {
              this.pathStack.pushPathByName(name, param);
            },
            onFirstVisibleIndexChange: (index: number) => {
              this.taskFirstVisibleIndex = index;
            }
          })
            .width('100%')
            .height('100%')
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    .tabBar(this.tabBarStyle($r('app.media.ic_tab_transfer'), this.transferTabLabel()))
    .id('tab_transfer_center')
    .clip(false)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onWillHide(() => {
      cancelFocusRequests(this);
      this.saveTabScroll(1);
    })
  }

  @Builder
  settingsTab() {
    TabContent() {
      Row() {
        // 首帧只保留空的页签容器：设置页重量级内容在首帧之后构建
        if (this.firstFrameContentReady) {
          SettingsContent({
            scroller: this.settingsScroller,
            contentSidePadding: this.getContentSidePaddingVp(),
            externalRestarting: this.settingsRestarting,
            onScrollDelta: (deltaY: number, absY: number) => {
              this.handleScrollDelta(deltaY, absY)
            },
            onOpenDiagnosticLogs: () => {
              this.pathStack.pushPathByName('HttpLogsPage', undefined);
            }
          })
            .width('100%')
            .height('100%')
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    .tabBar(this.tabBarStyle($r('app.media.ic_tab_settings'), $r('app.string.tab_settings')))
    .id('tab_settings')
    .clip(false)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onWillHide(() => {
      cancelFocusRequests(this);
      this.saveTabScroll(2);
    })
  }

  /** 宽屏侧边栏面板：下传当前选中索引与活跃会话数，接收选中项变化执行页签切换。 */
  @Builder
  widescreenSideBarPanel() {
    WidescreenSideBar({
      selectedIndex: this.currentTabIndex,
      activeTransferCount: this.viewModel.activeTransferCount,
      onSelect: (index: number): void => {
        this.handleSideBarSelect(index);
      }
    })
  }

  /**
   * 宽屏侧边栏覆盖层：挂在根 Stack 的 HdsNavigation 之后（位于标题栏与子页面之上），
   * 使侧边栏可铺满全高、菜单从顶部小间距起排布，且点击优先命中侧边栏而不被全宽标题栏遮挡。
   * 底色与页面背景一致并以右侧细竖线分隔；宽屏侧边栏形态下常驻显示（含子页面），
   * 子页面在右侧内容列内推入并自行让出左侧侧边栏宽度。
   */
  @Builder
  widescreenSideBarOverlay() {
    Column() {
      this.widescreenSideBarPanel()
    }
    .width(DesignTokens.size.widescreenSideBarWidth)
    .height('100%')
    .padding({ top: DesignTokens.space.sm })
    .backgroundColor($r('app.color.page_background'))
    .border({
      width: { right: DesignTokens.component.borderSlim },
      // 与页面背景同色时 border_light 对比过弱，分隔线使用中等描边色保证可见
      color: $r('app.color.border_medium')
    })
    // 覆盖层底色与页面背景同为 page_background：安全区扩展与内容区同策略
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 底部浮动页签栏形态的页签容器（窄屏、md 及以下平板竖屏与套件能力降级时使用）。 */
  @Builder
  floatingTabs() {
    // 显式指定当前页签索引：页签容器在断点切换时会被条件渲染重建，不指定则落回默认索引 0，
    // 与标题栏文案（按 currentTabIndex 取值）不一致
    HdsTabs({ controller: this.hdsController, index: this.currentTabIndex }) {
      this.sendTab()
      this.transferTab()
      this.settingsTab()
    }
    .animationDuration(DesignTokens.animation.durationNormal)
    // 页签容器自身默认会裁剪超出其范围的子组件：不关闭则页签内容无法延伸至标题栏区域，
    // 标题栏透视/材质下无可透出内容；须与页签内容容器的不裁剪配套设置
    .clip(false)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .barHeight(56)
    .barOverlap(true)
    .barPosition(BarPosition.End)
    .vertical(false)
    .barFloatingStyle({
      // 页签栏与窗口底边的间距：存在系统导航条时安全区已提供该间距，仅补 4vp 少量间隙（避免贴住导航条）；
      // 无系统导航条（PC 自由窗口、手机/平板小窗）时安全区不提供间距，须显式留出固定 12vp。
      // 该间距加页签栏高度（56vp）仍小于内容底部避让（tabBarClearance 80vp），内容不被页签栏遮挡
      barBottomMargin: this.naviIndicatorHeight > 0 ? DesignTokens.space.xxs : DesignTokens.space.sm,
      gradientMask: {
        maskColor: $r('app.color.gradient_mask'),
        maskHeight: 92
      },
      systemMaterialEffect: {
        materialType: hdsMaterial.MaterialType.ADAPTIVE,
        materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
      }
    })
    .onChange((index: number) => {
      this.currentTabIndex = index;
      this.showTabBar();
      this.updateMtaScanByVisibility();
      this.refreshLocalInterfacesIfHomeVisible();
    })
    // 切页签动画开始时即切换标题栏文案/菜单，并恢复目标页签的滚动位置。
    // 横向滑动未达切换阈值松手时会触发回弹动画（index === targetIndex，仍停留在当前页签），
    // 此时保存的滚动位置是旧值，恢复会把当前页签拉回过去的位置（表现为回到顶部），故仅在实际切换时恢复
    .onAnimationStart((index: number, targetIndex: number) => {
      this.currentTabIndex = targetIndex;
      if (index !== targetIndex) {
        this.restoreTabScroll(targetIndex);
      }
    })
    .width('100%')
    .height('100%')
  }

  /**
   * 宽屏形态的页签容器：导航已由常驻宽侧边栏承担，故隐藏页签栏
   * （页签栏高度归零且禁用滑动切换），仅保留 TabContent 的切换回调与滚动位置保持链路。
   */
  @Builder
  hiddenBarTabs() {
    // 显式指定当前页签索引：容器重建（断点切换）后回到用户当前页签，与标题栏文案保持一致
    HdsTabs({ controller: this.hdsController, index: this.currentTabIndex }) {
      this.sendTab()
      this.transferTab()
      this.settingsTab()
    }
    .animationDuration(DesignTokens.animation.durationNormal)
    .barHeight(0)
    // 隐藏页签栏时仍会绘制 TabBar 与 TabContent 的默认分隔线（1px），带底部系统导航条安全区的设备会在安全区上沿露出横线
    .divider({ mode: DividerMode.NONE })
    .scrollable(false)
    .barPosition(BarPosition.End)
    .vertical(false)
    .onChange((index: number) => {
      this.currentTabIndex = index;
      this.showTabBar();
      this.updateMtaScanByVisibility();
      this.refreshLocalInterfacesIfHomeVisible();
    })
    // 切页签动画开始时即切换标题栏文案/菜单，并恢复目标页签的滚动位置。
    // 横向滑动未达切换阈值松手时会触发回弹动画（index === targetIndex，仍停留在当前页签），
    // 此时保存的滚动位置是旧值，恢复会把当前页签拉回过去的位置（表现为回到顶部），故仅在实际切换时恢复
    .onAnimationStart((index: number, targetIndex: number) => {
      this.currentTabIndex = targetIndex;
      if (index !== targetIndex) {
        this.restoreTabScroll(targetIndex);
      }
    })
    .width('100%')
    .height('100%')
    // 页签容器自身默认会裁剪超出其范围的子组件：不关闭则页签内容无法延伸至标题栏区域，
    // 标题栏透视/材质下无可透出内容；须与页签内容容器的不裁剪配套设置
    .clip(false)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 导航内容区：宽屏仅渲染右侧内容列（侧边栏由根 Stack 顶层覆盖层承载），其余形态为单栏页签容器。 */
  @Builder
  navigationContent() {
    // 页签容器形态：宽屏（lg/xl、套件能力可用）→ 仅渲染右侧内容列，侧边栏由根 Stack 覆盖层承载；
    // 其余情况（手机、md 及以下平板竖屏）→ 底部浮动水平栏
    // 窗口高度不参与形态判断：矮窗下侧边栏同样可用，且比底部页签栏更省竖向空间
    if (this.useWidescreenSideBar()) {
      // 宽屏右侧内容列：左侧让出侧边栏宽度、顶部让出标题栏高度（页签栏已由侧边栏承担，容器仅保留切换与滚动链路）；
      // 标题栏起始内边距同样让出侧边栏宽度（见 mainTitleBarOptions），标题/返回键/多选操作落在本列内
      Column() {
        this.hiddenBarTabs()
      }
      .width('100%')
      .height('100%')
      .padding({
        left: DesignTokens.size.widescreenSideBarWidth,
        top: DesignTokens.size.widescreenTitleBarHeight
      })
    } else {
      Stack({ alignContent: Alignment.Bottom }) {
        Column() {
          this.floatingTabs()
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.page_background'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      // 安全区扩展逐层设置：内容根节点到滚动容器之间的各直接节点均需具备，
      // 否则滚动后延伸失效（内容根组件内部另按同规则逐层配置）
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
  }

  build() {
    // 根 Stack 作为全应用拖放目标：任意页签与子页面均可拖入内容；
    // 悬停时叠加高亮遮罩提示，遮罩不拦截触摸（HitTestMode.None），不影响正常滚动与点击
    Stack({ alignContent: Alignment.TopStart }) {
      // 导航容器承载路由与标题栏，两种形态共用；窄屏内容区为单栏页签容器，
      // 宽屏（平板横屏 / 折叠屏展开 / PC）内容区仅渲染右侧内容列，侧边栏由下方根 Stack 顶层覆盖层承载
      HdsNavigation(this.pathStack) {
        this.navigationContent()
      }
      .width('100%')
      .height('100%')
      // 导航根容器使用绘制级安全区扩展：背景/分割线绘制到系统安全区，布局仍避让系统安全区，
      // 底部悬浮页签的间距（barFloatingStyle.barBottomMargin）条件化：有系统导航条时安全区
      // 自动提供导航条间距、该间距补 4vp；无导航条时安全区不提供、回退固定 12vp。
      // 导航条高度经 avoidAreaChange 监听动态更新（全屏/小窗/分屏/旋转/折叠），
      // 若根容器改用布局级忽略安全区，安全区不再提供该间距、页签会贴住系统小白条
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      // 导航根容器设置与页面一致的背景色：冷启动首帧窗口内容未覆盖顶部区域时不透出壁纸
      .backgroundColor($r('app.color.page_background'))
      // 主页面为根页面无返回语义：非多选时隐藏返回入口；多选时显示返回按钮，作为「取消」退出多选
      .titleMode(HdsNavigationTitleMode.MINI)
      .titleBar(this.mainTitleBarOptions())
      .hideBackButton(!this.transferSelectionActive())
      .hideToolBar(true)
      // 只绑定当前页签的滚动控制器：嵌套底部页签时逐页签绑定才能保留标题栏滚动模糊
      .bindToScrollable([this.currentTabScroller()])
      // 强制单栏：避免宽屏（≥600vp，平板/PC/折叠屏展开态）下 Navigation Auto 自动分栏，
      // 导致主页面被限制在左侧 navBar 区域、右侧内容区空白（本功能不做宽屏分栏，子页面在导航容器内推入）
      .mode(NavigationMode.Stack)
      .bindSheet($$this.isShowLocalDeviceSheet, this.localDeviceSheet(),
        buildLocalDeviceSheetOptions(this.breakpointInfo.widthBreakpoint, this.windowWidthVp,
          this.useWidescreenSideBar()))
      // 首页栏可见性联动互传发现扫描：推入子页面即停止扫描，返回时恢复；
      // 宽屏侧边栏覆盖层不随首页栏隐藏，子页面保持侧边栏常驻
      .onNavBarStateChange((visible: boolean) => {
        this.navBarVisible = visible;
        this.updateMtaScanByVisibility();
      })

      // 宽屏侧边栏覆盖层：置于 HdsNavigation 之后（位于全宽标题栏与子页面之上），宽屏侧边栏形态下常驻显示
      if (this.useWidescreenSideBar()) {
        this.widescreenSideBarOverlay()
      }

      // 壳层底部浮层：发送失败浮卡与设置待生效提示共用宿主与定位规则，均位于页面树内，
      // 主题切换时原地刷新；两者同时存在时纵向堆叠，避免互相遮挡操作。
      // 宽屏侧边栏形态贴右下角（宽 400vp，右边距与内容列对齐）；其余形态底部居中，窄屏占窗口 92%，平板/宽屏固定 480vp。
      if (this.sendFailureCardViewModel.visible || this.pendingReasonCount > 0) {
        Column() {
          Column({ space: DesignTokens.space.sm }) {
            if (this.sendFailureCardViewModel.visible) {
              SendFailureCard({
                model: this.sendFailureCardViewModel,
                onOpenTarget: (): void => {
                  this.openSendFailureCardTarget();
                },
                onRefresh: (): void => {
                  this.refreshDevicesFromFailureCard();
                },
                onDismiss: (): void => {
                  this.sendFailureCardViewModel.dismiss();
                }
              })
            }
            if (this.pendingReasonCount > 0) {
              SettingsPendingChip({
                aliasOnly: this.aliasOnlyPending,
                reasonCount: this.pendingReasonCount,
                busy: this.settingsPendingBusy,
                restarting: this.settingsRestarting,
                onRestart: (): void => {
                  this.restartFromSettingsPending();
                }
              })
            }
          }
          .width(this.useWidescreenSideBar() ? 400 :
            (isNarrowWidth(this.breakpointInfo.widthBreakpoint) ? '92%' : 480))
        }
        .width('100%')
        .height('100%')
        .padding({
          right: this.useWidescreenSideBar() ? this.getContentSidePaddingVp() : 0,
          bottom: this.useWidescreenSideBar() ?
            DesignTokens.space.lg + this.naviIndicatorHeight : DesignTokens.size.tabBarClearance
        })
        .justifyContent(FlexAlign.End)
        .alignItems(this.useWidescreenSideBar() ? HorizontalAlign.End : HorizontalAlign.Center)
        .hitTestBehavior(HitTestMode.Transparent)
        .id('settings_pending_overlay')
      }

      // 拖拽悬停高亮遮罩：半透明遮罩（DesignTokens 色板中的既有遮罩色）+ 居中提示文案
      if (this.isDragOver) {
        Column({ space: DesignTokens.space.sm }) {
          Text($r('app.string.drag_drop_hint'))
            .fontSize(DesignTokens.font.bodyL)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_on_color'))
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor($r('app.color.overlay_mask'))
        .hitTestBehavior(HitTestMode.None)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
    }
    .width('100%')
    .height('100%')
    // 拖放目标根容器同步铺满系统栏区域：整窗任意位置拖入均可用
    .backgroundColor($r('app.color.page_background'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .bindSheet($$this.isShowPermissionGuideSheet, this.permissionGuideSheet(),
      buildPermissionGuideSheetOptions(this.breakpointInfo.widthBreakpoint, this.windowWidthVp,
        this.useWidescreenSideBar(), (): void => {
          this.markPermissionGuideShown();
        }))
    .allowDrop([
      uniformTypeDescriptor.UniformDataType.FILE,
      uniformTypeDescriptor.UniformDataType.FOLDER,
      uniformTypeDescriptor.UniformDataType.DIRECTORY,
      uniformTypeDescriptor.UniformDataType.IMAGE,
      uniformTypeDescriptor.UniformDataType.VIDEO,
      uniformTypeDescriptor.UniformDataType.AUDIO,
      uniformTypeDescriptor.UniformDataType.PLAIN_TEXT,
      uniformTypeDescriptor.UniformDataType.HYPERLINK
    ])
    .onDragEnter(() => {
      this.isDragOver = true;
    })
    .onDragLeave(() => {
      this.isDragOver = false;
    })
    .onDrop((event: DragEvent) => {
      // 放开即收起高亮遮罩：数据获取失败时会有 1500ms 重试，遮罩不应在放下后继续停留
      this.isDragOver = false;
      this.handleDropContent(event);
    })
  }
}
