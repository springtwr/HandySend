import { common } from '@kit.AbilityKit';
import {
  ComponentContent,
  CustomContentDialogV2,
  AdvancedDialogV2Button,
  promptAction,
  uiObserver,
  window
} from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  HdsNavDestination,
  HdsNavDestinationTitleMode,
  HdsNavigationMenuContentOptions,
  HdsNavigationMenuItemOptions,
  TextStyleMode
} from '@kit.UIDesignKit';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { DesignTokens } from '../common/DesignTokens';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../utils/OverlayCloseBus';
import { EmptyState } from '../components/EmptyState';
import { FileEntryMenuItems, FileEntryMenuOptions } from '../components/FileEntryActions';
import { FileEntryThumb } from '../components/FileEntryThumb';
import { getPageMargin, PageTitlePadding } from '../common/Breakpoints';
import {
  getSubPageContentMaxWidth,
  getSubPageSidebarInsetVp,
  getSubPageTitlePaddingVp
} from '../common/PageLayout';
import { DialogWidthKind, getDialogMaxWidthVp } from '../common/PopupLayout';
import { GallerySaveResult, MediaFileInfo } from '../model/Types';
import { saveMediaToGallery } from '../service/AppService';
import { ReceiveHistoryViewModel } from '../viewmodel/ReceiveHistoryViewModel';
import { ReceiveHistoryItemViewModel } from '../viewmodel/ReceiveHistoryItemViewModel';
import { copyText } from '../utils/ClipboardUtil';
import { readTextOfLocation, TEXT_READ_MAX_BYTES } from '../utils/FileTextUtil';
import { TEXT_PREVIEW_READ_MAX_BYTES } from '../utils/FilePreviewPolicy';
import { formatSizeDetailed } from '../utils/FormatUtil';
import { gallerySaveLocalPath, isGalleryImage, isSaveToGalleryCandidate } from '../utils/GallerySavePolicy';
import { buildGallerySaveDialog, GallerySaveDialogParams } from '../views/SaveToGalleryDialog';
import {
  FileOpenResult,
  isFileMissing,
  isGalleryLocation,
  normalizeFileLocation,
  openContainingFolder,
  openWithOtherApp
} from '../utils/FileLocationUtil';
import { resolveSingleLineTextAlign } from '../utils/TextAlignUtil';
import { getStringSync, resolveTextSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  announceResource,
  cancelFocusRequests,
  clearComponentAccessibilityState,
  foldAccessibilityPreviewText,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  requestFocusForAccessibility,
  runAfterLayout
} from '../utils/AccessibilityUtil';

// 无障碍摘要中的预览长度上限：避免单焦点朗读整段长文本
const A11Y_PREVIEW_MAX_CHARS: number = 80;

@ComponentV2
export struct ReceiveHistoryPage {
  // 系统宽度断点（随窗口尺寸变化自动刷新，宽屏限宽用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：宽屏侧边栏右侧列内容居中偏移与标题栏对齐用
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Local viewModel: ReceiveHistoryViewModel = new ReceiveHistoryViewModel();
  // NavDestination 返回栈（onReady 注入）
  // 列表滚动控制器：绑定到子页面容器以驱动标题栏滚动模糊
  private scroller: Scroller = new Scroller()
  // 历史删除/清空确认弹窗（A 类 CustomContentDialogV2，正文强制左对齐）状态
  @Local deleteDialogTitle: string = ''
  @Local deleteDialogMessage: string = ''
  @Local deleteDialogCheck: boolean = false
  @Local deleteDialogCheckLabel: ResourceStr = $r('app.string.history_delete_files_label')
  // 当前打开的弹窗 id（关闭时使用）
  private activeDialogId: number = -1
  // 全文弹窗关闭后焦点回归的触发条目 id（原始条目 id）
  private fullTextReturnItemId: string = ''
  // 单文件保存到相册弹窗节点（ComponentContent 方式自带 customStyle=true，避免系统背板叠加成两层弹窗）
  private galleryContentNode: ComponentContent<GallerySaveDialogParams> | null = null
  // 相册保存弹窗关闭后焦点回归的条目节点 id（打开弹窗时记录触发条目）
  private galleryReturnFocusId: string = ''
  // 新传输直达详情前的弹层收起：本页只处理自己打开的确认/全文/相册弹窗
  private overlayCloseCallback: () => void = (): void => {
    this.closeActiveDialog(false);
    // 新详情即将接焦：本页相册保存弹窗关闭后不回归焦点
    this.galleryReturnFocusId = '';
    this.closeGallerySaveDialog();
    // 新详情即将接焦：取消本页尚未执行的焦点请求，避免延迟回调抢焦点
    cancelFocusRequests(this);
  }
  // 文本消息完整内容弹窗：打开时暂存当前条目的完整文本，关闭时清空
  @Local fullTextDialogContent: string = ''
  // 全文弹窗内容不可用（文件缺失/读取失败）：弹窗内给出明确提示
  @Local fullTextDialogUnavailable: boolean = false
  // 全文弹窗内容为截断预览（超阈值时读前 128KB）：弹窗内挂截断说明
  @Local fullTextDialogTruncated: boolean = false
  // 全文弹窗内容区可用宽度（vp，由内容文本 onAreaChange 获取，用于判定单行/多行对齐）
  @Local fullTextDialogContentWidth: number = 0
  // PC/2in1 右键菜单：是否打开、当前条目 id，以及鼠标在行内的位置（vp）
  @Local contextMenuShown: boolean = false
  @Local contextMenuRowId: string = ''
  @Local contextMenuX: number = 0
  @Local contextMenuY: number = 0
  // 行右侧「更多」菜单当前展开的条目 id（键盘/点击/读屏统一以显隐状态打开菜单）
  @Local moreMenuRowId: string = ''
  // 历史列表当前首个可见条目下标：多选/删除后的焦点定位以此为基准，避免虚拟滚动下指向离屏首项
  private historyFirstVisibleIndex: number = 0
  // 确认回调（打开时暂存，确认时执行）
  private deleteConfirmCallback: (deleteFiles: boolean) => void = (_deleteFiles: boolean) => {
  }
  // 标题省略位置策略：系统 API >= 24 支持多行行中省略（末尾字符可见），
  // 低版本设备降级为行尾省略；版本能力在页面创建时确定一次。
  // 组合判断：数值判断在前短路（低版本上不调用 apiAvailable），再以 apiAvailable 确认能力可用
  private ellipsisMode: EllipsisMode = deviceInfo.sdkApiVersion >= 24 && deviceInfo.apiAvailable(24) ?
    EllipsisMode.MULTILINE_CENTER : EllipsisMode.END

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
    this.withAnimation(() => {
      this.viewModel.loadHistory();
    });
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    this.galleryReturnFocusId = '';
    this.closeGallerySaveDialog();
    unsubscribeOverlayClose(this.overlayCloseCallback);
    // 页面离开时收起右键菜单状态，避免页面复用后残留
    this.contextMenuShown = false;
    this.contextMenuRowId = '';
    this.moreMenuRowId = '';
  }

  /** 聚焦当前可见区域附近的条目；空列表回退空态。 */
  private focusVisibleHistoryItem(delayMs: number = 60): void {
    this.focusHistoryItemOrVisible('', delayMs);
  }

  /** 优先聚焦指定条目（仍存在时），否则回退当前可见条目或空态。 */
  private focusHistoryItemOrVisible(itemId: string, delayMs: number = 150): void {
    runAfterLayout(this, (): void => {
      let items: Array<ReceiveHistoryItemViewModel> = this.viewModel.historyItems;
      if (itemId.length > 0 && this.historyContainsId(items, itemId)) {
        requestFocusForAccessibility('receive_history_item_' + itemId);
        return;
      }
      if (items.length === 0) {
        requestFocusForAccessibility('receive_history_empty');
        return;
      }
      let index: number = Math.max(0, Math.min(this.historyFirstVisibleIndex, items.length - 1));
      requestFocusForAccessibility('receive_history_item_' + items[index].id);
    }, delayMs);
  }

  /** 条目主操作：多选模式切换勾选并播报已选数量；否则打开文件夹或查看文本内容。 */
  private activateHistoryItem(item: ReceiveHistoryItemViewModel): void {
    if (this.viewModel.selectionMode) {
      this.viewModel.toggleSelect(item.id);
      announceResource(this.getUIContext(), $r('app.string.multi_select_count', this.viewModel.selectedCount));
    } else if (item.isFolder) {
      this.handleOpenLocation(item);
    } else {
      this.requestFullText(item);
    }
  }

  private withAnimation(action: () => void): void {
    this.getUIContext()
      .animateTo({ duration: DesignTokens.animation.durationNormal, curve: Curve.FastOutSlowIn }, () => {
        action();
      });
  }

  /**
   * 标题栏结束端入口：文字型「多选」直接显示，清空历史入口以图标资源引用传入、档位留空（组件默认档位），
   * 尺寸与返回箭头相当；无历史时返回空菜单，标题栏结束端不占位。
   * 返回箭头由组件承载，保持系统默认尺寸。
   */
  private buildTitleMenu(): HdsNavigationMenuContentOptions {
    if (this.viewModel.historyItems.length === 0) {
      return { value: [] };
    }
    let selectItem: HdsNavigationMenuItemOptions = {
      content: {
        label: getStringSync(this.getUIContext(), $r('app.string.a11y_multi_select_enter')),
        type: TextStyleMode.NORMAL,
        action: () => {
          this.viewModel.enterSelection('');
          announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_entered'));
          this.focusVisibleHistoryItem();
        }
      }
    };
    let clearItem: HdsNavigationMenuItemOptions = {
      content: {
        icon: $r('sys.symbol.trash'),
        label: $r('app.string.clear_history'),
        action: () => {
          let countMsg: string = this.formatHistoryMessage($r('app.string.history_clear_message_count'),
            '%d', String(this.viewModel.historyItems.length));
          this.showHistoryDeleteConfirmDialog(
            $r('app.string.history_clear_title'),
            countMsg,
            (deleteFiles: boolean) => {
              this.withAnimation(() => {
                this.viewModel.clearAllHistory(deleteFiles);
              });
            });
        }
      }
    };
    let items: Array<HdsNavigationMenuItemOptions> = [selectItem, clearItem];
    // maxCount 预留自动「更多」槽位，使当前两项均直接显示
    return { value: items, maxCount: items.length + 1 };
  }

  /** 多选标题文案：未选择 / 已选择 n 项。 */
  private selectionTitleText(): string {
    let count: number = this.viewModel.selectedCount;
    if (count <= 0) {
      return getStringSync(this.getUIContext(), $r('app.string.multi_select_none'));
    }
    return getStringSync(this.getUIContext(), $r('app.string.multi_select_count'))
      .replace('%d', String(count));
  }

  /**
   * 多选标题栏菜单：文字型首项与「删除」。
   * 首项文案随勾选状态在「全选」「取消全选」间切换（全部勾选后为后者）；
   * 删除不带数量（数量由标题展示），颜色由标题栏样式统一提供。
   * 「删除」在未勾选任何条目时置灰。
   */
  private buildSelectionMenu(): HdsNavigationMenuContentOptions {
    // 文字型菜单项的 label 需传字符串：组件不解析 Resource
    let selectAllLabel: string = getStringSync(this.getUIContext(), this.viewModel.allSelected ?
      $r('app.string.multi_select_deselect_all') : $r('app.string.multi_select_all'));
    let deleteLabel: string = getStringSync(this.getUIContext(), $r('app.string.multi_select_delete'));
    let selectAll: HdsNavigationMenuItemOptions = {
      content: {
        label: selectAllLabel,
        type: TextStyleMode.NORMAL,
        action: () => {
          this.viewModel.toggleSelectAll();
          announceResource(this.getUIContext(), $r('app.string.multi_select_count', this.viewModel.selectedCount));
        }
      }
    };
    let deleteSelected: HdsNavigationMenuItemOptions = {
      content: {
        label: deleteLabel,
        type: TextStyleMode.NORMAL,
        isEnabled: this.viewModel.selectedCount > 0,
        action: () => {
          this.openBatchDeleteConfirm();
        }
      }
    };
    let items: Array<HdsNavigationMenuItemOptions> = [selectAll, deleteSelected];
    return { value: items, maxCount: items.length };
  }

  // ── DialogV2 弹窗：历史删除/清空确认（A 类 CustomContentDialogV2，正文强制左对齐） ──

  private showHistoryDeleteConfirmDialog(title: ResourceStr, message: string,
    onConfirm: (deleteFiles: boolean) => void, checkLabel?: ResourceStr, anchorItemId?: string): void {
    this.deleteDialogTitle = typeof title === 'string' ? title : this.resolveTitleString(title);
    this.deleteDialogMessage = message;
    this.deleteDialogCheck = false;
    this.deleteDialogCheckLabel = checkLabel !== undefined ? checkLabel :
      $r('app.string.history_delete_files_label');
    let beforeIds: Array<string> = [];
    for (let i = 0; i < this.viewModel.historyItems.length; i++) {
      beforeIds.push(this.viewModel.historyItems[i].id);
    }
    let deleteAnchorId: string = anchorItemId !== undefined ? anchorItemId : '';
    this.deleteConfirmCallback = (deleteFiles: boolean): void => {
      onConfirm(deleteFiles);
      announceResource(this.getUIContext(), $r('app.string.a11y_history_deleted'));
      runAfterLayout(this, (): void => {
        let remaining: Array<ReceiveHistoryItemViewModel> = this.viewModel.historyItems;
        if (remaining.length === 0) {
          requestFocusForAccessibility('receive_history_empty');
          return;
        }
        let targetId: string = '';
        if (deleteAnchorId.length > 0) {
          let anchorIndex: number = beforeIds.indexOf(deleteAnchorId);
          if (anchorIndex >= 0) {
            // 单项删除：优先聚焦被删项之后仍存活的下一逻辑项，其次前一项
            for (let i = anchorIndex + 1; i < beforeIds.length && targetId.length === 0; i++) {
              if (this.historyContainsId(remaining, beforeIds[i])) {
                targetId = beforeIds[i];
              }
            }
            for (let i = anchorIndex - 1; i >= 0 && targetId.length === 0; i--) {
              if (this.historyContainsId(remaining, beforeIds[i])) {
                targetId = beforeIds[i];
              }
            }
          }
        }
        if (targetId.length === 0) {
          // 批量删除/清空：布局更新后按最新可见索引选择当前挂载区内的条目
          let targetIndex: number = Math.max(0, Math.min(this.historyFirstVisibleIndex, remaining.length - 1));
          targetId = remaining[targetIndex].id;
        }
        requestFocusForAccessibility('receive_history_item_' + targetId);
      }, 150);
    };
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.historyDeleteConfirmDialog();
      },
      onDidDisappear: (): void => {
        if (this.activeDialogId >= 0) {
          this.activeDialogId = -1;
          this.focusVisibleHistoryItem(150);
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

  private historyContainsId(items: Array<ReceiveHistoryItemViewModel>, id: string): boolean {
    for (let i = 0; i < items.length; i++) {
      if (items[i].id === id) {
        return true;
      }
    }
    return false;
  }

  private resolveTitleString(res: Resource): string {
    return getStringSync(this.getUIContext(), res);
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    let dialogId: number = this.activeDialogId;
    this.activeDialogId = -1;
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_e) {
      }
      if (restoreFocus) {
        this.focusVisibleHistoryItem(150);
      }
    }
  }

  @Builder
  historyDeleteConfirmDialog() {
    CustomContentDialogV2({
      primaryTitle: this.deleteDialogTitle,
      contentBuilder: () => {
        this.historyDeleteConfirmContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_cancel'),
          action: () => {
            this.closeActiveDialog();
          }
        }),
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_confirm'),
          action: () => {
            this.closeActiveDialog(false);
            this.deleteConfirmCallback(this.deleteDialogCheck);
          }
        })
      ]
    })
    // 宽屏下限制弹窗最大宽度，避免铺满过宽
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.COMPACT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
      .id('receive_history_delete_dialog')
  }

  // 弹窗内容区：系统确认弹窗的正文短文本会居中且无法配置对齐，这里用单段 Text 强制左对齐
  @Builder
  historyDeleteConfirmContent() {
    Column({ space: DesignTokens.space.md }) {
      Text(this.deleteDialogMessage)
        .width('100%')
        .fontSize(DesignTokens.font.subtitleM)
        .fontColor($r('app.color.text_primary'))
        .textAlign(TextAlign.Start)

      Row({ space: DesignTokens.space.tiny }) {
        Checkbox()
          .select(this.deleteDialogCheck)
          .margin(0)
          .hitTestBehavior(HitTestMode.None)
          .focusable(false)
        Text(this.deleteDialogCheckLabel)
          .fontSize(DesignTokens.font.subtitleM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
      }
      .width('100%')
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.CHECKBOX)
      .accessibilityText(resolveTextSync(this.getUIContext(), this.deleteDialogCheckLabel))
      .accessibilityChecked(this.deleteDialogCheck)
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'receive_history_delete_check', (): void => {
          this.deleteDialogCheck = !this.deleteDialogCheck;
        });
      })
      .onClick(() => {
        this.deleteDialogCheck = !this.deleteDialogCheck;
      })
      .focusable(true)
    }
    .width('100%')
  }

  // ── 多选批量删除 ──

  /** 批量删除确认弹窗：确认后按勾选范围删除，取消不产生任何效果。 */
  private openBatchDeleteConfirm(): void {
    if (this.viewModel.selectedCount === 0) {
      return;
    }
    let countMsg: string = this.formatHistoryMessage($r('app.string.history_delete_message_count'),
      '%d', String(this.viewModel.selectedCount));
    this.showHistoryDeleteConfirmDialog(
      $r('app.string.history_delete_title'),
      countMsg,
      (deleteFiles: boolean) => {
        this.withAnimation(() => {
          this.viewModel.deleteSelected(deleteFiles);
        });
      });
  }

  // 解析带占位符（%s/%d）的字符串资源，用于确认弹窗的消息文本
  private formatHistoryMessage(resource: Resource, placeholder: string, value: string): string {
    let raw: string = getStringSync(this.getUIContext(), resource);
    if (raw.length === 0) {
      return '';
    }
    return raw.replace(placeholder, value);
  }

  /** 打开类结果态 → 明确提示文案（成功不提示）。 */
  private openResultMessage(result: FileOpenResult): ResourceStr {
    if (result === FileOpenResult.fileMissing) {
      return $r('app.string.history_open_file_missing');
    }
    if (result === FileOpenResult.accessDenied) {
      return $r('app.string.history_open_file_access_denied');
    }
    if (result === FileOpenResult.noApp) {
      return $r('app.string.session_file_open_no_app');
    }
    return $r('app.string.session_file_open_failed');
  }

  /** 提示文案 toast（展示失败静默忽略，不影响流程），同步做屏幕朗读播报。 */
  private showMessage(message: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
      announceResource(this.getUIContext(), message);
    } catch (_e) {
      // toast 展示失败不影响流程
    }
  }

  // 打开所在位置：经文件管理器定位目录（接收历史条目通常非图库来源；图库来源已在菜单层置灰，不进入本方法）。
  private handleOpenLocation(item: ReceiveHistoryItemViewModel): void {
    let hostContext = this.getUIContext().getHostContext();
    if (hostContext === undefined) {
      return;
    }
    let context = hostContext as common.UIAbilityContext;
    openContainingFolder(context, normalizeFileLocation(item.path))
      .then((result: FileOpenResult): void => {
        if (result === FileOpenResult.fileMissing) {
          this.showMessage($r('app.string.history_open_file_missing'));
        } else if (result !== FileOpenResult.success) {
          this.showMessage($r('app.string.history_open_dir_failed'));
        }
      })
      .catch((_e: Object): void => {
        this.showMessage($r('app.string.history_open_dir_failed'));
      });
  }

  // 用其他应用打开：由系统给出可处理该文件的应用列表，用户选定后以其打开。
  private handleOpenWithApp(item: ReceiveHistoryItemViewModel): void {
    let hostContext = this.getUIContext().getHostContext();
    if (hostContext === undefined) {
      return;
    }
    let context = hostContext as common.UIAbilityContext;
    openWithOtherApp(context, normalizeFileLocation(item.path), item.fileType, item.fileName)
      .then((result: FileOpenResult): void => {
        if (result !== FileOpenResult.success) {
          this.showMessage(this.openResultMessage(result));
        }
      })
      .catch((_e: Object): void => {
        this.showMessage($r('app.string.session_file_open_failed'));
      });
  }

  /**
   * 保存单个媒体文件到相册：菜单点击仅作入口，实际写入需用户在弹窗内点击 SaveButton
   * 获取临时授权（应用未申请 WRITE_IMAGEVIDEO 受限权限）。
   */
  private handleSaveToGallery(item: ReceiveHistoryItemViewModel): void {
    let hostContext = this.getUIContext().getHostContext();
    if (hostContext === undefined) {
      return;
    }
    // 与「打开所在位置」同口径：点击时探测源文件，缺失则明确提示，不打开无意义的保存弹窗
    if (isFileMissing(normalizeFileLocation(item.path))) {
      this.showMessage($r('app.string.history_open_file_missing'));
      return;
    }
    let mediaFile: MediaFileInfo = {
      // 保存服务按本机路径转 file URI；file:// 形式的条目先归一为本机路径
      filePath: gallerySaveLocalPath(item.path),
      fileName: item.fileName,
      fileType: item.fileType,
      isImage: isGalleryImage(item.fileType, item.fileName)
    };
    let params = new GallerySaveDialogParams();
    params.mediaFiles = [mediaFile];
    params.mediaCountText = this.buildGalleryMediaCountText(1);
    this.galleryReturnFocusId = 'receive_history_item_' + item.id;
    params.onPerformSave = (files: Array<MediaFileInfo>): Promise<GallerySaveResult> => {
      let context = this.getUIContext().getHostContext();
      if (context === undefined) {
        let failed: GallerySaveResult = { successCount: 0, failCount: files.length, errors: ['no context'] };
        return Promise.resolve(failed);
      }
      return saveMediaToGallery(context as common.UIAbilityContext, files);
    };
    params.onSaveComplete = (result: GallerySaveResult): void => {
      this.showMessage(result.successCount > 0 ? $r('app.string.gallery_save_success') :
        $r('app.string.gallery_save_failed'));
      if (result.successCount > 0) {
        // 按条目精确回写：同会话中未保存的其他文件不被误标，相册图标随即出现
        this.viewModel.markSavedToGallery(item.id);
      }
      // 弹窗已随保存完成关闭时才回归焦点；授权失败弹窗保持打开时焦点留在弹窗内
      if (this.galleryContentNode === null) {
        this.requestGalleryFocusReturn();
      }
    };
    params.onDismiss = (): void => {
      this.galleryContentNode = null;
      this.requestGalleryFocusReturn();
    };
    params.onCloseDialog = (): void => {
      this.closeGallerySaveDialog();
    };
    let contentNode = new ComponentContent(this.getUIContext(), wrapBuilder(buildGallerySaveDialog), params);
    this.galleryContentNode = contentNode;
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(contentNode, {
        autoCancel: true,
        alignment: DialogAlignment.Center,
        onDidDisappear: (): void => {
          if (this.galleryContentNode === null || this.galleryContentNode === contentNode) {
            this.galleryContentNode = null;
            this.requestGalleryFocusReturn();
          }
        }
      })
      .catch(() => {
        if (this.galleryContentNode === contentNode) {
          this.galleryContentNode = null;
          this.galleryReturnFocusId = '';
        }
      });
  }

  /** 相册保存弹窗的媒体数量文案（单文件固定为 1，复用既有资源）。 */
  private buildGalleryMediaCountText(count: number): string {
    return getStringSync(this.getUIContext(), $r('app.string.gallery_save_media_count'))
      .replace('%d', String(count));
  }

  /** 相册保存弹窗关闭后回归触发条目的焦点（每次打开仅执行一次）。 */
  private requestGalleryFocusReturn(): void {
    let focusId: string = this.galleryReturnFocusId;
    if (focusId.length === 0) {
      return;
    }
    this.galleryReturnFocusId = '';
    requestFocusAfterLayout(this, focusId);
  }

  private closeGallerySaveDialog(): void {
    let contentNode: ComponentContent<GallerySaveDialogParams> | null = this.galleryContentNode;
    this.galleryContentNode = null;
    if (contentNode !== null) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(contentNode).catch(() => {
        });
      } catch (_e) {
      }
    }
  }

  // 复制文本类条目的内容：读取文件本身（不再依赖偏好存储中的正文字段）；
  // 超过读取上限时仅复制前部内容，并明确提示截断
  private copyItemText(item: ReceiveHistoryItemViewModel): void {
    let content = readTextOfLocation(item.path);
    if (content === undefined) {
      this.showMessage($r('app.string.session_file_preview_unavailable'));
      return;
    }
    if (item.fileSize > TEXT_READ_MAX_BYTES) {
      if (!copyText(content)) {
        this.showMessage($r('app.string.copy_failed'));
        return;
      }
      this.showMessage(getStringSync(this.getUIContext(), $r('app.string.copy_truncated_message'))
        .replace('%s', formatSizeDetailed(TEXT_READ_MAX_BYTES)));
      return;
    }
    this.copyMessageText(content);
  }

  // 复制已读取的文本内容到剪贴板
  private copyMessageText(text: string): void {
    if (!copyText(text)) {
      this.showMessage($r('app.string.copy_failed'));
      return;
    }
    this.showMessage($r('app.string.copy_success'));
  }

  // ── DialogV2 弹窗：文本消息完整内容（B 类 CustomContentDialogV2） ──

  /**
   * 查看全文入口（条目点击与菜单「预览全文」共用）：
   * 超过预览阈值时截断预览前 128KB 并挂截断说明；
   * 其余不可用情形（非文本类 / 无路径）不产生任何副作用。
   */
  private requestFullText(item: ReceiveHistoryItemViewModel): void {
    if (!item.canViewTruncatedText) {
      return;
    }
    this.openFullTextDialog(item);
  }

  // 打开文本弹窗：仅文本类条目且可读时有效，其余情况不产生任何副作用
  private openFullTextDialog(item: ReceiveHistoryItemViewModel): void {
    if (!item.canViewTruncatedText) {
      return;
    }
    let content = item.readFullText();
    this.fullTextDialogUnavailable = content === undefined;
    this.fullTextDialogContent = content !== undefined ? content : '';
    this.fullTextDialogTruncated = content !== undefined && item.isPreviewOverLimit;
    this.fullTextReturnItemId = item.id;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.fullTextDialog();
      },
      onDidDisappear: () => {
        // 弹窗关闭（含点击遮罩/返回键）后清空暂存内容；非按钮关闭时清理活动 id 并回归该项或可见项
        this.fullTextDialogContent = '';
        this.fullTextDialogUnavailable = false;
        this.fullTextDialogTruncated = false;
        this.fullTextDialogContentWidth = 0;
        if (this.activeDialogId >= 0) {
          this.activeDialogId = -1;
          this.focusHistoryItemOrVisible(this.fullTextReturnItemId, 150);
        }
        this.fullTextReturnItemId = '';
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.activeDialogId = id;
      })
      .catch(() => {
        this.fullTextReturnItemId = '';
      });
  }

  // 关闭文本弹窗并清空暂存内容
  private closeFullTextDialog(): void {
    let focusItemId: string = this.fullTextReturnItemId;
    let hadDialog: boolean = this.activeDialogId >= 0;
    this.closeActiveDialog(false);
    this.fullTextDialogContent = '';
    this.fullTextDialogUnavailable = false;
    this.fullTextDialogTruncated = false;
    this.fullTextDialogContentWidth = 0;
    this.fullTextReturnItemId = '';
    if (hadDialog) {
      this.focusHistoryItemOrVisible(focusItemId, 150);
    }
  }

  @Builder
  fullTextDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.history_text_content_title'),
      contentBuilder: () => {
        this.fullTextDialogContentBuilder();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.dialog_cancel'),
          action: () => {
            this.closeFullTextDialog();
          }
        }),
        new AdvancedDialogV2Button({
          content: $r('app.string.copy'),
          enabled: !this.fullTextDialogUnavailable,
          action: () => {
            if (this.fullTextDialogUnavailable) {
              this.showMessage($r('app.string.session_file_preview_unavailable'));
              return;
            }
            if (!copyText(this.fullTextDialogContent)) {
              this.showMessage($r('app.string.copy_failed'));
              return;
            }
            if (this.fullTextDialogTruncated) {
              let hint: string = getStringSync(this.getUIContext(), $r('app.string.copy_truncated_message'))
                .replace('%s', formatSizeDetailed(TEXT_PREVIEW_READ_MAX_BYTES));
              this.showMessage(hint);
            } else {
              this.showMessage($r('app.string.copy_success'));
            }
            this.closeFullTextDialog();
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

  // 弹窗内容区：完整文本，超出最大高度时在弹窗内滚动阅读；不可用时明确提示
  @Builder
  fullTextDialogContentBuilder() {
    if (this.fullTextDialogUnavailable) {
      Text($r('app.string.session_file_preview_unavailable'))
        .width('100%')
        .fontSize(DesignTokens.font.bodyM)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
    } else {
      Column({ space: DesignTokens.space.xxs }) {
        // 截断预览时明确说明，避免误当全文
        if (this.fullTextDialogTruncated) {
          Text($r('app.string.session_file_preview_over_limit'))
            .width('100%')
            .fontSize(DesignTokens.font.bodyS)
            .fontColor($r('app.color.warning_text'))
        }
        Scroll() {
          Text(this.fullTextDialogContent)
            .width('100%')
            .fontSize(DesignTokens.font.bodyM)
            .fontColor($r('app.color.text_primary'))
            .textAlign(this.fullTextDialogTextAlign())
            .wordBreak(WordBreak.BREAK_ALL)
            .copyOption(CopyOptions.LocalDevice)
            .onAreaChange((_oldValue: Area, newValue: Area) => {
              // 记录内容区可用宽度（vp），供单行/多行对齐判定
              if (typeof newValue.width === 'number') {
                this.fullTextDialogContentWidth = newValue.width;
              }
            })
        }
        .width('100%')
        .constraintSize({ maxHeight: 320 })
        .scrollBar(getPageScrollBarState())
      }
      .width('100%')
    }
  }

  /** 全文弹窗文本对齐：单行居中、多行左对齐（按单行测量宽度与内容区可用宽度比较判定）。 */
  private fullTextDialogTextAlign(): TextAlign {
    return resolveSingleLineTextAlign(this.getUIContext(), this.fullTextDialogContent,
      DesignTokens.font.bodyM, this.fullTextDialogContentWidth);
  }

  // 条目操作菜单选项：公共项（预览全文 / 打开所在位置 / 用其他应用打开 / 保存到相册）
  // 的可用性与说明由公共能力判定，与详情页条目同口径。
  private menuOptionsFor(item: ReceiveHistoryItemViewModel): FileEntryMenuOptions {
    // 保存到相册只对图片 / 视频且不在图库中的条目提供；已保存过的条目保留该项但置灰
    let saveCandidate: boolean = isSaveToGalleryCandidate(item.path, item.fileType, item.fileName);
    return {
      showPreviewItem: item.isTextEntry,
      // 超阈值同样可截断预览（前 128KB 并挂截断说明），故预览可用性覆盖超限情形
      canPreviewText: item.canViewFullText || item.isPreviewOverLimit,
      // 图库来源条目（媒体库图片 / 视频标识）与应用私有文本均无文件管理器可导航目录，该项置灰；
      // 「用其他应用打开」走应用文件分享机制，沙箱自有文件属可分享目录，不受影响
      canOpenLocation: item.canOpenContainingFolder && !isGalleryLocation(item.path) && !item.isSandboxText,
      canOpenWithApp: item.canOpenContainingFolder,
      showSaveToGallery: saveCandidate,
      canSaveToGallery: saveCandidate && !item.savedToGallery,
      onPreviewText: (): void => {
        this.requestFullText(item);
      },
      onOpenLocation: (): void => {
        this.handleOpenLocation(item);
      },
      onOpenWithApp: (): void => {
        this.handleOpenWithApp(item);
      },
      onSaveToGallery: (): void => {
        this.handleSaveToGallery(item);
      }
    };
  }

  // 文件夹摘要菜单：逐文件操作交给系统文件管理器，这里只保留打开目录与删除记录。
  @Builder
  folderHistoryMenu(item: ReceiveHistoryItemViewModel) {
    Menu() {
      MenuItem({
        content: $r('app.string.history_open_directory'),
        startIcon: $r('sys.symbol.folder')
      })
        .enabled(item.path.length > 0)
        .onClick(() => {
          this.handleOpenLocation(item);
        })
      MenuItem({
        content: $r('app.string.delete_record'),
        startIcon: $r('sys.symbol.trash')
      })
        .contentFontColor($r('app.color.danger_text'))
        .onClick(() => {
          let name: string = item.fileName.length > 0 ? item.fileName :
            getStringSync(this.getUIContext(), $r('app.string.history_folder_multi_name'));
          this.showHistoryDeleteConfirmDialog(
            $r('app.string.history_delete_title'),
            this.formatHistoryMessage($r('app.string.history_delete_message_file'), '%s', name),
            (deleteFiles: boolean) => {
              this.withAnimation(() => {
                this.viewModel.deleteEntry(item.id, deleteFiles);
              });
            },
            $r('app.string.history_delete_folder_label'), item.id);
        })
    }
  }

  // 列表项更多操作菜单：公共项（预览全文 / 打开所在位置 / 用其他应用打开）
  // 之后追加本页专有项（复制文本 / 删除记录）
  @Builder
  historyMenuBuilder(item: ReceiveHistoryItemViewModel) {
    if (item.isFolder) {
      this.folderHistoryMenu(item)
    } else {
      Menu() {
        FileEntryMenuItems(this.menuOptionsFor(item))
      if (item.canCopyText) {
        MenuItem({
          content: $r('app.string.copy'),
          startIcon: $r('sys.symbol.doc_plaintext_fill')
        })
          .onClick(() => {
            this.copyItemText(item);
          })
      }
      MenuItem({
        content: $r('app.string.delete_record'),
        startIcon: $r('sys.symbol.trash')
      })
        .contentFontColor($r('app.color.danger_text'))
        .onClick(() => {
          // 文本消息条目不带文件名：删除确认改用通用文案
          let message: string = item.isMessage ?
            getStringSync(this.getUIContext(), $r('app.string.history_delete_message_text')) :
            this.formatHistoryMessage($r('app.string.history_delete_message_file'), '%s', item.fileName);
          this.showHistoryDeleteConfirmDialog(
            $r('app.string.history_delete_title'),
            message,
            (deleteFiles: boolean) => {
              this.withAnimation(() => {
                this.viewModel.deleteEntry(item.id, deleteFiles);
              });
            },
            undefined, item.id);
        })
      }
    }
  }

  /** 折叠文本预览中的换行并截断，避免无障碍摘要一次朗读过长。 */
  private a11yPreviewText(text: string): string {
    return foldAccessibilityPreviewText(text, A11Y_PREVIEW_MAX_CHARS);
  }

  /** 条目主名称文案：文件夹名 / 文本消息标签 / 文件名。 */
  private itemDisplayName(item: ReceiveHistoryItemViewModel): ResourceStr {
    if (item.isFolder) {
      return item.fileName.length > 0 ? item.fileName : $r('app.string.history_folder_multi_name');
    }
    if (item.isMessage) {
      return $r('app.string.transfer_center_text_label');
    }
    return item.fileName;
  }

  /** 条目操作菜单按钮的无障碍名称，包含条目名。 */
  private moreActionsLabel(item: ReceiveHistoryItemViewModel): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_more_actions'))
      .replace('%s', resolveTextSync(this.getUIContext(), this.itemDisplayName(item)));
  }

  /** 接收历史条目无障碍摘要：名称、预览、发送者、数量/大小、相册状态与时间。 */
  private itemAccessibilityText(item: ReceiveHistoryItemViewModel): string {
    let segments: Array<string> = [resolveTextSync(this.getUIContext(), this.itemDisplayName(item))];
    if (item.previewText.length > 0) {
      let preview: string = this.a11yPreviewText(item.previewText);
      if (preview.length > 0) {
        segments.push(preview);
      }
    }
    if (item.senderAlias.length > 0) {
      segments.push(item.senderAlias);
    }
    if (item.isFolder) {
      segments.push(resolveTextSync(this.getUIContext(),
        $r('app.string.history_folder_file_count', item.fileCount)));
    }
    if (item.fileSize > 0) {
      segments.push(item.formattedSize);
    }
    if (item.savedToGallery && !item.isFolder) {
      segments.push(resolveTextSync(this.getUIContext(), $r('app.string.gallery_save_success')));
    }
    segments.push(item.formattedTime);
    return segments.join(', ');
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

  build() {
    HdsNavDestination() {
      Row() {
        Column() {
          if (this.viewModel.historyItems.length === 0) {
            // 空态：套卡片以与同页条目语言一致；不占满高度，与列表首行同一位置
            // （左右沿用列表页边距，顶部沿用列表的 16vp 首元素间距），不再以底部页签栏避让高度充当顶部偏移
            EmptyState({
              mainText: $r('app.string.receive_history_empty'),
              useCard: true,
              focusId: 'receive_history_empty'
            })
              .padding({
                left: getPageMargin(this.breakpointInfo.widthBreakpoint),
                right: getPageMargin(this.breakpointInfo.widthBreakpoint),
                top: DesignTokens.space.md
              })
          } else {
            Column() {
              List({ scroller: this.scroller }) {
                Repeat(this.viewModel.historyItems).each((ri: RepeatItem<ReceiveHistoryItemViewModel>) => {
                  ListItem() {
                    Row({ space: DesignTokens.space.sm }) {
                      // 多选模式下展示复选框；点击交由整行处理（指示器不拦截触摸，避免双次切换）
                      if (this.viewModel.selectionMode) {
                        Checkbox()
                          .select(ri.item.selected)
                          .shape(CheckBoxShape.ROUNDED_SQUARE)
                          .margin(0)
                          .hitTestBehavior(HitTestMode.None)
                          .focusable(false)
                          .id('receive_history_checkbox_' + ri.item.id)
                      }

                      // 左侧类型图标区：文件夹用目录图标；图片 / 视频缩略由公共组件按需懒加载
                      if (ri.item.isFolder) {
                        SymbolGlyph($r('sys.symbol.folder'))
                          .fontSize(DesignTokens.size.thumbSm)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([$r('app.color.text_secondary')])
                          .width(DesignTokens.size.thumbSm)
                          .height(DesignTokens.size.thumbSm)
                          .accessibilityLevel('no')
                      } else {
                        FileEntryThumb({
                          path: ri.item.path,
                          fileType: ri.item.fileType,
                          fileName: ri.item.fileName,
                          isMessage: ri.item.isMessage,
                          thumbSize: DesignTokens.size.thumbSm,
                          cornerRadius: DesignTokens.radius.md
                        })
                          .accessibilityLevel('no')
                      }

                      // 多行文本：文件名 /（文本类缩略预览）/ 发送者·大小 / 时间。
                      // 文本消息条目不展示沙箱文件名（内部实现细节）：首行改用“文本”标签，内容由缩略预览行承载
                      Column() {
                        Text(ri.item.isFolder ?
                          (ri.item.fileName.length > 0 ? ri.item.fileName :
                            $r('app.string.history_folder_multi_name')) :
                          (ri.item.isMessage ? $r('app.string.transfer_center_text_label') : ri.item.fileName))
                          .fontSize(DesignTokens.font.subtitleM)
                          .fontWeight(FontWeight.Medium)
                          .fontColor($r('app.color.text_primary'))
                          // 最多两行，超出时按系统能力选择行中/行尾省略；
                          // 按字符断行保证无空格长串（如哈希文件名）的末尾字符可见
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .ellipsisMode(this.ellipsisMode)
                          .wordBreak(WordBreak.BREAK_ALL)

                        // 文本类条目内容缩略预览：仅在按需读取到内容时渲染，最多两行、超出省略；
                        // 非文本/路径为空/文件缺失时无预览行（不占位、不报错）
                        if (ri.item.previewText.length > 0) {
                          Text(ri.item.previewText)
                            .fontSize(DesignTokens.font.bodyS)
                            .fontColor($r('app.color.text_secondary'))
                            .maxLines(2)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .ellipsisMode(this.ellipsisMode)
                            .wordBreak(WordBreak.BREAK_ALL)
                            .margin({ top: DesignTokens.space.xxs })
                        }

                        Row({ space: DesignTokens.space.tiny }) {
                          Text(ri.item.senderAlias)
                            .fontSize(DesignTokens.font.bodyS)
                            .fontColor($r('app.color.text_secondary'))

                          if (ri.item.isFolder) {
                            Text($r('app.string.history_folder_file_count', ri.item.fileCount))
                              .fontSize(DesignTokens.font.bodyS)
                              .fontColor($r('app.color.text_secondary'))
                          }

                          if (ri.item.fileSize > 0) {
                            Text(ri.item.formattedSize)
                              .fontSize(DesignTokens.font.bodyS)
                              .fontColor($r('app.color.text_secondary'))
                          }

                          if (ri.item.savedToGallery && !ri.item.isFolder) {
                            Image($r('app.media.ic_more_photoalbums'))
                              .width(DesignTokens.size.iconXs)
                              .height(DesignTokens.size.iconXs)
                              .accessibilityLevel('no')
                          }
                        }
                        .margin({ top: DesignTokens.space.xxs })

                        Text(ri.item.formattedTime)
                          .fontSize(DesignTokens.font.captionM)
                          .fontColor($r('app.color.text_tertiary'))
                          .maxFontScale(1)
                          .margin({ top: DesignTokens.space.xxs })
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)

                      // 更多操作菜单（下拉）：公共项 + 复制文本 / 删除记录；多选模式下不展示
                      if (!this.viewModel.selectionMode) {
                        SymbolGlyph($r('sys.symbol.arrowtriangle_down_fill'))
                          .fontSize(DesignTokens.size.iconXs)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([$r('app.color.text_secondary')])
                          .responseRegion({
                            x: -16,
                            y: -16,
                            width: 48,
                            height: 48
                          })
                          .focusBox(a11yFocusBoxStyle())
                          .onKeyEvent((event: KeyEvent): void => {
                            handleKeyboardActivation(event, this, 'receive_history_more_' + ri.item.id, (): void => {
                              this.moreMenuRowId = ri.item.id;
                            });
                          })
                          .onClick(() => {
                            this.moreMenuRowId = ri.item.id;
                          })
                          .focusable(true)
                          .bindMenu(this.moreMenuRowId === ri.item.id,
                            this.historyMenuBuilder(ri.item), {
                              onDisappear: () => {
                                if (this.moreMenuRowId === ri.item.id) {
                                  this.moreMenuRowId = '';
                                }
                              }
                            })
                          .accessibilityRole(AccessibilityRoleType.BUTTON)
                          .accessibilityText(this.moreActionsLabel(ri.item))
                          .accessibilityLevel('yes')
                      }
                    }
                    .width('100%')
                    .padding(DesignTokens.space.md)
                    .backgroundColor($r('app.color.card_background'))
                    .borderRadius(DesignTokens.radius.lg)
                    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
                    .margin({ bottom: DesignTokens.space.tiny })
                    .id('receive_history_item_' + ri.item.id)
                    // 多选态由复选框子组件提供 checked 状态；非多选态无复选框，不显式设置 checked 语义
                    .accessibilityGroup(true, {
                      stateControllerId: 'receive_history_checkbox_' + ri.item.id
                    })
                    .accessibilityRole(AccessibilityRoleType.BUTTON)
                    .accessibilityText(this.itemAccessibilityText(ri.item))
                    // 点击：多选模式下切换勾选；否则查看文本类记录内容
                    // （超阈值截断预览前 128KB 并挂截断说明），其余由判定拦截，不产生任何副作用
                    .focusBox(a11yFocusBoxStyle())
                    .onKeyEvent((event: KeyEvent): void => {
                      handleKeyboardActivation(event, this, 'receive_history_item_' + ri.item.id, (): void => {
                        this.activateHistoryItem(ri.item);
                      }, this.viewModel.selectionMode);
                    })
                    .onClick(() => {
                      this.activateHistoryItem(ri.item);
                    })
                    .focusable(true)
                    .tabStop(!this.viewModel.selectionMode)
                    // 长按进入多选模式并选中本条（已在多选模式中时不重复响应）
                    .gesture(LongPressGesture().onAction(() => {
                      if (!this.viewModel.selectionMode) {
                        this.contextMenuShown = false;
                        this.viewModel.enterSelection(ri.item.id);
                        announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_entered'));
                      }
                    }))
                    // PC/2in1：鼠标右键打开行内「更多」菜单，与右侧下拉入口共用同一份菜单；
                    // 多选模式下不响应右键（与右侧入口一致）
                    .onMouse((event: MouseEvent) => {
                      if (event.button === MouseButton.Right && event.action === MouseAction.Release &&
                        !this.viewModel.selectionMode) {
                        this.contextMenuX = event.x;
                        this.contextMenuY = event.y;
                        this.contextMenuRowId = ri.item.id;
                        this.contextMenuShown = true;
                      }
                    })
                    .bindContextMenu(this.contextMenuShown && this.contextMenuRowId === ri.item.id,
                      this.historyMenuBuilder(ri.item), {
                        anchorPosition: { x: this.contextMenuX, y: this.contextMenuY },
                        aboutToDisappear: (): void => {
                          if (this.contextMenuRowId === ri.item.id) {
                            this.contextMenuShown = false;
                            this.contextMenuRowId = '';
                          }
                        }
                      })
                    // 点击态反馈：多选模式下用于切换勾选；否则为可查看文本内容
                    // （含超阈值截断预览）的条目启用系统点击缩放反馈
                    .clickEffect(this.viewModel.selectionMode ||
                      ri.item.canViewFullText || ri.item.isPreviewOverLimit ?
                      { level: ClickEffectLevel.LIGHT } : null)
                    .transition(
                      TransitionEffect.OPACITY
                        .combine(TransitionEffect.translate({ y: 20 }))
                        .animation({ duration: 300, curve: Curve.FastOutSlowIn })
                    )
                    // 行出现时懒加载文本缩略预览（fire-and-forget，内部已捕获异常；
                    // 图片 / 视频缩略由 FileEntryThumb 自行按需加载）
                    .onAppear(() => {
                      ri.item.loadTextPreview();
                    })
                  }
                })
                  .key((item: ReceiveHistoryItemViewModel) => item.id)
                  // 开启虚拟滚动：仅加载可见区与预加载区内的条目，控制长历史列表的渲染与内存开销
                  .virtualScroll()
              }
              .width('100%')
              .height('100%')
              .scrollBar(getPageScrollBarState(true))
              .edgeEffect(EdgeEffect.Spring)
              // 滚动容器不裁剪：滚动中的条目可绘制到标题栏区域内，使毛玻璃背板有内容可透出
              .clip(false)
              // 与不裁剪配套：预加载条目一并参与绘制，避免条目离开视口即被回收，
              // 表现为内容尚未到达标题栏区域便消失
              .cachedCount(3, true)
              // 顶部间距取 space.md：与主页、发送页、设置页的首元素间距同一口径
              .padding({
                left: getPageMargin(this.breakpointInfo.widthBreakpoint),
                right: getPageMargin(this.breakpointInfo.widthBreakpoint),
                top: DesignTokens.space.md
              })
              .divider({ strokeWidth: 0 })
              .onScrollIndex((first: number, _last: number) => {
                this.historyFirstVisibleIndex = first;
              })
              .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
            }
            .width('100%')
            .layoutWeight(1)
            .width('100%')
            .height('100%')
            .backgroundColor($r('app.color.page_background'))
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
          }
        }
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: this.getContentMaxWidth() })
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      // 内容从顶部排列，避免内容不满一屏时被交叉轴默认居中
      .alignItems(VerticalAlign.Top)
      .padding({ left: this.getSidebarInsetVp() })
      .backgroundColor($r('app.color.page_background'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    // 子页面容器背景覆盖至标题栏区域：无内容经过时标题栏底色与页面背景一致，不露出系统默认底色
    .backgroundColor($r('app.color.page_background'))
    .titleBar(buildImmersiveTitleBar({
      title: this.viewModel.selectionMode ? this.selectionTitleText() :
        $r('app.string.receive_history_title'),
      menu: this.viewModel.selectionMode ? this.buildSelectionMenu() : this.buildTitleMenu(),
      startPaddingVp: this.getTitlePadding().start,
      endPaddingVp: this.getTitlePadding().end
    }))
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    // 多选时返回作为「取消」退出多选，不离开本页
    .onBackPressed((): boolean => {
      if (this.viewModel.selectionMode) {
        this.viewModel.exitSelection();
        announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_exited'));
        this.focusVisibleHistoryItem();
        return true;
      }
      return false;
    })
  }
}

// 路由表引用：ReceiveHistoryPageBuilder(name, param)
@Builder
export function ReceiveHistoryPageBuilder(_name: string, _param: Object) {
  ReceiveHistoryPage()
}
