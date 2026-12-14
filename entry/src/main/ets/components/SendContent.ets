import { pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  curves,
  CustomContentDialogV2,
  AlertDialogV2,
  AdvancedDialogV2Button,
  promptAction,
  uiObserver
} from '@kit.ArkUI';
import { getLogger } from '../utils/Logger';
import { LogDomains } from '../common/LogDomains';
import {
  subscribe, unsubscribe, connectByIp, getPort,
  deviceNeedsPlaintextConfirmation, isAutoOpenSessionDetailAfterSend
} from '../service/AppService';
import { DiscoveredDevice, StagedFile, FavoriteDevice } from '../model/Types';
import { isMtaFavorite } from '../model/DeviceIdentity';
import { SendContentZone } from './send/SendContentZone';
import { SendTargetZone } from './send/SendTargetZone';
import { setTransferMethodDispatcher } from '../service/transfer/DefaultRegistrations';
import { DesignTokens } from '../common/DesignTokens';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../utils/OverlayCloseBus';
import { getSheetWidth, isNarrowWidth, isWidescreenSideBarLayout, isWideWidth } from '../common/Breakpoints';
import {
  SendViewModel,
  SendInitiateResult,
  BatchNoticeKind,
  MtaSendPrepareStatus,
  SendFailureNotice,
  MtaSendOutcome,
  FavoriteSendResult,
  shouldShowPartialProtocolDisabledHint,
  shouldShowProtocolDisabledHint
} from '../viewmodel/SendViewModel';
import { FavoriteDevicesViewModel } from '../viewmodel/FavoriteDevicesViewModel';
import { FavoriteDevicesSheet } from '../views/FavoriteDevicesSheet';
import { isValidIpAddress } from '../utils/IPValidator';
import { isLargeTransfer } from '../utils/LargeTransferUtil';
import { formatSizeDetailed } from '../utils/FormatUtil';
import { getStringSync } from '../utils/ResourceUtil';
import { isMtaDevice, MtaSendRequest } from '../model/mta/MtaMainModels';
import { isDemoDevice } from '../service/demo/DemoDevices';
import { DemoScenarioType } from '../service/demo/DemoData';
import { triggerScenario } from '../service/demo/DemoScenarioService';
import { DemoScenarioSheet } from './demo/DemoScenarioSheet';
import { SHARE_MAX_ITEMS } from '../model/ShareInbox';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SendContent', '发送内容');

@ComponentV2
export struct SendContent {
  // 系统宽度断点（随窗口尺寸变化自动刷新，收藏面板宽度断点化用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 发送页视图模型由页面宿主持有：页签容器跨断点重建时暂存列表等状态不丢失
  @Require @Param viewModel: SendViewModel
  // 滚动控制器由壳层下传：壳层需将它绑定到导航组件（驱动标题栏滚动模糊）与页签控制器
  @Require @Param scroller: Scroller
  @Local refreshAngle: number = 0
  @Event onScrollDelta: (deltaY: number, absY: number) => void = (_deltaY: number, _absY: number) => {
  }
  // 页面导航回调（NavBar 首页组件经 UIContext 上抛，由 MainTabFloating 持有 pathStack 执行）
  @Event onNavigateTo: (name: string, param: Object | undefined) => void =
    (_name: string, _param: Object | undefined) => {
    }
  // 协议状态提示卡的关闭状态（部分关闭与全部关闭提示共用）：由页面宿主持有并下传
  // （跨 TabContent 重建保持，不持久化，重启应用后重新提示）
  @Param protocolHintDismissed: boolean = false
  // 本次启动是否允许显示「部分传输方式已关闭」提示（同一关闭状态只提示一次）
  @Param partialProtocolHintVisible: boolean = false
  // 关闭该提示（本次会话内不再显示）
  @Event onDismissProtocolHint: () => void = () => {
  }
  // 跳转设置页（仅切换页签，不直接改动开关）
  @Event onOpenSettings: () => void = () => {
  }
  // 切到任务页（多条失败的动作入口）
  @Event onOpenTaskCenter: () => void = () => {
  }
  // 打开指定会话详情（单条失败的动作入口；宿主负责先回根再切换页签）
  @Event onOpenSessionDetail: (sessionId: string) => void = (_sessionId: string) => {
  }
  // 当前是否应由浮卡提醒失败（宿主判定页面可见性：任务列表在场/应用在后台时不打扰）
  @Event shouldShowSendFailureCard: () => boolean = (): boolean => true
  private refreshCallback: () => void = () => {
  }
  // 文本发送弹窗（B 类 CustomContentDialogV2）输入值
  @Local textSendValue: string = ''
  // 文本弹窗确认按钮可用性：输入非空白（trim 后长度 > 0）时可用，新增/编辑模式统一适用
  @Local textSendValid: boolean = false
  // 文本弹窗编辑目标下标：-1 为新增模式；>= 0 为编辑模式（对应 viewModel.stagedFiles 中条目）
  @Local textEditTargetIndex: number = -1
  // IP 输入弹窗（B 类 CustomContentDialogV2）输入值与校验状态
  @Local ipInputValue: string = ''
  @Local ipInputValid: boolean = false
  // 演示场景菜单当前目标设备（仅演示分支存在）：undefined 表示菜单未打开
  @Local demoScenarioDevice: DiscoveredDevice | undefined = undefined
  // 当前打开的弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // 大文件发送二次确认弹窗文案、待执行发送动作与 Promise 结算回调（关闭时复位）
  @Local largeFileDialogMessage: string = ''
  private largeFileDialogId: number = -1
  private largeFilePendingAction: (() => void) | undefined = undefined
  private largeFileConfirmResolve: ((ok: boolean) => void) | undefined = undefined
  // 收藏设备面板（半模态）显隐与面板状态
  @Local isShowFavoritesSheet: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的收藏面板与发送弹窗
  private overlayCloseCallback: () => void = (): void => {
    this.isShowFavoritesSheet = false;
    this.settleLargeFileConfirm(false);
    this.closePlaintextConfirmDialog();
    this.closeActiveDialog();
    this.closeSendFailureCard();
  }
  @Local favoritesPanelViewModel: FavoriteDevicesViewModel = new FavoriteDevicesViewModel()
  // ── 发送结果反馈：开始确认 toast + 失败浮卡 ──
  // 浮卡内容由 @Local 承载：同一张卡片在连续失败时就地更新，不叠加多个弹窗
  @Local private sendFailureTitle: string = ''
  @Local private sendFailureBody: string = ''
  @Local private sendFailureMulti: boolean = false
  // 是否在失败浮卡提供“刷新设备列表”：仅超时/连接类失败（对端可能已更换网络或 IP）
  @Local private sendFailureSuggestRefresh: boolean = false
  private sendFailureSessionId: string = ''
  private sendFailureCount: number = 0
  private sendFailureLastMessage: string = ''
  // 多条失败时失败原因是否一致：一致才展示具体原因，不一致只提示去任务页查看
  private sendFailureUniform: boolean = true
  private sendFailureDialogId: number = -1
  // 浮卡实例打开的窗口断点签名与代次：跨形态后旧实例不可信，代次用于作废其迟到回调
  private sendFailureCardBreakpoint: string = ''
  private sendFailureCardGeneration: number = 0
  // 明文发送风险确认：辅助标题（含设备名）与确认后要执行的动作
  @Local private plaintextConfirmTarget: string = ''
  private pendingPlaintextAction: (() => void) | undefined = undefined
  private plaintextConfirmDialogId: number = -1
  // 明文确认弹窗打开的窗口断点签名与代次：跨形态后旧实例不可信
  private plaintextConfirmBreakpoint: string = ''
  private plaintextConfirmGeneration: number = 0
  // 页面已销毁标记：在途发送的回调不再触碰 UI，避免在已销毁的组件上取 UIContext
  private isDetached: boolean = false
  // MTA 发起前会话快照：建链完成即返回，不能靠发起返回判定结果，
  // 改在变更通知里等本次新建会话进入终态（见 checkMtaSendWatch）
  private mtaWatchBeforeIds: Array<string> | undefined = undefined
  // 本次 MTA 发送已自动进入详情的新会话标识：只跳转一次，避免每次注册表变更重复导航
  private mtaAutoOpenSessionId: string = ''

  // 发现快照刷新时更新面板在线状态（面板打开期间设备上线/离线实时反映）
  @Monitor('viewModel.discoveredDevices')
  onDiscoveredDevicesChange(): void {
    this.favoritesPanelViewModel.refreshOnlineStatus();
  }

  // 互传发现快照刷新时同样更新面板在线状态（MTA 设备独立于 LocalSend 发现列表）
  @Monitor('viewModel.mtaDiscoveredDevices')
  onMtaDiscoveredDevicesChange(): void {
    this.favoritesPanelViewModel.refreshOnlineStatus();
  }

  // 批量上限/文件夹扫描提示：ViewModel 只置一次类型，视图取本地化文案后清除。
  @Monitor('viewModel.batchNotice')
  onLimitNoticeChange(): void {
    let kind: BatchNoticeKind = this.viewModel.batchNotice;
    if (kind === BatchNoticeKind.none) {
      return;
    }
    let count: number = this.viewModel.batchNoticeCount;
    this.viewModel.batchNotice = BatchNoticeKind.none;
    let res: Resource | undefined = undefined;
    if (kind === BatchNoticeKind.unsupported) {
      res = $r('app.string.send_batch_unsupported');
    } else if (kind === BatchNoticeKind.emptyFolder) {
      res = $r('app.string.send_folder_empty');
    } else if (kind === BatchNoticeKind.folderTooMany) {
      res = $r('app.string.send_folder_too_many');
    } else if (kind === BatchNoticeKind.scanFailed) {
      res = $r('app.string.send_folder_scan_failed');
    } else if (kind === BatchNoticeKind.overLimit) {
      res = $r('app.string.send_batch_over_limit');
    } else if (kind === BatchNoticeKind.softHint) {
      res = $r('app.string.send_batch_soft_hint');
    }
    if (res === undefined) {
      return;
    }
    let text: string = getStringSync(this.getUIContext(), res);
    if (count > 0) {
      text = text.replace('%d', String(count));
    }
    this.getUIContext().getPromptAction().showToast({ message: text, duration: 3000 });
  }

  // 面板关闭时退出多选：面板视图模型的生命周期跟随发送页（@Local 字段）而非面板本身，
  // bindSheet 关闭只隐藏面板、不销毁该实例，故须在此显式复位，
  // 否则再次打开面板会直接呈现上次遗留的多选态与勾选。
  @Monitor('isShowFavoritesSheet')
  onFavoritesSheetVisibilityChange(): void {
    if (!this.isShowFavoritesSheet) {
      this.favoritesPanelViewModel.exitSelection();
    }
  }

  aboutToAppear(): void {
    this.isDetached = false;
    subscribeOverlayClose(this.overlayCloseCallback);
    // 收藏面板：绑定在线快照来源并订阅收藏变更（新增/重命名/删除面板实时同步）
    this.favoritesPanelViewModel.attach(this.viewModel);
    this.favoritesPanelViewModel.subscribeFavorites();
    this.refreshCallback = () => {
      this.viewModel.refresh();
      // MTA 发送的终态只能从注册表变更通知里拿到（发起返回早于对端确认）
      this.checkMtaSendWatch();
    };
    subscribe(this.refreshCallback);
    this.viewModel.refresh();
    // 方式区动作分发：方式描述符的 action 交由发送页执行真实副作用（弹窗/导航/分享链接）
    setTransferMethodDispatcher((key: string): void => {
      this.onMethodAction(key);
    });
  }

  /** 方式区动作分发：按注册表方式键执行发送页动作。 */
  onMethodAction(key: string): void {
    if (key === 'by-ip') {
      this.onSendByIp();
    } else if (key === 'favorites') {
      this.onOpenFavorites();
    }
  }

  /** 设备详情页路由参数（目标区设备条目信息入口使用）。 */
  private deviceNavParam(device: DiscoveredDevice): Record<string, Object> {
    return {
      'alias': device.alias,
      'ip': device.ip,
      'port': device.port,
      'fingerprint': device.fingerprint,
      'version': device.version,
      'deviceModel': device.deviceModel,
      'deviceType': device.deviceType,
      'protocol': device.protocol,
      // 来源与 MTA 字段：详情页据此切换展示字段与可用操作
      'source': isMtaDevice(device) ? 'mta' : 'localsend',
      'mtaSenderIdHex': device.mtaSenderIdHex !== undefined ? device.mtaSenderIdHex : '',
      'mtaBleAddress': device.mtaBleAddress !== undefined ? device.mtaBleAddress : '',
      'mtaBrandId': device.mtaBrandId !== undefined ? device.mtaBrandId : -1,
      'mtaBrandName': device.mtaBrandName !== undefined ? device.mtaBrandName : ''
    };
  }

  aboutToDisappear(): void {
    this.isDetached = true;
    unsubscribeOverlayClose(this.overlayCloseCallback);
    unsubscribe(this.refreshCallback);
    this.favoritesPanelViewModel.unsubscribeFavorites();
    // 浮卡挂在 UIContext 层，不随页面销毁自动消失：离开发送页时主动关闭
    this.closeSendFailureCard();
  }

  // 连接警告横幅文案：按优先级取一条（无警告时返回 undefined）。
  // 互传发现依赖蓝牙、互传传输依赖 WLAN（有线局域网不可替代），故 WLAN 关闭时
  // 需区分局域网是否可用：不可用时与「未连接局域网」合并为同一提示，可用时只提示互传；
  // 局域网警告需服务器就绪。互传相关提示受「显示互传提醒」设置控制（关闭时不提示）。
  // 协议总开关关闭的类别不再提示（主动禁用不是故障，改由中性禁用提示行说明）。
  private getConnectionWarningText(): ResourceStr | undefined {
    if (this.viewModel.mtaEnabled && this.viewModel.mtaConnectionWarnings) {
      if (!this.viewModel.mtaWifiOn && this.viewModel.noWifiWarning) {
        // 该合并提示只在 LocalSend 与互传均开启时成立；LocalSend 已关闭时只说明互传自身的 WLAN 依赖
        return this.viewModel.localSendEnabled ?
          $r('app.string.wifi_off_lan_and_mta_warning') :
          $r('app.string.mta_wifi_off_standalone_warning');
      }
      if (!this.viewModel.mtaWifiOn && !this.viewModel.mtaBluetoothOn) {
        return $r('app.string.mta_bt_wifi_off_warning');
      }
      if (!this.viewModel.mtaWifiOn) {
        return $r('app.string.mta_wifi_off_lan_ok_warning');
      }
    }
    if (this.viewModel.localSendEnabled && this.viewModel.noWifiWarning && this.viewModel.serverReady) {
      return $r('app.string.no_wifi_warning');
    }
    if (this.viewModel.localSendEnabled && this.viewModel.allInterfacesDisabled && this.viewModel.serverReady) {
      return $r('app.string.all_interfaces_disabled_warning');
    }
    if (this.viewModel.mtaEnabled && this.viewModel.mtaConnectionWarnings && !this.viewModel.mtaBluetoothOn) {
      return $r('app.string.mta_bluetooth_off_warning');
    }
    return undefined;
  }

  // 部分关闭提示文案：动态列出已关闭的传输方式（网页传输默认关闭且面板内自带开启入口，
  // 不列入本提示；全部关闭时由「所有传输方式均已关闭」提示负责）
  private partialProtocolHintText(): string {
    let names: Array<string> = [];
    if (!this.viewModel.localSendEnabled) {
      names.push(getStringSync(this.getUIContext(), $r('app.string.localsend_enabled_label')));
    }
    if (!this.viewModel.mtaEnabled) {
      names.push(getStringSync(this.getUIContext(), $r('app.string.mta_enabled_label')));
    }
    let template: string = getStringSync(this.getUIContext(),
      $r('app.string.send_partial_protocols_disabled_hint'));
    return template.replace('%s', names.join(' / '));
  }

  handlePasteData(text: string): void {
    try {
      if (!this.viewModel.handlePasteData(text)) {
        this.getUIContext()
          .getPromptAction()
          .showToast({ message: $r('app.string.send_clipboard_empty'), duration: 2000 });
        return;
      }
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_clipboard_pasted'), duration: 2000 });
    } catch (e) {
      logger.error('粘贴数据处理失败：' + JSON.stringify(e));
    }
  }

  // 大文件发送二次确认：暂存总量达到阈值时先弹确认（取消/发送两键），否则直接执行
  private runAfterLargeFileConfirm(action: () => void): void {
    let totalBytes: number = this.viewModel.getStagedTotalBytes();
    if (!isLargeTransfer(totalBytes)) {
      action();
      return;
    }
    this.largeFilePendingAction = action;
    this.largeFileConfirmResolve = undefined;
    this.openLargeFileConfirmDialog(totalBytes);
  }

  // 大文件发送二次确认（Promise 版，供 async 发送链路使用）：无需确认返回真；
  // 需确认时弹确认框，确认返回真，取消/关闭返回假
  private confirmLargeFileIfNeeded(): Promise<boolean> {
    let totalBytes: number = this.viewModel.getStagedTotalBytes();
    if (!isLargeTransfer(totalBytes)) {
      return Promise.resolve(true);
    }
    return new Promise<boolean>((resolve: (ok: boolean) => void) => {
      this.largeFilePendingAction = undefined;
      this.largeFileConfirmResolve = resolve;
      this.openLargeFileConfirmDialog(totalBytes);
    });
  }

  /** 打开大文件确认弹窗（调用方已备好待执行动作或结算回调）。 */
  private openLargeFileConfirmDialog(totalBytes: number): void {
    this.largeFileDialogMessage = getStringSync(this.getUIContext(),
      $r('app.string.large_file_send_confirm_message')).replace('%s', formatSizeDetailed(totalBytes));
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.largeFileConfirmDialog();
      },
      onDidDisappear: () => {
        // 遮罩/返回关闭同样视为取消：结算未完成的 Promise，避免 async 链路悬挂
        let resolve = this.largeFileConfirmResolve;
        this.largeFileDialogMessage = '';
        this.largeFileDialogId = -1;
        this.largeFilePendingAction = undefined;
        this.largeFileConfirmResolve = undefined;
        if (resolve !== undefined) {
          resolve(false);
        }
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.largeFileDialogId = id;
      })
      .catch(() => {
      });
  }

  /** 关闭大文件确认弹窗并复位弹窗 id（弹窗 id 尚未就绪时为空操作）。 */
  private closeLargeFileDialog(): void {
    if (this.largeFileDialogId >= 0) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.largeFileDialogId);
      this.largeFileDialogId = -1;
    }
  }

  /** 结算大文件确认（确认执行暂存动作/结算 Promise，取消两者皆不执行）。 */
  private settleLargeFileConfirm(ok: boolean): void {
    let pending = this.largeFilePendingAction;
    let resolve = this.largeFileConfirmResolve;
    // 先关闭弹窗再执行发送，避免发送刷新与弹窗关闭竞争
    this.closeLargeFileDialog();
    this.largeFilePendingAction = undefined;
    this.largeFileConfirmResolve = undefined;
    if (ok && pending !== undefined) {
      pending();
    }
    if (resolve !== undefined) {
      resolve(ok);
    }
  }

  /** 大文件发送二次确认弹窗（取消 / 发送两键）。 */
  @Builder
  largeFileConfirmDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.large_file_send_confirm_title'),
      content: this.largeFileDialogMessage,
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.settleLargeFileConfirm(false);
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          this.settleLargeFileConfirm(true);
        }
      })
    })
      // 宽屏下限制弹窗最大宽度，避免铺满过宽（与项目既有弹窗一致）
      .constraintSize({ maxWidth: 480 })
      .id('send_large_file_confirm_dialog')
  }

  // 粘贴控件授权成功后的剪贴板读取链路：先预检再读取，避免对空/非纯文本剪贴板发起 getData。
  // 预检采用官方推荐做法——hasData（有内容）与 hasDataType(MIMETYPE_TEXT_PLAIN)（含纯文本），
  // 任一不满足即提示"剪贴板为空"并返回；getPrimaryText 返回 undefined 时规范化为空串，
  // 交由 handlePasteData 内部按空文本提示，消除 undefined 传入 text.length 抛 TypeError 的问题。
  private async readClipboardAndHandle(): Promise<void> {
    try {
      let systemPasteboard = pasteboard.getSystemPasteboard();
      // 预检：剪贴板无内容时不读取数据本体（空态 getData 行为在不同版本存在差异）
      let hasContent: boolean = await systemPasteboard.hasData();
      if (!hasContent) {
        this.getUIContext()
          .getPromptAction()
          .showToast({ message: $r('app.string.send_clipboard_empty'), duration: 2000 });
        return;
      }
      // 预检：剪贴板仅含非文本内容（图片/文件/HTML 等）时同样按空处理
      if (!systemPasteboard.hasDataType(pasteboard.MIMETYPE_TEXT_PLAIN)) {
        this.getUIContext()
          .getPromptAction()
          .showToast({ message: $r('app.string.send_clipboard_empty'), duration: 2000 });
        return;
      }
      let pasteData: pasteboard.PasteData = await systemPasteboard.getData();
      // 规范化为空串兜底：读取间隙剪贴板可能被其他应用覆盖，getPrimaryText 仍可能返回 undefined
      let text: string = pasteData.getPrimaryText() ?? '';
      this.handlePasteData(text);
    } catch (e) {
      // 剪贴板服务异常、数据损坏等场景沿用既有兜底提示
      logger.error('剪贴板读取失败：' + JSON.stringify(e));
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.clipboard_read_failed'), duration: 2000 });
    }
  }

  // 刷新旋转使用 springMotion
  refreshDevices(): void {
    // 扫描中/统一刷新中不累加旋转角度（由 LoadingProgress 或既有扫描反馈呈现）
    if (!this.viewModel.isRefreshing && !this.viewModel.isScanning) {
      this.getUIContext()
        .animateTo({
          duration: 800,
          curve: curves.springMotion(DesignTokens.animation.springStiffness, DesignTokens.animation.springDamping)
        }, () => {
          this.viewModel.refreshAngle = this.viewModel.refreshAngle + 360;
        });
    }
    // 统一刷新入口：刷新中重复点击由 ViewModel 合并为一次待补刷
    this.viewModel.refreshAllDevices();
  }

  sendToSelectedDevice(device: DiscoveredDevice): void {
    // 演示虚拟设备（仅演示分支存在）：不参与真实发送，弹出场景菜单选择模拟场景；
    // 拦截先于暂存内容检查（发送场景使用内置演示文件清单，无需用户暂存内容）
    if (isDemoDevice(device.fingerprint)) {
      this.openDemoScenarioDialog(device);
      return;
    }
    // 暂存元数据仍在补全：不发起/不排队，只给即时提示，避免无任务却占用发送状态
    if (this.viewModel.isFillingStagedMeta) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_preparing_files'), duration: 2000, alignment: Alignment.Center });
      return;
    }
    // 未暂存内容时提示并中断发送（点击设备即发送的统一拦截）
    if (this.viewModel.stagedFiles.length === 0) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_select_file_first'), duration: 2000, alignment: Alignment.Center });
      return;
    }
    // 本机启用加密而对方未启用：发送前逐次确认，取消则不建任务
    if (this.needsPlaintextConfirm(device)) {
      this.openPlaintextConfirmDialog(device.alias, () => {
        this.confirmLargeFileAndSend(device, true);
      });
      return;
    }
    this.confirmLargeFileAndSend(device, false);
  }

  /** 大文件二次确认后按设备类型分发；allowPlaintext 表示用户已确认本次明文发送。 */
  private confirmLargeFileAndSend(device: DiscoveredDevice, allowPlaintext: boolean): void {
    this.runAfterLargeFileConfirm(() => {
      // MTA（互传联盟）设备：走 MTA 发送编排（会话仍统一登记到注册表）
      if (isMtaDevice(device)) {
        this.sendToMtaDevice(device);
        return;
      }
      // 点击设备即发送：统一走内联发送（无单/多目标模式差异，停留发送页）
      this.beginInlineSend(device, allowPlaintext);
    });
  }

  /** 该目标是否需要用户确认明文降级（判定与发送链路共用同一纯函数）。 */
  private needsPlaintextConfirm(device: DiscoveredDevice): boolean {
    if (isMtaDevice(device)) {
      return false;
    }
    return deviceNeedsPlaintextConfirmation(device);
  }

  /**
   * 发起内联发送并给出结果反馈：
   * 点击当帧即确认「已开始发送」（不引入人为延迟）；会话终结为失败时弹出失败浮卡
   * （「自动进入任务详情」开启时改为跳转详情页，失败由详情页承载、不再弹卡）。
   * 预判不可发起（忙/无内容）时不弹开始确认，避免两条提示互相打架。
   */
  private beginInlineSend(device: DiscoveredDevice, allowPlaintext: boolean): void {
    let pre: SendInitiateResult = this.viewModel.precheckSend(device);
    if (pre !== SendInitiateResult.initiated) {
      this.showSendInitiateFeedback(pre);
      return;
    }
    // 发送前快照：失败提示只认本次点击后新建的会话，历史失败不会被重复提示
    let beforeIds: Array<string> = this.viewModel.sendSessionIdsForIp(device.ip);
    // 自动进入任务详情：新会话登记后立即跳转，此时发送仍在后台继续；
    // 已进入详情时不再弹失败浮卡（失败原因在详情页可见）
    let autoEnterDetail: boolean = isAutoOpenSessionDetailAfterSend();
    let autoOpened: boolean = false;
    this.showSendToast($r('app.string.send_started_toast'), device.alias);
    this.viewModel.sendToMultipleDeviceInline(device, (sessionId: string) => {
      if (autoEnterDetail && !this.isDetached) {
        autoOpened = true;
        // 离开发送页前收起既有失败浮卡：浮卡挂在 UIContext 层，切页签不会自动消失，
        // 其内容属于上一次发送，留在详情页会误导
        this.closeSendFailureCard();
        this.onOpenSessionDetail(sessionId);
      }
    }, allowPlaintext).then((result: SendInitiateResult) => {
      if (this.isDetached) {
        return;
      }
      // 竞态兜底：预判后被并发操作拦截时按实际结果补提示
      this.showSendInitiateFeedback(result);
      let failure: SendFailureNotice | undefined = this.viewModel.newSendFailure(device.ip, beforeIds);
      if (failure !== undefined && !autoOpened) {
        this.showSendFailureCard(failure);
      }
    }).catch((e: Object) => {
      logger.error('发送启动失败：' + String(e));
    });
  }

  /** 发送结果轻提示（%s 为目标设备名）。 */
  private showSendToast(text: Resource, alias: string): void {
    this.getUIContext()
      .getPromptAction()
      .showToast({
        message: getStringSync(this.getUIContext(), text).replace('%s', alias),
        duration: 1500
      });
  }

  // 发送发起结果的可见反馈：被拦截/无内容给出轻提示，已发起保持正常路径（无提示）
  private showSendInitiateFeedback(result: SendInitiateResult): void {
    if (result === SendInitiateResult.blocked) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_device_busy'), duration: 2000, alignment: Alignment.Center });
    } else if (result === SendInitiateResult.noContent) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_select_file_first'), duration: 2000, alignment: Alignment.Center });
    }
  }

  // ── 失败浮卡：只负责提醒与原因，操作收敛到任务区（详情页或任务列表） ──

  /**
   * 展示失败浮卡：已打开时就地更新（多次失败合并为一张卡，按任务数计，不按设备去重）。
   * 单条展示设备名 + 原因；多条不再挑某一台设备，原因一致时展示该原因，不一致时指引去任务页。
   */
  private showSendFailureCard(notice: SendFailureNotice): void {
    // 失败行已在眼前（任务列表）或应用不在前台（结果由系统通知/任务列表承载）时不弹卡
    if (!this.shouldShowSendFailureCard()) {
      logger.debug('失败浮卡跳过：结果已在当前页面可见或应用不在前台');
      return;
    }
    // 窗口形态已变化：旧浮层随页面重建消失，句柄与合并计数一并作废，从本条重新开始
    // （必须在累加计数之前判断，否则重置后标题会显示成「0 个任务失败」）
    let breakpoint: string = this.breakpointSignature();
    if (this.sendFailureCardBreakpoint.length > 0 && this.sendFailureCardBreakpoint !== breakpoint) {
      logger.debug('窗口形态已变化，重建失败浮卡');
      this.discardSendFailureCard();
      this.resetSendFailureCard();
    }
    this.sendFailureCount = this.sendFailureCount + 1;
    let multi: boolean = this.sendFailureCount > 1;
    this.sendFailureMulti = multi;
    if (!multi) {
      this.sendFailureUniform = true;
      this.sendFailureSessionId = notice.sessionId;
    } else {
      this.sendFailureUniform = this.sendFailureUniform && notice.message === this.sendFailureLastMessage;
    }
    this.sendFailureLastMessage = notice.message;
    // 仅当多次失败原因一致且本次为网络类失败时才给刷新入口：
    // 混合原因时刷新列表无法解决，仍指引用户去任务页
    this.sendFailureSuggestRefresh = this.sendFailureUniform && notice.suggestRefresh;
    this.sendFailureTitle = multi ?
      getStringSync(this.getUIContext(), $r('app.string.send_failure_card_title_multi'))
        .replace('%s', this.sendFailureCount.toString()) :
      getStringSync(this.getUIContext(), $r('app.string.send_failure_card_title'))
        .replace('%s', notice.alias);
    if (!multi) {
      // 原因为空时只展示标题，不重复「发送失败」这类无信息量的兜底文案
      this.sendFailureBody = notice.message;
    } else if (this.sendFailureUniform) {
      this.sendFailureBody = notice.message;
    } else {
      this.sendFailureBody = getStringSync(this.getUIContext(), $r('app.string.send_failure_card_mixed'));
    }
    this.openSendFailureCard(breakpoint);
  }

  /** 窗口断点签名（宽|高）：跨形态后旧浮卡实例不可信。 */
  private breakpointSignature(): string {
    return this.breakpointInfo.widthBreakpoint + '|' + this.breakpointInfo.heightBreakpoint;
  }

  /** 打开浮卡（幂等：已打开时只靠 @Local 内容更新，不重复 open）。 */
  private openSendFailureCard(breakpoint: string): void {
    // -1 空闲、-2 打开中、>=0 已打开：打开中同样视为已占用，避免同帧连续失败开出多张卡
    if (this.sendFailureDialogId !== -1) {
      return;
    }
    this.sendFailureDialogId = -2;
    this.sendFailureCardBreakpoint = breakpoint;
    // 代次用于作废旧实例的迟到回调：形态变化后旧实例可能稍后才回调 onDidDisappear，
    // 不设代次会把新实例刚写入的内容清空
    this.sendFailureCardGeneration = this.sendFailureCardGeneration + 1;
    let generation: number = this.sendFailureCardGeneration;
    // 只有宽屏侧边栏形态才贴右下角做桌面式通知；平板竖屏虽然够宽但仍用底部页签，按底部摆放。
    // 宽度：窄屏占窗口 92%，平板/宽屏固定窄卡，避免细长条铺满屏幕
    let sideBarLayout: boolean = isWidescreenSideBarLayout(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType) &&
      canIUse('SystemCapability.UIDesign.HDSPattern.Standard');
    let narrow: boolean = isNarrowWidth(this.breakpointInfo.widthBreakpoint);
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.sendFailureCard();
      },
      // 非模态：不遮挡页面、不拦截周边操作；浮在页面之上但位于系统弹窗之下
      isModal: false,
      autoCancel: false,
      alignment: sideBarLayout ? DialogAlignment.BottomEnd : DialogAlignment.Bottom,
      // 窄屏/平板抬升一行避开底部页签与手势区；宽屏无底部页签，只留页边距
      offset: sideBarLayout ? { dx: -DesignTokens.space.lg, dy: -DesignTokens.space.lg } :
        { dx: 0, dy: -DesignTokens.size.tabBarClearance },
      width: sideBarLayout ? 400 : (narrow ? '92%' : 480),
      // 卡片外观画在弹窗背板上：内容区不再自带底色与描边，避免叠出两层边框
      maskColor: Color.Transparent,
      backgroundColor: $r('app.color.card_background'),
      backgroundBlurStyle: BlurStyle.NONE,
      cornerRadius: DesignTokens.radius.lg,
      borderWidth: DesignTokens.component.borderSlim,
      borderColor: $r('app.color.danger_red'),
      shadow: { radius: 12, color: '#33000000', offsetY: 4 },
      onDidDisappear: () => {
        if (generation !== this.sendFailureCardGeneration) {
          return;
        }
        this.sendFailureDialogId = -1;
        this.resetSendFailureCard();
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        // 打开期间又被重建（代次已变）时丢弃旧实例，避免它的 id 覆盖新实例
        if (generation !== this.sendFailureCardGeneration) {
          this.closeDialogById(id);
          return;
        }
        this.sendFailureDialogId = id;
      })
      .catch(() => {
        if (generation !== this.sendFailureCardGeneration) {
          return;
        }
        this.sendFailureDialogId = -1;
        this.resetSendFailureCard();
      });
  }

  /** 按 id 关闭弹窗；实例可能已随窗口重建消失，关闭失败可忽略。 */
  private closeDialogById(id: number): void {
    if (id < 0) {
      return;
    }
    try {
      this.getUIContext().getPromptAction().closeCustomDialog(id);
    } catch (_e) {
    }
  }

  /** 作废旧浮卡实例但保留内容（随后会按新内容重开）。 */
  private discardSendFailureCard(): void {
    this.sendFailureCardGeneration = this.sendFailureCardGeneration + 1;
    this.closeDialogById(this.sendFailureDialogId);
    this.sendFailureDialogId = -1;
  }

  /** 关闭浮卡并清空内容。 */
  private closeSendFailureCard(): void {
    this.sendFailureCardGeneration = this.sendFailureCardGeneration + 1;
    this.closeDialogById(this.sendFailureDialogId);
    this.sendFailureDialogId = -1;
    this.resetSendFailureCard();
  }

  private resetSendFailureCard(): void {
    this.sendFailureTitle = '';
    this.sendFailureBody = '';
    this.sendFailureMulti = false;
    this.sendFailureSuggestRefresh = false;
    this.sendFailureSessionId = '';
    this.sendFailureCount = 0;
    this.sendFailureLastMessage = '';
    this.sendFailureUniform = true;
    this.sendFailureCardBreakpoint = '';
  }

  /**
   * 浮卡动作：单条失败直接进该会话详情（原因/文件/时间线都在那里）；
   * 多条失败进任务页，由用户自己挑要看的任务——合并后不替用户选其中一条。
   */
  private openFailureTarget(): void {
    let multi: boolean = this.sendFailureMulti;
    let sessionId: string = this.sendFailureSessionId;
    this.closeSendFailureCard();
    if (!multi && sessionId.length > 0) {
      this.onOpenSessionDetail(sessionId);
      return;
    }
    this.onOpenTaskCenter();
  }

  /** 网络类失败浮卡的刷新入口：关闭浮卡后刷新设备列表，并提示用户等待扫描完成。 */
  private refreshDevicesFromFailureCard(): void {
    this.closeSendFailureCard();
    this.refreshDevices();
    this.getUIContext()
      .getPromptAction()
      .showToast({ message: $r('app.string.send_refreshing_devices_toast'), duration: 1500 });
  }

  @Builder
  sendFailureCard() {
    Row({ space: DesignTokens.space.sm }) {
      SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
        .fontSize(DesignTokens.font.iconInline)
        .fontColor([$r('app.color.danger_red')])

      Column({ space: DesignTokens.space.mini }) {
        Text(this.sendFailureTitle)
          .fontSize(DesignTokens.font.bodyM)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.danger_red'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.sendFailureBody.length > 0) {
          Text(this.sendFailureBody)
            .fontSize(DesignTokens.font.bodyS)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(5)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }

        if (this.sendFailureSuggestRefresh) {
          Text($r('app.string.send_failure_card_action_refresh'))
            .fontSize(DesignTokens.font.bodyS)
            .fontColor($r('app.color.accent_blue_text'))
            .width('100%')
            .height(DesignTokens.size.inlineButton)
            .textAlign(TextAlign.Start)
            .onClick(() => {
              this.refreshDevicesFromFailureCard();
            })
            .id('send_failure_refresh')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button(this.sendFailureMulti ? $r('app.string.send_failure_card_action_tasks') :
        $r('app.string.send_failure_card_action_detail'))
        .fontSize(DesignTokens.font.bodyS)
        .height(DesignTokens.size.inlineButton)
        .fontColor($r('app.color.text_on_color'))
        .backgroundColor($r('app.color.accent_blue'))
        .borderRadius(DesignTokens.radius.max)
        .onClick(() => {
          this.openFailureTarget();
        })
        .id('send_failure_action')

      SymbolGlyph($r('sys.symbol.xmark'))
        .fontSize(DesignTokens.font.iconInline)
        .fontColor([$r('app.color.text_secondary')])
        .responseRegion({
          x: -8,
          y: -8,
          width: 40,
          height: 40
        })
        .onClick(() => {
          this.closeSendFailureCard();
        })
        .id('send_failure_close')
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    // 底色、圆角、描边与阴影由弹窗外壳统一绘制，内容区只负责排版，避免两层边框
    .id('send_failure_card')
  }

  // ── 明文发送风险确认弹窗（点击时就地确认，不建任务） ──

  private openPlaintextConfirmDialog(alias: string, action: () => void): void {
    let breakpoint: string = this.breakpointSignature();
    // 同一形态下已有弹窗时忽略连点；形态变化后旧实例不可信，作废重开
    if (this.plaintextConfirmDialogId !== -1) {
      if (this.plaintextConfirmBreakpoint === breakpoint) {
        return;
      }
      this.discardPlaintextConfirmDialog();
    }
    this.plaintextConfirmDialogId = -2;
    this.plaintextConfirmBreakpoint = breakpoint;
    this.plaintextConfirmGeneration = this.plaintextConfirmGeneration + 1;
    let generation: number = this.plaintextConfirmGeneration;
    this.pendingPlaintextAction = action;
    this.plaintextConfirmTarget = getStringSync(this.getUIContext(),
      $r('app.string.send_plaintext_confirm_target')).replace('%s', alias);
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.plaintextConfirmDialog();
      },
      onDidDisappear: () => {
        if (generation !== this.plaintextConfirmGeneration) {
          return;
        }
        this.plaintextConfirmDialogId = -1;
        this.plaintextConfirmBreakpoint = '';
        this.pendingPlaintextAction = undefined;
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        if (generation !== this.plaintextConfirmGeneration) {
          this.closeDialogById(id);
          return;
        }
        this.plaintextConfirmDialogId = id;
      })
      .catch(() => {
        if (generation !== this.plaintextConfirmGeneration) {
          return;
        }
        this.plaintextConfirmDialogId = -1;
        this.plaintextConfirmBreakpoint = '';
        this.pendingPlaintextAction = undefined;
      });
  }

  /** 作废旧明文确认弹窗实例（随后按新形态重开）。 */
  private discardPlaintextConfirmDialog(): void {
    this.plaintextConfirmGeneration = this.plaintextConfirmGeneration + 1;
    this.closeDialogById(this.plaintextConfirmDialogId);
    this.plaintextConfirmDialogId = -1;
  }

  private closePlaintextConfirmDialog(): void {
    this.plaintextConfirmGeneration = this.plaintextConfirmGeneration + 1;
    this.closeDialogById(this.plaintextConfirmDialogId);
    this.plaintextConfirmDialogId = -1;
    this.plaintextConfirmBreakpoint = '';
    this.pendingPlaintextAction = undefined;
  }

  /** 用户确认明文发送：关闭弹窗后执行打开时登记的后续动作。 */
  private confirmPlaintextSend(): void {
    let action: (() => void) | undefined = this.pendingPlaintextAction;
    this.closePlaintextConfirmDialog();
    if (action === undefined || this.isDetached) {
      return;
    }
    action();
  }

  /**
   * 明文发送风险确认弹窗：分条说明后果与可选处理方式。
   * 不修改全局加密设置；关闭加密会影响本机接收端，且需重启 LocalSend 服务后生效，
   * 应由用户在设置页自行决定。
   */
  @Builder
  plaintextConfirmDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.send_plaintext_confirm_title'),
      secondaryTitle: this.plaintextConfirmTarget,
      contentBuilder: () => {
        this.plaintextConfirmContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_cancel'),
          defaultFocus: true,
          action: () => {
            this.closePlaintextConfirmDialog();
          }
        }),
        new AdvancedDialogV2Button({
          content: $r('app.string.send_plaintext_confirm_send_anyway'),
          role: ButtonRole.ERROR,
          action: () => {
            this.confirmPlaintextSend();
          }
        })
      ]
    })
    // 宽屏下限制弹窗最大宽度，避免铺满过宽
      .constraintSize({ maxWidth: 480 })
      .id('send_plaintext_confirm_dialog')
  }

  @Builder
  plaintextConfirmContent() {
    Column({ space: DesignTokens.space.md }) {
      this.plaintextConfirmPoint($r('app.string.send_plaintext_confirm_point_plaintext'))
      this.plaintextConfirmPoint($r('app.string.send_plaintext_confirm_point_trusted'))
      this.plaintextConfirmPoint($r('app.string.send_plaintext_confirm_point_avoid'))
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // 正文与项目现有弹窗内容区一致：16fp、主文本色、左对齐
  @Builder
  plaintextConfirmPoint(text: Resource) {
    Row({ space: DesignTokens.space.sm }) {
      SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
        .fontSize(DesignTokens.font.iconInline)
        .fontColor([$r('app.color.warning_orange')])

      Text(text)
        .fontSize(DesignTokens.font.subtitleM)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }

  // MTA 单目标发送：编排（服务生命周期/收发互斥/注册表登记）由 MTA 发送适配器承接，
  // 会话统一经任务与通用详情页呈现，不再跳转 MTA 专用传输页。
  private async sendToMtaDevice(device: DiscoveredDevice): Promise<void> {
    if (this.viewModel.isMtaSendBusy()) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.mta_transfer_busy'), duration: 2000, alignment: Alignment.Center });
      return;
    }
    let prepared = await this.viewModel.buildMtaSendParams(device);
    let request: MtaSendRequest | undefined = prepared.request;
    if (prepared.status !== MtaSendPrepareStatus.ok || request === undefined) {
      let message: Resource = prepared.status === MtaSendPrepareStatus.folderUnsupported ?
        $r('app.string.send_mta_folder_unsupported') : $r('app.string.mta_transfer_no_content');
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: message, duration: 2000, alignment: Alignment.Center });
      return;
    }
    this.beginMtaSend(device, request);
  }

  /**
   * 发起 MTA 发送并给出与局域网一致的反馈：点击当帧确认开始，会话终结为失败时弹浮卡
   * （「自动进入任务详情」开启时改为进入详情页，失败由详情页承载）。
   * 结果只能等会话终态：`startMtaSend` 在建链（写回 P2pInfo）后就返回，
   * 早于对端确认/传输，按发起返回查询会漏掉「对方拒绝」这类终态。
   */
  private beginMtaSend(device: DiscoveredDevice, params: MtaSendRequest): void {
    this.mtaWatchBeforeIds = this.viewModel.mtaSendSessionIds();
    this.mtaAutoOpenSessionId = '';
    this.showSendToast($r('app.string.send_started_toast'), device.alias);
    this.viewModel.startMtaSend(params);
  }

  /** 检查本次 MTA 发起的结局：新会话出现时按设置进入详情，已结算则停止监听，失败时弹浮卡。 */
  private checkMtaSendWatch(): void {
    let beforeIds: Array<string> | undefined = this.mtaWatchBeforeIds;
    if (beforeIds === undefined) {
      return;
    }
    let outcome: MtaSendOutcome = this.viewModel.mtaSendOutcome(beforeIds);
    // 新会话一出现即按设置进入详情（MTA 会话在发送状态事件中才登记，故在变更通知里补跳）；
    // 已自动进入时不再弹失败浮卡，失败原因在详情页可见
    if (outcome.sessionId.length > 0 && this.mtaAutoOpenSessionId.length === 0 &&
      isAutoOpenSessionDetailAfterSend() && !this.isDetached) {
      this.mtaAutoOpenSessionId = outcome.sessionId;
      // 与点击设备路径一致：离开发送页前收起既有失败浮卡，避免旧内容覆盖详情页
      this.closeSendFailureCard();
      this.onOpenSessionDetail(outcome.sessionId);
    }
    if (!outcome.settled) {
      return;
    }
    this.mtaWatchBeforeIds = undefined;
    if (outcome.failure !== undefined && this.mtaAutoOpenSessionId.length === 0 && !this.isDetached) {
      this.showSendFailureCard(outcome.failure);
    }
  }

  // 点击网页图标：进入统一的「网页传输」面板。
  // 已挂载同一份暂存内容时直接进入，避免重复挂载重置本次上传免确认。
  onOpenWebPanel(): void {
    if (!this.viewModel.webSendAllowed || this.viewModel.stagedFiles.length === 0 ||
      this.viewModel.isWebShareMounted()) {
      this.onNavigateTo('ShareLinkPage', undefined);
      return;
    }
    // 挂载分享同样经大文件二次确认门禁（总量达阈值时先弹确认）
    this.runAfterLargeFileConfirm(() => {
      this.viewModel.shareByLink().then((shareUrl: string) => {
        if (shareUrl.length > 0) {
          this.onNavigateTo('ShareLinkPage', undefined);
        }
      });
    });
  }

  // 点击云图标：进入「远程传输」站点导航页。
  onOpenPortalPanel(): void {
    this.onNavigateTo('PortalPage', undefined);
  }

  // 点击"指定IP分享"菜单项：未暂存文件时居中提示，否则弹出IP输入框
  onSendByIp(): void {
    // LocalSend 总开关关闭时不允许按 IP 发送（菜单入口已置灰，此处为防御纵深）
    if (!this.viewModel.localSendEnabled) {
      logger.debug('LocalSend 已禁用，忽略按 IP 发送入口');
      return;
    }
    if (this.viewModel.stagedFiles.length === 0) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_select_file_first'), duration: 2000, alignment: Alignment.Center });
      return;
    }
    this.ipInputValue = '';
    this.ipInputValid = false;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.ipInputDialog();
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

  // ── DialogV2 弹窗：文本发送（B 类 CustomContentDialogV2） ──

  // 新增模式：复位弹窗状态（编辑目标置 -1、输入清空、确认禁用）后打开文本弹窗
  private openTextSendDialog(): void {
    this.textEditTargetIndex = -1;
    this.textSendValue = '';
    this.textSendValid = false;
    this.openTextDialogCommon();
  }

  // 打开文本弹窗（新增/编辑模式共用样板）：B 类 CustomContentDialogV2，id 记录供关闭使用
  private openTextDialogCommon(): void {
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.textSendDialog();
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

  // 打开文本编辑弹窗（编辑模式）：读取目标条目当前文本预填输入框后打开弹窗。
  // 条目不存在或非文本消息（普通文件，含 .txt）时直接返回，不进入编辑；
  // 底层文件被系统清理/不可读时按空串预填并继续允许编辑（不崩溃）。
  private openTextEditDialog(index: number): void {
    let staged: StagedFile | undefined = this.viewModel.stagedFiles[index];
    if (staged === undefined || staged.isManualText !== true) {
      return;
    }
    let current: string = '';
    try {
      current = fs.readTextSync(staged.uri);
    } catch (_e) {
      // 文件缺失/不可读（如缓存被系统清理）：按空串预填，不中断编辑
      current = '';
    }
    this.textEditTargetIndex = index;
    this.textSendValue = current;
    this.textSendValid = this.textSendValue.trim().length > 0;
    this.openTextDialogCommon();
  }

  private closeActiveDialog(): void {
    if (this.activeDialogId >= 0) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.activeDialogId);
      this.activeDialogId = -1;
    }
  }

  // ── 演示场景菜单（仅演示分支存在）：B 类 CustomContentDialogV2，样板同文本弹窗 ──

  // 打开演示场景菜单：记录目标设备供弹窗展示昵称，场景触发后由菜单回调关闭
  private openDemoScenarioDialog(device: DiscoveredDevice): void {
    this.demoScenarioDevice = device;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.demoScenarioDialog();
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

  // 关闭场景菜单并清理目标设备状态（选中/取消共用）
  private closeDemoScenarioDialog(): void {
    this.closeActiveDialog();
    this.demoScenarioDevice = undefined;
  }

  @Builder
  demoScenarioDialog() {
    if (this.demoScenarioDevice !== undefined) {
      DemoScenarioSheet({
        device: this.demoScenarioDevice,
        onScenario: (type: DemoScenarioType) => {
          let target = this.demoScenarioDevice;
          this.closeDemoScenarioDialog();
          if (target !== undefined) {
            triggerScenario(target, type);
          }
        },
        // 语言经 setLocale 持久化后冷启动生效，此处仅关闭菜单（重启应用后按新语言截图）
        onLanguage: () => {
          this.closeDemoScenarioDialog();
        },
        onCancel: () => {
          this.closeDemoScenarioDialog();
        }
      })
    }
  }

  @Builder
  textSendDialog() {
    CustomContentDialogV2({
      // 标题按模式切换：编辑模式（textEditTargetIndex >= 0）显示「编辑文本」，新增模式显示「输入文本」
      primaryTitle: this.textEditTargetIndex >= 0 ? $r('app.string.send_text_edit_title') :
        $r('app.string.send_text_input_title'),
      contentBuilder: () => {
        this.textSendContent();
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
          enabled: this.textSendValid,
          action: () => {
            if (this.textEditTargetIndex >= 0) {
              // 编辑模式：写回原暂存文本文件（内容已由 enabled 保证非空白，条目标识与持久化语义不变）
              this.viewModel.updateStagedTextFile(this.textEditTargetIndex, this.textSendValue);
            } else if (this.textSendValid) {
              // 新增模式：暂存新文本条目（既有行为，仅非空白内容暂存）
              this.viewModel.stageTextFile(this.textSendValue, 'text_');
            }
            this.closeActiveDialog();
          }
        })
      ]
    })
    // 宽屏下限制弹窗最大宽度，避免铺满过宽
      .constraintSize({ maxWidth: 480 })
  }

  @Builder
  textSendContent() {
    Column({ space: DesignTokens.space.sm }) {
      TextArea({ text: this.textSendValue })
        .height(120)
        .borderRadius(DesignTokens.radius.md)
        .defaultFocus(true)
        .id('send_text_input')
        .onChange((value: string) => {
          this.textSendValue = value;
          // 联动确认按钮可用性：空白（或仅空白字符）时禁用确认，禁止提交空文本
          this.textSendValid = value.trim().length > 0;
        })
    }
    .width('100%')
  }

  // ── DialogV2 弹窗：IP 输入（B 类 CustomContentDialogV2，确认按钮随有效性联动） ──

  @Builder
  ipInputDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.send_mode_ip'),
      contentBuilder: () => {
        this.ipInputContent();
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
          enabled: this.ipInputValid,
          action: () => {
            this.sendToSpecifiedIp(this.ipInputValue);
            this.closeActiveDialog();
          }
        })
      ]
    })
    // 宽屏下限制弹窗最大宽度，避免铺满过宽
      .constraintSize({ maxWidth: 480 })
  }

  @Builder
  ipInputContent() {
    Column({ space: DesignTokens.space.sm }) {
      TextInput({ placeholder: $r('app.string.send_mode_ip_placeholder'), text: this.ipInputValue })
        .borderRadius(DesignTokens.radius.max)
        .defaultFocus(true)
        .id('send_ip_input')
        .onChange((value: string) => {
          this.ipInputValue = value;
          this.ipInputValid = isValidIpAddress(value);
        })
    }
    .width('100%')
  }

  // 指定 IP 分享：大文件先二次确认，connectByIp → 成功走单目标发送流程，失败 Toast 提示
  async sendToSpecifiedIp(ip: string): Promise<void> {
    if (!(await this.confirmLargeFileIfNeeded())) {
      return;
    }
    let result: DiscoveredDevice | undefined = await connectByIp(ip, getPort());
    if (result === undefined) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_error_connection'), duration: 2000 });
      return;
    }
    let device: DiscoveredDevice = result;
    // 与点击设备同一套前置判定：本机加密而对方未启用时先确认，不产生秒失败任务。
    // 大文件确认已在方法开头完成，确认明文后直接发送。
    if (this.needsPlaintextConfirm(device)) {
      this.openPlaintextConfirmDialog(device.alias, () => {
        this.beginInlineSend(device, true);
      });
      return;
    }
    // 复用「点击设备即发送」的内联反馈（开始确认 + 失败浮卡）
    this.beginInlineSend(device, false);
  }

  // ── 收藏设备面板 ──

  // 点击「收藏列表」菜单项：刷新面板条目后直接打开半模态面板，不以是否已暂存内容为门禁；
  // 未选择内容时不阻止打开，仅在实际点击设备发起发送阶段拦截并提示。
  onOpenFavorites(): void {
    // LocalSend 与互传均关闭时没有可展示的收藏来源，入口已置灰，此处为防御纵深
    if (!this.viewModel.localSendEnabled && !this.viewModel.mtaEnabled) {
      logger.debug('LocalSend 与 MTA 均已禁用，忽略收藏入口');
      return;
    }
    this.favoritesPanelViewModel.refresh();
    this.isShowFavoritesSheet = true;
  }

  // 收藏条目「设备详情」：bindSheet 不支持路由跳转且模态会遮挡新页面，故先关闭面板再跳转；
  // 参数由面板视图模型构造（可选字段补空串），离线收藏同样可查看已保存信息。
  private onOpenFavoriteDetails(favorite: FavoriteDevice): void {
    this.isShowFavoritesSheet = false;
    this.onNavigateTo('DeviceDetailsPage', this.favoritesPanelViewModel.buildDetailsParams(favorite));
  }

  /**
   * MTA 收藏发送（返回 true 表示已由本分支处理）：
   * 仅当该收藏设备当前出现在 BLE 发现快照中时可发送；离线无法定向探测，给出明确提示。
   * 确认发送后关闭收藏面板，复用附近列表的 MTA 发送反馈（开始提示与失败浮卡）。
   */
  private mtaFavoriteSend(favorite: FavoriteDevice): boolean {
    if (!isMtaFavorite(favorite)) {
      return false;
    }
    let device: DiscoveredDevice | undefined = this.viewModel.findOnlineMtaDeviceForFavorite(favorite);
    if (device === undefined) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.favorites_mta_offline'), duration: 3000, alignment: Alignment.Center });
      return true;
    }
    let target: DiscoveredDevice = device;
    this.runAfterLargeFileConfirm(() => {
      this.isShowFavoritesSheet = false;
      this.sendToMtaDevice(target);
    });
    return true;
  }

  // 点击收藏条目请求发送：MTA 收藏依赖当前 BLE 发现（无法按地址定向探测）；
  // LocalSend 在线直发、离线先按保存地址定向探测（探测中给出行级反馈）。
  // 发送编排下沉到 ViewModel，返回结果枚举由本视图给出提示。
  private onFavoriteSendRequest(favorite: FavoriteDevice): void {
    if (this.mtaFavoriteSend(favorite)) {
      return;
    }
    // 已有定向探测进行中：忽略重复点击，避免重复发起
    if (this.favoritesPanelViewModel.probingFingerprint.length > 0) {
      return;
    }
    // 离线条目先按保存地址探测，探测期间展示行级进行中反馈
    let isOnline: boolean = false;
    for (let i = 0; i < this.favoritesPanelViewModel.items.length; i++) {
      let item = this.favoritesPanelViewModel.items[i];
      if (item.fingerprint === favorite.fingerprint) {
        isOnline = item.isOnline;
        break;
      }
    }
    if (!isOnline) {
      this.favoritesPanelViewModel.setProbing(favorite.fingerprint);
    }
    // 收藏发送同样经大文件二次确认门禁（总量达阈值时先弹确认）
    this.runAfterLargeFileConfirm(() => {
      this.startFavoriteSend(favorite, false);
    });
  }

  /** 发起收藏发送；返回需明文确认时弹窗，确认后以 allowPlaintext=true 重发。 */
  private startFavoriteSend(favorite: FavoriteDevice, allowPlaintext: boolean): void {
    // 确认后重发时补一次行级探测反馈（首次调用由入口按在线状态设置）
    if (allowPlaintext) {
      this.favoritesPanelViewModel.setProbing(favorite.fingerprint);
    }
    let autoEnterDetail: boolean = isAutoOpenSessionDetailAfterSend();
    this.viewModel.sendToFavorite(favorite, (sessionId: string) => {
      if (autoEnterDetail && !this.isDetached) {
        // 面板是模态：先收起面板再跳转，避免详情页被半模态遮挡；旧失败浮卡同样在离开前收起
        this.isShowFavoritesSheet = false;
        this.closeSendFailureCard();
        this.onOpenSessionDetail(sessionId);
      }
    }, allowPlaintext).then((result: FavoriteSendResult) => {
      this.favoritesPanelViewModel.clearProbing();
      if (result === FavoriteSendResult.plaintextRequired) {
        this.openPlaintextConfirmDialog(favorite.alias, () => {
          this.startFavoriteSend(favorite, true);
        });
        return;
      }
      this.showFavoriteSendFeedback(result);
    }).catch((e: Error) => {
      // 发送链路异常时复位探测反馈，避免面板行一直停在「探测中」
      this.favoritesPanelViewModel.clearProbing();
      logger.warn('收藏发送失败：' + e.message);
    });
  }

  // 收藏发送结果提示：探测失败明确提示；目标忙/无内容复用既有提示；已发起不提示（面板保持打开）
  private showFavoriteSendFeedback(result: FavoriteSendResult): void {
    if (result === FavoriteSendResult.probeFailed) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.favorites_probe_failed'), duration: 3000, alignment: Alignment.Center });
    } else if (result === FavoriteSendResult.busy) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_device_busy'), duration: 2000, alignment: Alignment.Center });
    } else if (result === FavoriteSendResult.noContent) {
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: $r('app.string.send_select_file_first'), duration: 2000, alignment: Alignment.Center });
    }
  }

  // 收藏面板内容（bindSheet 宿主为发送页根 Stack）：发送成功后面板保持打开，便于连续发送
  @Builder
  favoritesSheetBuilder() {
    FavoriteDevicesSheet({
      sendViewModel: this.viewModel,
      panelViewModel: this.favoritesPanelViewModel,
      onRequestSend: (favorite: FavoriteDevice) => {
        this.onFavoriteSendRequest(favorite);
      },
      onOpenDetails: (favorite: FavoriteDevice) => {
        this.onOpenFavoriteDetails(favorite);
      }
    })
  }

  build() {
    // 根容器：Stack 包裹既有 Scroll，作为收藏设备半模态等页内弹层的常驻宿主
    Stack({ alignContent: Alignment.TopStart }) {
      Scroll(this.scroller) {
        Column() {
          if (this.viewModel.localSendEnabled && !this.viewModel.serverReady &&
            !this.viewModel.serverRestarting) {
            Row({ space: DesignTokens.space.sm }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.warning_orange')])

              Text($r('app.string.server_offline_warning'))
                .fontSize(DesignTokens.font.bodyM)
                .fontColor($r('app.color.warning_orange'))
                .layoutWeight(1)

              Button($r('app.string.start_server'))
                .fontSize(DesignTokens.font.bodyS)
                .height(DesignTokens.size.inlineButton)
                .fontColor($r('app.color.text_on_color'))
                .backgroundColor($r('app.color.accent_blue'))
                .borderRadius(DesignTokens.radius.max)
                .onClick(() => {
                  this.viewModel.startServer().then(() => {
                  }).catch((_e: Error) => {
                    // 启动失败，保持离线
                  });
                })
                .id('send_server_start_btn')
            }
            .width('100%')
            .padding(DesignTokens.space.md)
            .backgroundColor($r('app.color.warning_bg'))
            .borderRadius(DesignTokens.radius.lg)
            .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.warning_orange') })
            .margin({ top: DesignTokens.space.md })
          }

          // 外部分享截断提示：只有代码侧确实发生截断时出现；关闭后本次不再提示。
          if (this.viewModel.shareTruncatedCount > 0) {
            Row({ space: DesignTokens.space.sm }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.warning_orange')])

              Column({ space: DesignTokens.space.mini }) {
                Text($r('app.string.share_truncated_title'))
                  .fontSize(DesignTokens.font.bodyM)
                  .fontColor($r('app.color.warning_orange'))
                  .width('100%')
                Text($r('app.string.share_truncated_message', SHARE_MAX_ITEMS,
                  this.viewModel.shareTruncatedCount))
                  .fontSize(DesignTokens.font.bodyS)
                  .fontColor($r('app.color.text_secondary'))
                  .width('100%')
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.text_secondary')])
                .responseRegion({
                  x: -14,
                  y: -14,
                  width: 48,
                  height: 48
                })
                .onClick(() => {
                  this.viewModel.clearShareTruncatedCount();
                })
                .id('send_share_truncated_dismiss')
            }
            .width('100%')
            .padding(DesignTokens.space.md)
            .backgroundColor($r('app.color.warning_bg'))
            .borderRadius(DesignTokens.radius.lg)
            .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.warning_orange') })
            .margin({ top: DesignTokens.space.md })
            .alignItems(VerticalAlign.Center)
          }

          // 「所有传输方式均已关闭」中性提示卡：全部关闭且无任何可用路径时说明；
          // 仅部分方式关闭时由下方「部分传输方式已关闭」提示卡负责。
          // 主动禁用不是故障，故取中性/信息语义色（非警示橙），并提供「去设置」入口与关闭入口。
          if (shouldShowProtocolDisabledHint(this.viewModel.localSendEnabled, this.viewModel.mtaEnabled,
            this.viewModel.webSendAllowed, this.protocolHintDismissed)) {
            Row({ space: DesignTokens.space.sm }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.accent_blue_text')])

              Text($r('app.string.send_all_protocols_disabled_hint'))
                .fontSize(DesignTokens.font.bodyM)
                .fontColor($r('app.color.text_secondary'))
                .layoutWeight(1)

              Button($r('app.string.send_protocol_hint_settings'))
                .fontSize(DesignTokens.font.bodyS)
                .height(DesignTokens.size.inlineButton)
                .fontColor($r('app.color.text_on_color'))
                .backgroundColor($r('app.color.accent_blue'))
                .borderRadius(DesignTokens.radius.max)
                .onClick(() => {
                  this.onOpenSettings();
                })
                .id('send_protocol_hint_settings_btn')

              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.text_secondary')])
                .responseRegion({
                  x: -14,
                  y: -14,
                  width: 48,
                  height: 48
                })
                .onClick(() => {
                  this.onDismissProtocolHint();
                })
                .id('send_protocol_hint_dismiss')
            }
            .width('100%')
            .padding(DesignTokens.space.md)
            .backgroundColor($r('app.color.accent_blue_bg'))
            .borderRadius(DesignTokens.radius.lg)
            .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
            .margin({ top: DesignTokens.space.md })
            .alignItems(VerticalAlign.Center)
          }

          // 「部分传输方式已关闭」中性提示卡：同一关闭状态只在状态变化后的首次启动提示一次，
          // 避免对特意关闭某种方式的用户反复打扰；可关闭、本次会话内有效。
          if (this.partialProtocolHintVisible &&
            shouldShowPartialProtocolDisabledHint(this.viewModel.localSendEnabled, this.viewModel.mtaEnabled,
              this.viewModel.webSendAllowed, this.protocolHintDismissed)) {
            Row({ space: DesignTokens.space.sm }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.accent_blue_text')])

              Text(this.partialProtocolHintText())
                .fontSize(DesignTokens.font.bodyM)
                .fontColor($r('app.color.text_secondary'))
                .layoutWeight(1)

              Button($r('app.string.send_protocol_hint_settings'))
                .fontSize(DesignTokens.font.bodyS)
                .height(DesignTokens.size.inlineButton)
                .fontColor($r('app.color.text_on_color'))
                .backgroundColor($r('app.color.accent_blue'))
                .borderRadius(DesignTokens.radius.max)
                .onClick(() => {
                  this.onOpenSettings();
                })
                .id('send_partial_protocol_hint_settings_btn')

              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.text_secondary')])
                .responseRegion({
                  x: -14,
                  y: -14,
                  width: 48,
                  height: 48
                })
                .onClick(() => {
                  this.onDismissProtocolHint();
                })
                .id('send_partial_protocol_hint_dismiss')
            }
            .width('100%')
            .padding(DesignTokens.space.md)
            .backgroundColor($r('app.color.accent_blue_bg'))
            .borderRadius(DesignTokens.radius.lg)
            .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
            .margin({ top: DesignTokens.space.md })
            .alignItems(VerticalAlign.Center)
          }

          // 连接警告横幅：网络/蓝牙/互传依赖按优先级只显示一条，避免多条横幅堆叠
          // （未连接局域网与未开启 WLAN 在互传场景下是同一件事，故合并为同一条提示）
          if (this.getConnectionWarningText() !== undefined) {
            Row({ space: DesignTokens.space.sm }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
                .fontSize(DesignTokens.font.iconInline)
                .fontColor([$r('app.color.warning_orange')])
              Text(this.getConnectionWarningText())
                .fontSize(DesignTokens.font.bodyM)
                .fontColor($r('app.color.warning_orange'))
                .layoutWeight(1)
            }
            .width('100%')
            .padding(DesignTokens.space.md)
            .borderRadius(DesignTokens.radius.lg)
            .backgroundColor($r('app.color.warning_bg'))
            .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.warning_orange') })
            .margin({ top: DesignTokens.space.md })
          }

          // 内容区 / 目标区上下纵向排列：内容区有暂存时压缩为摘要，目标区取自然高度，整页纵向滚动
          SendContentZone({
            viewModel: this.viewModel,
            onTextInput: () => {
              this.openTextSendDialog();
            },
            onPaste: () => {
              this.readClipboardAndHandle();
            },
            onEditText: (index: number) => {
              this.openTextEditDialog(index);
            }
          })

          SendTargetZone({
            viewModel: this.viewModel,
            onSend: (device: DiscoveredDevice) => {
              this.sendToSelectedDevice(device);
            },
            onInfo: (device: DiscoveredDevice) => {
              this.onNavigateTo('DeviceDetailsPage', this.deviceNavParam(device));
            },
            onRefresh: () => {
              this.refreshDevices();
            },
            onOpenWeb: () => {
              this.onOpenWebPanel();
            },
            onOpenPortal: () => {
              this.onOpenPortalPanel();
            }
          })
        }
        .width('100%')
        .padding(
          { left: DesignTokens.space.md, right: DesignTokens.space.md, bottom: DesignTokens.size.tabBarClearance })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .backgroundColor($r('app.color.page_background'))
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      // 滚动容器不裁剪：滚动中的内容可绘制到标题栏区域内，使毛玻璃背板有内容可透出
      .clip(false)
      // 安全区扩展逐层设置：滚动容器与其到内容根节点之间的各直接节点均需具备，
      // 否则滚动后延伸失效（顶层 Stack 同步配置）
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
    .width('100%')
    .height('100%')
    // 内容根节点延伸至系统状态栏与导航条区域：页面背景铺满屏幕，正文保持在安全区内
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    // 收藏设备半模态面板：以发送页根 Stack 为常驻宿主，双向绑定显隐
    .bindSheet($$this.isShowFavoritesSheet, this.favoritesSheetBuilder(), {
      height: SheetSize.MEDIUM,
      width: getSheetWidth(this.breakpointInfo.widthBreakpoint),
      // 宽屏（lg/xl）以居中弹窗呈现，窄屏保持底部弹窗（与手机行为一致）
      preferType: isWideWidth(this.breakpointInfo.widthBreakpoint) ? SheetType.CENTER : SheetType.BOTTOM,
      blurStyle: BlurStyle.Regular,
      title: {
        title: $r('app.string.favorite_devices_title')
      },
      showClose: true
    })
  }
}
