import { common, wantConstant, Want } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { AdvancedDialogV2Button, ConfirmDialogV2, promptAction, uiObserver, window } from '@kit.ArkUI';
import {
  DesignTokens
} from '../../common/DesignTokens';
import { getPageMargin } from '../../common/Breakpoints';
import { getSheetLayout, SheetLayout, useFitContentSheetHeight } from '../../common/PopupLayout';
import { isWidescreenSideBarActive } from '../../common/PageLayout';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import { copyText } from '../../utils/ClipboardUtil';
import { getStringSync } from '../../utils/ResourceUtil';
import { getDeviceType } from '../../service/repository/DeviceRepository';
import { buildDiagnosticLogAttachment } from '../../service/log/DiagnosticLogService';
import { LogAttachmentResult } from '../../model/LogFileTypes';
import { GallerySaveResult, MediaFileInfo } from '../../model/Types';
import { saveMediaToGallery } from '../../service/GallerySaveService';
import {
  SettingsViewModel
} from '../../viewmodel/SettingsViewModel';
import {
  CacheClearResult, clearAppCache, getAppCacheSize, hasActiveTransferSessions
} from '../../service/CacheCleanupService';
import { formatSizeDetailed } from '../../utils/FormatUtil';
import { subscribeOverlayClose, unsubscribeOverlayClose } from '../../utils/OverlayCloseBus';
import { CertificateSheet } from './CertificateSheet';
import { getAppContext } from '../../service/repository/AppCore';
import {
  a11yFocusBoxStyle,
  announceResource,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  cancelFocusRequests,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

// 更多设置分组（单卡片）：关于/评价/反馈/赞助/缓存/安全信息/诊断日志/恢复默认。
// 行间使用分隔线，入口行收敛为「标题 + 可选右侧值 + chevron」；恢复默认置于卡片底部居中红色文字行。
// 关于/反馈/评价/赞助/安全信息半屏弹窗直接绑定在本组件，各自独立。

// 反馈收件邮箱：邮箱路径统一写入收件人，避免用户手填出错
const FEEDBACK_MAIL_ADDRESS: string = 'springtwr@qq.com';

@ComponentV2
export struct MoreSettingsSection {
  // 系统宽度断点（随窗口尺寸变化自动刷新，半屏弹窗宽度断点化用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 窗口尺寸（vp）：弹窗宽度按窗口实际尺寸封顶
  @Env(SystemProperties.WINDOW_SIZE) windowSize: window.SizeInVP
  @Require @Param viewModel: SettingsViewModel
  @Local isShowFeedbackSheet: boolean = false
  @Local isShowAboutSheet: boolean = false
  @Local isShowSponsorSheet: boolean = false
  @Local isShowRateSheet: boolean = false
  @Local isShowCertificateSheet: boolean = false
  // 微信赞赏码是否在赞助弹窗内向下展开
  @Local sponsorShowWechat: boolean = false
  // 反馈邮件是否附带诊断日志（每次打开联系开发者弹窗时复位为不附带）
  @Local attachDiagnosticLogs: boolean = false
  // 赞赏码保存进行中：阻止连续点击生成重复图库条目，并避免缓存文件被并发清理
  @Local private savingSponsorCode: boolean = false
  // 当前缓存大小展示值：进入更多设置、点击入口与清理完成后刷新
  @Local private cacheSizeText: string = '0 B'
  // 当前打开的 A 类弹窗 id（接触开发者弹窗关闭时使用）
  private activeDialogId: number = -1
  // overlay 关闭半屏时抑制 onDisappear 的焦点回归，避免抢走新详情页焦点
  private suppressSheetFocusReturn: boolean = false
  // 新传输直达详情前的弹层收起：本组件只处理自己打开的半模态与弹窗
  private overlayCloseCallback: () => void = (): void => {
    this.suppressSheetFocusReturn = this.isShowAboutSheet || this.isShowRateSheet ||
      this.isShowFeedbackSheet || this.isShowSponsorSheet || this.isShowCertificateSheet;
    this.isShowAboutSheet = false;
    this.isShowRateSheet = false;
    this.isShowFeedbackSheet = false;
    this.isShowSponsorSheet = false;
    this.isShowCertificateSheet = false;
    this.closeActiveDialog(false);
    cancelFocusRequests(this);
  }

  aboutToAppear(): void {
    subscribeOverlayClose(this.overlayCloseCallback);
    this.refreshCacheSize();
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    unsubscribeOverlayClose(this.overlayCloseCallback);
  }
  // 打开诊断日志页意图：本组件不持有导航栈，经此上抛由持有栈的页面执行
  @Event onOpenDiagnosticLogs: () => void = () => {
  }

  @Builder
  feedbackSheetBuilder(): void {
    Column() {
      Column() {
        // 邮箱
        Row() {
          Image($r('app.media.ic_more_email'))
            .accessibilityLevel('no')
            .width(DesignTokens.size.iconXs)
            .height(DesignTokens.size.iconXs)

          Text($r('app.string.feedback_email'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .margin({ left: DesignTokens.space.sm })

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_feedback_email_entry', (): void => {
            this.openContactDeveloperDialog();
          });
        })
        .onClick(() => {
          this.openContactDeveloperDialog();
        })
        .focusable(true)
        .id('settings_feedback_email_entry')

        Divider().color($r('app.color.border_light'))

        // 代码仓库
        Row() {
          Image($r('app.media.ic_more_git'))
            .accessibilityLevel('no')
            .width(DesignTokens.size.iconXs)
            .height(DesignTokens.size.iconXs)

          Text($r('app.string.feedback_repo'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .margin({ left: DesignTokens.space.sm })

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityText($r('app.string.feedback_repo'))
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'feedback_repo', (): void => {
            this.openFeedbackRepo();
          });
        })
        .onClick(() => {
          this.openFeedbackRepo();
        })
        .focusable(true)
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

  @Builder
  sponsorSheetBuilder(): void {
    // 居中/矮屏收起按内容自适应高度；底部非矮屏收起与展开由 Scroll 承载可滚动
    if (this.sheetLayout().preferCenter ||
      (!this.sponsorShowWechat && useFitContentSheetHeight(false, this.windowSize.height))) {
      this.sponsorSheetContent()
    } else {
      Scroll() {
        this.sponsorSheetContent()
      }
      .width('100%')
      .height('100%')
      // 内容从顶部排列，避免内容少时在弹窗内垂直居中产生大片留白
      .align(Alignment.Top)
      .scrollBar(getPageScrollBarState())
      .edgeEffect(EdgeEffect.Spring)
    }
  }

  /** 赞助方式与微信赞赏码展开状态切换（同高级设置折叠动画）。 */
  private setSponsorWechatExpanded(expanded: boolean): void {
    this.getUIContext().animateTo({
      duration: 300,
      curve: Curve.FastOutSlowIn
    }, () => {
      this.sponsorShowWechat = expanded;
    });
  }

  /** 赞助弹窗内容：说明卡片 + 入口卡片（点击微信赞赏行向下展开赞赏码）。 */
  @Builder
  sponsorSheetContent(): void {
    Column() {
      Column() {
        Text($r('app.string.sponsor_message'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .textAlign(TextAlign.Center)
          .width('100%')
      }
      .width('100%')
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
      .padding(DesignTokens.space.lg)

      // 赞助方式入口卡片：与反馈弹窗一致的「图标 + 标题 + 箭头」行，替代大按钮
      Column() {
        Row() {
          Image($r('app.media.ic_more_afdian'))
            .accessibilityLevel('no')
            .width(DesignTokens.size.iconXs)
            .height(DesignTokens.size.iconXs)

          Text($r('app.string.sponsor_afdian'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .margin({ left: DesignTokens.space.sm })

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_sponsor_afdian_btn', (): void => {
            this.openSponsorAfdian();
          });
        })
        .onClick(() => {
          this.openSponsorAfdian();
        })
        .focusable(true)
        .id('settings_sponsor_afdian_btn')

        Divider().color($r('app.color.border_light'))

        Row() {
          Image($r('app.media.ic_more_wechat'))
            .accessibilityLevel('no')
            .width(DesignTokens.size.iconXs)
            .height(DesignTokens.size.iconXs)

          Text($r('app.string.sponsor_wechat'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .margin({ left: DesignTokens.space.sm })

          // 复用同一箭头并旋转 90°：收起朝右、展开朝下，与高级设置折叠一致
          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
            .rotate({ angle: this.sponsorShowWechat ? 90 : 0 })
        }
        .width('100%')
        .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityStateDescription(this.sponsorShowWechat ?
          $r('app.string.a11y_expanded') : $r('app.string.a11y_collapsed'))
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_sponsor_wechat_btn', (): void => {
            this.setSponsorWechatExpanded(!this.sponsorShowWechat);
          });
        })
        .onClick(() => {
          this.setSponsorWechatExpanded(!this.sponsorShowWechat);
        })
        .focusable(true)
        .id('settings_sponsor_wechat_btn')
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
      .margin({ top: DesignTokens.space.md })

      if (this.sponsorShowWechat) {
        this.sponsorWechatContent()
      }
    }
    .width('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
    .alignItems(HorizontalAlign.Start)
  }

  /** 微信赞赏码：收款码 + 扫码提示 + 保存到图库入口。 */
  @Builder
  sponsorWechatContent(): void {
    Column() {
      Column() {
        Image($r('app.media.ic_wechat_sponsor'))
          .accessibilityLevel('no')
          .width(220)
          .height(220)
          .objectFit(ImageFit.Contain)
          .borderRadius(DesignTokens.radius.md)
      }
      .width('100%')
      .padding(DesignTokens.space.md)
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })

      Text($r('app.string.sponsor_wechat_hint'))
        .fontSize(DesignTokens.regularFont.bodyM)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
        .width('100%')
        .margin({ top: DesignTokens.space.md })

      // SaveButton 安全控件：点击即授权，授权后复用 saveMediaToGallery 写入图库
      // 安全控件不支持 margin，用容器包裹拉开与上方提示的间距
      Column() {
        // 系统安全控件由系统按语言渲染内建文本且不提供 accessibilityText，规则无法识别
        // eslint-disable-next-line @correctness/accessibility-label-check
        SaveButton({
          icon: SaveIconStyle.FULL_FILLED,
          text: SaveDescription.SAVE_TO_GALLERY,
          buttonType: ButtonType.Capsule
        })
          .width('100%')
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          // 与设备详情「验证设备」按钮保持一致的蓝底白字与常规档正文字号
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_on_color'))
          .iconColor($r('app.color.text_on_color'))
          .backgroundColor($r('app.color.brand_solid'))
          .enabled(!this.savingSponsorCode)
          .onClick((_event: ClickEvent, result: SaveButtonOnClickResult) => {
            this.saveWechatSponsorCode(result);
          })
          .id('settings_sponsor_wechat_save_btn')
      }
      .width('100%')
      .margin({ top: DesignTokens.space.lg })
    }
    .width('100%')
    .margin({ top: DesignTokens.space.md })
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 保存微信赞赏码到图库：SaveButton 已完成临时授权，本方法把内置图片写入缓存并复用
   * saveMediaToGallery 写库，结束后清理缓存副本。
   */
  private async saveWechatSponsorCode(result: SaveButtonOnClickResult): Promise<void> {
    if (this.savingSponsorCode) {
      return;
    }
    let ui = this.getUIContext();
    if (result !== SaveButtonOnClickResult.SUCCESS) {
      ui.getPromptAction().showToast({ message: $r('app.string.gallery_save_failed'), duration: 1500 });
      announceResource(ui, $r('app.string.gallery_save_failed'));
      return;
    }
    this.savingSponsorCode = true;
    let path: string = '';
    try {
      let context = ui.getHostContext() as common.UIAbilityContext;
      path = context.cacheDir + '/wechat_sponsor.png';
      let bytes: Uint8Array = context.resourceManager.getMediaContentSync($r('app.media.ic_wechat_sponsor').id);
      let file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        // 复制为独立缓冲区再写，避免资源字节是更大缓冲区的视图时写入多余内容
        let content: Uint8Array = bytes.slice();
        fs.writeSync(file.fd, content.buffer);
      } finally {
        fs.closeSync(file);
      }
      let mediaFile: MediaFileInfo = {
        filePath: path,
        fileName: 'wechat_sponsor.png',
        fileType: 'image/png',
        isImage: true
      };
      let saveResult: GallerySaveResult = await saveMediaToGallery(context, [mediaFile]);
      let saveMessage: Resource = saveResult.successCount > 0 ? $r('app.string.gallery_save_success') :
        $r('app.string.gallery_save_failed');
      ui.getPromptAction().showToast({ message: saveMessage, duration: 1500 });
      announceResource(ui, saveMessage);
    } catch (_e) {
      ui.getPromptAction().showToast({ message: $r('app.string.gallery_save_failed'), duration: 1500 });
      announceResource(ui, $r('app.string.gallery_save_failed'));
    } finally {
      this.savingSponsorCode = false;
      if (path.length > 0) {
        try {
          fs.unlinkSync(path);
        } catch (_e) {
          // 缓存文件可能未创建，忽略清理失败
        }
      }
    }
  }

  /**
   * 缓存清理入口：赞赏码保存或传输进行中时给出提示；确认后由缓存清理服务执行，
   * 只清理临时文件。
   */
  private requestClearCache(): void {
    let cacheBytes: number = getAppCacheSize();
    this.cacheSizeText = formatSizeDetailed(cacheBytes);
    if (cacheBytes === 0) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.clear_cache_empty'),
        duration: 2000
      });
      announceResource(this.getUIContext(), $r('app.string.clear_cache_empty'));
      return;
    }
    if (this.savingSponsorCode || hasActiveTransferSessions()) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.clear_cache_busy'),
        duration: 2000
      });
      announceResource(this.getUIContext(), $r('app.string.clear_cache_busy'));
      return;
    }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.clear_cache_title'),
      message: $r('app.string.clear_cache_confirm'),
      primaryButton: {
        value: $r('app.string.dialog_cancel'),
        action: () => {
        }
      },
      secondaryButton: {
        value: $r('app.string.dialog_confirm'),
        action: () => {
          let result: CacheClearResult = clearAppCache();
          let message: ResourceStr = $r('app.string.clear_cache_failed');
          if (result.status === 'cleared') {
            let remainingBytes: number = getAppCacheSize();
            this.cacheSizeText = formatSizeDetailed(remainingBytes);
            if (result.bytes === 0) {
              message = remainingBytes === 0 ? $r('app.string.clear_cache_empty') :
                $r('app.string.clear_cache_failed');
            } else {
              message = getStringSync(this.getUIContext(), $r('app.string.clear_cache_success'))
                .replace('%s', formatSizeDetailed(result.bytes));
            }
          } else if (result.status === 'busy') {
            message = $r('app.string.clear_cache_busy');
          }
          this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
          announceResource(this.getUIContext(), message);
        }
      }
    });
  }

  /** 刷新缓存大小展示值。 */
  private refreshCacheSize(): void {
    this.cacheSizeText = formatSizeDetailed(getAppCacheSize());
  }

  // 证书半屏弹窗内容：三段 PEM 展示 + 重置证书
  @Builder
  certificateSheetBuilder(): void {
    CertificateSheet()
  }

  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowSize.width,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  // 证书半屏弹窗参数：底部弹窗多挡位可拖拽（detents），居中弹窗高度取 90%
  private buildCertificateSheetOptions(widthBp: WidthBreakpoint): SheetOptions {
    let layout: SheetLayout = getSheetLayout(widthBp, this.windowSize.width,
      isWidescreenSideBarActive(widthBp, this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
    if (layout.preferCenter) {
      // 居中弹窗：高度取 90%（系统最大高度为窗口短边 90%）
      return {
        width: layout.width,
        preferType: SheetType.CENTER,
        height: '90%',
        blurStyle: BlurStyle.Regular,
        title: {
          title: $r('app.string.security_info_title'),
          subtitle: $r('app.string.security_info_desc')
        },
        showClose: true,
        onDisappear: (): void => {
          if (this.suppressSheetFocusReturn) {
            this.suppressSheetFocusReturn = false;
            return;
          }
          requestFocusAfterLayout(this, 'settings_certificate_entry', 150);
        }
      };
    }
    // 底部弹窗：设置 detents 后 height 被忽略，首元素为初始高度，可拖拽切换挡位
    return {
      width: layout.width,
      preferType: SheetType.BOTTOM,
      detents: ['60%', '90%'],
      blurStyle: BlurStyle.Regular,
      title: {
        title: $r('app.string.security_info_title'),
        subtitle: $r('app.string.security_info_desc')
      },
      showClose: true,
      onDisappear: (): void => {
        if (this.suppressSheetFocusReturn) {
          this.suppressSheetFocusReturn = false;
          return;
        }
        requestFocusAfterLayout(this, 'settings_certificate_entry', 150);
      }
    };
  }

  @Builder
  rateSheetBuilder(): void {
    Column() {
      Column() {
        Text($r('app.string.rate_message'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .textAlign(TextAlign.Center)
          .width('100%')
      }
      .width('100%')
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
      .padding(DesignTokens.space.lg)

      // 评分入口：与反馈/赞助弹窗一致的「图标 + 标题 + 箭头」卡片行
      Column() {
        Row() {
          Image($r('app.media.ic_more_appgallery'))
            .accessibilityLevel('no')
            .width(DesignTokens.size.iconXs)
            .height(DesignTokens.size.iconXs)

          Text($r('app.string.rate_go'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .margin({ left: DesignTokens.space.sm })

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_rate_go_btn', (): void => {
            this.openAppGalleryRate();
          });
        })
        .onClick(() => {
          this.openAppGalleryRate();
        })
        .focusable(true)
        .id('settings_rate_go_btn')
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
      .margin({ top: DesignTokens.space.md })
    }
    .width('100%')
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
  }

  /** 设备类型取值（mobile / desktop / tablet）转展示文案，与「本机信息」同一套资源。 */
  private deviceTypeText(): string {
    let type: string = getDeviceType();
    let res: Resource = $r('app.string.device_type_mobile');
    if (type === 'desktop') {
      res = $r('app.string.device_type_desktop');
    } else if (type === 'tablet') {
      res = $r('app.string.device_type_tablet');
    }
    return getStringSync(this.getUIContext(), res);
  }

  /** 反馈邮件标题：固定主题，便于收件方在邮件列表里识别。 */
  private buildFeedbackMailSubject(): string {
    return getStringSync(this.getUIContext(), $r('app.string.feedback_mail_subject'));
  }

  /**
   * 反馈邮件正文：先留出填写位置，再附定位所需的版本与设备类型，最后列出可选补充项。
   * 可选段落只保留空行，由用户自行补内容。
   */
  private buildFeedbackMailBody(): string {
    let ui = this.getUIContext();
    let versionLine = getStringSync(ui, $r('app.string.feedback_mail_body_version'))
      .replace('%s', this.viewModel.handySendVersion);
    let deviceLine = getStringSync(ui, $r('app.string.feedback_mail_body_device'))
      .replace('%s', this.deviceTypeText());
    let lines: Array<string> = [
      getStringSync(ui, $r('app.string.feedback_mail_body_intro')),
      '',
      '',
      getStringSync(ui, $r('app.string.feedback_mail_body_meta_title')),
      versionLine,
      deviceLine,
      '',
      getStringSync(ui, $r('app.string.feedback_mail_body_steps')),
      '',
      getStringSync(ui, $r('app.string.feedback_mail_body_screenshots')),
      '',
      getStringSync(ui, $r('app.string.feedback_mail_body_logs'))
    ];
    return lines.join('\n');
  }

  /**
   * 邮箱反馈：先按系统邮件扩展面板拉起（安装多个邮件应用时由用户在面板中选择），
   * 面板不可用（无接入 ComposeMail 的邮件应用）时回退 mailto 隐式拉起默认邮件应用。
   * 勾选附带日志时先把全部诊断日志打包为 ZIP，再随面板意图以只读 URI 授权给邮件应用；
   * 打包失败、日志为空或回退 mailto（不支持附件）时，在正文补充手动附带的提示。
   */
  private openFeedbackMail(attachLogs: boolean): void {
    let context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let subject: string = this.buildFeedbackMailSubject();
    let body: string = this.buildFeedbackMailBody();
    if (!attachLogs) {
      this.startFeedbackMail(context, subject, body, '');
      return;
    }
    buildDiagnosticLogAttachment(context).then((attachment: LogAttachmentResult) => {
      if (attachment.status === 'ready') {
        this.startFeedbackMail(context, subject, body, attachment.filePath);
      } else {
        this.startFeedbackMail(context, subject, this.appendManualAttachNote(body), '');
      }
    }).catch(() => {
      this.startFeedbackMail(context, subject, this.appendManualAttachNote(body), '');
    });
  }

  /** 提示用户手动导出并附带日志：用于打包失败或当前邮件应用不支持附件。 */
  private appendManualAttachNote(body: string): string {
    let note: string = getStringSync(this.getUIContext(), $r('app.string.feedback_mail_logs_manual_attach'));
    return body + '\n' + note;
  }

  /** 拉起邮件应用；attachmentPath 非空时以只读 URI 附带该文件。 */
  private startFeedbackMail(context: common.UIAbilityContext, subject: string, body: string,
    attachmentPath: string): void {
    let wantParam: Record<string, Object> = {
      'sceneType': 1,
      // 邮件类扩展面板要求字符串参数统一 encodeURI 编码
      'email': [encodeURI(FEEDBACK_MAIL_ADDRESS)],
      'subject': encodeURI(subject),
      'body': encodeURI(body)
    };
    if (attachmentPath.length > 0) {
      wantParam['ability.params.stream'] = [encodeURI(fileUri.getUriFromPath(attachmentPath))];
      // 附件 URI 位于应用沙箱，需同时授予目标应用至少读权限
      wantParam['ability.want.params.uriPermissionFlag'] = wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION;
    }
    let callback: common.AbilityStartCallback = {
      onError: () => {
      },
      onResult: () => {
      }
    };
    context.startAbilityByType('mail', wantParam, callback).catch((_e: BusinessError) => {
      // mailto 不支持附件：原本要附带日志时在正文补充手动附带的提示
      let fallbackBody: string = attachmentPath.length > 0 ? this.appendManualAttachNote(body) : body;
      let want: Want = {
        action: 'ohos.want.action.sendToData',
        // query 段用 encodeURIComponent：正文含换行与中文，且需转义 & 与 =
        uri: `mailto:${FEEDBACK_MAIL_ADDRESS}?subject=${encodeURIComponent(subject)}` +
          `&body=${encodeURIComponent(fallbackBody)}`
      };
      context.startAbility(want).catch((_err: BusinessError) => {
        // 设备可能未安装邮件应用
      });
    });
  }

  // ── DialogV2 弹窗：联系开发者（A 类 ConfirmDialogV2，带附带日志复选） ──

  private openContactDeveloperDialog(): void {
    this.attachDiagnosticLogs = false;
    let dialogOptions: promptAction.CustomDialogOptions = {
      builder: () => {
        this.contactDeveloperDialog();
      },
      onDidDisappear: (): void => {
        this.handleDialogDismissed();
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

  private handleDialogDismissed(): void {
    if (this.activeDialogId >= 0) {
      this.activeDialogId = -1;
      requestFocusAfterLayout(this, 'settings_feedback_email_entry', 150);
    }
  }

  private closeActiveDialog(restoreFocus: boolean = true): void {
    if (this.activeDialogId >= 0) {
      let dialogId: number = this.activeDialogId;
      this.activeDialogId = -1;
      this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      if (restoreFocus) {
        requestFocusAfterLayout(this, 'settings_feedback_email_entry', 150);
      }
    }
  }

  @Builder
  contactDeveloperDialog() {
    ConfirmDialogV2({
      title: $r('app.string.contact_developer_title'),
      content: FEEDBACK_MAIL_ADDRESS,
      checkTips: $r('app.string.contact_developer_attach_logs'),
      checked: this.attachDiagnosticLogs,
      onCheckedChange: (checked: boolean) => {
        this.attachDiagnosticLogs = checked;
      },
      primaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.contact_developer_copy'),
        action: () => {
          if (copyText(FEEDBACK_MAIL_ADDRESS)) {
            this.getUIContext()
              .getPromptAction()
              .showToast({ message: $r('app.string.copy_success'), duration: 1500 });
              announceResource(this.getUIContext(), $r('app.string.copy_success'));
          }
          this.closeActiveDialog();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: $r('app.string.contact_developer_send'),
        action: () => {
          this.closeActiveDialog();
          this.openFeedbackMail(this.attachDiagnosticLogs);
        }
      })
    })
  }

  @Builder
  aboutSheetBuilder(): void {
    Column() {
      // 版本信息卡片
      Column() {
        Row() {
          Text($r('app.string.about_handysend_version'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_secondary'))
            .layoutWeight(1)
          Text(this.viewModel.handySendVersion)
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .fontWeight(FontWeight.Medium)
        }
        .width('100%')
        .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)

        Divider().color($r('app.color.border_light'))

        Row() {
          Text($r('app.string.about_protocol_version'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_secondary'))
            .layoutWeight(1)
          Text(this.viewModel.protocolVersion)
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .fontWeight(FontWeight.Medium)
        }
        .width('100%')
        .padding({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
      .borderRadius(DesignTokens.radius.lg)
      .backgroundColor($r('app.color.card_background'))
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })

      // 仓库地址卡片
      Column() {
        Column() {
          Text($r('app.string.about_project_url_title'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_tertiary'))
            .margin({ bottom: DesignTokens.space.tiny })

          Text('https://gitcode.com/springtwr/HandySend')
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.brand_text'))
            .fontWeight(FontWeight.Medium)
            .padding({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
            .textAlign(TextAlign.Center)
            .width('100%')
            .backgroundColor($r('app.color.brand_soft_bg'))
            .borderRadius(DesignTokens.radius.md)
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'about_project_url', (): void => {
                this.openProjectUrl();
              });
            })
            .onClick(() => {
              this.openProjectUrl();
            })
            .focusable(true)
            .gesture(
              LongPressGesture().onAction(() => {
                if (copyText('https://gitcode.com/springtwr/HandySend')) {
                  this.getUIContext()
                    .getPromptAction()
                    .showToast({ message: $r('app.string.copy_success'), duration: 1500 });
                    announceResource(this.getUIContext(), $r('app.string.copy_success'));
                }
              })
            )
        }
        .width('100%')

        Divider().color($r('app.color.border_light'))
          .margin({ top: DesignTokens.space.md, bottom: DesignTokens.space.md })

        Column() {
          Text($r('app.string.about_localsend_url_title'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_tertiary'))
            .margin({ bottom: DesignTokens.space.tiny })

          Text('https://github.com/localsend/localsend')
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.brand_text'))
            .fontWeight(FontWeight.Medium)
            .padding({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
            .textAlign(TextAlign.Center)
            .width('100%')
            .backgroundColor($r('app.color.brand_soft_bg'))
            .borderRadius(DesignTokens.radius.md)
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'about_localsend_url', (): void => {
                this.openLocalSendUrl();
              });
            })
            .onClick(() => {
              this.openLocalSendUrl();
            })
            .focusable(true)
            .gesture(
              LongPressGesture().onAction(() => {
                if (copyText('https://github.com/localsend/localsend')) {
                  this.getUIContext()
                    .getPromptAction()
                    .showToast({ message: $r('app.string.copy_success'), duration: 1500 });
                    announceResource(this.getUIContext(), $r('app.string.copy_success'));
                }
              })
            )
        }
        .width('100%')
      }
      .width('100%')
      .padding(DesignTokens.space.md)
      .borderRadius(DesignTokens.radius.lg)
      .backgroundColor($r('app.color.card_background'))
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
      .margin({ top: DesignTokens.space.md, bottom: DesignTokens.space.lg })
    }
    .padding({
      left: getPageMargin(this.breakpointInfo.widthBreakpoint),
      right: getPageMargin(this.breakpointInfo.widthBreakpoint),
      bottom: DesignTokens.space.lg
    })
  }

  private openFeedbackRepo(): void {
    let context: common.UIAbilityContext | undefined = getAppContext();
    if (context === undefined) {
      return;
    }
    context.openLink('https://gitcode.com/springtwr/HandySend/issues').catch((_e: Object) => {
      // 浏览器可能不可用
    });
  }

  private openSponsorAfdian(): void {
    let context: common.UIAbilityContext | undefined = getAppContext();
    if (context === undefined) {
      return;
    }
    context.openLink('https://ifdian.net/a/springtwr').catch((_e: Object) => {
      // 浏览器可能不可用
    });
  }

  private openAppGalleryRate(): void {
    let context: common.UIAbilityContext | undefined = getAppContext();
    if (context === undefined) {
      return;
    }
    let bundleName: string = context.abilityInfo.bundleName;
    let deepLink: string = `store://appgallery.huawei.com/app/detail?id=${bundleName}&action=write-review`;
    let want: Want = {
      action: 'ohos.want.action.appdetail',
      uri: deepLink
    };
    context.startAbility(want).catch((_e: BusinessError) => {
      // AppGallery 可能不可用（例如在模拟器上）
    });
  }

  private openProjectUrl(): void {
    let context: common.UIAbilityContext | undefined = getAppContext();
    if (context === undefined) {
      return;
    }
    context.openLink('https://gitcode.com/springtwr/HandySend').catch((_e: Object) => {
    });
  }

  private openLocalSendUrl(): void {
    let context: common.UIAbilityContext | undefined = getAppContext();
    if (context === undefined) {
      return;
    }
    context.openLink('https://github.com/localsend/localsend').catch((_e: Object) => {
    });
  }

  private confirmRestoreDefaults(): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.restore_defaults'),
      message: hasActiveTransferSessions() ?
        $r('app.string.restore_defaults_confirm_interrupt') :
        $r('app.string.restore_defaults_confirm'),
      primaryButton: {
        value: $r('app.string.dialog_cancel'),
        action: () => {
        }
      },
      secondaryButton: {
        value: $r('app.string.dialog_confirm'),
        action: () => {
          this.viewModel.restoreDefaults();
        }
      }
    });
  }

  build() {
    Column() {
      // 卡片（标题由设置分组统一渲染）
      Column() {
        // 关于（右侧展示版本号）
        Row() {
          Text($r('app.string.about_card_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row() {
            Text(this.viewModel.handySendVersion)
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
          handleKeyboardActivation(event, this, 'settings_about_entry', (): void => {
            this.isShowAboutSheet = true;
          });
        })
        .onClick(() => {
          this.isShowAboutSheet = true;
        })
        .focusable(true)
        .id('settings_about_entry')
        .bindSheet($$this.isShowAboutSheet, this.aboutSheetBuilder(), {
          // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 避免内容少时弹层过矮
          height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
            SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
          width: this.sheetLayout().width,
          preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.about_card_label'),
            subtitle: $r('app.string.about_description')
          },
          showClose: true,
          onDisappear: (): void => {
            if (this.suppressSheetFocusReturn) {
              this.suppressSheetFocusReturn = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_about_entry', 150);
          }
        })

        Divider().color($r('app.color.border_light'))

        // 评价
        Row() {
          Text($r('app.string.rate_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_rate_entry', (): void => {
            this.isShowRateSheet = true;
          });
        })
        .onClick(() => {
          this.isShowRateSheet = true;
        })
        .focusable(true)
        .id('settings_rate_entry')
        .bindSheet($$this.isShowRateSheet, this.rateSheetBuilder(), {
          // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 避免内容少时弹层过矮
          height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
            SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
          width: this.sheetLayout().width,
          preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.rate_label'),
            subtitle: $r('app.string.rate_description')
          },
          showClose: true,
          onDisappear: (): void => {
            if (this.suppressSheetFocusReturn) {
              this.suppressSheetFocusReturn = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_rate_entry', 150);
          }
        })

        Divider().color($r('app.color.border_light'))

        // 反馈
        Row() {
          Text($r('app.string.feedback_title'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_feedback_entry', (): void => {
            this.isShowFeedbackSheet = true;
          });
        })
        .onClick(() => {
          this.isShowFeedbackSheet = true;
        })
        .focusable(true)
        .id('settings_feedback_entry')
        .bindSheet($$this.isShowFeedbackSheet, this.feedbackSheetBuilder(), {
          // 居中/矮屏按内容自适应，底部非矮屏用 MEDIUM 避免内容少时弹层过矮
          height: useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
            SheetSize.FIT_CONTENT : SheetSize.MEDIUM,
          width: this.sheetLayout().width,
          preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.feedback_title'),
            subtitle: $r('app.string.feedback_desc')
          },
          showClose: true,
          onDisappear: (): void => {
            if (this.suppressSheetFocusReturn) {
              this.suppressSheetFocusReturn = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_feedback_entry', 150);
          }
        })

        Divider().color($r('app.color.border_light'))

        // 赞助
        Row() {
          Text($r('app.string.sponsor_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_sponsor_entry', (): void => {
            // 每次打开都从赞助方式列表开始
            this.sponsorShowWechat = false;
            this.isShowSponsorSheet = true;
          });
        })
        .onClick(() => {
          // 每次打开都从赞助方式列表开始
          this.sponsorShowWechat = false;
          this.isShowSponsorSheet = true;
        })
        .focusable(true)
        .id('settings_sponsor_entry')
        .bindSheet($$this.isShowSponsorSheet, this.sponsorSheetBuilder(), {
          // 居中/矮屏收起按内容自适应；底部非矮屏收起用 MEDIUM，展开用 LARGE 并支持滚动
          height: !this.sheetLayout().preferCenter && this.sponsorShowWechat ? SheetSize.LARGE :
            (useFitContentSheetHeight(this.sheetLayout().preferCenter, this.windowSize.height) ?
              SheetSize.FIT_CONTENT : SheetSize.MEDIUM),
          width: this.sheetLayout().width,
          preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
          blurStyle: BlurStyle.Regular,
          title: {
            title: $r('app.string.sponsor_label'),
            subtitle: $r('app.string.sponsor_description')
          },
          showClose: true,
          onWillDismiss: (dismissSheetAction: DismissSheetAction) => {
            // 微信赞赏展开时系统返回先收起展开区，不关闭半模态
            if (dismissSheetAction.reason === DismissReason.PRESS_BACK && this.sponsorShowWechat) {
              this.setSponsorWechatExpanded(false);
              return;
            }
            dismissSheetAction.dismiss();
          },
          onWillSpringBackWhenDismiss: (_springBackAction: SpringBackAction) => {
            // 不调用 springBack：取消下拉回弹，使下拉直接进入关闭流程
          },
          onDisappear: (): void => {
            if (this.suppressSheetFocusReturn) {
              this.suppressSheetFocusReturn = false;
              return;
            }
            requestFocusAfterLayout(this, 'settings_sponsor_entry', 150);
          }
        })

        Divider().color($r('app.color.border_light'))

        // 缓存（右侧展示当前缓存大小；只清理临时文件）
        Row() {
          Text($r('app.string.cache_label'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Row({ space: DesignTokens.space.xxs }) {
            Text(this.cacheSizeText)
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_tertiary'))

            SymbolGlyph($r('sys.symbol.chevron_forward'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.size.iconMd)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_secondary')])
          }
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_clear_cache_entry', (): void => {
            this.requestClearCache();
          });
        })
        .onClick(() => {
          this.requestClearCache();
        })
        .focusable(true)
        .id('settings_clear_cache_entry')

        Divider().color($r('app.color.border_light'))

        // 安全信息（点击弹出证书半屏弹窗）
        Row() {
          Text($r('app.string.security_info_title'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_certificate_entry', (): void => {
            this.isShowCertificateSheet = true;
          });
        })
        .onClick(() => {
          this.isShowCertificateSheet = true;
        })
        .focusable(true)
        .id('settings_certificate_entry')
        .bindSheet($$this.isShowCertificateSheet, this.certificateSheetBuilder(),
          this.buildCertificateSheetOptions(this.breakpointInfo.widthBreakpoint))

        Divider().color($r('app.color.border_light'))

        // 诊断日志（带箭头的导航入口行）
        Row() {
          Text($r('app.string.diagnostic_logs_title'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .accessibilityLevel('no')
            .fontSize(DesignTokens.size.iconMd)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_diagnostic_logs_entry', (): void => {
            this.onOpenDiagnosticLogs();
          });
        })
        .onClick(() => {
          this.onOpenDiagnosticLogs();
        })
        .focusable(true)
        .id('settings_diagnostic_logs_entry')

        Divider().color($r('app.color.border_light'))

        // 恢复默认（危险操作，需确认，有活跃传输时提示可能中断；卡片底部居中红色文字行）
        Row() {
          Text($r('app.string.restore_defaults'))
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.danger_text'))
        }
        .width('100%')
        .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'settings_restore_defaults_btn', (): void => {
            this.confirmRestoreDefaults();
          });
        })
        .onClick(() => {
          this.confirmRestoreDefaults();
        })
        .focusable(true)
        .id('settings_restore_defaults_btn')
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
