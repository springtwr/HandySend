/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import {
  AbilityConstant,
  Configuration,
  ConfigurationConstant,
  systemConfiguration,
  UIAbility,
  Want
} from '@kit.AbilityKit';
import { ThemeControl, window } from '@kit.ArkUI';
import { deviceInfo, BusinessError, commonEventManager } from '@kit.BasicServicesKit';
import { resourceManager } from '@kit.LocalizationKit';
import { systemShare } from '@kit.ShareKit';
import {
  triggerRefresh,
  setPendingSharedUris,
  consumePendingSharedUris,
  setPendingSharedFolders,
  consumePendingSharedFolders,
  setPendingSharedTexts,
  consumePendingSharedTexts,
  addPendingSharedTruncatedCount,
  addPendingSharedTextTruncatedCount,
  setPendingNavigation,
  NAV_TARGET_SEND,
  cleanupSendDirWithContext,
  cleanupReceiveCacheDirWithContext,
  cleanupMtaThumbnailDirWithContext,
  startMtaReceiveIfEnabled,
  stopMtaReceive,
  stopLocalServer,
  addLog
} from '../service/AppService';
import {
  startDiagnosticLogging,
  flushDiagnosticLog,
  markDiagnosticSessionEnd
} from '../service/log/DiagnosticLogService';
import { NAVIGATION_PARAM_KEY, NAVIGATION_SESSION_PARAM_KEY,
  NAV_TARGET_SESSION_DETAIL, NAV_TARGET_TRANSFER_CENTER } from '../utils/WantAgentUtil';
import { cleanLivePhotoCaches } from '../service/livephoto/LivePhotoPreparer';
import { initFavorites } from '../service/repository/FavoritesService';
import { initHistory } from '../service/repository/ReceiveHistoryService';
import { initDeviceIdentity } from '../service/repository/DeviceRepository';
import { setAppContext } from '../service/repository/AppCore';
import {
  loadFromPreferences,
  syncSystemLanguageIfFollowing,
  getTheme,
  applyThemeToApp,
  subscribeThemeApplied,
  unsubscribeThemeApplied
} from '../service/repository/SettingsRepository';
import { isMtaReceivingActive } from '../service/repository/MtaRepository';
import {
  initBackgroundTransferService,
  startTransferTaskIfActive,
  startWebKeepaliveIfEnabled,
  stopTransferTask,
  hasActiveSessions
} from '../service/BackgroundTransferService';
import {
  refreshBackgroundAttention,
  setDesktopWindowFocused,
  setDesktopWindowMinimized,
  withdrawBackgroundAttention
} from '../service/BackgroundAttentionNotifier';
import {
  requestNotificationPermission,
  requestBluetoothPermission,
  isPrivacyAgreed
} from '../service/PermissionService';
import { DialogService } from '../service/DialogService';
import { getLogger, initLogger, registerAddLog } from '../utils/Logger';
import { readJsonString } from '../utils/JsonGuard';
import { initDemoModule } from '../service/demo/DemoScenarioService';
import { errorText } from '../utils/FormatUtil';
import {
  mergeShareTextJson,
  mergeShareUriJson,
  parseShareUriList,
  SHARE_MAX_ITEMS,
  SHARE_MAX_TEXTS,
  SHARE_MAX_TEXT_CHARS
} from '../model/ShareInbox';
import {
  fromResourceColorMode,
  normalizeColorMode,
  resolveEffectiveColorMode
} from '../utils/ThemeModeUtil';
import { LogDomains } from '../common/LogDomains';
import { APP_THEME } from '../common/AppTheme';
import { initAllPreferences, flushAllPreferences } from '../utils/PreferencesUtil';
import { flushAllSessionDraftLogs } from '../service/transfer/SessionDraftStore';

const logger = getLogger(LogDomains.GENERAL, 'HandySend:EntryAbility', '启动');

// 隐私弹框签署结果公共事件名：用户点击系统标准化隐私弹窗后由应用市场发出
const PRIVACY_STATE_CHANGED_EVENT: string = 'usual.event.PRIVACY_STATE_CHANGED';

// 进程内冷启动清理状态：清理实际执行后才置位，Ability 重建时不重复清理
let livePhotoColdCleanupDone: boolean = false;
let tempDirColdCleanupDone: boolean = false;

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;
  // PC 主窗口状态/焦点监听回调引用，用于 onWindowStageDestroy 退订
  private windowStatusCallback: ((status: window.WindowStatusType) => void) | null = null;
  private windowEventCallback: ((event: window.WindowEventType) => void) | null = null;
  // 系统语言/地区变化公共事件的订阅者引用，用于 onDestroy 退订
  private localeSubscriber: commonEventManager.CommonEventSubscriber | null = null;
  // 隐私签署结果公共事件的订阅者引用，用于 onDestroy 退订
  private privacySubscriber: commonEventManager.CommonEventSubscriber | null = null;
  // 隐私签署结果订阅是否正在异步创建，避免在途重复订阅
  private privacySubscribePending: boolean = false;
  // 本次启动是否已发起权限申请：状态判断与事件两条路径可能先后命中，需去重
  private startupPermissionRequested: boolean = false;
  // 延迟临时目录清理定时器 id（-1 表示未调度或已取消）
  private cleanupTimerId: number = -1;
  // Ability 是否已销毁：异步回调据此避免操作已销毁实例
  private destroyed: boolean = false;
  // 窗口当前已应用的实际生效浅/深色：按生效模式去重，窗口销毁时清空
  private lastWindowColorMode: ConfigurationConstant.ColorMode | undefined = undefined;
  // 主题已应用事件的订阅标志：EventBus 订阅不去重，保证同一 Ability 只绑定一次
  private themeListenerBound: boolean = false;
  // 系统配置回调最近一次给出的系统深浅色
  private lastSystemColorMode: ConfigurationConstant.ColorMode | undefined = undefined;
  // API 24+ 系统配置更新回调引用：退订时须传入与注册相同的对象
  private systemConfigCallback: systemConfiguration.UpdatedCallback | null = null;
  // 主题应用完成后的窗口刷新回调：仅刷新窗口，不重入 setColorMode
  private themeAppliedCallback: () => void = (): void => {
    if (!this.destroyed) {
      this.refreshWindowTheme();
    }
  };

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 文件日志必须早于其余初始化：首帧前的启动异常也要留下会话记录。
    let persistedDebug: boolean | undefined = startDiagnosticLogging(this.context);
    registerAddLog(addLog);
    initLogger(persistedDebug);
    logger.info('Ability 创建（onCreate）');

    // 初始化全部偏好存储（设置/任务历史/接收历史）：三个存储相互独立，
    // 各服务 init 内部亦会初始化自身存储，此处统一前置保证任何服务取数前已就绪
    initAllPreferences(this.context);
    // 先发布应用上下文：接收历史初始化与后续会话草稿写入都依赖 filesDir。
    setAppContext(this.context);
    // 动态照片临时目录属于上一次进程的临时产物；进程内仅执行一次（模块级守卫，Ability 重建不重复清理）
    if (!livePhotoColdCleanupDone) {
      cleanLivePhotoCaches(this.context);
      livePhotoColdCleanupDone = true;
    }

    // 初始化 FavoritesService 和 ReceiveHistoryService
    initFavorites(this.context);
    initHistory(this.context);

    // 前置初始化设备身份：此时偏好存储已就绪，确保 onForeground 拉起 MTA 接收服务
    // 时昵称已可用，不会以空设备名启动。
    initDeviceIdentity();

    // 前置加载全部设置项：onForeground 早于首页 aboutToAppear（initAppService）
    // 执行，若不在此加载，冷启动时 startMtaReceiveIfEnabled 读到的仍是
    // SettingsRepository 的模块默认值（如 MTA 接收开关默认开），导致用户
    // 已关闭的开关在启动瞬间失效。loadFromPreferences 为幂等读取，后续
    // initAppService 中再次调用无副作用。
    loadFromPreferences();
    // 系统深浅色回调仅在偏好已加载后注册：回调内按当前持久化主题决定是否刷新窗口；
    // API 24 以下不注册，跟随系统切换由 onForeground 与 onConfigurationUpdate 补偿。
    this.registerSystemColorModeListener();

    // 初始化后台传输服务：订阅 changeBus + 注册长时任务取消监听（进程级幂等）
    initBackgroundTransferService();

    // 初始化演示模块（仅演示分支存在）：解析落盘目录、安装适配器命令装饰、启动待确认续期
    initDemoModule(this.context);

    this.handleShareWant(want);
    this.handleNavigationWant(want);

    // 订阅系统语言/地区变化公共事件：应用挂在小窗/悬浮窗或分屏时不会进入后台，
    // onForeground 不触发，仅靠 onForeground 补偿会漏掉此场景下的系统语言变化。
    // 订阅本身不受 loadFromPreferences 顺序影响（回调仅在系统语言真变化时触发）。
    this.subscribeSystemLocaleChanged();
  }

  /**
   * 订阅系统语言/地区变化公共事件（COMMON_EVENT_LOCALE_CHANGED）：
   * 收到事件时同步「跟随系统」语言，覆盖应用未进入后台（小窗/悬浮窗、分屏）时
   * 系统语言变化无法由 onForeground 补偿的缺口。订阅成功/失败均记录日志。
   */
  private subscribeSystemLocaleChanged(): void {
    commonEventManager.createSubscriber({
      events: [commonEventManager.Support.COMMON_EVENT_LOCALE_CHANGED]
    }).then((subscriber: commonEventManager.CommonEventSubscriber) => {
      if (this.destroyed) {
        return;
      }
      this.localeSubscriber = subscriber;
      try {
        commonEventManager.subscribe(subscriber, (err: BusinessError) => {
          if (this.destroyed) {
            return;
          }
          if (err) {
            logger.warn('系统语言变化事件回调异常：' + errorText(err));
            return;
          }
          logger.debug('收到系统语言/地区变化事件，同步「跟随系统」语言');
          syncSystemLanguageIfFollowing();
        });
        logger.debug('已订阅系统语言/地区变化公共事件（COMMON_EVENT_LOCALE_CHANGED）');
      } catch (e) {
        this.localeSubscriber = null;
        logger.warn('订阅系统语言变化公共事件失败，跟随系统在非前后台切换场景下将无法同步：' +
          errorText(e));
      }
    }).catch((e: BusinessError) => {
      logger.warn('创建系统语言变化事件订阅者失败，跟随系统在非前后台切换场景下将无法同步：' +
        errorText(e));
    });
  }

  // 退订系统语言/地区变化公共事件，避免订阅者泄漏；无订阅者时直接返回。
  private unsubscribeSystemLocaleChanged(): void {
    if (this.localeSubscriber === null) {
      return;
    }
    try {
      commonEventManager.unsubscribe(this.localeSubscriber);
      logger.debug('已退订系统语言/地区变化公共事件（COMMON_EVENT_LOCALE_CHANGED）');
    } catch (e) {
      logger.warn('退订系统语言变化公共事件异常：' + errorText(e));
    }
    this.localeSubscriber = null;
  }

  onNewWant(want: Want): void {
    logger.debug('Ability 收到新意图（onNewWant）');
    this.handleShareWant(want);
    this.handleNavigationWant(want);
  }

  /**
   * 解析通知点击带来的深链意图：命中「任务中心」或「任务详情」时置位一次性导航信号
   * （冷启动经 onCreate、热启动经 onNewWant 两条路径统一收口）。
   * 详情意图缺少会话标识时退回任务中心，避免进入无内容的详情页。
   * 与分享 want（handleShareWant）解析链路相互独立，互不干扰。
   */
  private handleNavigationWant(want: Want): void {
    if (want.parameters === undefined) {
      return;
    }
    let target: Object | undefined = want.parameters[NAVIGATION_PARAM_KEY];
    if (target === undefined || typeof target !== 'string') {
      return;
    }
    let targetValue: string = target;
    if (targetValue === NAV_TARGET_SESSION_DETAIL) {
      let sessionId: Object | undefined = want.parameters[NAVIGATION_SESSION_PARAM_KEY];
      if (sessionId !== undefined && typeof sessionId === 'string' && sessionId.length > 0) {
        setPendingNavigation(NAV_TARGET_SESSION_DETAIL, sessionId);
        return;
      }
      setPendingNavigation(NAV_TARGET_TRANSFER_CENTER);
      return;
    }
    if (targetValue === NAV_TARGET_TRANSFER_CENTER) {
      setPendingNavigation(NAV_TARGET_TRANSFER_CENTER);
    }
  }

  private handleShareWant(want: Want): void {
    systemShare.getSharedData(want).then((data: systemShare.SharedData) => {
      let uris: Array<string> = [];
      let folders: Array<string> = [];
      let texts: Array<Record<string, string>> = [];
      let itemTruncatedCount: number = 0; // 文件/文件夹截断项数
      let textTruncatedCount: number = 0; // 文本记录截断条数
      let records: Array<systemShare.SharedRecord> = data.getRecords();
      for (let i = 0; i < records.length; i++) {
        let record: systemShare.SharedRecord = records[i];
        let uri: string = record.uri ?? '';
        let content: string = record.content ?? '';
        let title: string = record.title ?? '';
        let utd: string = record.utd ?? '';
        logger.debug('分享意图记录[' + i + ']：utd=' + utd +
          ' uri_empty=' + (uri.length === 0) + ' content_empty=' + (content.length === 0));
        if (uri.length > 0) {
          // 文件夹与文件使用不同 UTD：文件夹单独收件，复用发送页扫描链路。
          if (utd === 'general.folder') {
            folders.push(uri);
          } else {
            uris.push(uri);
          }
        } else if (content.length > 0 || title.length > 0) {
          // URI 为空但有内容 → 文本/链接通道
          let textRecord: Record<string, string> = {
            'content': content,
            'title': title,
            'utd': utd
          };
          texts.push(textRecord);
        }
        // 两者均空则静默跳过
      }
      logger.debug('分享意图汇总：records=' + records.length + ' files=' + uris.length +
        ' folders=' + folders.length + ' texts=' + texts.length);
      if (uris.length > SHARE_MAX_ITEMS) {
        itemTruncatedCount += uris.length - SHARE_MAX_ITEMS;
        uris = uris.slice(0, SHARE_MAX_ITEMS);
      }
      if (folders.length > SHARE_MAX_ITEMS) {
        itemTruncatedCount += folders.length - SHARE_MAX_ITEMS;
        folders = folders.slice(0, SHARE_MAX_ITEMS);
      }
      // 与尚未消费的 pending 合并（多次分享连续到达时不覆盖），合并后再按上限截断
      if (uris.length > 0) {
        let merged = mergeShareUriJson(consumePendingSharedUris(), JSON.stringify(uris));
        setPendingSharedUris(merged.json);
        itemTruncatedCount += merged.truncatedCount;
      }
      if (folders.length > 0) {
        let merged = mergeShareUriJson(consumePendingSharedFolders(), JSON.stringify(folders));
        setPendingSharedFolders(merged.json);
        itemTruncatedCount += merged.truncatedCount;
      }
      if (texts.length > 0) {
        let merged = mergeShareTextJson(consumePendingSharedTexts(), JSON.stringify(texts));
        setPendingSharedTexts(merged.json);
        textTruncatedCount += merged.truncatedCount;
      }
      let totalTruncated: number = itemTruncatedCount + textTruncatedCount;
      logger.debug('分享收件箱：files=' + uris.length + ' folders=' + folders.length +
        ' texts=' + texts.length + ' truncated=' + totalTruncated +
        ' truncatedItems=' + itemTruncatedCount + ' truncatedTexts=' + textTruncatedCount +
        ' limit=' + SHARE_MAX_ITEMS + ' textLimit=' + SHARE_MAX_TEXTS +
        ' textCharLimit=' + SHARE_MAX_TEXT_CHARS);
      if (itemTruncatedCount > 0) {
        addPendingSharedTruncatedCount(itemTruncatedCount);
      }
      if (textTruncatedCount > 0) {
        addPendingSharedTextTruncatedCount(textTruncatedCount);
      }
      if (totalTruncated > 0) {
        logger.warn('外部分享超上限，已截断 ' + totalTruncated + ' 项（文件/文件夹 ' +
          itemTruncatedCount + '，文本 ' + textTruncatedCount + '）');
      }
      if (uris.length > 0 || folders.length > 0 || texts.length > 0) {
        // 分享内容有效：置位一次性导航信号，主页面消费后回到发送页（与拖入落点一致）
        setPendingNavigation(NAV_TARGET_SEND);
      }
    }).catch(() => {
      if (want.parameters !== undefined) {
        let sharedParam: Object | undefined = want.parameters['handysend.sharedUris'];
        if (sharedParam !== undefined && typeof sharedParam === 'string') {
          let json: string = sharedParam;
          if (json.length > 0) {
            let merged = mergeShareUriJson(consumePendingSharedUris(), json);
            setPendingSharedUris(merged.json);
            if (merged.truncatedCount > 0) {
              addPendingSharedTruncatedCount(merged.truncatedCount);
            }
            // 兜底参数可能为空列表或脏数据：仅在确有可暂存 URI 时导航
            if (parseShareUriList(merged.json).length > 0) {
              setPendingNavigation(NAV_TARGET_SEND);
            }
          }
        }
      }
    });
  }

  onDestroy(): void {
    // 先标记销毁再退订/取消定时器，避免异步回调在销毁流程中继续操作本实例
    this.destroyed = true;
    this.cancelCleanupTimer();
    logger.info('Ability 销毁（onDestroy）');
    // 退订主题已应用事件与系统深浅色回调，避免订阅者泄漏（窗口已销毁时退订为空操作）
    this.unbindThemeAppliedListener();
    this.unregisterSystemColorModeListener();
    // 退订系统语言/地区变化公共事件（onCreate 中订阅），避免订阅者泄漏
    this.unsubscribeSystemLocaleChanged();
    // 退订隐私弹框签署结果公共事件（等待用户同意时按需订阅），避免订阅者泄漏
    this.unsubscribePrivacyStateChanged();
    // 偏好写入为防抖刷盘，进程终止前全部强制落盘，防止 pending 写入丢失
    flushAllPreferences();
    // 完成日志按批量刷盘，未经 onBackground 的退出路径也兜底刷新最后一批完成日志
    flushAllSessionDraftLogs();
    // 退出前撤回待确认提醒与角标，避免应用退出后残留已失效的提醒
    withdrawBackgroundAttention();
    // 兜底释放长时任务：进程终止时系统亦会清理，此处按官方最佳实践显式释放
    stopTransferTask(true);
    // 兜底清理：正常退出链路（onBackground 停 MTA → 页面 aboutToDisappear
    // 停服务器）已覆盖，此处兜住页面清理未执行的边缘场景，防止进程存活
    // 而 Ability 重建时原生层 server_handle/discovery_handle/预注册接收 fd 残留。
    // 两者均幂等，重复调用无副作用
    stopMtaReceive();
    stopLocalServer().catch((_e: Error) => {
    });
    // 退出前收尾：写 session-end 并关闭文件，便于导出时识别本次会话正常结束。
    markDiagnosticSessionEnd();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    logger.info('Ability 窗口舞台创建（onWindowStageCreate）');

    let targetPage: string = 'pages/MainTabFloating';

    windowStage.loadContent(targetPage, (err) => {
      if (err.code) {
        logger.error('页面内容加载失败，原因：' + errorText(err));
        return;
      }
      logger.info('页面内容加载成功');
      try {
        // 应用级 ArkUI 主题必须在 loadContent 完成回调内设置：
        // 让 Toggle / Checkbox / TextInput / 系统弹窗等系统组件跟随应用品牌色与语义色；
        // 各项引用 app.color 资源，深浅色切换由资源目录自动适配
        ThemeControl.setDefaultTheme(APP_THEME);
      } catch (e) {
        logger.warn('设置应用级主题失败，原因：' + errorText(e));
      }
      try {
        // 将窗口背景色与页面背景对齐并最先设置：内容未绘制/页面转场期间状态栏
        // 和导航条避让区会露出窗口背景色，若不设置则为系统默认背景色，造成闪变；
        // 取到主窗口后先绑定主题事件并应用持久化主题，随后独立刷新一次窗口配色（按生效模式去重）
        this.mainWindow = windowStage.getMainWindowSync();
        try {
          this.lastWindowColorMode = undefined;
          this.bindThemeAppliedListener();
          applyThemeToApp(getTheme());
          this.refreshWindowTheme();
        } catch (e) {
          logger.warn('初始化窗口主题失败，原因：' + errorText(e));
        }
        let uiContext = this.mainWindow.getUIContext();
        // 初始化 DialogService：弹窗服务可能被早期流程使用，需在内容加载后即时就绪
        DialogService.init(uiContext);
        // 2in1（PC/桌面）自由窗口：设置窗口最小尺寸约束，避免窗口被缩得过小破坏布局
        this.applyDesktopWindowLimits();
        // 2in1（PC/桌面）自由窗口：启用系统主窗口尺寸与位置记忆，重启后恢复上次窗口状态
        this.enableDesktopWindowRectAutoSave(windowStage);
        // 仅 PC/2in1：有活跃传输时拦截标题栏关闭按钮，弹出二次确认（继续/退出）
        if (deviceInfo.deviceType === '2in1') {
          this.registerCloseIntercept(windowStage);
          // 最小化/失焦与前后台切换不是同一口径，需单独同步窗口状态以驱动通知与角标
          this.registerDesktopWindowAttention();
        }
        // 以下初始化不参与首屏渲染，延后至内容加载完成后执行（让出主线程），
        // 避免阻塞首帧、缩短启动窗停留；延后回调内自持 try/catch 兜底异常，防止未捕获错误
        if (this.cleanupTimerId < 0) {
          this.cleanupTimerId = setTimeout(() => {
            this.cleanupTimerId = -1;
            if (this.destroyed) {
              return;
            }
            try {
              // 冷启动清扫临时文件：暂存列表/接收会话均为内存态，进程被杀/崩溃等
              // 意外退出后 cache 目录中的文件成为孤儿（含 MTA 预览缩略图与旧版本
              // files 目录残留，TLS 身份保留）。进程内仅执行一次（模块级守卫，
              // Ability 重建不重复清理），取消未执行时不得提前置位。
              if (!tempDirColdCleanupDone) {
                cleanupSendDirWithContext(this.context);
                cleanupReceiveCacheDirWithContext(this.context);
                cleanupMtaThumbnailDirWithContext(this.context);
                tempDirColdCleanupDone = true;
              }
              // 字体注册不属于冷启动清理守卫范围：Ability 重建需用新的 UIContext 重新注册；
              // 全局注册 MaterialIcons 字体，用于指纹图标渲染（首屏不渲染该字体）
              // 使用 Flutter SDK 的 MaterialIcons-Regular.otf，其中包含 0xF0xxx PUA 码点
              uiContext.getFont().registerFont({
                familyName: 'MaterialIcons',
                familySrc: $rawfile('materialicons-regular.otf')
              });
              logger.debug('MaterialIcons 字体已注册');
            } catch (e) {
              logger.warn('清理缓存目录/注册字体失败，原因：' + errorText(e));
            }
          }, 0);
        }
      } catch (e) {
        logger.error('初始化窗口/DialogService 失败，原因：' + errorText(e));
      }
      // 首次启动申请通知与蓝牙权限：两个接口仅首次弹窗，已授权或用户已拒绝后静默返回；
      // 经 PermissionService 串行排队，避免启动阶段多个系统弹窗互相冲突；
      // 隐私声明未签署时先等用户同意（见 requestStartupPermissionsAfterPrivacy）
      this.requestStartupPermissionsAfterPrivacy();
    });
  }

  /**
   * 首次启动按需申请通知与蓝牙权限，但仅在隐私声明已签署后发起。
   *
   * 接入应用市场隐私托管服务后，首次启动由系统先弹标准化隐私弹窗，其优先级高于
   * 权限申请弹窗：此时申请会被系统丢弃且不再补弹，表现为「必须去设置页手动开启，
   * 或等第二次冷启动才弹」。已签署（含未接入托管服务的本地调试场景）时立即申请，
   * 未签署则订阅签署结果公共事件，等用户同意后再申请。
   */
  private requestStartupPermissionsAfterPrivacy(): void {
    if (this.startupPermissionRequested) {
      return;
    }
    if (isPrivacyAgreed()) {
      this.doRequestStartupPermissions();
      return;
    }
    logger.info('隐私声明尚未签署，等待用户同意后再申请启动权限');
    this.subscribePrivacyStateChanged();
  }

  /**
   * 订阅隐私弹框签署结果公共事件，收到用户签署结果后按状态发起启动权限申请。
   * 事件仅在用户点击隐私弹窗按钮后发出，此时系统已写入签署结果，故直接复查状态
   * 而不解析事件负载（负载中的分身索引本应用不涉及）。
   */
  private subscribePrivacyStateChanged(): void {
    if (this.destroyed || this.privacySubscriber !== null || this.privacySubscribePending) {
      return;
    }
    this.privacySubscribePending = true;
    commonEventManager.createSubscriber({
      events: [PRIVACY_STATE_CHANGED_EVENT]
    }).then((subscriber: commonEventManager.CommonEventSubscriber) => {
      this.privacySubscribePending = false;
      if (this.destroyed) {
        return;
      }
      this.privacySubscriber = subscriber;
      try {
        commonEventManager.subscribe(subscriber, (err: BusinessError) => {
          if (this.destroyed) {
            return;
          }
          if (err) {
            logger.warn('隐私签署结果事件回调异常：' + errorText(err));
            return;
          }
          if (isPrivacyAgreed()) {
            logger.info('用户已同意隐私声明，开始申请启动权限');
            this.doRequestStartupPermissions();
          } else {
            logger.info('用户未同意隐私声明，本次不申请启动权限');
          }
        });
        logger.debug('已订阅隐私弹框签署结果公共事件（PRIVACY_STATE_CHANGED）');
      } catch (e) {
        this.privacySubscriber = null;
        logger.warn('订阅隐私签署结果公共事件失败：' + errorText(e));
      }
    }).catch((e: BusinessError) => {
      this.privacySubscribePending = false;
      logger.warn('创建隐私签署结果公共事件订阅者失败：' + errorText(e));
    });
  }

  /** 发起启动权限申请（幂等：状态判断与事件两条路径可能先后命中，只执行一次） */
  private doRequestStartupPermissions(): void {
    if (this.startupPermissionRequested) {
      return;
    }
    this.startupPermissionRequested = true;
    let ctx = this.context;
    requestNotificationPermission(ctx).then((): Promise<boolean> => {
      return requestBluetoothPermission(ctx);
    }).then((bluetoothGranted: boolean): void => {
      // onForeground 早于本链路拉起接收服务，其蓝牙申请撞上系统隐私弹窗被丢弃，
      // 接收服务已在「蓝牙权限被拒绝」分支停止；权限授予后此处补拉起一次
      if (bluetoothGranted) {
        startMtaReceiveIfEnabled(ctx);
      }
    }).catch((e: BusinessError): void => {
      logger.warn('启动权限申请异常：' + errorText(e));
    });
  }

  /** 退订隐私弹框签署结果公共事件，避免订阅者泄漏；无订阅者时直接返回 */
  private unsubscribePrivacyStateChanged(): void {
    if (this.privacySubscriber === null) {
      return;
    }
    try {
      commonEventManager.unsubscribe(this.privacySubscriber);
      logger.debug('已退订隐私弹框签署结果公共事件（PRIVACY_STATE_CHANGED）');
    } catch (e) {
      logger.warn('退订隐私签署结果公共事件异常：' + errorText(e));
    }
    this.privacySubscriber = null;
  }

  /**
   * 注册 windowStageClose 拦截（仅 PC/2in1；API 14+）：
   * - 无活跃传输 → 返回 false 正常退出；
   * - 有活跃传输 → 同步返回 true 阻止关闭，并异步弹出应用内二次确认：
   *   选"继续"保留窗口与传输，选"退出"主动终止应用。
   * 平台无主窗口隐藏能力，故不再接入状态栏托盘、也不最小化窗口。
   */
  private registerCloseIntercept(windowStage: window.WindowStage): void {
    try {
      windowStage.on('windowStageClose', () => {
        if (!hasActiveSessions()) {
          logger.debug('窗口关闭：无活跃传输，正常退出');
          return false;
        }
        logger.debug('窗口关闭：存在活跃传输，弹出确认弹窗');
        DialogService.showCloseConfirmDialog((keepRunning: boolean) => {
          if (!keepRunning) {
            logger.debug('窗口关闭：用户选择退出，正在终止应用');
            flushDiagnosticLog('window-close', true);
            this.context.terminateSelf().catch((_e: BusinessError) => {
            });
          }
        });
        return true;
      });
      logger.debug('窗口关闭拦截已注册（PC/2in1）');
    } catch (e) {
      logger.warn('注册窗口关闭拦截失败：' + errorText(e));
    }
  }

  /**
   * 注册 PC 主窗口状态与焦点监听（仅 2in1）：
   * 部分机型最小化窗口时不会驱动 UIAbility 进入后台；窗口未最小化但被其他窗口
   * 遮挡时也会失去焦点。两者都需要通知与角标兜底，不能只按 onBackground 判断。
   */
  private registerDesktopWindowAttention(): void {
    if (this.mainWindow === null) {
      return;
    }
    let statusCallback = (status: window.WindowStatusType): void => {
      setDesktopWindowMinimized(status === window.WindowStatusType.MINIMIZE);
    };
    let eventCallback = (event: window.WindowEventType): void => {
      if (event === window.WindowEventType.WINDOW_ACTIVE) {
        setDesktopWindowFocused(true);
      } else if (event === window.WindowEventType.WINDOW_INACTIVE) {
        setDesktopWindowFocused(false);
      }
    };
    try {
      if (this.windowStatusCallback === null) {
        this.mainWindow.on('windowStatusChange', statusCallback);
        this.windowStatusCallback = statusCallback;
      }
      if (this.windowEventCallback === null) {
        this.mainWindow.on('windowEvent', eventCallback);
        this.windowEventCallback = eventCallback;
      }
      // 注册时同步一次初值：冷启动窗口通常未最小化；焦点按实际状态取
      setDesktopWindowMinimized(this.mainWindow.getWindowStatus() === window.WindowStatusType.MINIMIZE);
      setDesktopWindowFocused(this.mainWindow.isFocused());
      logger.debug('PC 主窗口状态与焦点监听已注册');
    } catch (e) {
      logger.warn('注册 PC 主窗口状态与焦点监听失败：' + errorText(e));
    }
  }

  /** 退订 PC 主窗口状态与焦点监听，避免窗口销毁后回调仍持有 Ability 引用。 */
  private unregisterDesktopWindowAttention(): void {
    if (this.mainWindow !== null) {
      try {
        if (this.windowStatusCallback !== null) {
          this.mainWindow.off('windowStatusChange', this.windowStatusCallback);
        }
        if (this.windowEventCallback !== null) {
          this.mainWindow.off('windowEvent', this.windowEventCallback);
        }
        logger.debug('PC 主窗口状态与焦点监听已退订');
      } catch (e) {
        logger.warn('退订 PC 主窗口状态与焦点监听失败：' + errorText(e));
      }
    }
    this.windowStatusCallback = null;
    this.windowEventCallback = null;
  }

  // 取消尚未执行的冷启动清理定时器；取消时清理标志不置位，留给后续 window stage 执行
  private cancelCleanupTimer(): void {
    if (this.cleanupTimerId >= 0) {
      clearTimeout(this.cleanupTimerId);
      this.cleanupTimerId = -1;
    }
  }

  // 2in1 设备上约束窗口最小尺寸（480x640vp）。手机/平板不受影响（设备类型不符直接跳过）。
  private applyDesktopWindowLimits(): void {
    if (deviceInfo.deviceType !== '2in1') {
      return;
    }
    if (this.mainWindow === null) {
      return;
    }
    try {
      this.mainWindow.setWindowLimits({
        minWidth: 480,
        minHeight: 640,
        pixelUnit: window.PixelUnit.VP
      }).then((_limits: window.WindowLimits) => {
        logger.debug('桌面窗口最小尺寸已生效（最小 480x640vp）');
      }).catch((_e: BusinessError) => {
        logger.warn('设置桌面窗口最小尺寸失败：' + errorText(_e));
      });
    } catch (e) {
      logger.warn('设置桌面窗口最小尺寸失败：' + errorText(e));
    }
  }

  // 2in1（PC/桌面）启用系统主窗口尺寸与位置记忆：系统在关闭时记住窗口状态并在下次启动恢复
  // （自由窗口保留大小与位置、超出工作区回弹；最大化/沉浸式/最小化沿用之前状态）。非 2in1 跳过。
  private enableDesktopWindowRectAutoSave(windowStage: window.WindowStage): void {
    if (deviceInfo.deviceType !== '2in1') {
      return;
    }
    try {
      windowStage.setWindowRectAutoSave(true).then(() => {
        logger.debug('桌面窗口尺寸与位置记忆已启用');
      }).catch((e: BusinessError) => {
        logger.warn('启用桌面窗口尺寸与位置记忆失败：' + errorText(e));
      });
    } catch (e) {
      logger.warn('启用桌面窗口尺寸与位置记忆失败：' + errorText(e));
    }
  }

  onWindowStageDestroy(): void {
    this.cancelCleanupTimer();
    // 主窗口销毁，释放 UI 相关资源；先退订主题事件并清空已应用模式，窗口重建时重新应用
    this.unregisterDesktopWindowAttention();
    this.unbindThemeAppliedListener();
    this.lastWindowColorMode = undefined;
    this.mainWindow = null;
    logger.info('Ability 窗口舞台销毁（onWindowStageDestroy）');
    // 随后可能进入 onDestroy 并关闭文件，这里同步落盘，避免异步 flush 与关闭竞态
    flushDiagnosticLog('window-stage-destroy', true);
  }

  onForeground(): void {
    // 应用回到前台
    logger.info('Ability 回到前台（onForeground）');
    // 「跟随系统」语言同步放在回到前台时执行：设置应用语言会触发系统配置变化回调
    // （onConfigurationUpdate），若在该回调内再次同步会形成无限递归并栈溢出；
    // 用户在系统设置中更改语言后返回应用即可跟随。
    // 置于方法开头，避免被后续调用（如 startMtaReceiveIfEnabled 等）抛出的异常阻断，
    // 保证语言同步始终有机会执行。
    syncSystemLanguageIfFollowing();
    // 补偿 API 24 以下无系统深浅色回调与后台期间系统主题切换：回前台按当前设置刷新窗口
    this.refreshWindowTheme();
    // 回前台延迟停止长时任务（通知随之消失）；3 秒内重新退后台则取消停止并复用任务
    stopTransferTask();
    // 同步复位 PC 最小化/焦点标记：窗口状态事件可能晚于前后台事件或缺失，
    // 避免回到前台后仍按最小化或失焦状态发布通知
    setDesktopWindowMinimized(false);
    if (this.mainWindow !== null) {
      try {
        setDesktopWindowFocused(this.mainWindow.isFocused());
      } catch (e) {
        logger.warn('读取主窗口焦点状态失败：' + errorText(e));
      }
    }
    // 回到前台：按实际焦点状态重算关注通知（有焦点则撤回，无焦点仍保留提醒）
    refreshBackgroundAttention();
    triggerRefresh();
    // 进入前台按「允许接收」开关启动 MTA 接收服务（BLE 广播 + GATT Server）
    startMtaReceiveIfEnabled(this.context);
  }

  onBackground(): void {
    // 应用退到后台
    logger.info('Ability 退到后台（onBackground）');
    // 偏好写入为防抖刷盘，退后台时全部立即落盘，防止进程在后台被杀导致 pending 写入丢失
    flushAllPreferences();
    // 完成日志只 append 不逐条 fsync；退后台统一刷盘，进程强杀时页缓存仍可保底。
    flushAllSessionDraftLogs();
    // MTA 接收进行中（建链/下载/落盘）时跳过停止，由长时任务保活继续接收；
    // 其余情况（含等待本端确认）维持现状停止服务——后台无法完成确认操作
    if (!isMtaReceivingActive()) {
      stopMtaReceive();
    }
    // 有活跃传输则申请 dataTransfer 长时任务并发布进度通知；无传输仍为网页分享保留 5 分钟有界保活
    startTransferTaskIfActive(this.context);
    startWebKeepaliveIfEnabled(this.context);
    // 前台期间已存在的待确认请求在退后台时补发关注通知
    refreshBackgroundAttention();
    // 进程随时可能被系统回收，退后台即把最后一段日志交给文件系统。
    flushDiagnosticLog('background', false);
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    logger.debug('Ability 配置更新（onConfigurationUpdate）：colorMode=' + JSON.stringify(newConfig.colorMode));
    // 配置更新仅作为系统深浅色提示：显式主题不采用提示值；跟随系统时按提示刷新窗口配色，
    // 避免避让区露出与页面不匹配的底色（未变化时由生效模式去重）
    this.refreshWindowTheme(getTheme() === 'system' ? newConfig.colorMode : undefined);
    // 注意：此处不再同步「跟随系统」语言——设置应用语言会触发本回调，若在此再次设置
    // 会形成无限递归（Stack overflow）；该同步已移至 onForeground 及系统语言变化公共事件回调执行。
  }

  /** 注册系统深浅色变化回调（API 24+）：仅在跟随系统主题时触发窗口刷新。 */
  private registerSystemColorModeListener(): void {
    if (this.systemConfigCallback !== null) {
      return;
    }
    if (deviceInfo.sdkApiVersion < 24 || !deviceInfo.apiAvailable(24)) {
      return;
    }
    let callback: systemConfiguration.UpdatedCallback = {
      onColorModeUpdated: (colorMode: ConfigurationConstant.ColorMode): void => {
        if (this.destroyed) {
          return;
        }
        this.lastSystemColorMode = normalizeColorMode(colorMode);
        if (getTheme() === 'system') {
          this.refreshWindowTheme(colorMode);
        }
      }
    };
    try {
      this.context.getApplicationContext().onSystemConfigurationUpdated(callback);
      this.systemConfigCallback = callback;
      logger.debug('已注册系统深浅色变化回调');
    } catch (e) {
      this.systemConfigCallback = null;
      logger.warn('注册系统深浅色变化回调失败：' + errorText(e));
    }
  }

  /** 退订系统深浅色变化回调：必须传入与注册相同的回调对象，重复调用为空操作。 */
  private unregisterSystemColorModeListener(): void {
    let callback: systemConfiguration.UpdatedCallback | null = this.systemConfigCallback;
    this.systemConfigCallback = null;
    if (callback === null) {
      return;
    }
    try {
      this.context.getApplicationContext().offSystemConfigurationUpdated(callback);
      logger.debug('已退订系统深浅色变化回调');
    } catch (e) {
      logger.warn('退订系统深浅色变化回调失败：' + errorText(e));
    }
  }

  /** 订阅主题已应用事件：幂等绑定，先退订由窗口销毁/Ability 销毁配对处理。 */
  private bindThemeAppliedListener(): void {
    if (this.themeListenerBound) {
      return;
    }
    subscribeThemeApplied(this.themeAppliedCallback);
    this.themeListenerBound = true;
  }

  /** 退订主题已应用事件，避免窗口销毁后回调继续持有 Ability。 */
  private unbindThemeAppliedListener(): void {
    if (!this.themeListenerBound) {
      return;
    }
    unsubscribeThemeApplied(this.themeAppliedCallback);
    this.themeListenerBound = false;
  }

  /**
   * 按持久化主题解析目标浅/深色并同步窗口配色（window 背景；PC/2in1 与平板另同步容器色及三键）：
   * 显式 light/dark 完全忽略系统模式与 COLOR_MODE_NOT_SET；跟随系统才解析系统模式并兜底浅色。
   * 按实际生效浅/深色去重；取色失败不更新去重缓存，后续事件或回前台重试。
   */
  private refreshWindowTheme(systemHint?: ConfigurationConstant.ColorMode): void {
    if (this.mainWindow === null) {
      return;
    }
    try {
      let theme: string = getTheme();
      let systemMode: ConfigurationConstant.ColorMode | undefined = undefined;
      if (theme === 'system') {
        systemMode = this.resolveSystemColorMode(systemHint);
      }
      let targetMode: ConfigurationConstant.ColorMode = resolveEffectiveColorMode(theme, systemMode);
      if (targetMode === this.lastWindowColorMode) {
        return;
      }
      let hexColor: string = this.readPageBackgroundHex(targetMode);
      if (hexColor.length === 0) {
        return;
      }
      if (this.applyWindowColors(hexColor, targetMode)) {
        this.lastWindowColorMode = targetMode;
        logger.debug('窗口主题配色已同步：mode=' +
          (targetMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ? 'dark' : 'light') +
          ' color=' + hexColor);
      }
    } catch (e) {
      logger.warn('刷新窗口主题配色失败：' + errorText(e));
    }
  }

  /**
   * 解析跟随系统模式下的系统浅/深色：依次取事件提示、资源管理器当前配置、Ability 当前配置、
   * 最近一次系统回调记录，均无效时兜底浅色（不把 COLOR_MODE_NOT_SET 当作有效模式）。
   * 实测 setColorMode 回调期间 Ability 配置可能短暂滞后而同栈资源管理器配置已更新，
   * 且窗口色需与资源实际解析结果一致，故资源管理器配置优先于 Ability 配置。
   */
  private resolveSystemColorMode(systemHint?: ConfigurationConstant.ColorMode):
    ConfigurationConstant.ColorMode {
    let hintMode: ConfigurationConstant.ColorMode | undefined = normalizeColorMode(systemHint);
    if (hintMode !== undefined) {
      return hintMode;
    }
    try {
      let resourceConfig: resourceManager.Configuration =
        this.context.resourceManager.getConfigurationSync();
      let resourceMode: ConfigurationConstant.ColorMode | undefined =
        fromResourceColorMode(resourceConfig.colorMode);
      if (resourceMode !== undefined) {
        return resourceMode;
      }
    } catch (e) {
      logger.warn('读取资源配置深浅色失败：' + errorText(e));
    }
    let contextMode: ConfigurationConstant.ColorMode | undefined =
      normalizeColorMode(this.context.config.colorMode);
    if (contextMode !== undefined) {
      return contextMode;
    }
    let lastMode: ConfigurationConstant.ColorMode | undefined = normalizeColorMode(this.lastSystemColorMode);
    if (lastMode !== undefined) {
      return lastMode;
    }
    logger.debug('系统深浅色来源均不可用，窗口按浅色兜底');
    return ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  }

  /**
   * 按目标浅/深色读取 page_background：经差异化资源配置读取目标模式的颜色，
   * 不依赖 setColorMode 后当前资源管理器是否已刷新；失败时回退当前资源取色，均失败返回空串。
   */
  private readPageBackgroundHex(mode: ConfigurationConstant.ColorMode): string {
    try {
      let config: resourceManager.Configuration =
        this.context.resourceManager.getOverrideConfiguration();
      config.colorMode = mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ?
        resourceManager.ColorMode.DARK : resourceManager.ColorMode.LIGHT;
      let overrideManager: resourceManager.ResourceManager =
        this.context.resourceManager.getOverrideResourceManager(config);
      let colorValue: number = overrideManager.getColorSync($r('app.color.page_background').id);
      // getColorSync 返回 ARGB 格式，转为 #RRGGBB 字符串
      return '#' + (colorValue & 0xFFFFFF).toString(16).padStart(6, '0');
    } catch (e) {
      logger.warn('按目标模式读取页面背景色失败，回退当前资源：' + errorText(e));
    }
    try {
      let colorValue: number = this.context.resourceManager.getColorSync($r('app.color.page_background').id);
      return '#' + (colorValue & 0xFFFFFF).toString(16).padStart(6, '0');
    } catch (e) {
      logger.warn('读取页面背景色失败：' + errorText(e));
    }
    return '';
  }

  /**
   * 设置窗口背景色（与 page_background 对齐），覆盖内容未绘制与页面转场期间状态栏/导航条
   * 避让区露出的底色；PC/2in1 与平板自由窗口同步容器色（系统标题栏底色）与三键颜色模式。
   * 各项独立捕获异常，仅当全部成功时返回 true 以便调用方更新去重缓存、失败留待下次重试。
   */
  private applyWindowColors(hexColor: string, colorMode: ConfigurationConstant.ColorMode): boolean {
    if (this.mainWindow === null) {
      return false;
    }
    let allApplied: boolean = true;
    try {
      this.mainWindow.setWindowBackgroundColor(hexColor);
      logger.debug('窗口背景色已设置为 ' + hexColor);
    } catch (e) {
      allApplied = false;
      logger.warn('设置窗口背景色失败：' + errorText(e));
    }
    if (deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'tablet') {
      try {
        this.mainWindow.setWindowContainerColor(hexColor, hexColor);
        logger.debug('窗口容器背景色已设置为 ' + hexColor);
      } catch (e) {
        allApplied = false;
        logger.warn('设置窗口容器背景色失败：' + errorText(e));
      }
      try {
        let buttonStyle: window.DecorButtonStyle = { colorMode: colorMode };
        this.mainWindow.setDecorButtonStyle(buttonStyle);
      } catch (e) {
        allApplied = false;
        logger.warn('设置标题栏按钮颜色模式失败：' + errorText(e));
      }
    }
    return allApplied;
  }
}