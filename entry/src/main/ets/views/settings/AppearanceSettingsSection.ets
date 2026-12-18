import {
  ConfigurationConstant, common
} from '@kit.AbilityKit';
import {
  DesignTokens
} from '../../common/DesignTokens';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import {
  getSheetWidth, isWideWidth
} from '../../common/Breakpoints';
import {
  getLanguageDisplayName
} from '../../utils/LanguageUtil';
import {
  SettingsViewModel
} from '../../viewmodel/SettingsViewModel';
import {
  LANGUAGE_LIST, LanguageOption
} from '../../common/LanguageConstants';
import { uiObserver } from '@kit.ArkUI';
import { DEFAULT_THEME } from '../../model/SettingsDefaults';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';

interface ThemeOption {
  value: string
  label: Resource
}

// 主题模式选项：顺序即弹窗列表顺序，跟随系统为默认项，排在最前
const THEME_OPTIONS: Array<ThemeOption> = [
  { value: 'system', label: $r('app.string.theme_system') },
  { value: 'light', label: $r('app.string.theme_light') },
  { value: 'dark', label: $r('app.string.theme_dark') }
];

// 外观设置分组（主题/语言/滚动隐藏页签，从 SettingsContent 拆出）。
@ComponentV2
export struct AppearanceSettingsSection {
  // 系统宽度断点（随窗口尺寸变化自动刷新，半屏弹窗宽度断点化用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Require @Param viewModel: SettingsViewModel
  @Local isShowLanguageSheet: boolean = false
  @Local isShowThemeSheet: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的两个半模态
  private overlayCloseCallback: () => void = (): void => {
    this.isShowLanguageSheet = false;
    this.isShowThemeSheet = false;
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
  }

  aboutToDisappear(): void {
    unsubscribeOverlayClose(this.overlayCloseCallback);
  }

  // 当前主题的显示名
  private getThemeLabel(): ResourceStr {
    for (let i = 0; i < THEME_OPTIONS.length; i++) {
      if (THEME_OPTIONS[i].value === this.viewModel.theme) {
        return THEME_OPTIONS[i].label;
      }
    }
    // 回退项由默认值常量驱动（常量未登记时取首项，即默认选项所在位置）
    for (let i = 0; i < THEME_OPTIONS.length; i++) {
      if (THEME_OPTIONS[i].value === DEFAULT_THEME) {
        return THEME_OPTIONS[i].label;
      }
    }
    return THEME_OPTIONS[0].label;
  }

  // 切换主题：仅在新值与当前值不同时生效，避免初始化回灌时重复调用系统 API
  private applyTheme(next: string): void {
    if (next === this.viewModel.theme) {
      return;
    }
    this.viewModel.setThemeMode(next);
    try {
      let context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (next === 'light') {
        context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
      } else if (next === 'dark') {
        context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      } else {
        context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
      }
    } catch (_e) {
    }
  }

  // 主题半屏弹窗：系统标题 + 卡片列表，选中项仅文字高亮
  @Builder
  themeSheetBuilder(): void {
    Column() {
      // 卡片容器：列表项 + Divider 分隔线
      Column() {
        List({ space: 0 }) {
          ForEach(THEME_OPTIONS, (item: ThemeOption, index: number) => {
            ListItem() {
              Column() {
                Row() {
                  Text(item.label)
                    .fontSize(DesignTokens.font.bodyM)
                    .fontColor(
                      this.viewModel.theme === item.value ? $r('app.color.accent_blue') : $r('app.color.text_primary'))
                    .fontWeight(this.viewModel.theme === item.value ? FontWeight.Bold : FontWeight.Normal)
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({
                  left: DesignTokens.space.lg,
                  right: DesignTokens.space.lg,
                  top: DesignTokens.space.md,
                  bottom: DesignTokens.space.md
                })
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .alignItems(VerticalAlign.Center)
                .onClick(() => {
                  this.applyTheme(item.value);
                  this.isShowThemeSheet = false;
                })
                .id('settings_theme_option')

                if (index < THEME_OPTIONS.length - 1) {
                  Divider().color($r('app.color.border_light'))
                }
              }
              .width('100%')
            }
          }, (item: ThemeOption) => item.value)
        }
        .width('100%')
        .scrollBar(getPageScrollBarState())
      }
      .width('100%')
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
    .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md, bottom: DesignTokens.space.lg })
  }

  // 语言半屏弹窗：系统标题 + 卡片列表，选中项仅文字高亮
  @Builder
  languageSheetBuilder(): void {
    Column() {
      // 卡片容器：列表项 + Divider 分隔线（还原 LanguagePage 卡片风格）
      Column() {
        List({ space: 0 }) {
          ForEach(LANGUAGE_LIST, (item: LanguageOption, index: number) => {
            ListItem() {
              Column() {
                Row() {
                  Text(item.label)
                    .fontSize(DesignTokens.font.bodyM)
                    .fontColor(
                      this.viewModel.locale === item.value ? $r('app.color.accent_blue') : $r('app.color.text_primary'))
                    .fontWeight(this.viewModel.locale === item.value ? FontWeight.Bold : FontWeight.Normal)
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({
                  left: DesignTokens.space.lg,
                  right: DesignTokens.space.lg,
                  top: DesignTokens.space.md,
                  bottom: DesignTokens.space.md
                })
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .alignItems(VerticalAlign.Center)
                .onClick(() => {
                  this.viewModel.setLocaleValue(item.value);
                  this.isShowLanguageSheet = false;
                })
                .id('settings_language_option')

                if (index < LANGUAGE_LIST.length - 1) {
                  Divider().color($r('app.color.border_light'))
                }
              }
              .width('100%')
            }
          }, (item: LanguageOption) => item.value)
        }
        .width('100%')
        .scrollBar(getPageScrollBarState())
      }
      .width('100%')
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
    .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md, bottom: DesignTokens.space.lg })
  }

  build() {
    Column() {
      // 卡片（标题由设置分组统一渲染）
      Column() {
        // 主题模式入口（半屏弹窗三选一）
        Row() {
          Text($r('app.string.theme_label'))
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row() {
            Text(this.getThemeLabel())
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.End)
              .layoutWeight(1)
              .margin({ right: DesignTokens.space.xxs })
            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .fontSize(DesignTokens.font.subtitleL)
              .fontColor([$r('app.color.text_secondary')])
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
        }
        .width('100%')
        .padding({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.isShowThemeSheet = true;
        })
        .id('settings_theme_entry')
        .bindSheet($$this.isShowThemeSheet, this.themeSheetBuilder(), {
          height: SheetSize.MEDIUM,
          width: getSheetWidth(this.breakpointInfo.widthBreakpoint),
          // 宽屏（lg/xl）以居中弹窗呈现，窄屏保持底部弹窗（与手机行为一致）
          preferType: isWideWidth(this.breakpointInfo.widthBreakpoint) ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.theme_label'),
            subtitle: ''
          },
          showClose: true
        })

        // 语言选择入口（半屏弹窗）
        Row() {
          Text($r('app.string.language_label'))
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row() {
            Text(getLanguageDisplayName(this.viewModel.locale))
              .fontSize(DesignTokens.font.bodyM)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.End)
              .layoutWeight(1)
              .margin({ right: DesignTokens.space.xxs })
            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .fontSize(DesignTokens.font.subtitleL)
              .fontColor([$r('app.color.text_secondary')])
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
        }
        .width('100%')
        .padding({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.isShowLanguageSheet = true;
        })
        .id('settings_language_entry')
        .bindSheet($$this.isShowLanguageSheet, this.languageSheetBuilder(), {
          height: SheetSize.MEDIUM,
          width: getSheetWidth(this.breakpointInfo.widthBreakpoint),
          // 宽屏（lg/xl）以居中弹窗呈现，窄屏保持底部弹窗（与手机行为一致）
          preferType: isWideWidth(this.breakpointInfo.widthBreakpoint) ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.language_title'),
            subtitle: ''
          },
          showClose: true,
          keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_SCROLL
        })

        // 滚动时隐藏页签开关
        Row() {
          Text($r('app.string.hide_tab_bar_on_scroll_label'))
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: this.viewModel.hideTabBarOnScroll })
            .onChange((isOn: boolean) => {
              this.viewModel.setHideTabBarOnScrollEnabled(isOn);
            })
            .id('settings_hide_tab_bar_toggle')
        }
        .width('100%')
        .padding({ top: DesignTokens.space.sm, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)

        Text($r('app.string.hide_tab_bar_on_scroll_desc'))
          .fontSize(DesignTokens.font.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .alignSelf(ItemAlign.Start)
          .margin({ bottom: DesignTokens.space.tiny })
      }
      .width('100%')
      .padding({
        left: DesignTokens.space.lg,
        right: DesignTokens.space.lg,
        top: DesignTokens.space.md,
        bottom: DesignTokens.space.md
      })
      .borderRadius(DesignTokens.radius.lg)
      .backgroundColor($r('app.color.card_background'))
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
      .margin({ top: DesignTokens.space.sm })
    }
    .width('100%')
  }
}
