/**
 * WidescreenSideBar.ets — 宽屏侧边栏面板
 *
 * 宽屏（平板横屏 / 折叠屏展开 / PC）主界面常驻侧边栏的内容：「发送 / 任务 / 设置」三项
 * 一级导航菜单，其中「任务」项在有活跃会话时显示数字角标。
 * 侧边栏不再重复绘制应用图标与应用名（PC/2in1 下由系统窗口标题栏承载应用名）。
 * 组件自身不设宽度，宽度由父容器（根 Stack 中的侧边栏覆盖层）决定；不承载业务逻辑。
 */

import {
  HdsSideMenu,
  HdsSideMenuBadgeParam,
  HdsSideMenuMainItem,
  HdsSideMenuMainItemParam
} from '@kit.UIDesignKit';
import { SymbolGlyphModifier } from '@kit.ArkUI';

@ComponentV2
export struct WidescreenSideBar {
  // 当前选中导航项索引：由主页面按当前页签下传，选中态始终以主页面为准
  @Require @Param selectedIndex: number
  // 活跃会话数：驱动「任务」项角标，为 0 时不显示角标
  @Param activeTransferCount: number = 0
  // 导航项点击回调：由主页面执行页签切换与子页面栈回退
  @Event onSelect: (index: number) => void = (_index: number) => {
  }
  // 参与渲染的菜单项集合（角标变化时就地刷新，见 syncTransferBadge）
  @Local private menuItems: Array<HdsSideMenuMainItem> = []
  // 「任务」菜单项引用：角标刷新时定点更新，不重建整个菜单项集合
  private transferItem: HdsSideMenuMainItem | undefined = undefined
  // HdsSideMenu 挂载时会以当前选中项回调一次 action 与 $selectedIndex（非用户操作），
  // 须延后到挂载回调结束后才接受选择；当前用 0ms 定时器实现，依赖回调先于该定时器触发，
  // 若 HdsSideMenu 回调时机变化需重新确认；组件销毁时清理定时器
  private selectReady: boolean = false
  private selectReadyTimer: number = -1

  aboutToAppear(): void {
    this.selectReady = false;
    this.menuItems = this.createMenuItems();
    this.selectReadyTimer = setTimeout((): void => {
      this.selectReadyTimer = -1;
      this.selectReady = true;
    }, 0);
  }

  aboutToDisappear(): void {
    if (this.selectReadyTimer >= 0) {
      clearTimeout(this.selectReadyTimer);
      this.selectReadyTimer = -1;
    }
  }

  /** 活跃会话数变化时刷新「任务」项角标（无需切换页面）。 */
  @Monitor('activeTransferCount')
  onActiveTransferCountChanged(): void {
    this.syncTransferBadge();
  }

  /**
   * 构建三项导航菜单项，顺序与内容区页签索引一致（0 发送 / 1 任务 / 2 设置）。
   * 文案复用既有页签资源；图标采用系统符号（可着色修饰符）承载，
   * 菜单组件据此随选中 / 未选中态为图标着色，与文案选中态一致。
   */
  private createMenuItems(): Array<HdsSideMenuMainItem> {
    let sendParam: HdsSideMenuMainItemParam = {
      itemId: 'widescreen_nav_send',
      label: $r('app.string.tab_send'),
      symbol: new SymbolGlyphModifier($r('sys.symbol.paperplane_fill')),
      action: (): void => {
        this.handleItemAction(0);
      }
    };
    let transferParam: HdsSideMenuMainItemParam = {
      itemId: 'widescreen_nav_transfer',
      label: $r('app.string.tab_transfer_center'),
      symbol: new SymbolGlyphModifier($r('sys.symbol.arrow_left_arrow_right')),
      action: (): void => {
        this.handleItemAction(1);
      }
    };
    // 角标随初始活跃会话数下发；数量为 0 时该组件不显示角标
    let transferBadge: HdsSideMenuBadgeParam = { count: this.activeTransferCount };
    transferParam.badge = transferBadge;
    let transferItem: HdsSideMenuMainItem = new HdsSideMenuMainItem(transferParam);
    this.transferItem = transferItem;
    let settingsParam: HdsSideMenuMainItemParam = {
      itemId: 'widescreen_nav_settings',
      label: $r('app.string.tab_settings'),
      symbol: new SymbolGlyphModifier($r('sys.symbol.gearshape_fill')),
      action: (): void => {
        this.handleItemAction(2);
      }
    };
    return [
      new HdsSideMenuMainItem(sendParam),
      transferItem,
      new HdsSideMenuMainItem(settingsParam)
    ];
  }

  /**
   * 菜单项点击动作：选中项变化由 $selectedIndex 处理，点击当前已选模块需由 item.action 触发，
   * 以便子页面内点击当前模块时回到该模块根页面；点击其它模块交由 $selectedIndex 更换选中项。
   * HdsSideMenu 挂载阶段也会对当前选中项回调 action 与 $selectedIndex，由 selectReady 过滤。
   */
  private handleItemAction(index: number): void {
    if (!this.selectReady || this.selectedIndex !== index) {
      return;
    }
    this.onSelect(index);
  }

  /**
   * 刷新「任务」项角标：沿用菜单项自带的角标更新能力就地更新（不重建集合，避免选中态抖动）。
   * 角标数量口径由菜单组件自带：0 不显示、1 显示圆点、大于 99 显示「99+」。
   */
  private syncTransferBadge(): void {
    if (this.transferItem === undefined) {
      return;
    }
    let badge: HdsSideMenuBadgeParam = { count: this.activeTransferCount };
    this.transferItem.updateBadge(badge);
  }

  build() {
    Column() {
      HdsSideMenu({
        items: this.menuItems,
        selectedIndex: this.selectedIndex,
        $selectedIndex: (index: number): void => {
          // 忽略挂载阶段回调与同索引回传（点击当前项由 action 处理，避免重复回调）
          if (!this.selectReady || index === this.selectedIndex) {
            return;
          }
          this.onSelect(index);
        }
      })
        .width('100%')
        .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
