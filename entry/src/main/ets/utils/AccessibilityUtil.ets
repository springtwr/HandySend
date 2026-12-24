/**
 * AccessibilityUtil.ets — 无障碍主动事件工具
 *
 * 封装屏幕朗读主动播报与焦点请求，供各页面/服务复用。
 * 依赖 AppCore 已注入的 UIAbilityContext 获取应用包名；取包名、构造事件与发送失败只记录日志，不向业务抛错。
 */
import { accessibility } from '@kit.AccessibilityKit';
import { ColorMetrics, LengthMetrics } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { KeyCode } from '@kit.InputKit';
import { LogDomains } from '../common/LogDomains';
import { getAppContext } from '../service/repository/AppCore';
import { getLogger } from './Logger';
import { resolveTextSync } from './ResourceUtil';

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

/** 折叠文本中的换行并截断超长片段，避免无障碍摘要一次朗读过长（maxChars<=0 时不截断）。 */
export function foldAccessibilityPreviewText(text: string, maxChars: number): string {
  let folded: string = text.split('\r').join(' ').split('\n').join(' ').trim();
  if (maxChars > 0 && folded.length > maxChars) {
    return folded.substring(0, maxChars) + '…';
  }
  return folded;
}

/** 播报一条资源文案（自动按当前语言与占位符解析）。 */
export function announceResource(uiContext: UIContext, message: ResourceStr): void {
  announceForAccessibility(resolveTextSync(uiContext, message));
}

/** 信息类键值行的统一朗读文案：标签与值按当前语言分隔符拼接。 */
export function formatKeyValueAccessibilityText(uiContext: UIContext, label: ResourceStr, value: string): string {
  let separator: string = resolveTextSync(uiContext, $r('app.string.a11y_key_value_separator'));
  return resolveTextSync(uiContext, label) + separator + value;
}

/** 判断键值是否为键盘确认键：Enter（含小键盘回车）、Space、DPAD_CENTER。 */
function isActivationKeyCode(keyCode: number): boolean {
  return keyCode === KeyCode.KEYCODE_ENTER || keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
    keyCode === KeyCode.KEYCODE_SPACE || keyCode === KeyCode.KEYCODE_DPAD_CENTER;
}

interface ActivationControlState {
  keys: Set<number>
  timer: number
}

// 按组件实例 → 控件稳定 token 隔离按下状态：同一组件内不同入口互不吞键，
// 确认键动作可能切换焦点/打开弹层导致 Up 不再回到本控件
const activationStates: Map<Object, Map<string, ActivationControlState>> =
  new Map<Object, Map<string, ActivationControlState>>();

function clearActivationControlState(owner: Object, controlKey: string): void {
  let controls: Map<string, ActivationControlState> | undefined = activationStates.get(owner);
  if (controls === undefined) {
    return;
  }
  let state: ActivationControlState | undefined = controls.get(controlKey);
  if (state === undefined) {
    return;
  }
  if (state.timer >= 0) {
    clearTimeout(state.timer);
  }
  state.keys.clear();
  controls.delete(controlKey);
  if (controls.size === 0) {
    activationStates.delete(owner);
  }
}

function clearActivationOwnerState(owner: Object): void {
  let controls: Map<string, ActivationControlState> | undefined = activationStates.get(owner);
  if (controls === undefined) {
    return;
  }
  controls.forEach((state: ActivationControlState): void => {
    if (state.timer >= 0) {
      clearTimeout(state.timer);
    }
    state.keys.clear();
  });
  activationStates.delete(owner);
}

function scheduleActivationControlReset(owner: Object, controlKey: string,
  state: ActivationControlState): void {
  if (state.timer >= 0) {
    clearTimeout(state.timer);
  }
  // 仅作为焦点切换丢失 Up 时的兜底清理，期间同一控件重复 Down 会被过滤
  state.timer = setTimeout(() => {
    state.keys.clear();
    let controls: Map<string, ActivationControlState> | undefined = activationStates.get(owner);
    if (controls !== undefined && controls.get(controlKey) === state) {
      controls.delete(controlKey);
      if (controls.size === 0) {
        activationStates.delete(owner);
      }
    }
  }, 800);
}

/** 组件销毁时清理自身按下状态与待执行焦点请求。 */
export function clearComponentAccessibilityState(owner: Object): void {
  clearActivationOwnerState(owner);
  cancelFocusRequests(owner);
}

/** 自绘可点击元素的键盘激活：确认键按下时消费事件并触发与点击一致的动作，等待抬起前忽略同控件重复 Down。 */
export function handleKeyboardActivation(event: KeyEvent, owner: Object, controlKey: string,
  action: () => void, allowEnter: boolean = true): void {
  let keyCode: number = event.keyCode;
  if (!isActivationKeyCode(keyCode)) {
    return;
  }
  if (!allowEnter && (keyCode === KeyCode.KEYCODE_ENTER || keyCode === KeyCode.KEYCODE_NUMPAD_ENTER)) {
    return;
  }
  let controls: Map<string, ActivationControlState> | undefined = activationStates.get(owner);
  if (event.type === KeyType.Up) {
    if (controls !== undefined) {
      let state: ActivationControlState | undefined = controls.get(controlKey);
      if (state !== undefined) {
        state.keys.delete(keyCode);
        if (state.keys.size === 0) {
          clearActivationControlState(owner, controlKey);
        }
      }
    }
    return;
  }
  if (event.type !== KeyType.Down) {
    return;
  }
  let state: ActivationControlState | undefined = undefined;
  if (controls === undefined) {
    controls = new Map<string, ActivationControlState>();
    activationStates.set(owner, controls);
  } else {
    state = controls.get(controlKey);
  }
  if (state === undefined) {
    state = { keys: new Set<number>(), timer: -1 };
    controls.set(controlKey, state);
  }
  if (state.keys.has(keyCode)) {
    scheduleActivationControlReset(owner, controlKey, state);
    event.stopPropagation();
    return;
  }
  state.keys.add(keyCode);
  scheduleActivationControlReset(owner, controlKey, state);
  event.stopPropagation();
  action();
}

/** 自绘可点击元素的系统焦点框样式：品牌色 2vp，配合键盘 Tab 走焦可见。 */
export function a11yFocusBoxStyle(): FocusBoxStyle {
  return {
    strokeWidth: LengthMetrics.vp(2),
    strokeColor: ColorMetrics.resourceColor($r('app.color.brand_solid'))
  };
}

/**
 * 公共对称热区几何工具：以控件视觉区域为中心、视觉尺寸不足目标值时向四周借空白扩展，
 * 字体会长高时保持不小于视觉尺寸，尺寸尚未测量时退化为控件自身区域；供需要对称外扩的组件按需选用，
 * 并作为热区纯函数测试的对称扩展基准。
 */
export function a11yCenteredTouchRegion(visualWidth: number, visualHeight: number,
  targetWidth: number, targetHeight: number): Rectangle {
  if (visualWidth <= 0 || visualHeight <= 0) {
    let fallback: Rectangle = { x: 0, y: 0, width: '100%', height: '100%' };
    return fallback;
  }
  let width: number = Math.max(visualWidth, targetWidth);
  let height: number = Math.max(visualHeight, targetHeight);
  let region: Rectangle = {
    x: -(width - visualWidth) / 2,
    y: -(height - visualHeight) / 2,
    width: width,
    height: height
  };
  return region;
}

/**
 * 保持控件完整宽度、仅向上下对称扩展热区：用于宽度已充足而高度受限的按钮或整行入口。
 * 尺寸尚未测量时退化为控件自身区域。
 */
export function a11yVerticalTouchRegion(visualHeight: number, targetHeight: number): Rectangle {
  if (visualHeight <= 0) {
    let fallback: Rectangle = { x: 0, y: 0, width: '100%', height: '100%' };
    return fallback;
  }
  let height: number = Math.max(visualHeight, targetHeight);
  let region: Rectangle = {
    x: 0,
    y: -(height - visualHeight) / 2,
    width: '100%',
    height: height
  };
  return region;
}

/**
 * 按各方向独立扩展热区：横向以控件为中心对称外扩，纵向可分别向上下借空间，
 * 适合紧邻其他可点击控件或卡片边缘的按钮；尺寸尚未测量时退化为控件自身区域。
 */
export function a11yExpandedTouchRegion(visualWidth: number, visualHeight: number,
  expandX: number, expandTop: number, expandBottom: number): Rectangle {
  if (visualWidth <= 0 || visualHeight <= 0) {
    let fallback: Rectangle = { x: 0, y: 0, width: '100%', height: '100%' };
    return fallback;
  }
  let horizontal: number = Math.max(0, expandX);
  let top: number = Math.max(0, expandTop);
  let bottom: number = Math.max(0, expandBottom);
  let region: Rectangle = {
    x: -horizontal,
    y: -top,
    width: visualWidth + horizontal * 2,
    height: visualHeight + top + bottom
  };
  return region;
}

interface PendingFocusRequest {
  timer: number
  action: () => void
}

// 按组件实例隔离待执行焦点请求：同组件新请求覆盖旧请求，不同组件互不取消
const pendingFocusRequests: Map<Object, PendingFocusRequest> = new Map<Object, PendingFocusRequest>();

/** 取消某组件尚未执行的焦点请求/延迟回调。 */
export function cancelFocusRequests(owner: Object): void {
  let pending: PendingFocusRequest | undefined = pendingFocusRequests.get(owner);
  if (pending !== undefined) {
    clearTimeout(pending.timer);
    pendingFocusRequests.delete(owner);
  }
}

/** 布局刷新后执行回调（按组件实例管理，后一次请求覆盖前一次；组件销毁时可取消）。 */
export function runAfterLayout(owner: Object, action: () => void, delayMs: number = 60): void {
  cancelFocusRequests(owner);
  let request: PendingFocusRequest = { timer: -1, action: action };
  request.timer = setTimeout(() => {
    let current: PendingFocusRequest | undefined = pendingFocusRequests.get(owner);
    if (current !== request) {
      return;
    }
    pendingFocusRequests.delete(owner);
    // 延迟布局回调（含直接焦点请求）执行前释放本组件挂起的确认键状态，避免焦点转移后吞键
    clearActivationOwnerState(owner);
    action();
  }, delayMs);
  pendingFocusRequests.set(owner, request);
}

/** 延迟到布局刷新后再请求焦点，避免目标节点尚未因删除/切换渲染；同组件新请求覆盖旧请求。 */
export function requestFocusAfterLayout(owner: Object, componentId: string, delayMs: number = 60): void {
  if (componentId.length === 0) {
    return;
  }
  runAfterLayout(owner, (): void => {
    requestFocusForAccessibility(componentId);
  }, delayMs);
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
