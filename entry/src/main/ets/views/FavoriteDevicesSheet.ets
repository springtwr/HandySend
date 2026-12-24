/**
 * FavoriteDevicesSheet.ets — 收藏设备面板内容组件
 *
 * 由发送页以 bindSheet 半模态承载，集中展示全部收藏设备（在线 / 离线）：
 * 点击条目请求发送（在线直发、离线由发送页先定向探测）、长按进入多选批量删除、
 * PC/2in1 上鼠标右键打开条目「更多」菜单；条目右侧「更多」菜单提供重命名 / 恢复默认别名 / 删除。
 * 设备图标与徽标口径复用附近列表同一套实现，保证两处展示一致。
 */

import {
  AlertDialogV2,
  AdvancedDialogV2Button,
  CustomContentDialogV2,
  promptAction,
  uiObserver,
  window
} from '@kit.ArkUI';
import { DialogWidthKind, getDialogMaxWidthVp } from '../common/PopupLayout';
import { DesignTokens } from '../common/DesignTokens';
import { getPageMargin } from '../common/Breakpoints';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { EmptyState } from '../components/EmptyState';
import { getDeviceIconResource } from '../utils/DeviceIconUtil';
import { getStringSync, resolveTextSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  announceResource,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  clearComponentAccessibilityState
} from '../utils/AccessibilityUtil';
import { FavoriteDevice } from '../model/Types';
import { SendViewModel } from '../viewmodel/SendViewModel';
import { FavoriteDeviceItemViewModel, FavoriteDevicesViewModel } from '../viewmodel/FavoriteDevicesViewModel';

@ComponentV2
export struct FavoriteDevicesSheet {
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param sendViewModel: SendViewModel
  @Require @Param panelViewModel: FavoriteDevicesViewModel
  // 点击条目请求发送（在线直发 / 离线探测由发送页编排）
  @Event onRequestSend: (favorite: FavoriteDevice) => void = (_favorite: FavoriteDevice) => {
  }
  // 点击「更多」菜单「设备详情」请求打开详情页（由发送页先关闭面板再路由跳转）
  @Event onOpenDetails: (favorite: FavoriteDevice) => void = (_favorite: FavoriteDevice) => {
  }
  // 重命名弹窗状态
  @Local renameTargetFingerprint: string = ''
  @Local renameValue: string = ''
  @Local renameValid: boolean = false
  // 待确认删除的指纹集合（单台为一项）
  private pendingDeleteFingerprints: Array<string> = []
  private pendingDeleteSingleAlias: string = ''
  // 是否由条目「更多」菜单触发的单台删除（否则为多选批量删除）
  private pendingDeleteIsSingleMenu: boolean = false
  // 当前打开的弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // PC/2in1 右键菜单：是否打开、当前条目指纹，以及鼠标在行内的位置（vp）
  @Local contextMenuShown: boolean = false
  @Local contextMenuFingerprint: string = ''
  @Local contextMenuX: number = 0
  @Local contextMenuY: number = 0
  // 条目右侧「更多」菜单当前展开的指纹（键盘/点击/读屏统一以显隐状态打开菜单）
  @Local moreMenuFingerprint: string = ''

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    // 面板关闭时收起右键菜单状态，避免面板复用后残留
    this.contextMenuShown = false;
    this.contextMenuFingerprint = '';
    this.moreMenuFingerprint = '';
  }

  private closeActiveDialog(focusId?: string): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (focusId !== undefined) {
        requestFocusAfterLayout(this, focusId, 150);
      }
    }
  }

  // 收藏条目焦点目标：条目已不存在（如删除后或面板清空）时回退空态
  private favoriteFocusId(fingerprint: string): string {
    if (fingerprint.length > 0) {
      for (let i = 0; i < this.panelViewModel.items.length; i++) {
        if (this.panelViewModel.items[i].fingerprint === fingerprint) {
          return 'favorite_device_item_' + fingerprint;
        }
      }
    }
    return 'favorites_empty_state';
  }

  // 重命名弹窗关闭后的焦点回归目标
  private renameReturnFocusId(): string {
    return this.favoriteFocusId(this.renameTargetFingerprint);
  }

  // 删除确认取消/遮罩关闭后的焦点回归目标（取本次待删首项；已不存在回空态）
  private deleteReturnFocusId(): string {
    let fingerprint: string = this.pendingDeleteFingerprints.length > 0 ?
      this.pendingDeleteFingerprints[0] : '';
    return this.favoriteFocusId(fingerprint);
  }

  /** 条目“更多”按钮的无障碍名称，包含设备别名。 */
  private moreActionsLabel(item: FavoriteDeviceItemViewModel): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_more_actions'))
      .replace('%s', item.alias);
  }

  /** 收藏条目无障碍摘要：别名、在线状态、来源/型号徽标与探测状态。 */
  private itemAccessibilityText(item: FavoriteDeviceItemViewModel): string {
    let segments: Array<string> = [item.alias];
    segments.push(resolveTextSync(this.getUIContext(), item.isOnline ?
      $r('app.string.favorites_online') : $r('app.string.favorites_offline')));
    if (item.isMta) {
      segments.push(resolveTextSync(this.getUIContext(), $r('app.string.mta_source_badge')));
      if (item.mtaBrandBadge.length > 0) {
        segments.push(item.mtaBrandBadge);
      }
    } else if (item.deviceModel.length > 0) {
      segments.push(item.deviceModel);
    }
    if (this.panelViewModel.probingFingerprint === item.fingerprint) {
      segments.push(resolveTextSync(this.getUIContext(), $r('app.string.favorites_probing')));
    }
    return segments.join(', ');
  }

  // 解析带占位符（%s/%d）的字符串资源，用于确认弹窗消息文本
  private formatMessage(resource: Resource, placeholder: string, value: string): string {
    let raw: string = getStringSync(this.getUIContext(), resource);
    if (raw.length === 0) {
      return '';
    }
    return raw.replace(placeholder, value);
  }

  // ── 重命名弹窗（B 类 CustomContentDialogV2，非空白校验、确认禁用） ──

  private openRenameDialog(item: FavoriteDeviceItemViewModel): void {
    this.renameTargetFingerprint = item.fingerprint;
    this.renameValue = item.alias;
    this.renameValid = item.alias.trim().length > 0;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.renameDialog();
      },
      onDidDisappear: (): void => {
        if (this.activeDialogId >= 0) {
          this.activeDialogId = -1;
          requestFocusAfterLayout(this, this.renameReturnFocusId(), 150);
        }
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.activeDialogId = id;
      })
      .catch(() => {
      });
  }

  @Builder
  renameDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.favorites_rename_title'),
      contentBuilder: () => {
        this.renameContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_cancel'),
          action: () => {
            this.closeActiveDialog(this.renameReturnFocusId());
          }
        }),
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_confirm'),
          enabled: this.renameValid,
          action: () => {
            if (this.renameValid) {
              this.panelViewModel.renameFavorite(this.renameTargetFingerprint, this.renameValue);
              announceResource(this.getUIContext(),
                $r('app.string.a11y_device_renamed', this.renameValue.trim()));
            }
            this.closeActiveDialog(this.renameReturnFocusId());
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.STANDARD, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  @Builder
  renameContent() {
    Column({ space: DesignTokens.space.sm }) {
      TextInput({ placeholder: $r('app.string.favorites_rename_placeholder'), text: this.renameValue })
        .borderRadius(DesignTokens.radius.max)
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .defaultFocus(true)
        .accessibilityText($r('app.string.favorites_rename_title'))
        .onChange((value: string) => {
          this.renameValue = value;
          // 联动确认按钮可用性：空白（或仅空白字符）时禁用确认
          this.renameValid = value.trim().length > 0;
        })
    }
    .width('100%')
  }

  // ── 删除二次确认（A 类 AlertDialogV2） ──

  private openDeleteConfirm(fingerprints: Array<string>, singleAlias: string, isSingleMenu: boolean): void {
    this.pendingDeleteFingerprints = fingerprints;
    this.pendingDeleteSingleAlias = singleAlias;
    this.pendingDeleteIsSingleMenu = isSingleMenu;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.deleteConfirmDialog();
      },
      onDidDisappear: (): void => {
        if (this.activeDialogId >= 0) {
          this.activeDialogId = -1;
          requestFocusAfterLayout(this, this.deleteReturnFocusId(), 150);
        }
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.activeDialogId = id;
      })
      .catch(() => {
      });
  }

  private deleteConfirmMessage(): string {
    if (this.pendingDeleteIsSingleMenu && this.pendingDeleteSingleAlias.length > 0) {
      return this.formatMessage($r('app.string.favorites_delete_confirm_single'), '%s',
        this.pendingDeleteSingleAlias);
    }
    return this.formatMessage($r('app.string.favorites_delete_confirm_batch'), '%d',
      String(this.pendingDeleteFingerprints.length));
  }

  private confirmDelete(): void {
    let firstRemovedIndex: number = -1;
    for (let i = 0; i < this.panelViewModel.items.length; i++) {
      if (this.pendingDeleteFingerprints.indexOf(this.panelViewModel.items[i].fingerprint) >= 0) {
        firstRemovedIndex = i;
        break;
      }
    }
    if (this.pendingDeleteIsSingleMenu) {
      if (this.pendingDeleteFingerprints.length > 0) {
        this.panelViewModel.removeOne(this.pendingDeleteFingerprints[0]);
      }
    } else {
      this.panelViewModel.removeSelected();
    }
    announceResource(this.getUIContext(), $r('app.string.a11y_favorites_removed'));
    let remaining: Array<FavoriteDeviceItemViewModel> = this.panelViewModel.items;
    if (remaining.length === 0) {
      requestFocusAfterLayout(this, 'favorites_empty_state', 150);
    } else {
      let targetIndex: number = firstRemovedIndex >= 0 ? Math.min(firstRemovedIndex, remaining.length - 1) : 0;
      requestFocusAfterLayout(this, 'favorite_device_item_' + remaining[targetIndex].fingerprint, 150);
    }
    this.pendingDeleteFingerprints = [];
    this.pendingDeleteSingleAlias = '';
    this.pendingDeleteIsSingleMenu = false;
  }

  @Builder
  deleteConfirmDialog() {
    AlertDialogV2({
      primaryTitle: $r('app.string.favorites_delete_confirm_title'),
      content: this.deleteConfirmMessage(),
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_cancel'),
        action: () => {
          this.closeActiveDialog(this.deleteReturnFocusId());
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.dialog_confirm'),
        action: () => {
          // 确认删除由 confirmDelete 统一安排剩余条目/空态焦点，避免与弹窗关闭重复
          this.closeActiveDialog();
          this.confirmDelete();
        }
      })
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  // 由顶部操作条触发的批量删除（勾选项集合）
  private openBatchDeleteConfirm(): void {
    let fingerprints: Array<string> = [];
    for (let i = 0; i < this.panelViewModel.items.length; i++) {
      if (this.panelViewModel.items[i].selected) {
        fingerprints.push(this.panelViewModel.items[i].fingerprint);
      }
    }
    if (fingerprints.length === 0) {
      return;
    }
    this.openDeleteConfirm(fingerprints, '', false);
  }

  // ── 条目「更多」菜单 ──

  @Builder
  itemMenu(item: FavoriteDeviceItemViewModel) {
    Menu() {
      MenuItem({ content: $r('app.string.favorites_details') })
        .onClick(() => {
          this.onOpenDetails(item.item);
        })
      MenuItem({ content: $r('app.string.favorites_rename') })
        .onClick(() => {
          this.openRenameDialog(item);
        })
      MenuItem({ content: $r('app.string.favorites_restore_default') })
        .enabled(this.panelViewModel.canRestoreDefaultAlias(item.fingerprint))
        .onClick(() => {
          this.panelViewModel.restoreDefaultAlias(item.fingerprint);
          announceResource(this.getUIContext(), $r('app.string.a11y_default_alias_restored'));
        })
      // 广播名不可得时紧随其后说明原因（该项不可点）
      if (!this.panelViewModel.canRestoreDefaultAlias(item.fingerprint)) {
        MenuItem({ content: $r('app.string.favorites_restore_default_unavailable') })
          .enabled(false)
      }
      MenuItem({ content: $r('app.string.favorites_delete') })
        .onClick(() => {
          this.openDeleteConfirm([item.fingerprint], item.alias, true);
        })
    }
  }

  // ── 顶部操作条（多选模式） ──

  @Builder
  selectionBar() {
    Row({ space: DesignTokens.space.md }) {
      Button($r('app.string.multi_select_cancel'))
        .type(ButtonType.Normal)
        .constraintSize({
          minHeight: DesignTokens.size.thumbSm,
          minWidth: DesignTokens.size.thumbSm
        })
        .labelStyle({ maxLines: 2 })
        .accessibilityText($r('app.string.multi_select_cancel'))
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_primary'))
        .backgroundColor(Color.Transparent)
        .borderRadius(0)
        .padding({
          left: DesignTokens.space.xxs,
          right: DesignTokens.space.xxs,
          top: DesignTokens.space.xxs,
          bottom: DesignTokens.space.xxs
        })
        .onClick(() => {
          this.panelViewModel.exitSelection();
          announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_exited'));
          requestFocusAfterLayout(this, this.panelViewModel.hasFavorites ?
            'favorites_selection_enter' : 'favorites_empty_state');
        })
        .id('favorites_selection_cancel')

      Blank()

      Button(this.panelViewModel.allSelected ?
        $r('app.string.multi_select_deselect_all') : $r('app.string.multi_select_all'))
        .type(ButtonType.Normal)
        .constraintSize({
          minHeight: DesignTokens.size.thumbSm,
          minWidth: DesignTokens.size.thumbSm
        })
        .labelStyle({ maxLines: 2 })
        .accessibilityText(this.panelViewModel.allSelected ?
          $r('app.string.multi_select_deselect_all') : $r('app.string.multi_select_all'))
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.brand_text'))
        .backgroundColor(Color.Transparent)
        .borderRadius(0)
        .padding({
          left: DesignTokens.space.xxs,
          right: DesignTokens.space.xxs,
          top: DesignTokens.space.xxs,
          bottom: DesignTokens.space.xxs
        })
        .onClick(() => {
          this.panelViewModel.toggleSelectAll();
          announceResource(this.getUIContext(),
            $r('app.string.multi_select_count', this.panelViewModel.selectedCount));
        })
        .id('favorites_selection_all')

      Button($r('app.string.multi_select_delete_count', this.panelViewModel.selectedCount))
        .type(ButtonType.Normal)
        .constraintSize({
          minHeight: DesignTokens.size.thumbSm,
          minWidth: DesignTokens.size.thumbSm
        })
        .labelStyle({ maxLines: 2 })
        .accessibilityText($r('app.string.multi_select_delete_count', this.panelViewModel.selectedCount))
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor(this.panelViewModel.selectedCount > 0 ? $r('app.color.danger_text') :
          $r('app.color.text_tertiary'))
        .backgroundColor(Color.Transparent)
        .borderRadius(0)
        .padding({
          left: DesignTokens.space.xxs,
          right: DesignTokens.space.xxs,
          top: DesignTokens.space.xxs,
          bottom: DesignTokens.space.xxs
        })
        .enabled(this.panelViewModel.selectedCount > 0)
        .onClick(() => {
          this.openBatchDeleteConfirm();
        })
        .id('favorites_selection_delete')
    }
    .width('100%')
    .padding({
      left: DesignTokens.space.md,
      right: DesignTokens.space.md
    })
    .alignItems(VerticalAlign.Center)
  }

  // ── 条目渲染 ──

  // 状态徽标统一样式（在线 / 离线 / 型号共用，保证样式与 DesignToken 一致）
  @Builder
  badge(text: ResourceStr, textColor: ResourceColor, bgColor: ResourceColor) {
    Text(text)
      .fontSize(DesignTokens.regularFont.bodyS)
      .fontColor(textColor)
      .backgroundColor(bgColor)
      .padding({
        left: DesignTokens.space.tiny,
        right: DesignTokens.space.tiny,
        top: DesignTokens.space.mini,
        bottom: DesignTokens.space.mini
      })
      .borderRadius(DesignTokens.radius.sm)
  }

  /** 行内“更多”按钮当前是否渲染并可聚焦（多选态或探测当前条目时隐藏）。 */
  private hasFocusableRowChild(item: FavoriteDeviceItemViewModel): boolean {
    return !this.panelViewModel.selectionMode &&
      this.panelViewModel.probingFingerprint !== item.fingerprint;
  }

  @Builder
  favoriteItem(item: FavoriteDeviceItemViewModel) {
    Row({ space: DesignTokens.space.sm }) {
      // 多选模式下展示复选框；点击交由整行处理（指示器不拦截触摸，避免双次切换）
      if (this.panelViewModel.selectionMode) {
        Checkbox()
          .select(item.selected)
          .shape(CheckBoxShape.ROUNDED_SQUARE)
          .margin(0)
          .hitTestBehavior(HitTestMode.None)
          .focusable(false)
          .id('favorite_device_checkbox_' + item.fingerprint)
      }

      if (item.isMta) {
        // MTA 收藏：对端手机品牌彩色图标（与附近列表一致）
        Image(item.mtaBrandIcon)
          .width(DesignTokens.size.iconLg)
          .height(DesignTokens.size.iconLg)
          .accessibilityLevel('no')
      } else {
        Image(getDeviceIconResource(item.deviceType))
          .width(DesignTokens.size.iconLg)
          .height(DesignTokens.size.iconLg)
          .fillColor($r('app.color.text_primary'))
          .accessibilityLevel('no')
      }

      Column() {
        Text(item.alias)
          .fontSize(DesignTokens.regularFont.subtitleM)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Row({ space: DesignTokens.space.tiny }) {
          this.badge(item.isOnline ? $r('app.string.favorites_online') : $r('app.string.favorites_offline'),
            item.isOnline ? $r('app.color.success_text') : $r('app.color.text_secondary'),
            item.isOnline ? $r('app.color.success_bg') : $r('app.color.bg_inset'))
          if (item.isMta) {
            // 与附近列表同口径：来源徽标 + 品牌徽标（品牌未知回退固定文案）
            this.badge($r('app.string.mta_source_badge'), $r('app.color.brand_text'),
              $r('app.color.brand_soft_bg'))
            this.badge(item.mtaBrandBadge, $r('app.color.brand_text'), $r('app.color.brand_soft_bg'))
          } else if (item.deviceModel.length > 0) {
            this.badge(item.deviceModel, $r('app.color.brand_text'), $r('app.color.brand_soft_bg'))
          }
        }
        .margin({ top: DesignTokens.space.tiny })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.panelViewModel.probingFingerprint === item.fingerprint) {
        // 离线定向探测进行中：行级反馈替代右侧操作图标
        Row({ space: DesignTokens.space.xxs }) {
          LoadingProgress()
            .width(DesignTokens.size.iconSm)
            .height(DesignTokens.size.iconSm)
            .color($r('app.color.brand_solid'))
            .accessibilityLevel('no')
          Text($r('app.string.favorites_probing'))
            .fontSize(DesignTokens.regularFont.bodyS)
            .fontColor($r('app.color.text_secondary'))
        }
      } else if (!this.panelViewModel.selectionMode) {
        SymbolGlyph($r('sys.symbol.ellipsis_circle'))
          .fontSize(DesignTokens.size.iconSm)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('app.color.text_secondary')])
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText(this.moreActionsLabel(item))
          .accessibilityLevel('yes')
          .margin({ left: DesignTokens.space.xxs })
          .responseRegion({
            x: -8,
            y: -8,
            width: 48,
            height: 48
          })
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'favorite_device_more_' + item.fingerprint, (): void => {
              this.moreMenuFingerprint = item.fingerprint;
            });
          })
          .onClick(() => {
            this.moreMenuFingerprint = item.fingerprint;
          })
          .focusable(true)
          .bindMenu(this.moreMenuFingerprint === item.fingerprint, this.itemMenu(item), {
            onDisappear: () => {
              if (this.moreMenuFingerprint === item.fingerprint) {
                this.moreMenuFingerprint = '';
              }
            }
          })
          .id('favorite_device_more')
      }
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .backgroundColor($r('app.color.bg_inset'))
    .borderRadius(DesignTokens.radius.md)
    .alignItems(VerticalAlign.Center)
    // 多选态由复选框子组件提供 checked 状态；非多选态无复选框，不显式设置 checked 语义
    .accessibilityGroup(true, {
      stateControllerId: 'favorite_device_checkbox_' + item.fingerprint
    })
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .accessibilityText(this.itemAccessibilityText(item))
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'favorite_device_item_' + item.fingerprint, (): void => {
        if (this.panelViewModel.selectionMode) {
          this.panelViewModel.toggleSelect(item.fingerprint);
          announceResource(this.getUIContext(),
            $r('app.string.multi_select_count', this.panelViewModel.selectedCount));
        } else if (this.panelViewModel.probingFingerprint.length === 0) {
          this.onRequestSend(item.item);
        }
      }, !this.hasFocusableRowChild(item));
    })
    .onClick(() => {
      if (this.panelViewModel.selectionMode) {
        this.panelViewModel.toggleSelect(item.fingerprint);
        announceResource(this.getUIContext(),
          $r('app.string.multi_select_count', this.panelViewModel.selectedCount));
      } else if (this.panelViewModel.probingFingerprint.length === 0) {
        this.onRequestSend(item.item);
      }
    })
    .focusable(true)
    .tabStop(this.hasFocusableRowChild(item))
    .gesture(LongPressGesture().onAction(() => {
      if (!this.panelViewModel.selectionMode) {
        this.contextMenuShown = false;
        this.panelViewModel.enterSelection(item.fingerprint);
        announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_entered'));
      }
    }))
    // PC/2in1：鼠标右键打开行内「更多」菜单，与右侧更多入口共用同一份菜单；
    // 多选模式下不响应右键（与右侧入口一致）
    .onMouse((event: MouseEvent) => {
      if (event.button === MouseButton.Right && event.action === MouseAction.Release &&
        !this.panelViewModel.selectionMode) {
        this.contextMenuX = event.x;
        this.contextMenuY = event.y;
        this.contextMenuFingerprint = item.fingerprint;
        this.contextMenuShown = true;
      }
    })
    .bindContextMenu(this.contextMenuShown && this.contextMenuFingerprint === item.fingerprint,
      this.itemMenu(item), {
        anchorPosition: { x: this.contextMenuX, y: this.contextMenuY },
        aboutToDisappear: (): void => {
          if (this.contextMenuFingerprint === item.fingerprint) {
            this.contextMenuShown = false;
            this.contextMenuFingerprint = '';
          }
        }
      })
    .id('favorite_device_item_' + item.fingerprint)
  }

  /** 非多选态顶部入口：显式“多选”按钮，避免仅依赖长按/右键。 */
  @Builder
  selectionEntryBar() {
    Row() {
      Blank()
      Button($r('app.string.a11y_multi_select_enter'))
        .type(ButtonType.Normal)
        .constraintSize({
          minHeight: DesignTokens.size.thumbSm,
          minWidth: DesignTokens.size.thumbSm
        })
        .labelStyle({ maxLines: 2 })
        .accessibilityText($r('app.string.a11y_multi_select_enter'))
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.brand_text'))
        .backgroundColor(Color.Transparent)
        .borderRadius(0)
        .padding({
          left: DesignTokens.space.md,
          right: DesignTokens.space.md,
          top: DesignTokens.space.xxs,
          bottom: DesignTokens.space.xxs
        })
        .onClick(() => {
          this.panelViewModel.enterSelection('');
          announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_entered'));
          requestFocusAfterLayout(this, 'favorites_selection_all');
        })
        .id('favorites_selection_enter')
    }
    .width('100%')
    .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Column() {
      if (this.panelViewModel.selectionMode) {
        this.selectionBar()
      } else if (this.panelViewModel.hasFavorites) {
        this.selectionEntryBar()
      }

      if (this.panelViewModel.hasFavorites) {
        List() {
          Repeat(this.panelViewModel.items)
            .each((ri: RepeatItem<FavoriteDeviceItemViewModel>) => {
              ListItem() {
                this.favoriteItem(ri.item)
              }
              // 卡片纵向间距与附近列表 gutter（space.inner）口径一致
              .margin({ bottom: DesignTokens.space.inner })
            })
            .key((item: FavoriteDeviceItemViewModel) => item.fingerprint)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(getPageScrollBarState())
        .padding({
          left: getPageMargin(this.breakpointInfo.widthBreakpoint),
          right: getPageMargin(this.breakpointInfo.widthBreakpoint),
          bottom: DesignTokens.space.md
        })
      } else {
        EmptyState({
          mainText: $r('app.string.favorites_empty_title'),
          fillHeight: true,
          focusId: 'favorites_empty_state'
        })
      }
    }
    .width('100%')
    .height('100%')
    .padding({ top: DesignTokens.space.sm })
  }
}
