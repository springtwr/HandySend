/**
 * PortalPage.ets — 远程传输入口页。
 *
 * 卡片列表：每个预设或用户添加的站点一张卡片，最后一张卡片为添加入口。
 * 点击卡片经确认后由系统浏览器打开站点；长按或鼠标右键卡片弹出编辑/删除菜单；标题栏菜单可恢复默认站点。
 *
 * 页面不承载下载进度与浏览内容，站点数据由 PortalSiteRepository 维护。
 */

import { uiObserver, window, promptAction, AdvancedDialogV2Button, CustomContentDialogV2 } from '@kit.ArkUI';
import { common, Want } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  HdsNavDestination,
  HdsNavigationMenuContentOptions,
  HdsNavigationMenuItemOptions,
  HdsNavDestinationTitleMode
} from '@kit.UIDesignKit';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { DesignTokens } from '../common/DesignTokens';
import { buttonLabelStyle } from '../common/Typography';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { getPageMargin, PageTitlePadding } from '../common/Breakpoints';
import { DialogWidthKind, getDialogMaxWidthVp, getSheetLayout, SheetLayout } from '../common/PopupLayout';
import {
  getSubPageContentMaxWidth,
  getSubPageSidebarInsetVp,
  getSubPageTitlePaddingVp,
  isWidescreenSideBarActive
} from '../common/PageLayout';
import { PortalViewModel } from '../viewmodel/PortalViewModel';
import {
  PortalSite,
  PORTAL_BADGE_LARGE_FILE,
  PORTAL_BADGE_LOGIN,
  PORTAL_BADGE_P2P,
  PORTAL_BADGE_TEMPORARY
} from '../model/PortalSite';
import { PortalSiteCard } from '../views/PortalSiteCard';
import { getAppContext } from '../service/repository/AppCore';
import { acceptPortalRisk, isPortalRiskAccepted } from '../service/repository/PortalSiteRepository';
import { getStringSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  announceForAccessibility,
  announceResource,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../utils/AccessibilityUtil';

@ComponentV2
export struct PortalPage {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：宽屏侧边栏右侧列内容居中偏移与标题栏对齐用
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Local private viewModel: PortalViewModel = new PortalViewModel();
  @Local private isNavigatingBack: boolean = false;
  @Local private showSheet: boolean = false;
  // 当前半模态内容：add 添加站点，edit 编辑站点，help 使用说明
  @Local private sheetType: string = 'add';
  // 半模态关闭后焦点回归的触发节点 id
  @Local private sheetReturnFocusId: string = 'portal_add_card';
  @Local private editingSiteId: string = '';
  @Local private inputName: string = '';
  @Local private inputUrl: string = '';
  @Local private inputNeedLogin: boolean = false;
  @Local private inputLargeFile: boolean = false;
  @Local private inputTemporary: boolean = false;
  @Local private inputP2p: boolean = false;
  @Local private errorText: string = '';
  private pathStack: NavPathStack = new NavPathStack();
  private scroller: Scroller = new Scroller();
  private riskDialogId: number = -1;

  aboutToAppear(): void {
    this.viewModel.load();
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    this.viewModel.unload();
    this.closeRiskDialog();
  }

  /** 首次进入：强制确认第三方站点风险；不可点击外部关闭，返回键视为不同意并退出。 */
  private openRiskDialog(): void {
    let options: promptAction.CustomDialogOptions = {
      builder: (): void => {
        this.riskDialog()
      },
      alignment: DialogAlignment.Center,
      autoCancel: false,
      onWillDismiss: (action: DismissDialogAction): void => {
        action.dismiss();
        this.pathStack.pop();
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(options)
      .then((id: number): void => {
        this.riskDialogId = id;
      })
      .catch((_e: Error): void => {
        // 弹窗打开失败不阻塞页面，避免用户无法进入功能
      });
  }

  private closeRiskDialog(): void {
    if (this.riskDialogId < 0) {
      return;
    }
    try {
      this.getUIContext().getPromptAction().closeCustomDialog(this.riskDialogId);
    } catch (_e) {
    }
    this.riskDialogId = -1;
  }

  private acceptRisk(): void {
    acceptPortalRisk();
    this.closeRiskDialog();
  }

  private declineRisk(): void {
    this.closeRiskDialog();
    this.pathStack.pop();
  }

  onBackPress(): boolean {
    if (this.isNavigatingBack) {
      return true;
    }
    this.isNavigatingBack = true;
    this.pathStack.pop();
    return true;
  }

  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowSize.width,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  // 内容最大宽度：仅宽屏侧边栏右侧列限宽，其余形态全宽
  private getContentMaxWidth(): Length {
    return getSubPageContentMaxWidth(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
  }

  // 宽屏侧边栏形态下内容列左侧让出的侧边栏宽度
  private getSidebarInsetVp(): number {
    return getSubPageSidebarInsetVp(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType);
  }

  // 标题栏左右内边距：触摸贴边、指针跟随内容居中偏移
  private getTitlePadding(): PageTitlePadding {
    return getSubPageTitlePaddingVp(this.breakpointInfo.widthBreakpoint,
      this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType, this.windowSize.width);
  }

  private toast(message: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 1500 });
      announceResource(this.getUIContext(), message);
    } catch (_e) {
      // 提示展示失败不影响主流程
    }
  }

  /** 标题栏菜单：使用说明（右上角常驻）与恢复默认（溢出菜单）。 */
  private buildTitleMenu(): HdsNavigationMenuContentOptions {
    let helpItem: HdsNavigationMenuItemOptions = {
      content: {
        icon: $r('sys.symbol.questionmark_circle'),
        label: $r('app.string.portal_help'),
        action: (): void => {
          this.sheetType = 'help';
          this.sheetReturnFocusId = 'portal_add_card';
          this.showSheet = true;
        }
      }
    };
    let restore: HdsNavigationMenuItemOptions = {
      content: {
        icon: $r('sys.symbol.arrow_clockwise'),
        label: $r('app.string.portal_restore_default'),
        action: (): void => {
          this.confirmRestore();
        }
      }
    };
    return { value: [helpItem, restore], maxCount: 2 };
  }

  /** 删除确认：预设删除后记入忽略列表，日常使用不复活，恢复默认才回来。 */
  private confirmDelete(site: PortalSite): void {
    let message: string = getStringSync(this.getUIContext(), $r('app.string.portal_delete_message'))
      .replace('%s', site.name);
    this.getUIContext().getPromptAction().showDialog({
      title: $r('app.string.portal_delete_title'),
      message: message,
      buttons: [
        {
          text: $r('app.string.portal_cancel'),
          color: $r('app.color.text_secondary')
        },
        {
          text: $r('app.string.portal_delete_confirm'),
          color: $r('app.color.danger_text')
        }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse): void => {
      if (result.index === 1) {
        this.viewModel.remove(site.id);
        this.toast($r('app.string.portal_removed'));
      }
    }).catch((_e: Error): void => {
    });
  }

  /** 恢复默认确认：会重新读取内置站点配置并复活已删除的预设，保留用户站点。 */
  private confirmRestore(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: $r('app.string.portal_restore_title'),
      message: $r('app.string.portal_restore_message'),
      buttons: [
        {
          text: $r('app.string.portal_cancel'),
          color: $r('app.color.text_secondary')
        },
        {
          text: $r('app.string.portal_restore_default'),
          color: $r('app.color.brand_text')
        }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse): void => {
      if (result.index === 1) {
        this.restoreDefaults();
      }
    }).catch((_e: Error): void => {
    });
  }

  private restoreDefaults(): void {
    let ok: boolean = this.viewModel.restoreDefaults();
    this.toast(ok ? $r('app.string.portal_restore_success') : $r('app.string.portal_restore_failed'));
  }

  /** 打开前确认；确认后交给系统浏览器，应用不承载网页内容。 */
  private openSite(site: PortalSite): void {
    let template: string = getStringSync(this.getUIContext(),
      $r('app.string.portal_open_confirm_message'));
    let message: string = template.replace('%s', site.name).replace('%s', site.url);
    this.getUIContext().getPromptAction().showDialog({
      title: $r('app.string.portal_open_confirm_title'),
      message: message,
      buttons: [
        {
          text: $r('app.string.portal_cancel'),
          color: $r('app.color.text_secondary')
        },
        {
          text: $r('app.string.portal_open_confirm_action'),
          color: $r('app.color.brand_text')
        }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse): void => {
      if (result.index === 1) {
        this.launchBrowser(site.url);
      }
    }).catch((_e: Error): void => {
    });
  }

  /** 交给系统浏览器打开站点地址。 */
  private launchBrowser(url: string): void {
    let context: common.UIAbilityContext | undefined = getAppContext();
    if (context === undefined) {
      this.toast($r('app.string.portal_open_failed'));
      return;
    }
    let want: Want = {
      action: 'ohos.want.action.viewData',
      uri: url
    };
    context.startAbility(want).catch((_e: Error): void => {
      this.toast($r('app.string.portal_open_failed'));
    });
  }

  private resetAddForm(): void {
    this.inputName = '';
    this.inputUrl = '';
    this.inputNeedLogin = false;
    this.inputLargeFile = false;
    this.inputTemporary = false;
    this.inputP2p = false;
    this.editingSiteId = '';
    this.errorText = '';
  }

  /** 长按或右键卡片菜单「编辑」：打开编辑表单，预填当前站点。 */
  private openEdit(site: PortalSite): void {
    this.sheetType = 'edit';
    this.editingSiteId = site.id;
    this.inputName = site.name;
    this.inputUrl = site.url;
    this.inputNeedLogin = site.badges.indexOf(PORTAL_BADGE_LOGIN) >= 0;
    this.inputLargeFile = site.badges.indexOf(PORTAL_BADGE_LARGE_FILE) >= 0;
    this.inputTemporary = site.badges.indexOf(PORTAL_BADGE_TEMPORARY) >= 0;
    this.inputP2p = site.badges.indexOf(PORTAL_BADGE_P2P) >= 0;
    this.errorText = '';
    this.sheetReturnFocusId = 'portal_site_card_' + site.id;
    this.showSheet = true;
  }

  private submitForm(): void {
    let result: string;
    if (this.sheetType === 'edit') {
      result = this.viewModel.update(this.editingSiteId, this.inputName, this.inputUrl,
        this.inputNeedLogin, this.inputLargeFile, this.inputP2p, this.inputTemporary);
    } else {
      result = this.viewModel.add(this.inputName, this.inputUrl,
        this.inputNeedLogin, this.inputLargeFile, this.inputP2p, this.inputTemporary);
    }
    if (result.length === 0) {
      this.showSheet = false;
      this.resetAddForm();
      this.toast($r('app.string.portal_saved'));
      return;
    }
    if (result === 'name') {
      this.errorText = getStringSync(this.getUIContext(), $r('app.string.portal_name_required'));
    } else if (result === 'url') {
      this.errorText = getStringSync(this.getUIContext(), $r('app.string.portal_invalid_url'));
    } else if (result === 'full') {
      this.errorText = getStringSync(this.getUIContext(), $r('app.string.portal_limit_reached'));
    } else if (result === 'notfound') {
      this.errorText = getStringSync(this.getUIContext(), $r('app.string.portal_site_missing'));
    } else {
      this.errorText = getStringSync(this.getUIContext(), $r('app.string.portal_duplicate_url'));
    }
    if (this.errorText.length > 0) {
      announceForAccessibility(this.errorText);
    }
  }

  /** 当前半模态标题。 */
  private sheetTitle(): ResourceStr {
    if (this.sheetType === 'help') {
      return $r('app.string.portal_help');
    }
    if (this.sheetType === 'edit') {
      return $r('app.string.portal_edit_title');
    }
    return $r('app.string.portal_add_title');
  }

  @Builder
  addCard() {
    Column({ space: DesignTokens.space.xxs }) {
      SymbolGlyph($r('sys.symbol.plus'))
        .accessibilityLevel('no')
        .fontSize(DesignTokens.size.iconSm)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([$r('app.color.brand_text')])
      Text($r('app.string.portal_add'))
        .fontSize(DesignTokens.regularFont.bodyS)
        .fontColor($r('app.color.text_secondary'))
    }
    .width('100%')
    .constraintSize({ minHeight: 96 })
    .justifyContent(FlexAlign.Center)
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({
      width: DesignTokens.component.borderSlim,
      color: $r('app.color.border_light'),
      style: BorderStyle.Dashed
    })
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .accessibilityText($r('app.string.portal_add'))
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'portal_add_card', (): void => {
        this.sheetType = 'add';
        this.resetAddForm();
        this.sheetReturnFocusId = 'portal_add_card';
        this.showSheet = true;
      });
    })
    .onClick((): void => {
      this.sheetType = 'add';
      this.resetAddForm();
      this.sheetReturnFocusId = 'portal_add_card';
      this.showSheet = true;
    })
    .focusable(true)
    .id('portal_add_card')
  }

  @Builder
  addSheet() {
    Column({ space: DesignTokens.space.md }) {
      Column({ space: DesignTokens.space.tiny }) {
        Text($r('app.string.portal_name_label'))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
        TextInput({ text: this.inputName, placeholder: $r('app.string.portal_name_placeholder') })
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .fontSize(DesignTokens.regularFont.bodyM)
          .accessibilityText($r('app.string.portal_name_label'))
          .accessibilityDescription(this.errorText)
          .defaultFocus(true)
          .accessibilityDefaultFocus(true)
          .onChange((value: string): void => {
            this.inputName = value;
            this.errorText = '';
          })
          .id('portal_name_input')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      Column({ space: DesignTokens.space.tiny }) {
        Text($r('app.string.portal_url_label'))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
        TextInput({ text: this.inputUrl, placeholder: $r('app.string.portal_url_placeholder') })
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .fontSize(DesignTokens.regularFont.bodyM)
          .accessibilityText($r('app.string.portal_url_label'))
          .accessibilityDescription(this.errorText)
          .onChange((value: string): void => {
            this.inputUrl = value;
            this.errorText = '';
          })
          .id('portal_url_input')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      Column() {
        Row() {
          Text($r('app.string.portal_need_login'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.inputNeedLogin })
            .responseRegion({
              x: -8,
              y: -14,
              width: 52,
              height: DesignTokens.size.thumbSm
            })
            .onChange((isOn: boolean): void => {
              this.inputNeedLogin = isOn;
            })
            .id('portal_need_login_toggle')
        }
        .width('100%')
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true, {
          stateControllerId: 'portal_need_login_toggle',
          actionControllerId: 'portal_need_login_toggle'
        })

        Row() {
          Text($r('app.string.portal_large_file'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.inputLargeFile })
            .responseRegion({
              x: -8,
              y: -14,
              width: 52,
              height: DesignTokens.size.thumbSm
            })
            .onChange((isOn: boolean): void => {
              this.inputLargeFile = isOn;
            })
            .id('portal_large_file_toggle')
        }
        .width('100%')
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true, {
          stateControllerId: 'portal_large_file_toggle',
          actionControllerId: 'portal_large_file_toggle'
        })

        Row() {
          Text($r('app.string.portal_badge_temporary'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.inputTemporary })
            .responseRegion({
              x: -8,
              y: -14,
              width: 52,
              height: DesignTokens.size.thumbSm
            })
            .onChange((isOn: boolean): void => {
              this.inputTemporary = isOn;
            })
            .id('portal_temporary_toggle')
        }
        .width('100%')
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true, {
          stateControllerId: 'portal_temporary_toggle',
          actionControllerId: 'portal_temporary_toggle'
        })

        Row() {
          Text($r('app.string.portal_badge_p2p'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.inputP2p })
            .responseRegion({
              x: -8,
              y: -14,
              width: 52,
              height: DesignTokens.size.thumbSm
            })
            .onChange((isOn: boolean): void => {
              this.inputP2p = isOn;
            })
            .id('portal_p2p_toggle')
        }
        .width('100%')
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true, {
          stateControllerId: 'portal_p2p_toggle',
          actionControllerId: 'portal_p2p_toggle'
        })
      }
      .width('100%')

      if (this.errorText.length > 0) {
        Text(this.errorText)
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.danger_text'))
          .width('100%')
          .id('portal_sheet_error')
      }

      Row({ space: DesignTokens.space.sm }) {
        Button($r('app.string.portal_cancel'))
          .layoutWeight(1)
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .backgroundColor($r('app.color.card_background'))
          .fontColor($r('app.color.text_primary'))
          .onClick((): void => {
            this.showSheet = false;
            this.resetAddForm();
          })
        Button($r('app.string.portal_save'))
          .layoutWeight(1)
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .onClick((): void => {
            this.submitForm();
          })
          .id('portal_save_btn')
      }
      .width('100%')
      .margin({ top: DesignTokens.space.tiny })
    }
    .width('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
    .alignItems(HorizontalAlign.Start)
  }

  /** 使用说明条目：圆点 + 正文；indent 用于徽标子项缩进，bold 用于分组标题。 */
  @Builder
  helpItem(text: ResourceStr, indent: boolean = false, bold: boolean = false) {
    Row({ space: DesignTokens.space.sm }) {
      Circle({ width: 4, height: 4 })
        .accessibilityLevel('no')
        .fill($r('app.color.brand_solid'))
        .margin({ top: bold ? 8 : 7 })
      Text(text)
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontWeight(bold ? FontWeight.Medium : FontWeight.Normal)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: indent ? DesignTokens.space.md : 0 })
    .alignItems(VerticalAlign.Top)
  }

  /** 使用说明内容：通用说明 + 徽标含义。 */
  @Builder
  helpContent() {
    Scroll() {
      Column({ space: DesignTokens.space.md }) {
        this.helpItem($r('app.string.portal_help_1'))
        this.helpItem($r('app.string.portal_help_2'))
        this.helpItem($r('app.string.portal_help_3'))
        this.helpItem($r('app.string.portal_help_4'))

        this.helpItem($r('app.string.portal_help_5'), false, true)

        Column({ space: DesignTokens.space.sm }) {
          this.helpItem($r('app.string.portal_help_5_1'), true)
          this.helpItem($r('app.string.portal_help_5_2'), true)
          this.helpItem($r('app.string.portal_help_5_3'), true)
          this.helpItem($r('app.string.portal_help_5_4'), true)
        }
        .width('100%')
      }
      .width('100%')
      .padding({
        left: DesignTokens.space.lg,
        right: DesignTokens.space.lg,
        bottom: DesignTokens.space.lg
      })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    // 不设百分比高度：配合 FIT_CONTENT 由内容决定高度；限制滚动视口高度，矮窗内容超出时可内部滚动
    .constraintSize({ maxHeight: this.sheetContentMaxHeightVp() })
    .scrollBar(getPageScrollBarState())
  }

  /** 半模态内容滚动视口最大高度（vp）：预留标题栏与系统安全区，不限制弹窗本身按内容自适应高度。 */
  private sheetContentMaxHeightVp(): number {
    if (this.windowSize.height <= 0) {
      return 560;
    }
    return Math.max(160, this.windowSize.height - 160);
  }

  @Builder
  sheetContent() {
    if (this.sheetType === 'help') {
      this.helpContent()
    } else {
      Scroll() {
        this.addSheet()
      }
      .width('100%')
      .constraintSize({ maxHeight: this.sheetContentMaxHeightVp() })
      .scrollBar(getPageScrollBarState())
      .edgeEffect(EdgeEffect.Spring)
    }
  }

  /** 首次进入的风险声明：DialogV2 承载标题与操作区，正文为说明与三条要点。 */
  @Builder
  riskDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.portal_risk_title'),
      contentBuilder: () => {
        this.riskContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.portal_risk_decline'),
          defaultFocus: true,
          action: (): void => {
            this.declineRisk();
          }
        }),
        new AdvancedDialogV2Button({
          content: $r('app.string.portal_risk_accept'),
          action: (): void => {
            this.acceptRisk();
          }
        })
      ]
    })
      // 宽屏下限制弹窗最大宽度，避免铺满过宽
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  @Builder
  riskContent() {
    Column({ space: DesignTokens.space.md }) {
      Text($r('app.string.portal_risk_intro'))
        .fontSize(DesignTokens.regularFont.subtitleM)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
        .textAlign(TextAlign.Start)

      this.riskPoint($r('app.string.portal_risk_1'))
      this.riskPoint($r('app.string.portal_risk_2'))
      this.riskPoint($r('app.string.portal_risk_3'))
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 风险要点：与明文发送风险确认弹窗同款（警告图标 + 正文左对齐）。 */
  @Builder
  riskPoint(text: Resource) {
    Row({ space: DesignTokens.space.sm }) {
      SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
        .accessibilityLevel('no')
        .fontSize(DesignTokens.font.iconInline)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([$r('app.color.warning_text')])

      Text(text)
        .fontSize(DesignTokens.regularFont.subtitleM)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }

  build() {
    HdsNavDestination() {
      Column() {
        Column() {
          List({ space: DesignTokens.space.sm, scroller: this.scroller }) {
            ForEach(this.viewModel.sites, (site: PortalSite) => {
              ListItem() {
                PortalSiteCard({
                  site: site,
                  onOpen: (target: PortalSite): void => {
                    this.openSite(target);
                  },
                  onEdit: (target: PortalSite): void => {
                    this.openEdit(target);
                  },
                  onDelete: (target: PortalSite): void => {
                    this.confirmDelete(target);
                  }
                })
              }
            }, (site: PortalSite) => site.id + '|' + site.name + '|' + site.url + '|' + site.badges.join(','))
            ListItem() {
              this.addCard()
            }
          }
          .width('100%')
          .height('100%')
          .scrollBar(getPageScrollBarState())
          .edgeEffect(EdgeEffect.Spring)
          // 列表铺满内容列并扩展到底部安全区，底部不设固定内边距，避免页面底部出现大片空白
          .padding({
            left: getPageMargin(this.breakpointInfo.widthBreakpoint),
            right: getPageMargin(this.breakpointInfo.widthBreakpoint),
            top: DesignTokens.space.md
          })
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        }
        .width('100%')
        .layoutWeight(1)
        .height('100%')
        .constraintSize({ maxWidth: this.getContentMaxWidth() })
        .backgroundColor($r('app.color.page_background'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Start)
      .alignItems(HorizontalAlign.Center)
      .padding({ left: this.getSidebarInsetVp() })
      .backgroundColor($r('app.color.page_background'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
    .titleBar(buildImmersiveTitleBar({
      title: $r('app.string.portal_title'),
      menu: this.buildTitleMenu(),
      startPaddingVp: this.getTitlePadding().start,
      endPaddingVp: this.getTitlePadding().end
    }))
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .bindSheet($$this.showSheet, this.sheetContent(), {
      // 帮助说明与站点表单均按内容自适应高度，避免固定高度在内容不足时底部留白
      height: SheetSize.FIT_CONTENT,
      width: this.sheetLayout().width,
      preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
      dragBar: true,
      showClose: true,
      title: {
        title: this.sheetTitle()
      },
      onDisappear: (): void => {
        requestFocusAfterLayout(this, this.sheetReturnFocusId, 150);
      }
    })
    .onHidden((): void => {
      // 子页面被其他详情覆盖时 NavDestination 不一定触发 aboutToDisappear，取消待执行焦点回归
      cancelFocusRequests(this);
    })
    .onBackPressed((): boolean => {
      return this.onBackPress();
    })
    .onReady((ctx: NavDestinationContext) => {
      this.pathStack = ctx.pathStack;
      if (!isPortalRiskAccepted()) {
        this.openRiskDialog();
      }
    })
  }
}

// 路由表引用：PortalPageBuilder(name, param)
@Builder
export function PortalPageBuilder(_name: string, _param: Object) {
  PortalPage()
}
