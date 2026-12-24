/**
 * SessionDetailPage.ets — 唯一通用会话详情页
 *
 * 一套协议无关的页面外壳：方向说明 → 设备卡（独立）→ 总进度（独立）→
 * 「文件」区块（文件清单卡片）→「详情」区块（信息卡片）→「时间线」区块（时间线卡片），
 * 底部固定操作按钮。协议差异仅经适配器展示描述符、能力声明与可选插槽表达。
 * 返回操作不取消会话；取消是独立显式操作。
 */

import { common } from '@kit.AbilityKit';
import {
  ComponentContent,
  promptAction,
  CustomContentDialogV2,
  AdvancedDialogV2Button,
  uiObserver,
  window
} from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  HdsNavDestination,
  HdsNavDestinationTitleMode,
  HdsNavigationMenuContentOptions,
  HdsNavigationMenuItemOptions
} from '@kit.UIDesignKit';
import { buildImmersiveTitleBar } from '../common/ImmersiveTitleBar';
import { DesignTokens } from '../common/DesignTokens';
import { buttonLabelStyle } from '../common/Typography';
import { getPageScrollBarState } from '../common/ScrollBarUtil';
import { getPageMargin, PageTitlePadding } from '../common/Breakpoints';
import {
  getSubPageContentMaxWidth,
  getSubPageSidebarInsetVp,
  getSubPageTitlePaddingVp
} from '../common/PageLayout';
import { DialogWidthKind, getDialogMaxWidthVp } from '../common/PopupLayout';
import { SessionDetailParams, SessionDetailViewModel } from '../viewmodel/SessionDetailViewModel';
import { SessionHeader } from '../views/transfer/SessionHeader';
import { SessionFileList, sessionFileEntryNodeId } from '../views/transfer/SessionFileList';
import { SessionActions } from '../views/transfer/SessionActions';
import { SessionMetaSection } from '../views/transfer/SessionMetaSection';
import { SessionTimeline } from '../views/transfer/SessionTimeline';
import {
  normalizeSessionErrorReasonText,
  resolveSessionErrorReason,
  SessionErrorReasonView
} from '../views/transfer/SessionErrorReason';
import { SingleValueDialogContent } from '../components/SingleValueDialogContent';
import { FileEntryThumb } from '../components/FileEntryThumb';
import { buildGallerySaveDialog, GallerySaveDialogParams } from '../views/SaveToGalleryDialog';
import {
  sessionFileStageBgColor,
  sessionFileStageColor,
  sessionFileStageLabel
} from '../views/transfer/SessionStatusBadge';
import { GallerySaveResult, MediaFileInfo, VerifyPageParams } from '../model/Types';
import { SessionFile, SessionFileStage } from '../model/transfer/TransferSession';
import { hasDisplayText } from '../service/transfer/adapters/SessionAdapter';
import { getServerFingerprint, saveMediaToGallery } from '../service/AppService';
import { formatSizeDetailed, formatSpeed, formatDuration } from '../utils/FormatUtil';
import { gallerySaveLocalPath, isGalleryImage } from '../utils/GallerySavePolicy';
import { resolveSingleLineTextAlign } from '../utils/TextAlignUtil';
import { isUrl } from '../utils/IPValidator';
import { copyText } from '../utils/ClipboardUtil';
import { readTextOfLocation, TEXT_READ_MAX_BYTES } from '../utils/FileTextUtil';
import { getStringSync } from '../utils/ResourceUtil';
import {
  announceResource,
  cancelFocusRequests,
  clearComponentAccessibilityState,
  requestFocusAfterLayout
} from '../utils/AccessibilityUtil';
import {
  FileOpenResult,
  isFileMissing,
  normalizeFileLocation,
  openContainingFolder,
  openWithOtherApp
} from '../utils/FileLocationUtil';
import { needsOverLimitHint } from '../utils/FilePreviewPolicy';
import { getLogger } from '../utils/Logger';
import { LogDomains } from '../common/LogDomains';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../utils/OverlayCloseBus';
import { markSessionDetailOpen, markSessionDetailClosed } from '../utils/SessionDetailStack';

const logger = getLogger(LogDomains.TRANSFER, 'HandySend:SessionDetail', '会话详情');

// 悬浮底部操作区的滚动预留高度（按钮 + 上下内边距 + 与末条的间距）：
// 操作区悬浮于内容之上，内容需预留该高度以保证末张卡片可完整滚出操作区之上
const ACTION_AREA_CLEARANCE: number = 96;

@ComponentV2
export struct SessionDetailPage {
  // 系统宽度断点（随窗口尺寸变化自动刷新，宽屏限宽用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：宽屏侧边栏右侧列内容居中偏移与标题栏对齐用
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Param pageParam: Object = new Object()
  @Local viewModel: SessionDetailViewModel = new SessionDetailViewModel()
  private pathStack: NavPathStack = new NavPathStack()
  // 内容滚动控制器：绑定到子页面容器以驱动标题栏滚动模糊
  private scroller: Scroller = new Scroller()
  private context: common.UIAbilityContext | undefined = undefined
  // 多文件时的「点击预览」弹窗：预读到的文本内容、不可用标记与截断标记
  @Local filePreviewText: string = ''
  @Local filePreviewUnavailable: boolean = false
  @Local filePreviewTruncated: boolean = false
  // 预览弹窗内容区可用宽度（vp，由内容文本 onAreaChange 获取，用于判定单行/多行对齐）
  @Local filePreviewContentWidth: number = 0
  private filePreviewDialogId: number = -1
  // 校验和弹窗：打开时写入的值与弹窗 ID（与页内其它弹窗同层管理）
  @Local checksumDialogValue: string = ''
  private checksumDialogId: number = -1
  @Local failedFilesDialogValue: string = ''
  private failedFilesDialogId: number = -1
  // 完整文件名弹窗：打开时写入的值与弹窗 ID（与页内其它弹窗同层管理）
  @Local fullNameDialogValue: string = ''
  private fullNameDialogId: number = -1
  // 单文件保存到相册弹窗节点（ComponentContent 方式自带 customStyle=true，避免系统背板叠加成两层弹窗）
  private galleryContentNode: ComponentContent<GallerySaveDialogParams> | null = null
  // 相册保存弹窗关闭后焦点回归的文件条目节点 id
  private galleryReturnFocusId: string = ''
  // 本页是否已登记到会话详情栈（避免重复 aboutToAppear 造成重复记录）
  private detailMarkedOpen: boolean = false
  // 新传输直达详情前的弹层收起：关闭本页自己打开的文件预览/校验和/失败文件/完整文件名/相册保存弹窗
  private overlayCloseCallback: () => void = (): void => {
    this.closeFilePreviewDialog();
    this.closeChecksumDialog();
    this.closeFailedFilesDialog();
    this.closeFullNameDialog();
    // 新详情即将接焦：不回归本页条目焦点
    this.galleryReturnFocusId = '';
    this.closeGallerySaveDialog();
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let params: SessionDetailParams = this.pageParam as SessionDetailParams;
    if (!this.detailMarkedOpen) {
      markSessionDetailOpen(params.sessionId);
      this.detailMarkedOpen = true;
    }
    this.viewModel.load(params.sessionId);
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    this.galleryReturnFocusId = '';
    this.closeGallerySaveDialog();
    unsubscribeOverlayClose(this.overlayCloseCallback);
    let params: SessionDetailParams = this.pageParam as SessionDetailParams;
    if (this.detailMarkedOpen) {
      markSessionDetailClosed(params.sessionId);
      this.detailMarkedOpen = false;
    }
    this.viewModel.unload();
  }

  // ── 多文件条目操作菜单的三项执行与提示 ──

  /** 统一提示文案 toast（展示失败不影响流程），同步做屏幕朗读播报。 */
  private showToast(message: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
      announceResource(this.getUIContext(), message);
    } catch (_e) {
      // toast 展示失败不影响流程
    }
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

  /** 打开所在位置：经系统文件管理器定位目录（图库来源条目已在菜单层置灰，不进入本方法）；失败或缺失时提示。 */
  private handleOpenLocation(file: SessionFile): void {
    let context = this.context;
    if (context === undefined) {
      return;
    }
    let location = normalizeFileLocation(file.path);
    openContainingFolder(context, location).then((result: FileOpenResult): void => {
      if (result !== FileOpenResult.success) {
        this.showToast(this.openResultMessage(result));
      }
    }).catch((_e: Object): void => {
      this.showToast($r('app.string.history_open_dir_failed'));
    });
  }

  /** 用其他应用打开：由系统给出可选应用列表，用户选定后以其打开该文件。 */
  private handleOpenWithApp(file: SessionFile): void {
    let context = this.context;
    if (context === undefined) {
      return;
    }
    let location = normalizeFileLocation(file.path);
    openWithOtherApp(context, location, file.fileType, file.fileName)
      .then((result: FileOpenResult): void => {
        if (result !== FileOpenResult.success) {
          this.showToast(this.openResultMessage(result));
        }
      })
      .catch((_e: Object): void => {
        this.showToast($r('app.string.session_file_open_failed'));
      });
  }

  /**
   * 保存单个媒体文件到相册：菜单点击仅作入口，实际写入需用户在弹窗内点击 SaveButton
   * 获取临时授权（应用未申请 WRITE_IMAGEVIDEO 受限权限）。
   */
  private handleSaveToGallery(file: SessionFile): void {
    let context = this.context;
    if (context === undefined) {
      return;
    }
    // 与「打开所在位置」同口径：点击时探测源文件，缺失则明确提示，不打开无意义的保存弹窗
    if (isFileMissing(normalizeFileLocation(file.path))) {
      this.showToast($r('app.string.history_open_file_missing'));
      return;
    }
    let mediaFile: MediaFileInfo = {
      // 保存服务按本机路径转 file URI；file:// 形式的条目先归一为本机路径
      filePath: gallerySaveLocalPath(file.path),
      fileName: file.fileName,
      fileType: file.fileType,
      isImage: isGalleryImage(file.fileType, file.fileName)
    };
    let params = new GallerySaveDialogParams();
    params.mediaFiles = [mediaFile];
    params.mediaCountText = this.buildGalleryMediaCountText(1);
    this.galleryReturnFocusId = sessionFileEntryNodeId(file);
    params.onPerformSave = (files: Array<MediaFileInfo>): Promise<GallerySaveResult> => {
      let hostContext = this.context;
      if (hostContext === undefined) {
        let failed: GallerySaveResult = { successCount: 0, failCount: files.length, errors: ['no context'] };
        return Promise.resolve(failed);
      }
      return saveMediaToGallery(hostContext, files);
    };
    params.onSaveComplete = (result: GallerySaveResult): void => {
      this.showToast(result.successCount > 0 ? $r('app.string.gallery_save_success') :
        $r('app.string.gallery_save_failed'));
      if (result.successCount > 0) {
        // 回写接收历史：接收历史页的文件级条目据此显示相册图标并置灰保存项
        this.viewModel.markSavedToGallery(file);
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

  /** 复制多文件条目的文本内容：读取文件本身（缺省上限截断，超限明确提示截断）。 */
  private copyFileText(file: SessionFile): void {
    let content = readTextOfLocation(file.path);
    if (content === undefined) {
      this.showToast($r('app.string.session_file_preview_unavailable'));
      return;
    }
    if (!copyText(content)) {
      this.showToast($r('app.string.copy_failed'));
      return;
    }
    if (file.totalBytes > TEXT_READ_MAX_BYTES) {
      let hint: string = getStringSync(this.getUIContext(), $r('app.string.copy_truncated_message'))
        .replace('%s', formatSizeDetailed(TEXT_READ_MAX_BYTES));
      this.showToast(hint);
      return;
    }
    this.showToast($r('app.string.copy_success'));
  }

  /** 点击文本类条目：按需读取该文件内容并弹出全文弹窗；超限时截断预览并挂截断说明，读取失败明确提示不可用。 */
  private openFilePreview(file: SessionFile): void {
    // 超阈值截断预览（读取量与渲染量均不超过阈值）；失败仍明确提示不可用
    let truncated: boolean =
      needsOverLimitHint(this.viewModel.isTextFileEntry(file), file.path, file.totalBytes);
    let content = this.viewModel.readFileText(file);
    this.filePreviewUnavailable = content === undefined;
    this.filePreviewText = content !== undefined ? content : '';
    this.filePreviewTruncated = content !== undefined && truncated;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.filePreviewDialog();
      },
      onDidDisappear: () => {
        this.filePreviewDialogId = -1;
        this.filePreviewText = '';
        this.filePreviewUnavailable = false;
        this.filePreviewTruncated = false;
        this.filePreviewContentWidth = 0;
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.filePreviewDialogId = id;
      })
      .catch(() => {
      });
  }

  private closeFilePreviewDialog(): void {
    let dialogId: number = this.filePreviewDialogId;
    this.filePreviewDialogId = -1;
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_e) {
      }
    }
    this.filePreviewText = '';
    this.filePreviewUnavailable = false;
    this.filePreviewTruncated = false;
    this.filePreviewContentWidth = 0;
  }

  /** 文件条目菜单「校验和」：弹出完整值弹窗（内容区与单行值行同源）。 */
  private openChecksumDialog(file: SessionFile): void {
    if (file.checksum.length === 0) {
      return;
    }
    this.checksumDialogValue = file.checksum;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.checksumDialog();
      },
      onDidDisappear: () => {
        this.checksumDialogId = -1;
        this.checksumDialogValue = '';
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.checksumDialogId = id;
      })
      .catch(() => {
      });
  }

  private closeChecksumDialog(): void {
    let dialogId: number = this.checksumDialogId;
    this.checksumDialogId = -1;
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_e) {
      }
    }
    this.checksumDialogValue = '';
  }

  /** 失败原因本地化文本（仅失败/部分失败阶段有值；用于失败文件名单等卡外出口）。 */
  private failureReasonText(): string {
    let view: SessionErrorReasonView = resolveSessionErrorReason(this.viewModel.currentStage(),
      this.viewModel.meta.errorCode, this.viewModel.meta.errorMessage);
    if (!view.show) {
      return '';
    }
    if (typeof view.text === 'string') {
      return normalizeSessionErrorReasonText(view.text);
    }
    return normalizeSessionErrorReasonText(getStringSync(this.getUIContext(), view.text));
  }

  private openFailedFilesDialog(file: SessionFile | undefined): void {
    // 失败文件可能上千：只展示前 200 条，其余按失败总数给出提示，避免弹窗文本过长
    const MAX_FAILED_SHOWN = 200;
    let names: Array<string> = [];
    let failed = file !== undefined ? this.viewModel.failedFilesForFolder(file) : this.viewModel.failedFiles();
    let total: number = file !== undefined ? this.viewModel.failedCountForFolder(file) :
      this.viewModel.failedCount();
    let shown: number = Math.min(failed.length, MAX_FAILED_SHOWN);
    let localizedReason: string = this.failureReasonText();
    for (let i = 0; i < shown; i++) {
      // 实时会话的逐文件失败原因同源于会话级错误，统一走错误码本地化映射；
      // 历史条目若自带归档原因则保留（展示时同样去除句末标点），缺省回退当前本地化失败原因
      let archivedReason: string = normalizeSessionErrorReasonText(failed[i].reason);
      let reason: string = this.viewModel.session !== undefined ? localizedReason :
        (archivedReason.length > 0 ? archivedReason : localizedReason);
      names.push(reason.length > 0 ? failed[i].fileName + '：' + reason : failed[i].fileName);
    }
    // 历史摘要的名单有归档上限，实际失败数可能更多：按失败总数而非名单长度提示剩余
    if (total > shown) {
      names.push(getStringSync(this.getUIContext(), $r('app.string.session_folder_failed_more'))
        .replace('%d', String(total - shown)));
    }
    if (names.length === 0) {
      return;
    }
    this.failedFilesDialogValue = names.join('\n');
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.failedFilesDialog();
      },
      onDidDisappear: () => {
        this.failedFilesDialogId = -1;
        this.failedFilesDialogValue = '';
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.failedFilesDialogId = id;
      })
      .catch(() => {
      });
  }

  /**
   * 文件条目菜单「完整文件名」：弹出完整值弹窗。
   * 条目点击保持弹操作菜单（菜单优先），完整名称由菜单项进入，可看全（弹窗内可长按选择复制）。
   */
  private openFullNameDialog(file: SessionFile): void {
    if (file.fileName.length === 0) {
      return;
    }
    this.fullNameDialogValue = file.fileName;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.fullNameDialog();
      },
      onDidDisappear: () => {
        this.fullNameDialogId = -1;
        this.fullNameDialogValue = '';
      }
    };
    this.getUIContext()
      .getPromptAction()
      .openCustomDialog(dialogOptions)
      .then((id: number) => {
        this.fullNameDialogId = id;
      })
      .catch(() => {
      });
  }

  private closeFailedFilesDialog(): void {
    let dialogId: number = this.failedFilesDialogId;
    this.failedFilesDialogId = -1;
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_e) {
      }
    }
    this.failedFilesDialogValue = '';
  }

  private closeFullNameDialog(): void {
    let dialogId: number = this.fullNameDialogId;
    this.fullNameDialogId = -1;
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_e) {
      }
    }
    this.fullNameDialogValue = '';
  }

  /** 弹窗内容区必须在 @Builder 上下文创建，不能在普通回调中直接实例化组件。 */
  @Builder
  failedFilesDialogContent() {
    SingleValueDialogContent({ value: this.failedFilesDialogValue })
  }

  @Builder
  failedFilesDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.session_folder_failed_files'),
      contentBuilder: () => {
        this.failedFilesDialogContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.close'),
          action: () => {
            this.closeFailedFilesDialog();
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  @Builder
  fullNameDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.session_file_full_name'),
      contentBuilder: () => {
        this.fullNameDialogContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.close'),
          action: () => {
            this.closeFullNameDialog();
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  /** 弹窗内容区：组件实例必须在 @Builder 上下文中创建（不能在普通回调里直接调用）。 */
  @Builder
  fullNameDialogContent() {
    SingleValueDialogContent({ value: this.fullNameDialogValue })
  }

  @Builder
  checksumDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.session_detail_checksum_label'),
      contentBuilder: () => {
        this.checksumDialogContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.close'),
          action: () => {
            this.closeChecksumDialog();
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  /** 弹窗内容区：组件实例必须在 @Builder 上下文中创建（不能在普通回调里直接调用）。 */
  @Builder
  checksumDialogContent() {
    SingleValueDialogContent({ value: this.checksumDialogValue })
  }

  @Builder
  filePreviewDialog() {
    CustomContentDialogV2({
      primaryTitle: $r('app.string.session_file_preview'),
      contentBuilder: () => {
        this.filePreviewContent();
      },
      buttons: [
        new AdvancedDialogV2Button({
          content: $r('app.string.close'),
          action: () => {
            this.closeFilePreviewDialog();
          }
        })
      ]
    })
      .constraintSize({
        maxWidth: getDialogMaxWidthVp(DialogWidthKind.CONTENT, this.breakpointInfo.widthBreakpoint,
          this.windowSize.width)
      })
  }

  @Builder
  filePreviewContent() {
    if (this.filePreviewUnavailable) {
      Text($r('app.string.session_file_preview_unavailable'))
        .width('100%')
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
    } else {
      Column({ space: DesignTokens.space.xxs }) {
        // 截断预览时明确说明，避免误当全文
        if (this.filePreviewTruncated) {
          Text($r('app.string.session_file_preview_over_limit'))
            .width('100%')
            .fontSize(DesignTokens.regularFont.bodyS)
            .fontColor($r('app.color.warning_text'))
        }
        Scroll() {
          Text(this.filePreviewText)
            .width('100%')
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .textAlign(this.filePreviewTextAlign())
            .wordBreak(WordBreak.BREAK_ALL)
            .copyOption(CopyOptions.LocalDevice)
            .onAreaChange((_oldValue: Area, newValue: Area) => {
              // 记录内容区可用宽度（vp），供单行/多行对齐判定
              if (typeof newValue.width === 'number') {
                this.filePreviewContentWidth = newValue.width;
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

  /** 预览弹窗文本对齐：单行居中、多行左对齐（按单行测量宽度与内容区可用宽度比较判定）。 */
  private filePreviewTextAlign(): TextAlign {
    return resolveSingleLineTextAlign(this.getUIContext(), this.filePreviewText,
      DesignTokens.regularFont.bodyM, this.filePreviewContentWidth);
  }

  /** 内联预览文件（会话仅一个文本类文件时用于两条出口）。 */
  private inlinePreviewFile(): SessionFile | undefined {
    let files = this.viewModel.detailFiles();
    return files.length > 0 ? files[0] : undefined;
  }

  private openInlineFileLocation(): void {
    let file = this.inlinePreviewFile();
    if (file !== undefined) {
      this.handleOpenLocation(file);
    }
  }

  private openInlineFileWithApp(): void {
    let file = this.inlinePreviewFile();
    if (file !== undefined) {
      this.handleOpenWithApp(file);
    }
  }

  /** 内联预览文件是否为应用私有文本（沙箱落盘，仅目录出口无意义）。 */
  private isInlineFileSandboxText(): boolean {
    let file = this.inlinePreviewFile();
    return file !== undefined && this.viewModel.isSandboxTextFile(file);
  }

  /** 复制文本消息内容：写剪贴板成功后由协议适配器完成收尾（对照原 MTA 文本接收流程）。 */
  private copyTextMessage(): void {
    // 复制口径与多文件清单/接收历史一致：文件优先（200KB 上限截断）、描述符兜底
    let result = this.viewModel.copyableTextMessage();
    if (result.text.length === 0) {
      return;
    }
    if (!copyText(result.text)) {
      this.showToast($r('app.string.copy_failed'));
      return;
    }
    // 协议收尾：文本消息会话经适配器 confirm 回接受 ack，不进入下载流程
    this.viewModel.confirm();
    if (result.truncated) {
      let hint: string = getStringSync(this.getUIContext(), $r('app.string.copy_truncated_message'))
        .replace('%s', formatSizeDetailed(TEXT_READ_MAX_BYTES));
      this.showToast(hint);
      return;
    }
    this.showToast($r('app.string.copy_success'));
  }

  /** 指纹验证：跳转验证页（本地指纹 ↔ 对端指纹）。 */
  private openVerify(): void {
    let params: VerifyPageParams = {
      localFingerprint: getServerFingerprint(),
      remoteFingerprint: this.viewModel.peerFingerprint()
    };
    this.pathStack.pushPathByName('VerifyPage', params);
  }

  private stageTextOf(): ResourceStr {
    let session = this.viewModel.session;
    if (session === undefined) {
      return '';
    }
    return session.stageText;
  }

  /** 离散阶段文案是否非空（资源对象视为非空）。 */
  private hasStageText(): boolean {
    let text = this.stageTextOf();
    return typeof text === 'string' ? text.length > 0 : true;
  }

  /** 对端标题解析为可拼接字符串：字符串直出，资源经当前 UI 上下文解析。 */
  private peerTitleText(): string {
    let title = this.viewModel.display.peerTitle;
    if (typeof title === 'string') {
      return title;
    }
    return getStringSync(this.getUIContext(), title);
  }

  /**
   * 是否存在可展示的底部动作：无动作时不占位（终态返回由系统手势/标题栏承担）。
   * 文本消息会话在待确认或进行中可取消时占用底部操作区，其余阶段不占位。
   */
  private hasActions(): boolean {
    if (this.viewModel.isTextMessageSession()) {
      return this.viewModel.canConfirm() || this.viewModel.canCancel();
    }
    return this.viewModel.canConfirm() || this.viewModel.canDecline() || this.viewModel.canCancel();
  }

  /**
   * 标题栏菜单：指纹验证（次级入口，不占用底部动作区）。
   * 「保存到相册」不设整会话入口：接收成功后由设置项驱动自动提示；单个媒体文件的保存入口
   * 位于文件清单条目的操作菜单（按文件精确标记，见 SessionFileList）。
   * 图标以资源引用传入、档位留空（组件默认档位），尺寸与返回箭头相当；
   * 返回箭头由组件承载，保持系统默认尺寸。
   */
  private buildTitleMenu(): HdsNavigationMenuContentOptions {
    let items: Array<HdsNavigationMenuItemOptions> = [];
    if (this.viewModel.canVerify()) {
      items.push({
        content: {
          icon: $r('sys.symbol.checkmark_shield_fill'),
          label: $r('app.string.verify_button'),
          action: () => {
            this.openVerify();
          }
        }
      });
    }
    return { value: items };
  }

  /** 取消为独立显式操作：先确认再执行（对齐旧传输页的中止确认）。 */
  private confirmCancel(): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.session_detail_cancel_confirm_title'),
      message: $r('app.string.session_detail_cancel_confirm_message'),
      primaryButton: {
        value: $r('app.string.dialog_cancel'),
        action: () => {
        }
      },
      secondaryButton: {
        value: $r('app.string.dialog_confirm'),
        action: () => {
          this.viewModel.cancelTransfer();
        }
      }
    });
  }

  /** 打开文本消息内容中的链接（仅内容为 URL 时可达）。 */
  private openTextLink(): void {
    let url: string = this.viewModel.textPreview().trim();
    let context = this.context;
    if (context === undefined || url.length === 0) {
      return;
    }
    context.openLink(url).catch((e: Object): void => {
      logger.warn('打开文本链接失败：' + String(e));
    });
  }

  private speedText(): string {
    if (this.viewModel.speed <= 0) {
      return getStringSync(this.getUIContext(), $r('app.string.session_detail_placeholder'));
    }
    return formatSpeed(this.viewModel.speed);
  }

  private etaText(): string {
    if (this.viewModel.etaSeconds < 0) {
      return getStringSync(this.getUIContext(), $r('app.string.session_detail_placeholder'));
    }
    return formatDuration(this.viewModel.etaSeconds);
  }

  /** 总进度与速度/剩余时间（字节口径；无字节进度协议回退离散阶段文案）。 */
  @Builder
  progressBlock() {
    if (this.viewModel.hasByteProgress()) {
      Column({ space: DesignTokens.space.tiny }) {
        // 汇总行：文件数 + 总大小（左）与整体进度（右）
        Row({ space: DesignTokens.space.sm }) {
          Text($r('app.string.send_file_count_total', this.viewModel.fileCount(),
            formatSizeDetailed(this.viewModel.session?.totalBytes ?? 0)))
            .fontSize(DesignTokens.regularFont.subtitleM)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          Text(Math.round(this.viewModel.percent()) + '%')
            .fontSize(DesignTokens.regularFont.subtitleM)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.brand_text'))
            .id('session_detail_overall_percent')
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        // 准备态（校验和计算中）：追加阶段文案行，不渲染传输速度/剩余时间（此时口径无意义）；
        // 其余进行中会话展示实时速度 + 预计剩余时间（不可用时占位符）
        if (this.viewModel.isPreparingState()) {
          Text(this.stageTextOf())
            .fontSize(DesignTokens.regularFont.bodyS)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
        } else {
          Row({ space: DesignTokens.space.md }) {
            Text(getStringSync(this.getUIContext(), $r('app.string.session_detail_speed')) + ' ' + this.speedText())
              .fontSize(DesignTokens.regularFont.bodyS)
              .fontColor($r('app.color.text_secondary'))
            Text(getStringSync(this.getUIContext(), $r('app.string.session_detail_eta')) + ' ' + this.etaText())
              .fontSize(DesignTokens.regularFont.bodyS)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .justifyContent(FlexAlign.End)
        }
      }
      .width('100%')
      .accessibilityGroup(true)
    } else if (this.hasStageText()) {
      Text(this.stageTextOf())
        .fontSize(DesignTokens.regularFont.bodyS)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
    }
  }

  /** 分区标题（三区块共用；与设置页分组标题同款，左右缩进对齐卡片内文字）。 */
  @Builder
  sectionTitle(title: ResourceStr) {
    Text(title)
      .fontSize(DesignTokens.regularFont.subtitleS)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
  }

  /**
   * 文本消息正文区：沿用有界高度的内层垂直滚动，内容超出时可上下滑动查看；
   * 由外层文本消息卡提供卡片容器，此处不再单独套卡片。
   */
  @Builder
  previewScrollableText() {
    Column() {
      Scroll() {
        Text(this.viewModel.textPreview())
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
          // 内联文本预览支持长按自由选择复制（排版与不可用降级不变）
          .copyOption(CopyOptions.LocalDevice)
          .id('session_detail_text_content')
      }
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(getPageScrollBarState())
      .edgeEffect(EdgeEffect.Spring)
      .align(Alignment.Top)
      .width('100%')
      .constraintSize({ maxHeight: 240 })
    }
    .width('100%')
  }

  /** 内联文本消息对应的逐文件阶段（状态徽标与文件条目同源）。 */
  private textFileStage(): SessionFileStage {
    let file = this.inlinePreviewFile();
    return file !== undefined ? file.stage : SessionFileStage.waiting;
  }

  /**
   * 文本消息卡：与文件条目同款卡片结构。
   * 卡头为消息图标 + 方向标题 + 状态徽标，分隔线下为正文；
   * 正常/超限/不可用三种状态共用同一张卡，超限截断提示、操作按钮与 URL 入口均收在卡内。
   */
  @Builder
  textMessageCard() {
    Column() {
      Row({ space: DesignTokens.space.sm }) {
        FileEntryThumb({
          path: '',
          fileType: 'text/plain',
          fileName: '',
          isMessage: true
        })

        Text(this.viewModel.isOutbound() ?
          $r('app.string.session_detail_text_to_device', this.peerTitleText()) :
          $r('app.string.session_detail_text_from_device', this.peerTitleText()))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .wordBreak(WordBreak.BREAK_ALL)
          .layoutWeight(1)
          .id('session_detail_text_title')

        Text(sessionFileStageLabel(this.textFileStage()))
          .fontSize(DesignTokens.regularFont.captionM)
          .fontColor(sessionFileStageColor(this.textFileStage()))
          .backgroundColor(sessionFileStageBgColor(this.textFileStage()))
          .padding({
            left: DesignTokens.space.tiny,
            right: DesignTokens.space.tiny,
            top: DesignTokens.space.mini,
            bottom: DesignTokens.space.mini
          })
          .borderRadius(DesignTokens.radius.sm)
      }
      .width('100%')
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)

      Divider()
        .color($r('app.color.border_light'))
        .strokeWidth(DesignTokens.component.borderSlim)
        .margin({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })

      if (this.viewModel.previewOverLimit) {
        Text($r('app.string.session_file_preview_over_limit'))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.warning_text'))
          .width('100%')
          .margin({ bottom: DesignTokens.space.sm })
          .id('session_detail_preview_over_limit')
      }

      if (this.viewModel.previewUnavailable) {
        // 内联预览但内容不可用：卡内明确提示（不空白无响应）
        Text($r('app.string.session_file_preview_unavailable'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_secondary'))
          .textAlign(TextAlign.Center)
          .width('100%')
          .padding({ top: DesignTokens.space.lg, bottom: DesignTokens.space.lg })
          .id('session_detail_preview_unavailable')
      } else {
        // 正文：内容超出时卡内垂直滚动查看，不再限制显示行数
        this.previewScrollableText()
      }

      if (this.viewModel.previewOverLimit) {
        // 超限截断：保留「打开所在位置」与「用其他应用打开」出口；沙箱文本仅目录出口无意义不渲染
        Row({ space: DesignTokens.space.sm }) {
          if (!this.isInlineFileSandboxText()) {
            Button($r('app.string.history_open_directory'))
              .layoutWeight(1)
              .constraintSize({ minHeight: DesignTokens.size.thumbSm })
              .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
              .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
              .accessibilityText($r('app.string.history_open_directory'))
              .backgroundColor($r('app.color.bg_inset'))
              .fontColor($r('app.color.text_primary'))
              .borderRadius(DesignTokens.radius.max)
              .onClick(() => {
                this.openInlineFileLocation();
              })
          }
          Button($r('app.string.session_file_open_with_app'))
            .layoutWeight(1)
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
            .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
            .accessibilityText($r('app.string.session_file_open_with_app'))
            .backgroundColor($r('app.color.brand_solid'))
            .fontColor($r('app.color.text_on_color'))
            .borderRadius(DesignTokens.radius.max)
            .onClick(() => {
              this.openInlineFileWithApp();
            })
        }
        .width('100%')
        .margin({ top: DesignTokens.space.sm })
      } else if (!this.viewModel.previewUnavailable && isUrl(this.viewModel.textPreview())) {
        // 内容为 URL 时的「打开链接」入口（与正文同卡）
        Button($r('app.string.open_link'))
          .width('100%')
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .labelStyle(buttonLabelStyle(DesignTokens.regularFont.bodyM))
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .accessibilityText($r('app.string.open_link'))
          .margin({ top: DesignTokens.space.sm })
          .backgroundColor($r('app.color.brand_solid'))
          .fontColor($r('app.color.text_on_color'))
          .borderRadius(DesignTokens.radius.max)
          .onClick(() => {
            this.openTextLink();
          })
          .id('session_detail_text_open_link')
      }
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(DesignTokens.radius.lg)
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    .alignItems(HorizontalAlign.Start)
  }

  /** 逐文件清单卡片（普通批次与混合批次的独立文件共用）。 */
  @Builder
  fileListCard() {
    Column() {
      SessionFileList({
        viewModel: this.viewModel,
        onPreviewFile: (file: SessionFile) => {
          this.openFilePreview(file);
        },
        onOpenLocation: (file: SessionFile) => {
          this.handleOpenLocation(file);
        },
        onOpenWithApp: (file: SessionFile) => {
          this.handleOpenWithApp(file);
        },
        onCopyText: (file: SessionFile) => {
          this.copyFileText(file);
        },
        onSaveToGallery: (file: SessionFile) => {
          this.handleSaveToGallery(file);
        },
        onShowChecksum: (file: SessionFile) => {
          this.openChecksumDialog(file);
        },
        onShowFullName: (file: SessionFile) => {
          this.openFullNameDialog(file);
        },
        onShowFailedFiles: (file: SessionFile | undefined) => {
          this.openFailedFilesDialog(file);
        }
      })
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(DesignTokens.radius.lg)
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    .alignItems(HorizontalAlign.Start)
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

  // 页面左右页边距：按断点取值（窄屏 16vp，与改造前一致）
  private getContentSideMargin(): number {
    return getPageMargin(this.breakpointInfo.widthBreakpoint);
  }

  build() {
    HdsNavDestination() {
      // 悬浮式底部操作区：内容占满全高（可滚到操作区背后），操作区叠加于底部；
      // 滚动内容与底部操作区同宽（均按断点限宽），由 Stack 的水平居中语义居中
      Stack({ alignContent: Alignment.Bottom }) {
        Scroll(this.scroller) {
          Column({ space: DesignTokens.space.md }) {
            // ── 方向说明（实时会话与历史只读摘要共用；由展示描述符驱动，风格与分区标题一致） ──
            if (this.viewModel.isLoaded() && hasDisplayText(this.viewModel.display.directionLabel)) {
              Text(this.viewModel.display.directionLabel)
                .fontSize(DesignTokens.regularFont.subtitleS)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')
                .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
                .id('session_detail_direction')
            }

            if (this.viewModel.isLoaded()) {
              // ── 设备卡：位于文件区块上方独立展示（实时会话与历史条目统一取数） ──
              SessionHeader({
                display: this.viewModel.display,
                stage: this.viewModel.currentStage(),
                stageText: this.stageTextOf(),
                sourceLabel: this.viewModel.sourceLabel,
                peerFingerprint: this.viewModel.meta.peerFingerprint
              })

              // ── 大文件提示：待确认且达到阈值时展示风险提示（纯展示，不拦截确认） ──
              if (this.viewModel.needsLargeFileHint()) {
                Text($r('app.string.large_file_receive_hint'))
                  .fontSize(DesignTokens.regularFont.bodyS)
                  .fontColor($r('app.color.warning_text'))
                  .width('100%')
                  .padding(DesignTokens.space.sm)
                  .backgroundColor($r('app.color.warning_bg'))
                  .borderRadius(DesignTokens.radius.md)
                  .id('session_detail_large_file_hint')
              }

              if (this.viewModel.isInlinePreview()) {
                // ── 会话仅一个文本类文件：文本消息卡（与文件条目同款卡片结构，不渲染逐文件清单与字节进度）；
                //    正常/超限/不可用共用同一张卡 ──
                this.sectionTitle($r('app.string.session_detail_files'))
                this.textMessageCard()
              } else {
                // ── 总进度与速度/剩余时间：独立平铺于文件区块上方（历史条目无实时进度时不渲染） ──
                this.progressBlock()

                // ── 文件区块：分区标题 + 文件清单卡片（文本类条目提供点击预览入口） ──
                this.sectionTitle($r('app.string.session_detail_files'))
                this.fileListCard()
              }

              // ── 详情区块：分区标题 + 完整信息卡片（时间 / 性能 / 结果与错误 / 本机与标识） ──
              this.sectionTitle($r('app.string.session_detail_section_details'))
              SessionMetaSection({ viewModel: this.viewModel })

              // ── 时间线区块：分区标题 + 时间线卡片（实时会话与历史条目均有） ──
              this.sectionTitle($r('app.string.session_detail_timeline'))
              Column() {
                SessionTimeline({ events: this.viewModel.detailTimeline() })
              }
              .width('100%')
              .padding(DesignTokens.space.md)
              .backgroundColor($r('app.color.card_background'))
              .borderRadius(DesignTokens.radius.lg)
              .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
              .alignItems(HorizontalAlign.Start)
            } else {
              // 会话不存在（无效会话标识）：展示明确提示而非空白占位
              Text($r('app.string.session_detail_unavailable'))
                .fontSize(DesignTokens.regularFont.bodyM)
                .fontColor($r('app.color.text_secondary'))
                .margin({ top: DesignTokens.space.xl })
                .width('100%')
                .textAlign(TextAlign.Center)
            }
          }
          .width('100%')
          // 底部预留：悬浮操作区高度，保证末张卡片可完整滚出操作区之上
          .padding({
            left: this.getContentSideMargin(),
            right: this.getContentSideMargin(),
            top: DesignTokens.space.md,
            bottom: ACTION_AREA_CLEARANCE
          })
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .height('100%')
        // 宽屏限宽：内容限制在断点最大宽度内，由外层 Stack 的水平居中语义居中（页面背景仍铺满窗口）
        .constraintSize({ maxWidth: this.getContentMaxWidth() })
        .align(Alignment.Top)
        .scrollBar(getPageScrollBarState())
        .edgeEffect(EdgeEffect.Spring)
        // 滚动容器不裁剪：滚动中的内容可绘制到标题栏区域内，使毛玻璃背板有内容可透出
        .clip(false)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])

        // ── 底部固定操作区（按状态与能力渲染；同一时刻只呈现一组动作） ──
        if (this.hasActions()) {
          SessionActions({
            canConfirm: this.viewModel.canConfirm(),
            canDecline: this.viewModel.canDecline(),
            canCancel: this.viewModel.canCancel(),
            // 是否为对端发来的文本消息（与阶段无关）；动作为「关闭」+「复制」，关闭＝直接接受，复制＝写剪贴板成功后接受。
            // 本机外发方向（如网页下载本机分享的文本）走常规「拒绝」+「确认」
            isTextSession: this.viewModel.isTextMessageSession(),
            onConfirm: () => {
              this.viewModel.confirm();
            },
            onDecline: () => {
              this.viewModel.decline();
            },
            onCancel: () => {
              this.confirmCancel();
            },
            onCopyText: () => {
              this.copyTextMessage();
            }
          })
            .width('100%')
            // 与滚动内容同宽限宽：按钮与卡片左右边缘对齐，不在宽屏下横向拉伸
            .constraintSize({ maxWidth: this.getContentMaxWidth() })
            // 悬浮操作区自身完全透明（不设渐隐遮罩或半透明蒙板），按钮直接悬浮于内容之上；
            // 末条内容的可读性由滚动内容列的底部预留（ACTION_AREA_CLEARANCE）保证，不依赖遮罩遮挡
            .padding({
              left: this.getContentSideMargin(),
              right: this.getContentSideMargin(),
              top: DesignTokens.space.lg,
              bottom: DesignTokens.space.md
            })
        }
      }
      .width('100%')
      .height('100%')
      .padding({ left: this.getSidebarInsetVp() })
      .backgroundColor($r('app.color.page_background'))
      // 延伸安全区至屏幕最底：全面屏手势导航下系统导航条处不留白色小条（与验证/设备详情页一致）
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    // 子页面容器背景覆盖至标题栏区域：无内容经过时标题栏底色与页面背景一致，不露出系统默认底色
    .backgroundColor($r('app.color.page_background'))
    .titleBar(buildImmersiveTitleBar({
      title: $r('app.string.session_detail_title'),
      // 指纹验证与保存到相册移入标题栏菜单（次级入口，不占用底部动作区）
      menu: this.buildTitleMenu(),
      startPaddingVp: this.getTitlePadding().start,
      endPaddingVp: this.getTitlePadding().end
    }))
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .bindToScrollable([this.scroller])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onReady((ctx: NavDestinationContext) => {
      this.pathStack = ctx.pathStack;
    })
  }
}

// 路由表引用：SessionDetailPageBuilder(name, param)
@Builder
export function SessionDetailPageBuilder(name: string, param: Object) {
  SessionDetailPage({ pageParam: param })
}
