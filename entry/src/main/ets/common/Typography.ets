/**
 * Typography.ets — 响应式字号分档与 token 定义
 *
 * 按设备类型与窗口实际尺寸划分显示档：手机、平板档（10 寸左右平板及中等窗口）、
 * 大屏档（超大平板与 13 寸+ 笔记本/2in1 宽窗）；再按页面内容密度分密集档与常规档。
 * 纯逻辑与响应式 token 类不依赖系统服务，可纳入设备端纯函数测试。
 */

export enum TypographyTier {
  PHONE = 0,
  TABLET = 1,
  LARGE = 2
}

export enum TypographyDensity {
  DENSE = 0,
  REGULAR = 1
}

export interface FontTokenValues {
  displayS: number
  iconInline: number
  iconXs: number
  titleM: number
  titleS: number
  subtitleL: number
  subtitleM: number
  subtitleS: number
  bodyL: number
  bodyM: number
  bodyS: number
  captionM: number
}

// 平板档与手机档的窗口短边下限（与宽度断点 md 边界一致）
export const TYPOGRAPHY_TABLET_MIN_SHORT_SIDE_VP: number = 600;
// 大屏档的窗口短边下限（与宽度断点 lg 边界一致，用于区分 10 寸平板与 13 寸+ 大屏）
export const TYPOGRAPHY_LARGE_MIN_SHORT_SIDE_VP: number = 840;
// 2in1 自由窗口按窗口宽度分档：lg 及以上为大屏档，md 为平板档
export const TYPOGRAPHY_LARGE_MIN_2IN1_WIDTH_VP: number = 840;

/** 按设备类型与窗口尺寸（vp）解析显示档；数据缺失或未知设备回退手机档。 */
export function resolveTypographyTier(deviceType: string, windowWidthVp: number,
  windowHeightVp: number): TypographyTier {
  if (deviceType === 'phone') {
    return TypographyTier.PHONE;
  }
  if (!(windowWidthVp > 0) || !(windowHeightVp > 0) ||
    !Number.isFinite(windowWidthVp) || !Number.isFinite(windowHeightVp)) {
    return TypographyTier.PHONE;
  }
  if (deviceType === '2in1') {
    if (windowWidthVp >= TYPOGRAPHY_LARGE_MIN_2IN1_WIDTH_VP) {
      return TypographyTier.LARGE;
    }
    if (windowWidthVp >= TYPOGRAPHY_TABLET_MIN_SHORT_SIDE_VP) {
      return TypographyTier.TABLET;
    }
    return TypographyTier.PHONE;
  }
  if (deviceType === 'tablet') {
    let shortSideVp: number = Math.min(windowWidthVp, windowHeightVp);
    if (shortSideVp >= TYPOGRAPHY_LARGE_MIN_SHORT_SIDE_VP) {
      return TypographyTier.LARGE;
    }
    if (shortSideVp >= TYPOGRAPHY_TABLET_MIN_SHORT_SIDE_VP) {
      return TypographyTier.TABLET;
    }
    return TypographyTier.PHONE;
  }
  return TypographyTier.PHONE;
}

/** 密集档基础字号：标题随显示档递增，正文/辅助/说明逐档递增，图标与展示字形保持固定。 */
function denseTokensForTier(tier: TypographyTier): FontTokenValues {
  if (tier === TypographyTier.TABLET) {
    let tabletTokens: FontTokenValues = {
      displayS: 36,
      iconInline: 20,
      iconXs: 12,
      titleM: 25,
      titleS: 21,
      subtitleL: 20,
      subtitleM: 18,
      subtitleS: 16,
      bodyL: 18,
      bodyM: 16,
      bodyS: 14,
      captionM: 12
    };
    return tabletTokens;
  }
  if (tier === TypographyTier.LARGE) {
    let largeTokens: FontTokenValues = {
      displayS: 36,
      iconInline: 20,
      iconXs: 12,
      titleM: 26,
      titleS: 22,
      subtitleL: 21,
      subtitleM: 19,
      subtitleS: 17,
      bodyL: 19,
      bodyM: 17,
      bodyS: 15,
      captionM: 13
    };
    return largeTokens;
  }
  let phoneTokens: FontTokenValues = {
    displayS: 36,
    iconInline: 20,
    iconXs: 12,
    titleM: 24,
    titleS: 20,
    subtitleL: 19,
    subtitleM: 17,
    subtitleS: 15,
    bodyL: 17,
    bodyM: 15,
    bodyS: 13,
    captionM: 11
  };
  return phoneTokens;
}

/**
 * 计算指定显示档与页面密度档的完整字号 token 集合：
 * 手机档常规与密集同档（较原始基准正文/辅助/说明 +1fp）；平板与大屏常规档在密集档基础上 7 个文本 token 各 +1fp。
 */
export function fontTokensFor(tier: TypographyTier, density: TypographyDensity): FontTokenValues {
  let tokens: FontTokenValues = denseTokensForTier(tier);
  if (density === TypographyDensity.REGULAR && tier !== TypographyTier.PHONE) {
    tokens.subtitleL += 1;
    tokens.subtitleM += 1;
    tokens.subtitleS += 1;
    tokens.bodyL += 1;
    tokens.bodyM += 1;
    tokens.bodyS += 1;
    tokens.captionM += 1;
  }
  return tokens;
}

/**
 * 多行按钮标签样式：在 labelStyle 内显式指定字号与 Medium 字重，避免 Button 默认 label 字体（16fp）
 * 覆盖业务字号 token；最大两行供系统大字体或窄宽按钮换行。
 */
export function buttonLabelStyle(fontSize: number): LabelStyle {
  let style: LabelStyle = {
    maxLines: 2,
    font: {
      size: fontSize,
      weight: FontWeight.Medium,
      style: FontStyle.Normal,
      family: 'HarmonyOS Sans'
    }
  };
  return style;
}

/**
 * 空态链接文字字号：手机档较基准辅助字号小 1fp，缓解长链接地址在末尾折行；
 * 平板与大屏保持基准字号。
 */
export function emptyStateLinkFontSize(baseSize: number, tier: TypographyTier): number {
  return tier === TypographyTier.PHONE ? baseSize - 1 : baseSize;
}

/** 响应式字号 token 容器：@Trace 字段变化驱动读取该 token 的组件刷新。 */
@ObservedV2
export class ResponsiveFontTokens {
  @Trace displayS: number = 36
  @Trace iconInline: number = 20
  @Trace iconXs: number = 12
  @Trace titleM: number = 24
  @Trace titleS: number = 20
  @Trace subtitleL: number = 19
  @Trace subtitleM: number = 17
  @Trace subtitleS: number = 15
  @Trace bodyL: number = 17
  @Trace bodyM: number = 15
  @Trace bodyS: number = 13
  @Trace captionM: number = 11

  constructor(density: TypographyDensity) {
    this.apply(fontTokensFor(TypographyTier.PHONE, density));
  }

  /** 写入一组字号 token；仅在显示档切换时调用。 */
  apply(values: FontTokenValues): void {
    this.displayS = values.displayS;
    this.iconInline = values.iconInline;
    this.iconXs = values.iconXs;
    this.titleM = values.titleM;
    this.titleS = values.titleS;
    this.subtitleL = values.subtitleL;
    this.subtitleM = values.subtitleM;
    this.subtitleS = values.subtitleS;
    this.bodyL = values.bodyL;
    this.bodyM = values.bodyM;
    this.bodyS = values.bodyS;
    this.captionM = values.captionM;
  }
}
