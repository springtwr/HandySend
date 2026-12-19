/**
 * AppTheme.ets — ArkUI 系统组件应用级主题映射
 *
 * ThemeControl.setDefaultTheme 仅作用于读取 ArkUI 主题 token 的系统组件
 * （Toggle / Checkbox / Radio / Slider / TextInput / Button / 系统弹窗等）；
 * HDS 组件（HdsTabs / HdsSideMenu / HdsNavigation 等）不在其范围内，需按组件能力单独设色。
 * 各 token 引用 app.color 资源，深浅色随 dark 资源目录自动切换，不在此处重复维护色值；
 * 由于引用 Resource 不会触发品牌色到派生 token 的自动映射，蓝色高亮相关派生 token 需一并显式映射。
 */
import { CustomColors, CustomTheme } from '@kit.ArkUI';

class AppColors implements CustomColors {
  // 品牌与高亮派生 token
  brand: ResourceColor = $r('app.color.brand_solid');
  onPrimary: ResourceColor = $r('app.color.text_on_color');
  backgroundEmphasize: ResourceColor = $r('app.color.brand_solid');
  compBackgroundEmphasize: ResourceColor = $r('app.color.brand_solid');
  compEmphasizeSecondary: ResourceColor = $r('app.color.brand_soft_bg');
  compEmphasizeTertiary: ResourceColor = $r('app.color.brand_soft_bg');
  interactiveFocus: ResourceColor = $r('app.color.brand_solid');
  interactiveActive: ResourceColor = $r('app.color.brand_solid');
  interactiveSelect: ResourceColor = $r('app.color.brand_soft_bg');

  // 文本与图标
  fontPrimary: ResourceColor = $r('app.color.text_primary');
  fontSecondary: ResourceColor = $r('app.color.text_secondary');
  fontTertiary: ResourceColor = $r('app.color.text_tertiary');
  fontEmphasize: ResourceColor = $r('app.color.brand_text');
  fontOnPrimary: ResourceColor = $r('app.color.text_on_color');
  iconPrimary: ResourceColor = $r('app.color.text_primary');
  iconSecondary: ResourceColor = $r('app.color.text_secondary');
  iconTertiary: ResourceColor = $r('app.color.text_tertiary');
  iconEmphasize: ResourceColor = $r('app.color.brand_text');
  iconOnPrimary: ResourceColor = $r('app.color.text_on_color');

  // 语义色：官方 warning（红橙）对应本应用危险色，alert（橙）对应警告色，confirm（绿）对应成功色
  warning: ResourceColor = $r('app.color.danger_solid');
  alert: ResourceColor = $r('app.color.warning_text');
  confirm: ResourceColor = $r('app.color.success_text');
}

class AppTheme implements CustomTheme {
  colors: CustomColors = new AppColors();
}

export const APP_THEME: CustomTheme = new AppTheme();
