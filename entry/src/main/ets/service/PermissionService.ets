/**
 * PermissionService.ets — 运行时权限查询、申请与设置页引导
 *
 * 集中通知权限（Notification Kit）与蓝牙权限（user_grant，系统设置中归入
 * 「设备发现和连接」权限组）的：
 * - 授权状态查询（供设置页展示，便于发现「因缺权限导致功能异常」）；
 * - 首次申请（系统弹窗仅首次出现，用户拒绝后再次调用不再弹窗）；
 * - 被拒后的设置页/半模态弹窗引导，以及权限已授予时跳转系统设置撤销。
 *
 * 所有申请经模块内串行链排队：同一时刻只发起一个系统弹窗，
 * 避免多个权限申请同时弹出互相冲突。
 *
 * 隐私声明守卫：应用接入应用市场隐私托管服务后，首次启动由系统弹出标准化
 * 隐私弹窗，其优先级高于权限申请弹窗，未签署时系统会直接丢弃权限申请
 * （不弹窗也不再补弹）。故权限申请前须经 isPrivacyAgreed 判断。
 */

import { notificationManager } from '@kit.NotificationKit';
import { privacyManager } from '@kit.AppGalleryKit';
import { abilityAccessCtrl, bundleManager, common, Permissions, PermissionRequestResult, Want } from '@kit.AbilityKit';
import { BusinessError, commonEventManager } from '@kit.BasicServicesKit';
import { errorText } from '../utils/FormatUtil';
import { announceForAccessibility } from '../utils/AccessibilityUtil';
import { getLogger } from '../utils/Logger';
import { LogDomains } from '../common/LogDomains';

const logger = getLogger(LogDomains.GENERAL, 'HandySend:PermissionService', '权限');

const BLUETOOTH_PERMISSION: Permissions = 'ohos.permission.ACCESS_BLUETOOTH';

// 隐私弹框签署结果公共事件名：用户点击系统标准化隐私弹窗后由应用市场发出
const PRIVACY_STATE_CHANGED_EVENT: string = 'usual.event.PRIVACY_STATE_CHANGED';

// 权限申请串行链：后发申请排队等待前一个结束，避免系统弹窗互相冲突
let requestChain: Promise<void> = Promise.resolve();

// 隐私签署结果订阅：单回调，等待用户签署隐私声明后再展示权限引导
let privacyWatcher: (() => void) | null = null;
let privacySubscriber: commonEventManager.CommonEventSubscriber | null = null;
let privacySubscribePending: boolean = false;
let privacyUnavailableHandler: (() => void) | undefined = undefined;

function notifyPrivacyUnavailable(): void {
  let handler = privacyUnavailableHandler;
  privacyUnavailableHandler = undefined;
  if (handler !== undefined) {
    handler();
  }
}

/** 启动权限申请结果：区分隐私未签署与权限被拒，避免调用方静默消耗引导弹窗 */
export class StartupPermissionResult {
  privacyAgreed: boolean = false;
  notificationGranted: boolean = false;
  bluetoothGranted: boolean = false;

  constructor(privacyAgreed: boolean, notificationGranted: boolean, bluetoothGranted: boolean) {
    this.privacyAgreed = privacyAgreed;
    this.notificationGranted = notificationGranted;
    this.bluetoothGranted = bluetoothGranted;
  }
}

function enqueue(task: () => Promise<void>): Promise<void> {
  let next: Promise<void> = requestChain.then(task);
  requestChain = next.catch((): void => {
  });
  return next;
}

/** 当前应用 accessTokenId（查询本应用权限状态用） */
function selfTokenId(): number {
  return bundleManager.getBundleInfoForSelfSync(
    bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION).appInfo.accessTokenId;
}

/** 通知权限是否已开启 */
export function isNotificationPermissionGranted(): boolean {
  try {
    return notificationManager.isNotificationEnabledSync();
  } catch (e) {
    logger.warn('查询通知授权状态失败：' + errorText(e));
    return false;
  }
}

/** 蓝牙权限是否已授予 */
export function isBluetoothPermissionGranted(): boolean {
  try {
    let atManager = abilityAccessCtrl.createAtManager();
    let status: abilityAccessCtrl.GrantStatus = atManager.checkAccessTokenSync(selfTokenId(), BLUETOOTH_PERMISSION);
    return status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
  } catch (e) {
    logger.warn('查询蓝牙授权状态失败：' + errorText(e));
    return false;
  }
}

/**
 * 隐私声明是否已签署（可否进行系统权限申请）。
 *
 * 接入应用市场隐私托管服务后，首次启动由系统弹出标准化隐私弹窗，该弹窗优先级
 * 高于权限申请弹窗：未签署时系统会直接丢弃权限申请（既不弹窗也不补弹），
 * 故权限申请前须经此判断。
 *
 * 未接入托管服务时 getAppPrivacyMgmtInfo 报 1006700003（The application does
 * not use privacy manager service）或 type 非 FULL_MODE，此时系统不会弹隐私
 * 弹窗、权限申请不受其影响，一律视为已签署，保证本地调试与未上架场景行为不变。
 */
export function isPrivacyAgreed(): boolean {
  try {
    let mgmtInfo: privacyManager.AppPrivacyMgmtInfo = privacyManager.getAppPrivacyMgmtInfo();
    if (mgmtInfo.type !== privacyManager.AppPrivacyMgmtType.FULL_MODE) {
      return true;
    }
    let results: privacyManager.AppPrivacyResult[] = privacyManager.getAppPrivacyResult();
    if (results.length === 0) {
      logger.debug('已接入隐私管理服务但无签署记录，视为未签署');
      return false;
    }
    for (let i = 0; i < results.length; i++) {
      // DISAGREED（不同意）与 REQUIRE_RESIGNING_VERSION_UPDATE（协议变更需重签）均视为未签署
      if (results[i].result !== privacyManager.AppPrivacyResultType.FULL_MODE_AGREED) {
        return false;
      }
    }
    return true;
  } catch (e) {
    logger.warn('查询隐私签署状态失败，按已签署处理：' + errorText(e));
    return true;
  }
}

/**
 * 申请通知权限（首次调用弹窗；已开启或用户已拒绝时不再弹窗），
 * 返回申请后是否已开启。
 */
export async function requestNotificationPermission(context: common.UIAbilityContext): Promise<boolean> {
  if (isNotificationPermissionGranted()) {
    return true;
  }
  let granted: boolean = false;
  await enqueue(async (): Promise<void> => {
    try {
      await notificationManager.requestEnableNotification(context);
      granted = isNotificationPermissionGranted();
    } catch (e) {
      logger.debug('通知授权未通过：' + errorText(e));
      granted = false;
    }
  });
  return granted;
}

/**
 * 订阅隐私弹框签署结果公共事件；用户点击系统隐私弹窗后触发回调。
 * 单订阅（后调用覆盖前回调），用于隐私未签署时推迟展示权限引导弹窗。
 * 订阅完成后主动复查一次 isPrivacyAgreed，避免用户同意事件早于订阅完成而漏收；
 * 订阅创建/监听失败时清空回调并通知 onUnavailable，由调用方清除等待状态后重试。
 */
export function subscribePrivacyStateChanged(callback: () => void, onUnavailable?: () => void): void {
  privacyWatcher = callback;
  privacyUnavailableHandler = onUnavailable;
  if (privacySubscriber !== null || privacySubscribePending) {
    return;
  }
  privacySubscribePending = true;
  commonEventManager.createSubscriber({
    events: [PRIVACY_STATE_CHANGED_EVENT]
  }).then((subscriber: commonEventManager.CommonEventSubscriber): void => {
    privacySubscribePending = false;
    if (privacyWatcher === null) {
      // 订阅在途期间已取消：立即退订，避免残留订阅者
      try {
        commonEventManager.unsubscribe(subscriber);
      } catch (e) {
        logger.warn('退订隐私签署结果公共事件失败：' + errorText(e));
      }
      return;
    }
    privacySubscriber = subscriber;
    try {
      commonEventManager.subscribe(subscriber, (err: BusinessError): void => {
        if (err) {
          logger.warn('隐私签署结果事件回调异常：' + errorText(err));
          return;
        }
        let watcher = privacyWatcher;
        if (watcher !== null) {
          try {
            watcher();
          } catch (e) {
            logger.warn('隐私签署结果回调执行失败：' + errorText(e));
          }
        }
      });
      logger.debug('已订阅隐私弹框签署结果公共事件（PRIVACY_STATE_CHANGED）');
    } catch (e) {
      privacySubscriber = null;
      try {
        commonEventManager.unsubscribe(subscriber);
      } catch (unsubscribeError) {
        logger.warn('退订隐私签署结果公共事件失败：' + errorText(unsubscribeError));
      }
      privacyWatcher = null;
      logger.warn('订阅隐私签署结果公共事件失败：' + errorText(e));
      notifyPrivacyUnavailable();
      return;
    }
    // 订阅建立期间用户可能已完成隐私签署：主动复查一次，避免事件丢失
    let watcher = privacyWatcher;
    if (watcher !== null && isPrivacyAgreed()) {
      logger.debug('隐私签署事件订阅完成时复查到已签署，立即触发回调');
      try {
        watcher();
      } catch (e) {
        logger.warn('隐私签署复查回调执行失败：' + errorText(e));
        unsubscribePrivacyStateChanged();
        notifyPrivacyUnavailable();
      }
    }
  }).catch((e: BusinessError): void => {
    privacySubscribePending = false;
    privacyWatcher = null;
    logger.warn('创建隐私签署结果公共事件订阅者失败：' + errorText(e));
    notifyPrivacyUnavailable();
  });
}

/** 取消隐私签署结果订阅（无订阅或订阅在途时安全处理） */
export function unsubscribePrivacyStateChanged(): void {
  privacyWatcher = null;
  privacyUnavailableHandler = undefined;
  if (privacySubscriber === null) {
    return;
  }
  try {
    commonEventManager.unsubscribe(privacySubscriber);
    logger.debug('已退订隐私弹框签署结果公共事件（PRIVACY_STATE_CHANGED）');
  } catch (e) {
    logger.warn('退订隐私签署结果公共事件异常：' + errorText(e));
  }
  privacySubscriber = null;
}

/**
 * 依次申请启动所需的通知与蓝牙权限（仅由首次启动引导弹窗的用户点击触发）。
 * 返回区分隐私签署与两项权限结果的结构；隐私声明未签署时不发起任何申请。
 */
export async function requestStartupPermissions(
  context: common.UIAbilityContext): Promise<StartupPermissionResult> {
  if (!isPrivacyAgreed()) {
    logger.info('隐私声明尚未签署，暂不发起启动权限申请');
    return new StartupPermissionResult(false, false, false);
  }
  let notificationGranted: boolean = await requestNotificationPermission(context);
  let bluetoothGranted: boolean = await requestBluetoothPermission(context);
  return new StartupPermissionResult(true, notificationGranted, bluetoothGranted);
}

/**
 * 申请蓝牙权限（首次调用弹窗；已授予或用户已拒绝时不再弹窗），
 * 返回申请后是否已授予。
 */
export async function requestBluetoothPermission(context: common.Context): Promise<boolean> {
  if (isBluetoothPermissionGranted()) {
    return true;
  }
  let granted: boolean = false;
  await enqueue(async (): Promise<void> => {
    try {
      let atManager = abilityAccessCtrl.createAtManager();
      let permissions: Array<Permissions> = [BLUETOOTH_PERMISSION];
      let result: PermissionRequestResult = await atManager.requestPermissionsFromUser(context, permissions);
      granted = result.authResults.length > 0 && result.authResults[0] === 0;
    } catch (e) {
      logger.error('申请蓝牙权限失败：' + errorText(e));
      granted = false;
    }
  });
  return granted;
}

/**
 * 需要调整通知权限时（被拒后开启，或已开启后撤销）：拉起通知管理半模态弹窗，
 * 用户设置完成后 Promise 才返回（调用方随后重新查询状态才能读到最新结果）。
 * 低版本无 openNotificationSettingsWithResult 时回退到仅打开的 openNotificationSettings。
 */
export async function guideToNotificationSettings(context: common.UIAbilityContext): Promise<void> {
  try {
    await notificationManager.openNotificationSettingsWithResult(context);
  } catch (e) {
    logger.warn('打开通知设置半模态弹窗失败，回退系统设置页：' + errorText(e));
    try {
      await notificationManager.openNotificationSettings(context);
    } catch (e2) {
      logger.warn('打开通知设置失败：' + errorText(e2));
    }
  }
}

/** 即将跳转系统权限设置前播报一次，权限申请弹窗分支不调用。 */
export function announcePermissionSettingOpening(context: common.UIAbilityContext): void {
  try {
    let text: string = context.resourceManager.getStringSync(
      $r('app.string.a11y_opening_permission_settings').id);
    announceForAccessibility(text);
  } catch (e) {
    logger.warn('权限设置播报失败：' + errorText(e));
  }
}

/** 蓝牙权限被拒后：拉起权限设置弹窗，引导用户手动开启 */
export async function guideToBluetoothPermissionSetting(context: common.Context): Promise<void> {
  try {
    let atManager = abilityAccessCtrl.createAtManager();
    let permissions: Array<Permissions> = [BLUETOOTH_PERMISSION];
    await atManager.requestPermissionOnSetting(context, permissions);
  } catch (e) {
    logger.warn('打开蓝牙权限设置失败：' + errorText(e));
  }
}

/**
 * 打开本应用在系统设置中的详情页（权限开关所在页）。
 *
 * 已授予的权限无法经 requestPermissionOnSetting 再次拉起设置弹窗（该接口只接受
 * 已被用户撤销的权限），此路径作为权限已授予时的撤销入口——蓝牙权限在系统设置中
 * 归入「设备发现和连接」权限组。用户改动后返回应用，由 onForeground 的刷新链路回查授权状态。
 */
export async function guideToAppPermissionSettings(context: common.UIAbilityContext): Promise<void> {
  try {
    let bundleInfo = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    let want: Want = {
      bundleName: 'com.huawei.hmos.settings',
      abilityName: 'com.huawei.hmos.settings.MainAbility',
      uri: 'application_info_entry',
      // 目标页据包名定位到本应用的详情页
      parameters: { pushParams: bundleInfo.name }
    };
    await context.startAbility(want);
  } catch (e) {
    logger.warn('打开应用权限设置页失败：' + errorText(e));
  }
}
