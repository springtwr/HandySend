/**
 * AccessibilityUtil.ets — 无障碍主动事件工具
 *
 * 封装屏幕朗读主动播报与焦点请求，供各页面/服务复用。
 * 依赖 AppCore 已注入的 UIAbilityContext 获取应用包名；取包名、构造事件与发送失败只记录日志，不向业务抛错。
 */
import { accessibility } from '@kit.AccessibilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { LogDomains } from '../common/LogDomains';
import { getAppContext } from '../service/repository/AppCore';
import { getLogger } from './Logger';

const logger = getLogger(LogDomains.GENERAL, 'HandySend:AccessibilityUtil', '无障碍');

/** 取当前应用包名；上下文未就绪时返回空串（启动极早期事件直接忽略）。 */
function appBundleName(): string {
  let context = getAppContext();
  if (context === undefined) {
    return '';
  }
  return context.abilityInfo.bundleName;
}

/** 发送无障碍事件；同步异常与 Promise 失败均只记录，避免阻断业务流程。 */
function sendAccessibilityEvent(eventInfo: accessibility.EventInfo, failureMessage: string): void {
  try {
    accessibility.sendAccessibilityEvent(eventInfo).catch((error: BusinessError) => {
      logger.warn(failureMessage + ' error=' + String(error));
    });
  } catch (error) {
    logger.warn(failureMessage + ' error=' + String(error));
  }
}

/**
 * 主动播报一条无障碍提示（仅在关键状态变化/操作结果时调用，不用于逐帧进度）。
 * 空文本或应用上下文未就绪时直接忽略。
 */
export function announceForAccessibility(message: string): void {
  if (message.length === 0) {
    return;
  }
  try {
    let bundleName: string = appBundleName();
    if (bundleName.length === 0) {
      return;
    }
    let eventInfo: accessibility.EventInfo = {
      type: 'announceForAccessibility',
      bundleName: bundleName,
      triggerAction: 'common',
      textAnnouncedForAccessibility: message
    };
    sendAccessibilityEvent(eventInfo, '无障碍播报失败 length=' + String(message.length));
  } catch (error) {
    logger.warn('无障碍播报构造失败 error=' + String(error));
  }
}

/**
 * 请求无障碍焦点移到指定组件 id（组件需已设置 id）。
 * 用于列表项删除/弹窗关闭/多选切换后的焦点重定位；空 id 直接忽略。
 */
export function requestFocusForAccessibility(componentId: string): void {
  if (componentId.length === 0) {
    return;
  }
  try {
    let bundleName: string = appBundleName();
    if (bundleName.length === 0) {
      return;
    }
    let eventInfo: accessibility.EventInfo = {
      type: 'requestFocusForAccessibility',
      bundleName: bundleName,
      triggerAction: 'common',
      customId: componentId
    };
    sendAccessibilityEvent(eventInfo, '无障碍焦点请求失败 id=' + componentId);
  } catch (error) {
    logger.warn('无障碍焦点请求构造失败 id=' + componentId + ' error=' + String(error));
  }
}
