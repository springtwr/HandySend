import { ConfigurationConstant } from '@kit.AbilityKit';
import { i18n } from '@kit.LocalizationKit';
import { getLogger } from '../../utils/Logger';
import { EventBus } from '../../utils/EventBus';
import { LogDomains } from '../../common/LogDomains';
import { preferencesRepo } from './PreferencesRepo';
import {
  KEY_ENCRYPTED_TRANSFER,
  KEY_AUTO_CONFIRM_MODE,
  KEY_RECEIVE_PIN,
  KEY_SAVE_TO_GALLERY,
  KEY_DESTINATION,
  KEY_RECEIVE_DIRECTORY_URI,
  KEY_THEME,
  KEY_LOCALE,
  KEY_HIDE_TAB_BAR_ON_SCROLL,
  KEY_CREATE_CHECKSUMS,
  KEY_VERIFY_CHECKSUMS,
  KEY_AUTO_CLEAR_STAGED,
  KEY_SEND_ORIGINAL,
  KEY_AUTO_OPEN_SESSION_DETAIL,
  KEY_ADVANCED_SETTINGS,
  KEY_PORT,
  KEY_MULTICAST_GROUP,
  KEY_DISCOVERY_TIMEOUT,
  KEY_NETWORK_WHITELIST,
  KEY_NETWORK_BLACKLIST,
  KEY_LOCALSEND_ENABLED,
  KEY_MTA_ENABLED,
  KEY_WEB_SEND_ENABLED,
  KEY_WEB_RECEIVE_ENABLED,
  KEY_WEB_HTTPS_ENABLED,
  KEY_WEB_PORT,
  KEY_WEB_INTERFACES,
  KEY_WEB_INTERFACE_BLACKLIST,
  KEY_WEB_DISPLAY_ADDRESS,
  KEY_MTA_RECEIVE_ENABLED,
  KEY_MTA_AUTO_CONFIRM_MODE,
  KEY_MTA_SIMULATED_BRAND,
  KEY_MTA_CONNECTION_WARNINGS,
  KEY_PROTOCOL_HINT_SIGNATURE,
  KEY_PERMISSION_GUIDE_SHOWN,
  KEY_BACKGROUND_RECEIVE
} from '../../utils/PreferencesUtil';
import { AutoConfirmMode, NetworkInterface } from '../../model/Types';
import { isEnabledByDefault } from '../../utils/NetworkInterfaceRules';
import { normalizeMtaBrandId } from '../../model/mta/MtaBrandRegistry';
import {
  DEFAULT_ENCRYPTED_TRANSFER,
  DEFAULT_AUTO_CONFIRM_MODE,
  DEFAULT_RECEIVE_PIN,
  DEFAULT_SAVE_TO_GALLERY,
  DEFAULT_SEND_ORIGINAL,
  DEFAULT_DESTINATION,
  DEFAULT_RECEIVE_DIRECTORY_URI,
  DEFAULT_THEME,
  DEFAULT_LOCALE,
  DEFAULT_HIDE_TAB_BAR_ON_SCROLL,
  DEFAULT_CREATE_CHECKSUMS,
  DEFAULT_VERIFY_CHECKSUMS,
  DEFAULT_ADVANCED_SETTINGS,
  DEFAULT_PORT,
  DEFAULT_MULTICAST_GROUP,
  DEFAULT_DISCOVERY_TIMEOUT,
  DEFAULT_NETWORK_WHITELIST,
  DEFAULT_NETWORK_BLACKLIST,
  DEFAULT_AUTO_CLEAR_STAGED,
  DEFAULT_AUTO_OPEN_SESSION_DETAIL,
  DEFAULT_LOCALSEND_ENABLED,
  DEFAULT_MTA_ENABLED,
  DEFAULT_WEB_SEND_ENABLED,
  DEFAULT_WEB_RECEIVE_ENABLED,
  DEFAULT_WEB_HTTPS_ENABLED,
  DEFAULT_WEB_PORT,
  DEFAULT_WEB_LAST_PORT,
  DEFAULT_WEB_INTERFACES,
  DEFAULT_WEB_INTERFACE_BLACKLIST,
  DEFAULT_WEB_DISPLAY_ADDRESS,
  WEB_PORT_MIN,
  WEB_PORT_MAX,
  DEFAULT_MTA_RECEIVE_ENABLED,
  DEFAULT_MTA_AUTO_CONFIRM_MODE,
  DEFAULT_MTA_SIMULATED_BRAND,
  DEFAULT_MTA_CONNECTION_WARNINGS,
  DEFAULT_BACKGROUND_RECEIVE
} from '../../model/SettingsDefaults';
import { getAppContext, notifyChange } from './AppCore';
import { LANGUAGE_LIST } from '../../common/LanguageConstants';

const logger = getLogger(LogDomains.SETTINGS, 'HandySend:SettingsRepository', '设置');

// ── 设置运行时状态（缓存当前值；Preferences 负责持久化；部分纯偏好项不缓存，直接读） ──

let httpsEnabled: boolean = DEFAULT_ENCRYPTED_TRANSFER;
let autoConfirmMode: AutoConfirmMode = DEFAULT_AUTO_CONFIRM_MODE;
let receivePin: string = DEFAULT_RECEIVE_PIN;
let saveToGallery: boolean = DEFAULT_SAVE_TO_GALLERY;
let sendOriginal: boolean = DEFAULT_SEND_ORIGINAL;
let destination: string = DEFAULT_DESTINATION;
let receiveDirectoryUri: string = DEFAULT_RECEIVE_DIRECTORY_URI;
let theme: string = DEFAULT_THEME;
let locale: string = DEFAULT_LOCALE;
let hideTabBarOnScroll: boolean = DEFAULT_HIDE_TAB_BAR_ON_SCROLL;
let createChecksums: boolean = DEFAULT_CREATE_CHECKSUMS;
let verifyChecksums: boolean = DEFAULT_VERIFY_CHECKSUMS;
let advancedSettings: boolean = DEFAULT_ADVANCED_SETTINGS;
let port: number = DEFAULT_PORT;
let multicastGroup: string = DEFAULT_MULTICAST_GROUP;
let discoveryTimeout: number = DEFAULT_DISCOVERY_TIMEOUT;
let localSendEnabled: boolean = DEFAULT_LOCALSEND_ENABLED;
let mtaEnabled: boolean = DEFAULT_MTA_ENABLED;
let webSendAllowed: boolean = DEFAULT_WEB_SEND_ENABLED;
let webReceiveAllowed: boolean = DEFAULT_WEB_RECEIVE_ENABLED;
let webHttpsEnabled: boolean = DEFAULT_WEB_HTTPS_ENABLED;
let webPort: number = DEFAULT_WEB_PORT;
let webLastPort: number = DEFAULT_WEB_LAST_PORT;
let webInterfaces: string = DEFAULT_WEB_INTERFACES;
let webInterfaceBlacklist: string = DEFAULT_WEB_INTERFACE_BLACKLIST;
let webDisplayAddress: string = DEFAULT_WEB_DISPLAY_ADDRESS;
let mtaReceiveEnabled: boolean = DEFAULT_MTA_RECEIVE_ENABLED;
let mtaAutoConfirmMode: AutoConfirmMode = DEFAULT_MTA_AUTO_CONFIRM_MODE;
let mtaSimulatedBrand: number = DEFAULT_MTA_SIMULATED_BRAND;
let mtaConnectionWarnings: boolean = DEFAULT_MTA_CONNECTION_WARNINGS;
let backgroundReceiveEnabled: boolean = DEFAULT_BACKGROUND_RECEIVE;

// ── 从 Preferences 加载全部设置（应用启动时调用一次） ──

/** 解析持久化的 MTA 自动确认模式：仅接受三个合法值，其余回退默认（纯本地辅助） */
function parseMtaAutoConfirmMode(value: string): AutoConfirmMode {
  if (value === 'paired') {
    return AutoConfirmMode.paired;
  }
  if (value === 'on') {
    return AutoConfirmMode.on;
  }
  return AutoConfirmMode.off;
}

export function loadFromPreferences(): void {
  httpsEnabled = preferencesRepo.getBoolean(KEY_ENCRYPTED_TRANSFER, DEFAULT_ENCRYPTED_TRANSFER);

  let savedAutoConfirm: string = preferencesRepo.getString(KEY_AUTO_CONFIRM_MODE, DEFAULT_AUTO_CONFIRM_MODE as string);
  autoConfirmMode = (savedAutoConfirm === 'off' || savedAutoConfirm === 'paired' || savedAutoConfirm === 'on') ?
    savedAutoConfirm as AutoConfirmMode : DEFAULT_AUTO_CONFIRM_MODE;

  receivePin = preferencesRepo.getString(KEY_RECEIVE_PIN, DEFAULT_RECEIVE_PIN);
  saveToGallery = preferencesRepo.getBoolean(KEY_SAVE_TO_GALLERY, DEFAULT_SAVE_TO_GALLERY);
  sendOriginal = preferencesRepo.getBoolean(KEY_SEND_ORIGINAL, DEFAULT_SEND_ORIGINAL);
  backgroundReceiveEnabled = preferencesRepo.getBoolean(KEY_BACKGROUND_RECEIVE, DEFAULT_BACKGROUND_RECEIVE);
  destination = preferencesRepo.getString(KEY_DESTINATION, DEFAULT_DESTINATION);
  receiveDirectoryUri = preferencesRepo.getString(KEY_RECEIVE_DIRECTORY_URI, DEFAULT_RECEIVE_DIRECTORY_URI);
  theme = preferencesRepo.getString(KEY_THEME, DEFAULT_THEME);
  locale = preferencesRepo.getString(KEY_LOCALE, DEFAULT_LOCALE);
  hideTabBarOnScroll = preferencesRepo.getBoolean(KEY_HIDE_TAB_BAR_ON_SCROLL, DEFAULT_HIDE_TAB_BAR_ON_SCROLL);
  createChecksums = preferencesRepo.getBoolean(KEY_CREATE_CHECKSUMS, DEFAULT_CREATE_CHECKSUMS);
  verifyChecksums = preferencesRepo.getBoolean(KEY_VERIFY_CHECKSUMS, DEFAULT_VERIFY_CHECKSUMS);
  advancedSettings = preferencesRepo.getBoolean(KEY_ADVANCED_SETTINGS, DEFAULT_ADVANCED_SETTINGS);
  port = preferencesRepo.getNumber(KEY_PORT, DEFAULT_PORT);
  multicastGroup = preferencesRepo.getString(KEY_MULTICAST_GROUP, DEFAULT_MULTICAST_GROUP);
  discoveryTimeout = preferencesRepo.getNumber(KEY_DISCOVERY_TIMEOUT, DEFAULT_DISCOVERY_TIMEOUT);
  localSendEnabled = preferencesRepo.getBoolean(KEY_LOCALSEND_ENABLED, DEFAULT_LOCALSEND_ENABLED);
  mtaEnabled = preferencesRepo.getBoolean(KEY_MTA_ENABLED, DEFAULT_MTA_ENABLED);
  webSendAllowed = preferencesRepo.getBoolean(KEY_WEB_SEND_ENABLED, DEFAULT_WEB_SEND_ENABLED);
  webReceiveAllowed = preferencesRepo.getBoolean(KEY_WEB_RECEIVE_ENABLED, DEFAULT_WEB_RECEIVE_ENABLED);
  // 网页独立安全项：与 LocalSend 互不影响，加密传输默认关闭
  webHttpsEnabled = preferencesRepo.getBoolean(KEY_WEB_HTTPS_ENABLED, DEFAULT_WEB_HTTPS_ENABLED);
  webPort = preferencesRepo.getNumber(KEY_WEB_PORT, DEFAULT_WEB_PORT);
  if (webPort < WEB_PORT_MIN || webPort > WEB_PORT_MAX) {
    webPort = DEFAULT_WEB_PORT;
  }
  // 上次实际端口只在进程内复用：不持久化，避免下次启动沿用临时端口
  webLastPort = DEFAULT_WEB_LAST_PORT;
  webInterfaces = preferencesRepo.getString(KEY_WEB_INTERFACES, DEFAULT_WEB_INTERFACES);
  webInterfaceBlacklist = preferencesRepo.getString(KEY_WEB_INTERFACE_BLACKLIST,
    DEFAULT_WEB_INTERFACE_BLACKLIST);
  webDisplayAddress = preferencesRepo.getString(KEY_WEB_DISPLAY_ADDRESS, DEFAULT_WEB_DISPLAY_ADDRESS);
  mtaReceiveEnabled = preferencesRepo.getBoolean(KEY_MTA_RECEIVE_ENABLED, DEFAULT_MTA_RECEIVE_ENABLED);
  mtaAutoConfirmMode = parseMtaAutoConfirmMode(
    preferencesRepo.getString(KEY_MTA_AUTO_CONFIRM_MODE, DEFAULT_MTA_AUTO_CONFIRM_MODE.toString()));
  // 未注册/越界的持久化值按第三方处理（不写回，避免读取产生副作用）
  mtaSimulatedBrand = normalizeMtaBrandId(
    preferencesRepo.getNumber(KEY_MTA_SIMULATED_BRAND, DEFAULT_MTA_SIMULATED_BRAND));
  mtaConnectionWarnings = preferencesRepo.getBoolean(KEY_MTA_CONNECTION_WARNINGS, DEFAULT_MTA_CONNECTION_WARNINGS);
}

// ── 加密 / HTTPS ──

export function setHttpsEnabled(enabled: boolean): void {
  logger.debug('HTTPS 开关：' + httpsEnabled.toString() + ' → ' + enabled.toString());
  httpsEnabled = enabled;
  // 立即持久化，避免应用退出时丢失设置
  preferencesRepo.setBoolean(KEY_ENCRYPTED_TRANSFER, enabled);
  preferencesRepo.flushNow();
  logger.debug(
    '已持久化 key=' + KEY_ENCRYPTED_TRANSFER + ' value=' + enabled.toString() + ' 已刷盘');
  notifyChange();
}

export function getHttpsEnabled(): boolean {
  return httpsEnabled;
}

export function getEncryptedTransfer(): boolean {
  return httpsEnabled;
}

// ── 接收设置 ──

export function setAutoConfirmMode(mode: AutoConfirmMode): void {
  autoConfirmMode = mode;
  preferencesRepo.setString(KEY_AUTO_CONFIRM_MODE, mode);
  notifyChange();
}

export function getAutoConfirmMode(): AutoConfirmMode {
  return autoConfirmMode;
}

export function getReceivePin(): string {
  return receivePin;
}

export function setReceivePin(pin: string): void {
  receivePin = pin;
  preferencesRepo.setString(KEY_RECEIVE_PIN, pin);
  // PIN 变更需要重启服务器
  notifyChange();
}

export function setSaveToGallery(enabled: boolean): void {
  saveToGallery = enabled;
  preferencesRepo.setBoolean(KEY_SAVE_TO_GALLERY, enabled);
  notifyChange();
}

export function isSaveToGallery(): boolean {
  return saveToGallery;
}

/** 图库选择是否保留原始格式与分辨率。 */
export function setSendOriginal(enabled: boolean): void {
  sendOriginal = enabled;
  preferencesRepo.setBoolean(KEY_SEND_ORIGINAL, enabled);
  notifyChange();
}

export function isSendOriginal(): boolean {
  return sendOriginal;
}

/** 接收文件保存目录 URI：空串表示默认 Download/<包名>/。 */
export function getReceiveDirectoryUri(): string {
  return receiveDirectoryUri;
}

export function setReceiveDirectoryUri(uri: string): void {
  receiveDirectoryUri = uri;
  preferencesRepo.setString(KEY_RECEIVE_DIRECTORY_URI, uri);
  // 目录选择后立即持久化：避免用户选完马上退出导致下次启动回到默认目录
  preferencesRepo.flushNow();
  notifyChange();
}

export function setBackgroundReceiveEnabled(enabled: boolean): void {
  backgroundReceiveEnabled = enabled;
  preferencesRepo.setBoolean(KEY_BACKGROUND_RECEIVE, enabled);
  notifyChange();
}

export function isBackgroundReceiveEnabled(): boolean {
  return backgroundReceiveEnabled;
}

// ── 协议总开关 ──

export function setLocalSendEnabled(enabled: boolean): void {
  localSendEnabled = enabled;
  preferencesRepo.setBoolean(KEY_LOCALSEND_ENABLED, enabled);
  notifyChange();
}

export function getLocalSendEnabled(): boolean {
  return localSendEnabled;
}

export function setMtaEnabled(enabled: boolean): void {
  mtaEnabled = enabled;
  preferencesRepo.setBoolean(KEY_MTA_ENABLED, enabled);
  notifyChange();
}

export function getMtaEnabled(): boolean {
  return mtaEnabled;
}

// ── 网页发送/接收允许开关（持久化意图；运行时状态由 WebShareRepository 持有）──

export function setWebSendAllowed(enabled: boolean): void {
  webSendAllowed = enabled;
  preferencesRepo.setBoolean(KEY_WEB_SEND_ENABLED, enabled);
  notifyChange();
}

export function getWebSendAllowed(): boolean {
  return webSendAllowed;
}

export function setWebReceiveAllowed(enabled: boolean): void {
  webReceiveAllowed = enabled;
  preferencesRepo.setBoolean(KEY_WEB_RECEIVE_ENABLED, enabled);
  notifyChange();
}

export function getWebReceiveAllowed(): boolean {
  return webReceiveAllowed;
}

// ── 协议提示状态（非用户设置：记录已提示过的关闭状态签名）──

/** 已提示过的 LocalSend/互传关闭状态签名；为空表示尚未提示。 */
export function getNotifiedProtocolSignature(): string {
  return preferencesRepo.getString(KEY_PROTOCOL_HINT_SIGNATURE, '');
}

export function setNotifiedProtocolSignature(signature: string): void {
  preferencesRepo.setString(KEY_PROTOCOL_HINT_SIGNATURE, signature);
  // 提示签名需跨重启保持：立即持久化，避免提示展示后马上退出导致下次启动重复提示
  preferencesRepo.flushNow();
}

// ── 首次启动权限引导状态（非用户设置：仅首次启动提示一次）──

/** 首次启动权限引导半屏弹窗是否已展示过 */
export function isPermissionGuideShown(): boolean {
  return preferencesRepo.getBoolean(KEY_PERMISSION_GUIDE_SHOWN, false);
}

export function setPermissionGuideShown(shown: boolean): void {
  preferencesRepo.setBoolean(KEY_PERMISSION_GUIDE_SHOWN, shown);
  // 首次引导标记需跨重启保持：立即持久化，避免展示后马上退出导致下次启动重复弹出
  preferencesRepo.flushNow();
}

// ── 网页独立安全项：加密 / PIN / 端口 / 网卡 ──

export function setWebHttpsEnabled(enabled: boolean): void {
  webHttpsEnabled = enabled;
  preferencesRepo.setBoolean(KEY_WEB_HTTPS_ENABLED, enabled);
  notifyChange();
}

export function getWebHttpsEnabled(): boolean {
  return webHttpsEnabled;
}

/** 写入网页端口；端口变化时清空进程内的“上次实际端口”，使新端口优先尝试。 */
export function setWebPort(port: number): void {
  webPort = port;
  webLastPort = DEFAULT_WEB_LAST_PORT;
  preferencesRepo.setNumber(KEY_WEB_PORT, port);
  notifyChange();
}

export function getWebPort(): number {
  return webPort;
}

/**
 * 记录网页服务实际绑定端口（启动成功后调用；不触发变更通知）。
 * 仅进程内复用，重启服务时保持同一端口；应用重启后仍优先配置端口，
 * 不会被上次回退的临时端口带走。
 */
export function setWebLastPort(port: number): void {
  webLastPort = port;
}

export function getWebLastPort(): number {
  return webLastPort;
}

/** 写入网页网络接口白/黑名单（空数组表示未显式指定，按类型默认）。 */
export function setWebInterfaces(whitelist: Array<string>, blacklist: Array<string>): void {
  webInterfaces = whitelist.join(',');
  webInterfaceBlacklist = blacklist.join(',');
  preferencesRepo.setString(KEY_WEB_INTERFACES, webInterfaces);
  preferencesRepo.setString(KEY_WEB_INTERFACE_BLACKLIST, webInterfaceBlacklist);
  notifyChange();
}

function parseInterfaceList(text: string): Array<string> {
  if (text.length === 0) {
    return [];
  }
  let result: Array<string> = [];
  let parts: Array<string> = text.split(',');
  for (let i = 0; i < parts.length; i++) {
    let name: string = parts[i].trim();
    if (name.length > 0) {
      result.push(name);
    }
  }
  return result;
}

export function getWebInterfaceNames(): Array<string> {
  return parseInterfaceList(webInterfaces);
}

export function getWebInterfaceBlacklistNames(): Array<string> {
  return parseInterfaceList(webInterfaceBlacklist);
}

export function setWebDisplayAddress(ip: string): void {
  webDisplayAddress = ip;
  preferencesRepo.setString(KEY_WEB_DISPLAY_ADDRESS, ip);
  notifyChange();
}

export function getWebDisplayAddress(): string {
  return webDisplayAddress;
}

// ── MTA（互传联盟）接收开关 ──

export function setMtaReceiveEnabled(enabled: boolean): void {
  mtaReceiveEnabled = enabled;
  preferencesRepo.setBoolean(KEY_MTA_RECEIVE_ENABLED, enabled);
  notifyChange();
}

export function getMtaReceiveEnabled(): boolean {
  return mtaReceiveEnabled;
}

// ── MTA（互传联盟）接收自动确认 ──

/** 写入 MTA 自动确认模式（off/paired/on）；持久化并通知订阅者，无协议副作用 */
export function setMtaAutoConfirmMode(mode: AutoConfirmMode): void {
  mtaAutoConfirmMode = mode;
  preferencesRepo.setString(KEY_MTA_AUTO_CONFIRM_MODE, mode.toString());
  notifyChange();
}

/** 当前 MTA 自动确认模式（默认关闭） */
export function getMtaAutoConfirmMode(): AutoConfirmMode {
  return mtaAutoConfirmMode;
}

// ── MTA（互传联盟）模拟品牌 ──

/** 写入模拟品牌（未注册/越界值按第三方归一），持久化并通知订阅者；不含广播副作用 */
export function setMtaSimulatedBrand(id: number): void {
  mtaSimulatedBrand = normalizeMtaBrandId(id);
  preferencesRepo.setNumber(KEY_MTA_SIMULATED_BRAND, mtaSimulatedBrand);
  notifyChange();
}

/** 当前模拟品牌标识（默认第三方） */
export function getMtaSimulatedBrand(): number {
  return mtaSimulatedBrand;
}

// ── MTA（互传联盟）显示互传提醒 ──

/** 显示互传提醒开关：关闭后发送页不再显示 MTA 相关的蓝牙/WLAN 警告横幅 */
export function setMtaConnectionWarnings(enabled: boolean): void {
  mtaConnectionWarnings = enabled;
  preferencesRepo.setBoolean(KEY_MTA_CONNECTION_WARNINGS, enabled);
  notifyChange();
}

export function isMtaConnectionWarnings(): boolean {
  return mtaConnectionWarnings;
}

export function setDestination(path: string): void {
  destination = path;
  preferencesRepo.setString(KEY_DESTINATION, path);
  notifyChange();
}

export function getDestination(): string {
  return destination;
}

// ── 主题 / 语言 / 外观 ──

// 设备身份（customAlias）

export function setCustomAlias(alias: string): void {
  preferencesRepo.setCustomAlias(alias);
}

export function getCustomAlias(): string {
  return preferencesRepo.getCustomAlias();
}

// 主题已应用事件专用总线：仅通知窗口主题刷新方，与设置项领域变更总线隔离，
// 避免任意设置变更都触发窗口刷新；回调由 EventBus 逐个隔离异常，且不重入 setColorMode。
const themeAppliedBus: EventBus = new EventBus();

/** 订阅主题已应用事件（applyThemeToApp 触发后通知）；同一回调不去重，调用方自行保证只订阅一次 */
export function subscribeThemeApplied(callback: () => void): void {
  themeAppliedBus.subscribe(callback);
}

/** 退订主题已应用事件 */
export function unsubscribeThemeApplied(callback: () => void): void {
  themeAppliedBus.unsubscribe(callback);
}

// 应用主题色模式到应用上下文（浅色/深色/跟随系统）。theme 应用逻辑的唯一实现。
// setColorMode 失败时仍通知窗口按持久化主题独立刷新颜色，窗口刷新方不依赖本次调用成功。
export function applyThemeToApp(mode: string): void {
  try {
    let appCtx = getAppContext();
    if (appCtx) {
      let applicationContext = appCtx.getApplicationContext();
      if (mode === 'light') {
        applicationContext.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
      } else if (mode === 'dark') {
        applicationContext.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      } else {
        applicationContext.setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
      }
    }
  } catch (_e) {
    logger.warn('应用配色模式失败');
  }
  themeAppliedBus.notifyChange();
}

// 语言应用重入守卫：设置应用语言会触发系统配置变化回调，回调链路若重入语言设置
// 会造成无限递归（栈溢出），故真正调用 setAppPreferredLanguage 期间置位、结束复位。
let applyingLocale: boolean = false;

// 最近一次请求设置的语言（BCP47）：用于判断系统语言是否已应用，避免重复设置触发回调。
let lastRequestedLocaleBcp47: string = '';

// 应用语言偏好到应用上下文。locale 应用逻辑的唯一实现。
// value → BCP47 映射以 LANGUAGE_LIST 为单一数据来源，未登记的值原样透传。
export function applyLocaleToApp(lang: string): void {
  // 重入守卫：正在应用语言时直接返回，避免与配置变化回调互相触发形成递归
  if (applyingLocale) {
    return;
  }
  try {
    let bcp47 = lang;
    if (lang === 'system' || lang === '') {
      // 跟随系统：显式设置当前系统语言，避免 'default' 清除偏好语言需冷启动才生效；
      // 系统语言取不到（为空或调用异常）时回退 'default'，保持原有可用性。
      // 之后系统语言再变化时由 syncSystemLanguageIfFollowing 在回到前台或收到系统语言变化公共事件时补偿。
      let systemLang = '';
      try {
        systemLang = i18n.System.getSystemLanguage();
      } catch (_e) {
        logger.warn('获取系统语言失败');
      }
      bcp47 = systemLang.length > 0 ? systemLang : 'default';
    } else {
      for (let i = 0; i < LANGUAGE_LIST.length; i++) {
        if (LANGUAGE_LIST[i].value === lang) {
          bcp47 = LANGUAGE_LIST[i].bcp47;
          break;
        }
      }
    }
    applyingLocale = true;
    try {
      i18n.System.setAppPreferredLanguage(bcp47);
      // 记录本次请求设置的语言，供跟随系统同步比对，避免重复设置
      lastRequestedLocaleBcp47 = bcp47;
    } finally {
      // 无论成功与否都复位，保证后续调用不被误拦截
      applyingLocale = false;
    }
  } catch (_e) {
    logger.warn('设置应用首选语言失败');
  }
}

// 系统语言变化补偿：仅在用户选择「跟随系统」（locale 为空）时，把新的系统语言重新应用，
// 使应用在切换回跟随系统后仍持续跟随系统语言。非跟随系统、系统语言为空、或语言已应用
// 时均不做任何事；调用由 EntryAbility.onForeground 与系统语言变化公共事件订阅回调触发
// （不放在 onConfigurationUpdate 内，以免与 setAppPreferredLanguage 触发的配置回调形成递归）。
export function syncSystemLanguageIfFollowing(): void {
  // 重入守卫：正在应用语言时直接返回，不重复设置
  if (applyingLocale) {
    logger.debug('系统语言同步：跳过（正在应用语言，重入守卫）');
    return;
  }
  let currentLocale = getLocale();
  if (currentLocale !== '') {
    // 用户未选择「跟随系统」，此处不应同步，打一条说明便于比对
    logger.debug('系统语言同步：跳过（非跟随系统）locale=\'' + currentLocale + '\'');
    return;
  }
  try {
    let systemLang = i18n.System.getSystemLanguage();
    if (systemLang.length === 0) {
      logger.debug('系统语言同步：跳过（系统语言为空）systemLang=\'\'');
      return;
    }
    // 仅用于诊断：提前取一次当前已设语言以便聚合打印（读取无副作用，判定条件不变）
    let appPreferred = i18n.System.getAppPreferredLanguage();
    logger.debug('系统语言同步：locale=\'\' systemLang=\'' + systemLang +
      '\' appPreferred=\'' + appPreferred + '\' lastRequested=\'' + lastRequestedLocaleBcp47 + '\'');
    // 防回环：系统语言与"最近一次请求设置的语言"相同，或与当前已设语言相同，均无需重复设置
    if (lastRequestedLocaleBcp47 === systemLang) {
      logger.debug('系统语言同步：跳过（与最近一次请求设置的语言相同）');
      return;
    }
    if (appPreferred === systemLang) {
      logger.debug('系统语言同步：跳过（与当前已设语言相同）');
      return;
    }
    applyingLocale = true;
    try {
      i18n.System.setAppPreferredLanguage(systemLang);
      lastRequestedLocaleBcp47 = systemLang;
      logger.info('已应用系统语言：' + systemLang);
    } finally {
      applyingLocale = false;
    }
  } catch (_e) {
    logger.warn('跟随系统语言同步失败');
  }
}

export function setTheme(mode: string): void {
  theme = mode;
  preferencesRepo.setString(KEY_THEME, mode);
  applyThemeToApp(mode);
  notifyChange();
}

export function getTheme(): string {
  return theme;
}

export function setLocale(lang: string): void {
  locale = lang;
  preferencesRepo.setString(KEY_LOCALE, lang);
  applyLocaleToApp(lang);
  notifyChange();
}

export function getLocale(): string {
  return locale;
}

export function setHideTabBarOnScroll(enabled: boolean): void {
  hideTabBarOnScroll = enabled;
  preferencesRepo.setBoolean(KEY_HIDE_TAB_BAR_ON_SCROLL, enabled);
  notifyChange();
}

export function isHideTabBarOnScroll(): boolean {
  return hideTabBarOnScroll;
}

// ── 校验和设置 ──

export function setCreateChecksums(enabled: boolean): void {
  createChecksums = enabled;
  preferencesRepo.setBoolean(KEY_CREATE_CHECKSUMS, enabled);
  notifyChange();
}

export function isCreateChecksums(): boolean {
  return createChecksums;
}

export function setVerifyChecksums(enabled: boolean): void {
  verifyChecksums = enabled;
  preferencesRepo.setBoolean(KEY_VERIFY_CHECKSUMS, enabled);
  notifyChange();
}

export function isVerifyChecksums(): boolean {
  return verifyChecksums;
}

// ── 发送设置 ──

/** 发送成功后是否自动清空暂存内容（默认关闭：暂存保留以支持连续发送）。 */
export function setAutoClearStagedAfterSend(enabled: boolean): void {
  preferencesRepo.setBoolean(KEY_AUTO_CLEAR_STAGED, enabled);
  notifyChange();
}

export function isAutoClearStagedAfterSend(): boolean {
  return preferencesRepo.getBoolean(KEY_AUTO_CLEAR_STAGED, DEFAULT_AUTO_CLEAR_STAGED);
}

/** 点击设备发送后是否自动进入该任务详情页（默认关闭）。 */
export function setAutoOpenSessionDetailAfterSend(enabled: boolean): void {
  preferencesRepo.setBoolean(KEY_AUTO_OPEN_SESSION_DETAIL, enabled);
  notifyChange();
}

export function isAutoOpenSessionDetailAfterSend(): boolean {
  return preferencesRepo.getBoolean(KEY_AUTO_OPEN_SESSION_DETAIL, DEFAULT_AUTO_OPEN_SESSION_DETAIL);
}

export function setAdvancedSettings(enabled: boolean): void {
  advancedSettings = enabled;
  preferencesRepo.setBoolean(KEY_ADVANCED_SETTINGS, enabled);
  notifyChange();
}

export function isAdvancedSettings(): boolean {
  return advancedSettings;
}

// ── 网络设置 ──

export function setPort(p: number): void {
  port = p;
  preferencesRepo.setNumber(KEY_PORT, p);
  notifyChange();
}

export function getPort(): number {
  return port;
}

export function setMulticastGroup(group: string): void {
  multicastGroup = group;
  preferencesRepo.setString(KEY_MULTICAST_GROUP, group);
  notifyChange();
}

export function getMulticastGroup(): string {
  return multicastGroup;
}

export function setDiscoveryTimeout(timeout: number): void {
  discoveryTimeout = timeout;
  preferencesRepo.setNumber(KEY_DISCOVERY_TIMEOUT, timeout);
  notifyChange();
}

export function getDiscoveryTimeout(): number {
  return discoveryTimeout;
}

export function setNetworkWhitelist(list: string): void {
  logger.debug('网络白名单：\'' + list + '\'');
  preferencesRepo.setString(KEY_NETWORK_WHITELIST, list);
  notifyChange();
}

export function getNetworkWhitelist(): string {
  return preferencesRepo.getString(KEY_NETWORK_WHITELIST, DEFAULT_NETWORK_WHITELIST);
}

export function setNetworkBlacklist(list: string): void {
  logger.debug('网络黑名单：\'' + list + '\'');
  preferencesRepo.setString(KEY_NETWORK_BLACKLIST, list);
  notifyChange();
}

export function getNetworkBlacklist(): string {
  return preferencesRepo.getString(KEY_NETWORK_BLACKLIST, DEFAULT_NETWORK_BLACKLIST);
}

// ── 网络列表辅助（逗号分隔字符串 → Array<string>） ──

export function getNetworkListAsArray(key: string): Array<string> | undefined {
  let raw: string = preferencesRepo.getString(key, '');
  if (raw.length === 0) {
    return undefined;
  }
  let parts: Array<string> = raw.split(',');
  let result: Array<string> = [];
  for (let i = 0; i < parts.length; i++) {
    let trimmed: string = parts[i].trim();
    if (trimmed.length > 0) {
      result.push(trimmed);
    }
  }
  return result.length > 0 ? result : undefined;
}

// 确保白名单/黑名单有默认值：首次启动时（两者都为空），
// 根据当前接口类型自动设置——WiFi/以太网入白名单，其他入黑名单。
// 默认策略见 utils/NetworkInterfaceRules，与接口过滤、弹窗开关同源。
// 必须在 updateLocalInterfaces() 之后调用（依赖接口列表数据）。
export function ensureDefaultNetworkLists(interfaces: Array<NetworkInterface>): void {
  let currentWhitelist = getNetworkWhitelist();
  let currentBlacklist = getNetworkBlacklist();
  if (currentWhitelist.length > 0 || currentBlacklist.length > 0) {
    // 已有配置，不覆盖
    return;
  }
  let whitelistNames: Array<string> = [];
  let blacklistNames: Array<string> = [];
  for (let i = 0; i < interfaces.length; i++) {
    let name = interfaces[i].name;
    if (name.length === 0) {
      continue;
    }
    if (isEnabledByDefault(interfaces[i].type)) {
      whitelistNames.push(name);
    } else {
      blacklistNames.push(name);
    }
  }
  setNetworkWhitelist(whitelistNames.join(','));
  setNetworkBlacklist(blacklistNames.join(','));
  logger.debug('首次初始化：白名单=[' +
    whitelistNames.join(', ') + '] 黑名单=[' + blacklistNames.join(', ') + ']');
}
