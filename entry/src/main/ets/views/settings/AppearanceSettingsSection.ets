import {
  ConfigurationConstant, common
} from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  DesignTokens
} from '../../common/DesignTokens';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import {
  getPageMargin
} from '../../common/Breakpoints';
import { getSheetLayout, SheetLayout, useFitContentSheetHeight } from '../../common/PopupLayout';
import { isWidescreenSideBarActive } from '../../common/PageLayout';
import {
  getLanguageDisplayName
} from '../../utils/LanguageUtil';
import {
  SettingsViewModel
} from '../../viewmodel/SettingsViewModel';
import {
  LANGUAGE_LIST, LanguageOption
} from '../../common/LanguageConstants';
import { uiObserver, window } from '@kit.ArkUI';
import { DEFAULT_THEME } from '../../model/SettingsDefaults';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { OptionHelpIcon } from '../../components/settings/OptionHelpIcon';
import {
  a11yFocusBoxStyle,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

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

// 外观设置分组（单卡片）：主题 / 语言 / 滚动隐藏页签；行间使用分隔线，选项说明收进标题后的问号气泡。

@ComponentV2
export struct AppearanceSettingsSection {
  // 系统宽度断点（随窗口尺寸变化自动刷新，半屏弹窗宽度断点化用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：弹窗宽度按窗口实际尺寸封顶
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param viewModel: SettingsViewModel
  @Local isShowLanguageSheet: boolean = false
  @Local isShowThemeSheet: boolean = false
  // overlay 关闭半屏时抑制 onDisappear 的焦点回归，避免抢走新详情页焦点
  private suppressSheetFocusReturn: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的两个半模态
  private overlayCloseCallback: () => void = (): void => {
    this.suppressSheetFocusReturn = this.isShowThemeSheet || this.isShowLanguageSheet;
    this.isShowLanguageSheet = false;
    this.isShowThemeSheet = false;
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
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

  private selectThemeOption(value: string): void {
    this.applyTheme(value);
    this.isShowThemeSheet = false;
  }

  private selectLanguageOption(value: string): void {
    this.viewModel.setLocaleValue(value);
    this.isShowLanguageSheet = false;
  }

  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowSize.width,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  // 滚动隐藏页签开关仅对底部浮动页签栏生效：宽屏侧边栏形态壳层隐藏页签栏、滚动联动直接跳过，
  // 判定口径与 MainTabFloating.useWidescreenSideBar 一致（能力缺失回退浮动页签时仍须显示）
  private shouldShowHideTabBarSetting(): boolean {
    return !isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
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
                    .fontSize(DesignTokens.regularFont.bodyM)
                    .fontColor(
                      this.viewModel.theme === item.value ? $r('app.color.brand_text') : $r('app.color.text_primary'))
                    .fontWeight(this.viewModel.theme === item.value ? FontWeight.Bold : FontWeight.Normal)
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilitySelected(this.viewModel.theme === item.value)
                .focusBox(a11yFocusBoxStyle())
                .onKeyEvent((event: KeyEvent): void => {
                  handleKeyboardActivation(event, this, 'settings_theme_option_' + item.value, (): void => {
                    this.selectThemeOption(item.value);
                  });
                })
                .onClick(() => {
                  this.selectThemeOption(item.value);
                })
                .focusable(true)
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
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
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
                    .fontSize(DesignTokens.regularFont.bodyM)
                    .fontColor(
                      this.viewModel.locale === item.value ? $r('app.color.brand_text') : $r('app.color.text_primary'))
                    .fontWeight(this.viewModel.locale === item.value ? FontWeight.Bold : FontWeight.Normal)
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
                .constraintSize({ minHeight: DesignTokens.size.thumbSm })
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilitySelected(this.viewModel.locale === item.value)
                .focusBox(a11yFocusBoxStyle())
                .onKeyEvent((event: KeyEvent): void => {
                  handleKeyboardActivation(event, this, 'settings_language_option_' + item.value, (): void => {
                    this.selectLanguageOption(item.value);
                  });
                })
                .onClick(() => {
                  this.selectLanguageOption(item.value);
                })
                .focusable(true)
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
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
  }

  build() {
    Column() {
      // 卡片（标题由设置分组统一渲染）
      Column() {
        // 主题模式入口（半屏弹窗三选一）
        Row() {
          Text($r('app.string.theme_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row() {
            Text(this.getThemeLabel())
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.End)
              .layoutWeight(1)
              .margin({ right: DesignTokens.space.xxs })
            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.size.iconMd)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_secondary')])
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_theme_entry', (): void => {
            this.isShowThemeSheet = true;
          });
        })
        .onClick(() => {
          this.isShowThemeSheet = true;
        })
        .focusable(true)
        .id('settings_theme_entry')
        .bindSheet($$this.isShowThemeSheet, this.themeSheetBuilder(), {
          // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 避免内容少时弹层过矮
          height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
            SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
          width: this.sheetLayout().width,
          preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.theme_label'),
            subtitle: ''
          },
          showClose: true,
          onDisappear: (): void => {
            if (this.suppressSheetFocusReturn) {
              this.suppressSheetFocusReturn = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_theme_entry', 150);
          }
        })

        Divider().color($r('app.color.border_light'))

        // 语言选择入口（半屏弹窗）
        Row() {
          Text($r('app.string.language_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row() {
            Text(getLanguageDisplayName(this.viewModel.locale))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.End)
              .layoutWeight(1)
              .margin({ right: DesignTokens.space.xxs })
            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.size.iconMd)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_secondary')])
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_language_entry', (): void => {
            this.isShowLanguageSheet = true;
          });
        })
        .onClick(() => {
          this.isShowLanguageSheet = true;
        })
        .focusable(true)
        .id('settings_language_entry')
        .bindSheet($$this.isShowLanguageSheet, this.languageSheetBuilder(), {
          height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
            SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
          width: this.sheetLayout().width,
          preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.language_title'),
            subtitle: ''
          },
          showClose: true,
          keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_SCROLL,
          onDisappear: (): void => {
            if (this.suppressSheetFocusReturn) {
              this.suppressSheetFocusReturn = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_language_entry', 150);
          }
        })

        if (this.shouldShowHideTabBarSetting()) {
          Divider().color($r('app.color.border_light'))

          // 滚动时隐藏页签开关；开关行由分组承载标签/状态，帮助图标需保留独立焦点，属有意嵌套操作
          // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
          Row() {
            Row({ space: DesignTokens.space.xxs }) {
              Text($r('app.string.hide_tab_bar_on_scroll_label'))
                .fontSize(DesignTokens.regularFont.bodyM)
                .fontColor($r('app.color.text_primary'))

              OptionHelpIcon({ text: $r('app.string.hide_tab_bar_on_scroll_desc') })
            }
            .layoutWeight(1)
            .alignItems(VerticalAlign.Center)

            Toggle({ type: ToggleType.Switch, isOn: this.viewModel.hideTabBarOnScroll })
              .responseRegion({
                x: -8,
                y: -14,
                width: 52,
                height: DesignTokens.size.thumbSm
              })
              .onChange((isOn: boolean) => {
                this.viewModel.setHideTabBarOnScrollEnabled(isOn);
              })
              .id('settings_hide_tab_bar_toggle')
          }
          .width('100%')
          .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true, {
            stateControllerId: 'settings_hide_tab_bar_toggle',
            actionControllerId: 'settings_hide_tab_bar_toggle'
          })
        }
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .borderRadius(DesignTokens.radius.lg)
      .backgroundColor($r('app.color.card_background'))
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
  }
}
