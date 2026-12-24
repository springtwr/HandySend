/**
 * PortalSiteCard.ets — 远程传输站点卡片。
 *
 * 三行信息：站点名称、特性徽标、站点地址；左侧为名称首字色块。
 * 点击请求打开站点（页面确认后交给系统浏览器），长按或鼠标右键弹出编辑/删除菜单。
 */

import { LengthMetrics } from '@kit.ArkUI';
import { DesignTokens } from '../common/DesignTokens';
import { getStringSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../utils/AccessibilityUtil';
import {
  PortalSite,
  PORTAL_BADGE_LARGE_FILE,
  PORTAL_BADGE_LOGIN,
  PORTAL_BADGE_NO_LOGIN,
  PORTAL_BADGE_P2P,
  PORTAL_BADGE_TEMPORARY
} from '../model/PortalSite';

/** 徽标文案。 */
function badgeText(key: string): ResourceStr {
  if (key === PORTAL_BADGE_NO_LOGIN) {
    return $r('app.string.portal_badge_no_login');
  }
  if (key === PORTAL_BADGE_LOGIN) {
    return $r('app.string.portal_badge_login');
  }
  if (key === PORTAL_BADGE_P2P) {
    return $r('app.string.portal_badge_p2p');
  }
  if (key === PORTAL_BADGE_LARGE_FILE) {
    return $r('app.string.portal_badge_large_file');
  }
  if (key === PORTAL_BADGE_TEMPORARY) {
    return $r('app.string.portal_badge_temporary');
  }
  return key;
}

/** 徽标颜色：无需登录用绿，登录要求用橙，点对点用品牌蓝，大文件用主文字色，临时有效用次要文字色。 */
function badgeColor(key: string): Resource {
  if (key === PORTAL_BADGE_NO_LOGIN) {
    return $r('app.color.success_text');
  }
  if (key === PORTAL_BADGE_LOGIN) {
    return $r('app.color.warning_text');
  }
  if (key === PORTAL_BADGE_P2P) {
    return $r('app.color.brand_text');
  }
  if (key === PORTAL_BADGE_LARGE_FILE) {
    return $r('app.color.text_primary');
  }
  return $r('app.color.text_tertiary');
}

/** 徽标浅底：按特性取对应语义浅底，大文件与临时有效共用中性内嵌底。 */
function badgeBgColor(key: string): Resource {
  if (key === PORTAL_BADGE_NO_LOGIN) {
    return $r('app.color.success_bg');
  }
  if (key === PORTAL_BADGE_LOGIN) {
    return $r('app.color.warning_bg');
  }
  if (key === PORTAL_BADGE_P2P) {
    return $r('app.color.brand_soft_bg');
  }
  return $r('app.color.bg_inset');
}

/** 名称首字：取第一个字符作为色块文字。 */
function siteInitial(name: string): string {
  return name.length > 0 ? name.substring(0, 1).toUpperCase() : '?';
}

/** 地址展示：去掉协议前缀，缩短占用宽度。 */
function displayUrl(url: string): string {
  if (url.startsWith('https://')) {
    return url.substring(8);
  }
  if (url.startsWith('http://')) {
    return url.substring(7);
  }
  return url;
}

@ComponentV2
export struct PortalSiteCard {
  @Require @Param site: PortalSite;
  @Event onOpen: (site: PortalSite) => void = (_site: PortalSite): void => {
  };
  @Event onEdit: (site: PortalSite) => void = (_site: PortalSite): void => {
  };
  @Event onDelete: (site: PortalSite) => void = (_site: PortalSite): void => {
  }
  // “更多”菜单显隐：点击、读屏与键盘确认键统一走该状态打开菜单
  @Local moreMenuShown: boolean = false;

  /** 站点“更多”按钮的无障碍名称，包含站点名。 */
  private siteActionsLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_site_actions'))
      .replace('%s', this.site.name);
  }

  /**
   * 站点操作菜单：编辑与删除。
   * 参数为触发方式（触摸长按 / 鼠标右键），菜单内容不区分触发方式。
   */
  @Builder
  cardMenu(_responseType: ResponseType) {
    Menu() {
      MenuItem({ content: $r('app.string.portal_edit') })
        .accessibilityText($r('app.string.portal_edit'))
        .onClick((): void => {
          this.onEdit(this.site);
        })
      MenuItem({ content: $r('app.string.portal_delete_confirm') })
        .accessibilityText($r('app.string.portal_delete_confirm'))
        .onClick((): void => {
          this.onDelete(this.site);
        })
    }
  }

  /** 纯图标“更多”按钮的菜单入口：与长按/右键复用同一菜单内容。 */
  @Builder
  siteMoreMenu() {
    this.cardMenu(ResponseType.LongPress)
  }

  /** 本地图标：预设站点随包携带，用户站点回退首字母。 */
  @Builder
  iconImage(icon: Resource) {
    Image(icon)
      .accessibilityLevel('no')
      .width(DesignTokens.size.iconLg)
      .height(DesignTokens.size.iconLg)
      .borderRadius(DesignTokens.radius.md)
      .objectFit(ImageFit.Contain)
      .backgroundColor($r('app.color.card_background'))
      .border({
        width: DesignTokens.component.borderSlim,
        color: $r('app.color.border_light')
      })
  }

  @Builder
  badges() {
    // 窄屏或长英文文案下允许换行，避免多个徽标横向溢出卡片
    Flex({
      wrap: FlexWrap.Wrap,
      space: {
        main: LengthMetrics.vp(DesignTokens.space.tiny),
        cross: LengthMetrics.vp(DesignTokens.space.xxs)
      }
    }) {
      ForEach(this.site.badges, (badge: string) => {
        Text(badgeText(badge))
          .fontSize(DesignTokens.regularFont.captionM)
          .fontColor(badgeColor(badge))
          .backgroundColor(badgeBgColor(badge))
          .padding({
            left: DesignTokens.space.tiny,
            right: DesignTokens.space.tiny,
            top: DesignTokens.space.mini,
            bottom: DesignTokens.space.mini
          })
          .borderRadius(DesignTokens.radius.sm)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }, (badge: string) => badge)
    }
    .width('100%')
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    // 卡片打开入口与“更多”菜单按钮动作不同，需保留独立焦点
    // eslint-disable-next-line @correctness/accessibility-focus-redundancy-check
    Row({ space: DesignTokens.space.sm }) {
      if (this.site.id === 'airportal') {
        this.iconImage($r('app.media.ic_portal_airportal'))
      } else if (this.site.id === 'upfile') {
        this.iconImage($r('app.media.ic_portal_upfile'))
      } else if (this.site.id === 'sendwang') {
        this.iconImage($r('app.media.ic_portal_sendwang'))
      } else if (this.site.id === 'pairdrop') {
        this.iconImage($r('app.media.ic_portal_pairdrop'))
      } else if (this.site.id === 'webnote') {
        this.iconImage($r('app.media.ic_portal_webnote'))
      } else {
        Stack() {
          Text(siteInitial(this.site.name))
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.brand_text'))
            .accessibilityLevel('no')
        }
        .width(DesignTokens.size.iconLg)
        .height(DesignTokens.size.iconLg)
        .borderRadius(DesignTokens.radius.md)
        .backgroundColor($r('app.color.card_background'))
        .border({
          width: DesignTokens.component.borderSlim,
          color: $r('app.color.border_light')
        })
      }

      Column({ space: DesignTokens.space.xxs }) {
        Text(this.site.name)
          .fontSize(DesignTokens.regularFont.bodyL)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        this.badges()

        Text(displayUrl(this.site.url))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_tertiary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .justifyContent(FlexAlign.Center)

      // 纯图标“更多”按钮：为读屏/键盘/鼠标提供编辑与删除菜单入口，保留卡片长按与右键
      SymbolGlyph($r('sys.symbol.ellipsis_circle'))
        .fontSize(DesignTokens.size.iconSm)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([$r('app.color.text_secondary')])
        .margin({ left: DesignTokens.space.xxs })
        .responseRegion({
          x: -12,
          y: -12,
          width: 48,
          height: 48
        })
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'portal_site_more_btn', (): void => {
            this.moreMenuShown = true;
          });
        })
        .onClick((): void => {
          this.moreMenuShown = true;
        })
        .focusable(true)
        .bindMenu(this.moreMenuShown, this.siteMoreMenu, {
          onDisappear: (): void => {
            this.moreMenuShown = false;
          }
        })
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityText(this.siteActionsLabel())
        .accessibilityLevel('yes')
        .id('portal_site_more_btn')
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({
      width: DesignTokens.component.borderSlim,
      color: $r('app.color.border_light')
    })
    .alignItems(VerticalAlign.Center)
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'portal_site_card_' + this.site.id, (): void => {
        this.onOpen(this.site);
      }, false);
    })
    .onClick((): void => {
      this.onOpen(this.site);
    })
    .focusable(true)
    .tabStop(true)
    // 长按（触摸）与鼠标右键共用同一菜单：
    // ResponseType.LongPress 不响应鼠标长按，PC 上需由右键触发
    .bindContextMenuWithResponse(this.cardMenu)
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .id('portal_site_card_' + this.site.id)
  }
}
