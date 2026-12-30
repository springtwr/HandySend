/**
 * PermissionGuideRules.ets — 首次启动权限引导的纯判定规则
 *
 * 从 MainTabFloating 拆出可单测的超时恢复与隐私等待判定，避免把时序决策耦合在组件方法中。
 */

/** 超时补偿展示后真实启动准备落定：半屏尚未实际挂载时需要复位状态并重新调度 */
export function shouldResetUnmountedGuideAfterStartupResolved(sheetVisible: boolean,
  sheetMounted: boolean): boolean {
  return sheetVisible && !sheetMounted;
}

/** 隐私声明未签署时权限引导应等待隐私签署事件，不评估展示 */
export function shouldWaitForPrivacy(privacyAgreed: boolean): boolean {
  return !privacyAgreed;
}
