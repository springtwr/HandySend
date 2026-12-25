import { common } from '@kit.AbilityKit';

/** 取出资源对象携带的格式化参数（$r 传入的替换值），仅保留字符串/数字类型。 */
function resourceFormatArgs(res: Resource): Array<string | number> | undefined {
  let params: Object[] | undefined = res.params;
  if (params === undefined || params.length === 0) {
    return undefined;
  }
  let args: Array<string | number> = [];
  for (let i = 0; i < params.length; i++) {
    let param: Object = params[i];
    if (typeof param === 'string' || typeof param === 'number') {
      args.push(param);
    }
  }
  return args.length > 0 ? args : undefined;
}

// 资源字符串同步获取的唯一实现：null 安全（无上下文返回 ''）。
// 收敛各 View/Page/VM 中重复的 getHostContext + getStringSync 样板；
// 自动应用 $r 传入的参数或显式 args，避免带 %s/%d 的资源原样读出占位符。
export function getStringSync(uiContext: UIContext, res: Resource,
  args?: Array<string | number>): string {
  let ctx = uiContext.getHostContext();
  if (ctx === undefined) {
    return '';
  }
  try {
    let formatArgs: Array<string | number> | undefined = args !== undefined ? args : resourceFormatArgs(res);
    if (formatArgs !== undefined && formatArgs.length > 0) {
      return ctx.resourceManager.getStringSync(res.id, ...formatArgs);
    }
    return ctx.resourceManager.getStringSync(res.id);
  } catch (_e) {
    return '';
  }
}

// 解析 ResourceStr：字符串直接返回，Resource 走统一参数化读取。
export function resolveTextSync(uiContext: UIContext, value: ResourceStr): string {
  if (typeof value === 'string') {
    return value;
  }
  return getStringSync(uiContext, value);
}

// UIAbilityContext 直接版本（VM 持有 AbilityContext 而非 UIContext 时使用）。
export function getStringSyncFromContext(context: common.UIAbilityContext | undefined, res: Resource): string {
  if (context === undefined) {
    return '';
  }
  try {
    let formatArgs: Array<string | number> | undefined = resourceFormatArgs(res);
    if (formatArgs !== undefined && formatArgs.length > 0) {
      return context.resourceManager.getStringSync(res.id, ...formatArgs);
    }
    return context.resourceManager.getStringSync(res.id);
  } catch (_e) {
    return '';
  }
}
