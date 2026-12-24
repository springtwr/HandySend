/**
 * SendContentZone.ets — 发送页内容区
 *
 * 负责「要发送的内容」：区标题与操作（卡外）、六格类型入口、暂存列表、添加文件气泡与全量暂存列表半模态。
 * 窄屏暂存卡片为固定高度内容槽（标题在卡外，摘要卡内）：未占满时虚线提示区填满剩余空间并整区可点；
 * 溢出时列表内部滚动，底部固定半透明「查看全部」独立末行（仅列表底边保留极窄渐隐过渡）；空态卡片按入口磁贴高度单独收高。
 * 宽屏 0 文件且满足两栏条件时渲染全宽落地形态：六列一行入口卡 + 全宽设备区；有暂存文件时作为两栏工作台左栏，
 * 卡片只包摘要与列表内容，按卡片实际可用高度决定剩余空间提示区是否显示。
 * 六格入口默认三列两行；单栏空态按磁贴面积不小于手机竖屏磁贴（或横向矮窗）切六列一行；「文件」是唯一主入口。
 * 添加文件气泡跟随同屏空态入口的形态（三列两行 / 六列一行）与磁贴尺寸，宽度按实际可用内容宽度扣除左右边距封顶；
 * 双栏按两栏总宽度计算并居中于整块内容区，跨过左栏临时覆盖右栏。
 */

import { uiObserver } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { DesignTokens } from '../../common/DesignTokens';
import { WidthBreakpointType, getPageMargin, isNarrowWidth } from '../../common/Breakpoints';
import { getSheetLayout, SheetLayout } from '../../common/PopupLayout';
import { isWidescreenSideBarActive } from '../../common/PageLayout';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import { StagedFile } from '../../model/Types';
import {
  SEND_STAGED_COMPACT_VISIBLE_ROWS,
  SEND_STAGED_LANDSCAPE_VISIBLE_ROWS,
  SEND_STAGED_MAX_VISIBLE_ROWS,
  hasStagedSpareSpace,
  isCompactSendHeight,
  isCompactSendWindowHeight,
  isStagedListOverflow,
  largePortraitStagedRows,
  shouldUseSixColumnEntry,
  stagedListContentHeight,
  stagedVisibleRowCapacity,
  resolveSendPickerPopupLayout,
  SendPickerPopupLayout,
  shouldUseSixColumnWidePickerPopup,
  resolveSendPickerPopupOffsetXVp
} from '../../model/SendPageLayout';
import { SendViewModel } from '../../viewmodel/SendViewModel';
import { getFileTypeIconResource } from '../../utils/FileTypeIconUtil';
import { getStringSync, resolveTextSync } from '../../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  handleKeyboardActivation,
  requestFocusAfterLayout,
  clearComponentAccessibilityState
} from '../../utils/AccessibilityUtil';

// 类型入口磁贴：高度与图标随宽度断点放大，文字沿用密集档辅助字号以匹配网格比例
const ACTION_TILE_HEIGHT: WidthBreakpointType<number> = new WidthBreakpointType<number>(96, 96, 112, 128);
const ACTION_ICON_SIZE: WidthBreakpointType<number> = new WidthBreakpointType<number>(28, 32, 36, 36);

// 暂存行最小高度（含 40vp 缩略图、最多两行文件名、大小、移除按钮）与行间距（对齐 DesignTokens.space.mini）
const STAGED_ROW_HEIGHT: number = 48;
const STAGED_ROW_GAP: number = DesignTokens.space.mini;
// 暂存列表预加载行数：配合 Repeat 懒加载，只保留可视区上下各若干行
const STAGED_LIST_CACHED_COUNT: number = 12;

// 窄屏内容槽：卡片高度由摘要行与可见行数（横屏 2 行、紧凑 3 行、大屏竖屏按窗口高度 4~8 行、其余 4 行）计算；标题与摘要行使用最小高度随字号增长
const CONTENT_TITLE_ROW_HEIGHT: number = 28;
const CONTENT_SUMMARY_ROW_HEIGHT: number = 18;
const CARD_PAD_H: number = DesignTokens.space.md;
const CARD_PAD_V: number = DesignTokens.space.inner;
// 底部固定「查看全部」末行高度：仅溢出时占列表下方独立一行
const VIEW_ALL_FOOTER_HEIGHT: number = 22;
// 列表可视区底部渐隐高度：只做很窄的过渡，不遮挡文件名/正文
const LIST_EDGE_FADE_HEIGHT: number = DesignTokens.space.tiny;
// 列表滚动条预留右侧槽宽（宽屏列表统一预留；窄屏仅 2in1 等会显示滚动条的形态预留，避免压住移除按钮）
const SCROLLBAR_GUTTER: number = DesignTokens.space.lg;
// 全量暂存列表半模态：每个文件一张任务列表同款卡片（白底、圆角、细描边），卡片高度含上下内边距
const STAGED_SHEET_CARD_HEIGHT: number = STAGED_ROW_HEIGHT + DesignTokens.space.tiny * 2;
const STAGED_SHEET_CARD_GAP: number = DesignTokens.space.tiny;
// 全量暂存列表半模态的固定高度部分（标题栏、摘要行、间距与列表底部留白），加上卡片总高得到期望高度；
// 超过系统最大高度时由系统钳制，列表在内部滚动
const STAGED_SHEET_BASE_HEIGHT: number = 120;
// 元数据补全很快时不让加载动画闪一下：持续超过该延迟才显示处理中动画
const STAGING_LOADING_SHOW_DELAY_MS: number = 250;

// 入场动画错峰条数上限：超过该下标的条目不再累加延迟，
// 避免一次性选中大量文件时末条要等很久才出现
const MAX_STAGGERED_ITEM_COUNT: number = 6;

@ComponentV2
export struct SendContentZone {
  @Require @Param viewModel: SendViewModel
  // 宽屏宽布局形态（两栏工作台左栏 / 落地页）：区标题外置
  @Param wideLayout: boolean = false
  // 宽屏 0 文件落地形态：标题下方为内容高度的六列一行入口卡，不撑满整栏
  @Param wideLanding: boolean = false
  // 壳层滚动控制器：宽屏左栏列表复用，返回发送页顶部时一并复位
  @Param scroller: Scroller = new Scroller()
  // 窗口宽高（vp）：窄屏结合宽度断点、窗口高宽比与窗口高度选择暂存槽可见行数
  @Param windowWidthVp: number = 0
  @Param windowHeightVp: number = 0
  // 整块内容区实际可用宽度（vp）：单栏即当前内容区，双栏为两栏总宽（含栏间距），用于气泡宽度与居中偏移
  @Param contentWidthVp: number = 0
  // 系统宽度断点（随窗口尺寸变化自动刷新，入口磁贴尺寸取值用）
  @Env(SystemProperties.BREAK_POINT) breakpointInfo: uiObserver.WindowSizeLayoutBreakpointInfo
  // 「添加文件」气泡显隐：统一锚在区标题头部下方
  @Local isShowPickerPopup: boolean = false
  // 全量暂存列表半模态显隐（窄屏列表溢出时由「查看全部」末行打开）
  @Local isShowStagedSheet: boolean = false
  // 内容区宽度（vp）：用于气泡宽度与形态判定；由根节点 onAreaChange 更新
  @Local private zoneWidthVp: number = 0
  // 添加文件气泡当前布局：随内容区宽度、窗口尺寸与形态更新，对齐空态入口
  @Local private popupLayout: SendPickerPopupLayout = resolveSendPickerPopupLayout(0, 0, false)
  // 宽屏左栏列表内容区高度（vp，不含卡片内摘要行）：按实际可用高度计算可容纳行数，决定是否显示虚线提示区
  @Local private wideListAreaHeightVp: number = 0
  // 延迟显示的处理中动画状态：避免元数据补全瞬时完成时加载动画一闪而过
  @Local private showStagingLoading: boolean = false
  private stagingLoadingTimer: number = -1
  // 气泡收起后待执行的动作（系统选择器/文本对话框要在气泡完全消失后再打开）
  private pendingPickAction: (() => void) | undefined = undefined
  @Event onTextInput: () => void = () => {
  }
  @Event onPaste: () => void = () => {
  }
  // 点击暂存列表中文本消息条目的文件名区域时上抛（携带条目在 viewModel.stagedFiles 中的下标）；
  // 普通文件条目不触发，由宿主 SendContent 打开编辑弹窗
  @Event onEditText: (index: number) => void = (_index: number) => {
  }

  @Monitor('viewModel.stagedFiles')
  onStagedFilesChanged(): void {
    // 暂存清空后关闭依赖暂存内容的面板/气泡，避免停在空列表或残留气泡状态
    if (this.viewModel.stagedFiles.length === 0) {
      this.isShowPickerPopup = false;
      this.isShowStagedSheet = false;
    }
  }

  @Monitor('wideLayout')
  onWideLayoutChanged(): void {
    // 跨形态重建时关闭页内气泡与全量列表，避免旧锚点/旧高度口径残留
    this.isShowPickerPopup = false;
    this.isShowStagedSheet = false;
  }

  @Monitor('zoneWidthVp', 'windowWidthVp', 'windowHeightVp', 'contentWidthVp', 'wideLayout')
  onPopupLayoutInputChanged(): void {
    this.popupLayout = this.resolvePopupLayout();
  }

  /** 气泡按实际可用内容宽度布局：双栏取两栏总宽，其余取单栏内容区宽度。 */
  private popupAvailableWidthVp(): number {
    if (this.wideLayout && this.contentWidthVp > 0) {
      return this.contentWidthVp;
    }
    return this.zoneWidthVp;
  }

  /**
   * 计算添加文件气泡布局：单栏直接继承空态六格入口的形态与磁贴高度判定（气泡左右边距使实际单格略窄）；
   * 双栏工作台与宽屏落地页共用宽度断点磁贴高度，按两栏总宽度判断形态（通常为六列一行），宽度与居中同样按整块内容区计算。
   */
  private resolvePopupLayout(): SendPickerPopupLayout {
    let availableWidth: number = this.popupAvailableWidthVp();
    if (this.wideLayout) {
      let tileHeight: number = ACTION_TILE_HEIGHT.getValue(this.breakpointInfo.widthBreakpoint);
      let sixColumns: boolean = shouldUseSixColumnWidePickerPopup(availableWidth, tileHeight);
      return resolveSendPickerPopupLayout(availableWidth, tileHeight, sixColumns);
    }
    return resolveSendPickerPopupLayout(availableWidth, this.narrowEmptyTileHeight(),
      this.narrowUsesSixColumns());
  }

  /** 气泡相对左栏标题行锚点的水平偏移：双栏时右移至整块内容区中心，单栏保持居中无偏移。 */
  private popupOffsetXVp(): number {
    if (!this.wideLayout) {
      return 0;
    }
    return resolveSendPickerPopupOffsetXVp(this.zoneWidthVp, this.popupAvailableWidthVp());
  }

  @Monitor('viewModel.isFillingStagedMeta')
  onStagingMetaFillingChanged(): void {
    this.syncStagingLoading();
  }

  aboutToAppear(): void {
    this.syncStagingLoading();
  }

  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
    if (this.stagingLoadingTimer >= 0) {
      clearTimeout(this.stagingLoadingTimer);
      this.stagingLoadingTimer = -1;
    }
  }

  /**
   * 元数据补全持续超过延迟才显示处理中动画：少量文件补全很快，避免加载指示一闪而过；
   * 补全结束立即隐藏并取消尚未触发的计时器。
   */
  private syncStagingLoading(): void {
    if (this.viewModel.isFillingStagedMeta) {
      if (this.showStagingLoading || this.stagingLoadingTimer >= 0) {
        return;
      }
      this.stagingLoadingTimer = setTimeout((): void => {
        this.stagingLoadingTimer = -1;
        if (this.viewModel.isFillingStagedMeta) {
          this.showStagingLoading = true;
        }
      }, STAGING_LOADING_SHOW_DELAY_MS);
      return;
    }
    if (this.stagingLoadingTimer >= 0) {
      clearTimeout(this.stagingLoadingTimer);
      this.stagingLoadingTimer = -1;
    }
    this.showStagingLoading = false;
  }

  // ── 六格类型入口（空态与添加气泡共用） ──

  @Builder
  typePicker(compact: boolean) {
    Grid() {
      GridItem() {
        this.pickAction($r('sys.symbol.doc_text_fill'), $r('app.string.send_file'), 'send_pick_file',
          true, () => {
            this.dispatchPick(() => {
              this.viewModel.pickFiles();
            });
          })
      }

      // 文件夹：聚合为一个暂存条目，发送时展开为逐文件。
      // 入口在所有 API 版本展示以保持磁贴栅格完整；不具备能力的设备点击时只提示，不拉起选择器
      GridItem() {
        this.pickAction($r('sys.symbol.folder_fill'), $r('app.string.send_folder'), 'send_pick_folder',
          false, () => {
            this.dispatchPick(() => {
              this.viewModel.pickFolder();
            });
          })
      }

      // 下载：文件选择器直接定位到 Download 目录
      GridItem() {
        this.pickAction($r('sys.symbol.arrowshape_down_to_line_fill'), $r('app.string.send_download'),
          'send_pick_download', false, () => {
            this.dispatchPick(() => {
              this.viewModel.pickDownload();
            });
          })
      }

      // 图库：图库选择器不设 MIMEType 即同时展示图片与视频并可混选
      GridItem() {
        this.pickAction($r('sys.symbol.picture_fill'), $r('app.string.send_media'), 'send_pick_media',
          false, () => {
            this.dispatchPick(() => {
              this.viewModel.pickMedia();
            });
          })
      }

      // 粘贴：系统安全控件（PasteButton）读取剪贴板，无需额外权限；
      // 与其他磁贴同一底色与圆角（安全控件不支持透明底色，取磁贴底色保持一致）
      GridItem() {
        Column() {
          // 系统安全控件由系统按语言渲染内建文本且不提供 accessibilityText，规则无法识别
          // eslint-disable-next-line @correctness/accessibility-label-check
          PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Normal })
            .width('100%')
            .height('100%')
            .iconSize(ACTION_ICON_SIZE.getValue(this.breakpointInfo.widthBreakpoint))
            .fontSize(DesignTokens.font.bodyS)
            .minFontScale(1)
            .maxFontScale(1)
            .borderRadius(DesignTokens.radius.md)
            .backgroundColor($r('app.color.bg_inset'))
            .iconColor($r('app.color.text_primary'))
            .fontColor($r('app.color.text_primary'))
            .layoutDirection(SecurityComponentLayoutDirection.VERTICAL)
            .onClick((event: ClickEvent, result: PasteButtonOnClickResult) => {
              if (result === PasteButtonOnClickResult.SUCCESS) {
                this.dispatchPick(() => {
                  this.onPaste();
                });
              }
            })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .borderRadius(DesignTokens.radius.md)
        .backgroundColor($r('app.color.bg_inset'))
        .id('send_paste')
      }

      GridItem() {
        this.pickAction($r('sys.symbol.text_aligncenter'), $r('app.string.send_justify'), 'send_pick_justify',
          false, () => {
            this.dispatchPick(() => {
              this.onTextInput();
            });
          })
      }
    }
    // 空态固定三列两行；气泡形态跟随同屏空态入口，可能为三列两行或六列一行
    .columnsTemplate(compact && this.popupLayout.sixColumns ? '1fr 1fr 1fr 1fr 1fr 1fr' : '1fr 1fr 1fr')
    .rowsTemplate(compact && this.popupLayout.sixColumns ? '1fr' : '1fr 1fr')
    .columnsGap(compact ? this.popupLayout.gap : DesignTokens.space.inner)
    .rowsGap(compact ? this.popupLayout.gap : DesignTokens.space.inner)
    .width('100%')
    .height(compact ? (this.popupLayout.sixColumns ? this.popupLayout.tileHeight :
      this.popupLayout.tileHeight * 2 + this.popupLayout.gap) : '100%')
    .id(compact ? 'send_type_picker_compact' : 'send_type_picker')
  }

  @Builder
  typePickerSixColumns() {
    Grid() {
      GridItem() {
        this.pickAction($r('sys.symbol.doc_text_fill'), $r('app.string.send_file'), 'send_pick_file',
          true, () => {
            this.dispatchPick(() => {
              this.viewModel.pickFiles();
            });
          })
      }

      // 文件夹：聚合为一个暂存条目，发送时展开为逐文件。
      // 入口在所有 API 版本展示以保持磁贴栅格完整；不具备能力的设备点击时只提示，不拉起选择器
      GridItem() {
        this.pickAction($r('sys.symbol.folder_fill'), $r('app.string.send_folder'), 'send_pick_folder',
          false, () => {
            this.dispatchPick(() => {
              this.viewModel.pickFolder();
            });
          })
      }

      // 下载：文件选择器直接定位到 Download 目录
      GridItem() {
        this.pickAction($r('sys.symbol.arrowshape_down_to_line_fill'), $r('app.string.send_download'),
          'send_pick_download', false, () => {
            this.dispatchPick(() => {
              this.viewModel.pickDownload();
            });
          })
      }

      // 图库：图库选择器不设 MIMEType 即同时展示图片与视频并可混选
      GridItem() {
        this.pickAction($r('sys.symbol.picture_fill'), $r('app.string.send_media'), 'send_pick_media',
          false, () => {
            this.dispatchPick(() => {
              this.viewModel.pickMedia();
            });
          })
      }

      // 粘贴：系统安全控件（PasteButton）读取剪贴板，无需额外权限；
      // 与其他磁贴同一底色与圆角（安全控件不支持透明底色，取磁贴底色保持一致）
      GridItem() {
        Column() {
          // 系统安全控件由系统按语言渲染内建文本且不提供 accessibilityText，规则无法识别
          // eslint-disable-next-line @correctness/accessibility-label-check
          PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Normal })
            .width('100%')
            .height('100%')
            .iconSize(ACTION_ICON_SIZE.getValue(this.breakpointInfo.widthBreakpoint))
            .fontSize(DesignTokens.font.bodyS)
            .minFontScale(1)
            .maxFontScale(1)
            .borderRadius(DesignTokens.radius.md)
            .backgroundColor($r('app.color.bg_inset'))
            .iconColor($r('app.color.text_primary'))
            .fontColor($r('app.color.text_primary'))
            .layoutDirection(SecurityComponentLayoutDirection.VERTICAL)
            .onClick((event: ClickEvent, result: PasteButtonOnClickResult) => {
              if (result === PasteButtonOnClickResult.SUCCESS) {
                this.dispatchPick(() => {
                  this.onPaste();
                });
              }
            })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .borderRadius(DesignTokens.radius.md)
        .backgroundColor($r('app.color.bg_inset'))
        .id('send_paste_horizontal')
      }

      GridItem() {
        this.pickAction($r('sys.symbol.text_aligncenter'), $r('app.string.send_justify'), 'send_pick_justify',
          false, () => {
            this.dispatchPick(() => {
              this.onTextInput();
            });
          })
      }
    }
    // 宽屏落地页 / 单栏横屏空态：六列一行横向铺开（利用横向宽度、压低纵向占用）
    .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr')
    .rowsTemplate('1fr')
    .columnsGap(DesignTokens.space.inner)
    .rowsGap(DesignTokens.space.inner)
    .width('100%')
    .height('100%')
    .id('send_type_picker_horizontal')
  }

  // 磁贴入口：图标 + 文字，尺寸随宽度断点放大；「文件」为唯一主入口（品牌浅底 + 品牌色图标文字）
  @Builder
  pickAction(icon: Resource, label: ResourceStr, itemId: string, emphasized: boolean,
    action: () => void) {
    Column() {
      SymbolGlyph(icon)
        .accessibilityLevel('no')
        .fontSize(ACTION_ICON_SIZE.getValue(this.breakpointInfo.widthBreakpoint))
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([emphasized ? $r('app.color.brand_text') : $r('app.color.text_primary')])
      Text(label)
        .fontSize(DesignTokens.font.bodyS)
        .fontColor(emphasized ? $r('app.color.brand_text') : $r('app.color.text_primary'))
        .textAlign(TextAlign.Center)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: DesignTokens.space.tiny })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .borderRadius(DesignTokens.radius.md)
    .backgroundColor(emphasized ? $r('app.color.brand_soft_bg') : $r('app.color.bg_inset'))
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .accessibilityText(this.actionAccessibilityText(label))
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, itemId, (): void => {
        action();
      });
    })
    .onClick(() => {
      action();
    })
    .focusable(true)
    .id(itemId)
  }

  // 磁贴动作统一分发：气泡未打开时直接执行；气泡打开时先收起，
  // 待气泡收起（onStateChange）后再执行后续动作，避免系统选择器/对话框与气泡叠层
  private dispatchPick(action: () => void): void {
    if (!this.isShowPickerPopup) {
      action();
      return;
    }
    this.pendingPickAction = action;
    this.isShowPickerPopup = false;
  }

  // 气泡收起后执行待办动作；用户直接关闭气泡时无待办动作，不产生副作用
  private runPendingPick(): void {
    let action: (() => void) | undefined = this.pendingPickAction;
    this.pendingPickAction = undefined;
    if (action !== undefined) {
      action();
    }
  }

  // 「添加文件」气泡内容：形态与磁贴尺寸跟随同屏空态入口，宽度按可用内容宽度扣除分档左右边距
  @Builder
  pickerPopup() {
    Column() {
      this.typePicker(true)
    }
    .width('100%')
    .padding(this.popupLayout.padding)
    // 白底气泡落在白色卡片上易混在一起：加细描边明确浮层边界（箭头关闭仍能看清归属）
    .borderRadius(DesignTokens.radius.lg)
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_medium') })
    .id('send_add_files_popup')
  }

  // ── 暂存内容头部与摘要 ──

  // 暂存摘要行：数量/总大小与元数据补全加载态（窄屏与宽屏均收在卡片顶部）
  @Builder
  summaryRow() {
    Row({ space: DesignTokens.space.xxs }) {
      if (this.showStagingLoading) {
        // 大量文件选中后大小等属性异步补全：持续超过延迟才显示，避免瞬时补全时动画一闪而过
        LoadingProgress()
          .width(DesignTokens.size.iconXs)
          .height(DesignTokens.size.iconXs)
          .color($r('app.color.brand_solid'))
          .accessibilityText($r('app.string.a11y_loading'))
          .id('send_staging_loading')
      }
      Text(this.stagedSummaryText())
        .fontSize(DesignTokens.font.bodyS)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width('100%')
    .constraintSize({ minHeight: CONTENT_SUMMARY_ROW_HEIGHT })
    .padding({
      // 摘要与文件条目左缘对齐：宽屏条目缩进 SCROLLBAR_GUTTER，窄屏仅 2in1 预留滚动条槽宽
      left: this.wideLayout ? SCROLLBAR_GUTTER : this.narrowScrollGutter(),
      right: this.wideLayout ? SCROLLBAR_GUTTER : this.narrowScrollGutter()
    })
    .alignItems(VerticalAlign.Center)
    .margin({ top: DesignTokens.space.mini })
  }

  // 头部操作：仅标题行 + 固定操作（添加文件 / 清空）；窄屏摘要紧随其下，宽屏摘要收进卡片保持两栏顶边齐平
  @Builder
  contentHeader() {
    Column() {
      Row({ space: DesignTokens.space.tiny }) {
        Row({ space: DesignTokens.space.tiny }) {
          Text($r('app.string.send_content_section_title'))
            .fontSize(DesignTokens.font.titleS)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        if (this.viewModel.stagedFiles.length > 0) {
          // 固定入口：添加文件 + 清空；不随列表占满/溢出切换位置
          Text($r('app.string.send_add_files'))
            .fontSize(DesignTokens.font.bodyS)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.brand_text'))
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .padding({
              left: DesignTokens.space.xxs,
              right: DesignTokens.space.xxs,
              top: DesignTokens.space.xxs,
              bottom: DesignTokens.space.xxs
            })
            .responseRegion({
              x: -8,
              y: -12,
              width: 64,
              height: 48
            })
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'send_add_files', (): void => {
                this.togglePickerPopup();
              });
            })
            .onClick(() => {
              this.togglePickerPopup();
            })
            .focusable(true)
            .id('send_add_files')
          Text($r('app.string.send_clear_files'))
            .fontSize(DesignTokens.font.bodyS)
            .fontColor($r('app.color.text_secondary'))
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .padding({
              left: DesignTokens.space.xxs,
              right: DesignTokens.space.xxs,
              top: DesignTokens.space.xxs,
              bottom: DesignTokens.space.xxs
            })
            .responseRegion({
              x: -8,
              y: -12,
              width: 52,
              height: 48
            })
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'send_clear_files', (): void => {
                this.clearStagedFilesAndFocus();
              });
            })
            .onClick(() => {
              this.clearStagedFilesAndFocus();
            })
            .focusable(true)
            .id('send_clear_files')
        }
      }
      .width('100%')
      .constraintSize({ minHeight: CONTENT_TITLE_ROW_HEIGHT })
      .alignItems(VerticalAlign.Center)

    }
    .width('100%')
    // 「添加文件」气泡锚在整行头部居中弹出（不贴右侧按钮，左右手均对称）
    .bindPopup(this.isShowPickerPopup, {
      builder: () => {
        this.pickerPopup();
      },
      placement: Placement.Bottom,
      width: this.popupLayout.width,
      radius: DesignTokens.radius.lg,
      popupColor: $r('app.color.card_background'),
      enableArrow: false,
      autoCancel: true,
      offset: { x: this.popupOffsetXVp(), y: 6 },
      // 显隐状态由气泡回调回写：点空白收起时也能复位，否则再次点击无法重新弹出；
      // 收起后再执行所选动作，避免系统选择器/对话框与气泡叠层
      onStateChange: (event: PopupStateChangeParam) => {
        this.isShowPickerPopup = event.isVisible;
        if (!event.isVisible) {
          this.runPendingPick();
        }
      }
    })
    // 暂存清空/跨形态切换后该头部随卡片销毁：显式复位，避免下次出现时气泡自动弹出
    .onDisAppear(() => {
      this.isShowPickerPopup = false;
    })
  }

  /** 暂存汇总（文件夹聚合条目与普通文件共用同一口径）。 */
  private stagedSummaryText(): ResourceStr {
    if (this.viewModel.stagedFolderCount() > 0) {
      return $r('app.string.send_staged_folder_summary', this.viewModel.stagedFolderCount(),
        this.viewModel.stagedFileCount(), this.viewModel.getTotalSizeText());
    }
    return $r('app.string.send_file_count_total', this.viewModel.stagedFileCount(),
      this.viewModel.getTotalSizeText());
  }

  /** 暂存条目展示名：与文件名行同口径，供移除按钮拼装无障碍名称。 */
  private stagedRowName(item: StagedFile): string {
    if (item.isFolder === true) {
      return item.fileName;
    }
    if (item.isManualText === true && item.textPreview !== undefined) {
      return item.textPreview;
    }
    return item.displayName !== undefined ? item.displayName : item.fileName;
  }

  /** 类型磁贴无障碍名称：解析 ResourceStr 为字符串以适配 accessibilityText 重载。 */
  private actionAccessibilityText(label: ResourceStr): string {
    return resolveTextSync(this.getUIContext(), label);
  }

  /** 移除暂存文件的按钮名称，包含对应文件名/文本预览便于区分。 */
  private removeFileLabel(item: StagedFile): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_remove_file'))
      .replace('%s', this.stagedRowName(item));
  }

  /** 暂存条目节点 id 前缀：主列表与全量半模态共用条目构建器，用宿主区分避免 id 重复。 */
  private stagedHostKey(inSheet: boolean): string {
    return inSheet ? 'sheet' : 'main';
  }

  private stagedRemoveNodeId(inSheet: boolean, index: number): string {
    return 'send_staged_remove_' + this.stagedHostKey(inSheet) + '_' + index;
  }

  /** 暂存行键盘控件 token：以条目稳定 uri 区分，删除中间项后索引平移不串用旧按下状态。 */
  private stagedControlKey(inSheet: boolean, item: StagedFile, action: string): string {
    return 'send_staged_' + action + '_' + this.stagedHostKey(inSheet) + '_' + item.uri;
  }

  /** 半模态关闭后按主列表实际渲染条件选择回归节点，避免指向不存在的“查看全部” */
  private sheetDismissFocusId(): string {
    if (this.viewModel.stagedFiles.length === 0) {
      return 'send_pick_file';
    }
    if (!this.wideLayout && !this.wideLanding && this.narrowIsOverflow()) {
      return 'send_view_all_files';
    }
    return this.stagedRemoveNodeId(false, 0);
  }

  private togglePickerPopup(): void {
    this.isShowPickerPopup = !this.isShowPickerPopup;
  }

  private clearStagedFilesAndFocus(): void {
    this.viewModel.clearStagedFiles();
    requestFocusAfterLayout(this, 'send_pick_file');
  }

  /** 移除暂存条目并聚焦同宿主下一逻辑项：半模态内留在半模态，主列表留在主列表，清空后回空态入口。 */
  private removeStagedAt(index: number, inSheet: boolean): void {
    this.viewModel.removeStagedFile(index);
    let remainingCount: number = this.viewModel.stagedFiles.length;
    if (remainingCount === 0) {
      requestFocusAfterLayout(this, 'send_pick_file');
      return;
    }
    let nextIndex: number = Math.min(index, remainingCount - 1);
    requestFocusAfterLayout(this, this.stagedRemoveNodeId(inSheet, nextIndex));
  }

  // ── 暂存列表条目与列表 ──

  // 暂存列表条目：行内容（缩略图 / 文件名 / 大小 / 移除按钮）
  @Builder
  stagedRow(ri: RepeatItem<StagedFile>, inSheet: boolean = false) {
    Row({ space: DesignTokens.space.sm }) {
      // 缩略图 40vp（行高 48）：文件夹用目录图标；图片源直显，视频用异步生成的缩略图，
      // 其余回退类型图标
      Stack({ alignContent: Alignment.BottomEnd }) {
        if (ri.item.isFolder === true) {
          SymbolGlyph($r('sys.symbol.folder_fill'))
            .fontSize(DesignTokens.size.iconLg)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([$r('app.color.text_secondary')])
            .width(DesignTokens.size.iconLg)
            .height(DesignTokens.size.iconLg)
            .accessibilityLevel('no')
        } else if (ri.item.isImage) {
          Image(ri.item.uri)
            .width(DesignTokens.size.iconLg)
            .height(DesignTokens.size.iconLg)
            .borderRadius(DesignTokens.radius.sm)
            .objectFit(ImageFit.Cover)
            .autoResize(true)
            .accessibilityLevel('no')
        } else if (ri.item.previewPixelMap !== undefined) {
          Image(ri.item.previewPixelMap)
            .width(DesignTokens.size.iconLg)
            .height(DesignTokens.size.iconLg)
            .borderRadius(DesignTokens.radius.sm)
            .objectFit(ImageFit.Cover)
            .accessibilityLevel('no')
        } else {
          // 文本消息（isManualText 标记）显示消息图标，与接收历史列表一致；
          // 普通 .txt 文件不带该标记，仍按 MIME 显示文本文件图标
          Image(getFileTypeIconResource(ri.item.isManualText === true, ri.item.fileName, ri.item.fileType))
            .width(DesignTokens.size.iconLg)
            .height(DesignTokens.size.iconLg)
            .accessibilityLevel('no')
        }

        // 动态照片用缩略图角标，不占文件名行，保持普通文件与动态照片的行布局一致
        if (ri.item.isLivePhoto === true) {
          Text($r('app.string.live_photo_tag_short'))
            .fontSize(DesignTokens.font.captionM)
            .fontColor($r('app.color.brand_text'))
            .backgroundColor($r('app.color.brand_soft_bg'))
            .borderRadius(DesignTokens.radius.sm)
            .padding({ left: 2, right: 2, top: 0, bottom: 0 })
            .maxFontScale(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ right: 2, bottom: 2 })
            .id('send_staged_live_photo_tag')
        }
      }
      .width(DesignTokens.size.iconLg)
      .height(DesignTokens.size.iconLg)

      // 文件名（flex 自适应宽度，最多两行，超出尾部截断）。
      // 文本消息条目不展示沙箱文件名（内部实现细节），直接展示正文预览，便于分辨内容；
      // 文本消息条目可点击进入编辑；普通文件点击无操作（编辑能力仅面向 isManualText 标记的条目）
      if (ri.item.isManualText === true) {
        Text(ri.item.textPreview !== undefined ? ri.item.textPreview :
          (ri.item.displayName !== undefined ? ri.item.displayName : ri.item.fileName))
          .fontSize(DesignTokens.font.bodyS)
          .fontColor($r('app.color.text_primary'))
          // 文件名最多两行，超长尾部截断（最小 48vp 行高内垂直居中）
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityDescription($r('app.string.a11y_edit_text_message'))
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, this.stagedControlKey(inSheet, ri.item, 'edit'), (): void => {
              this.onEditText(ri.index);
            });
          })
          .onClick(() => {
            this.onEditText(ri.index);
          })
          .focusable(true)
          .id('send_staged_edit_' + this.stagedHostKey(inSheet) + '_' + ri.index)
      } else {
        Text(ri.item.isFolder === true ?
          ri.item.fileName + '（' + (ri.item.folderFileCount ?? 0) + ' 个文件）' :
          (ri.item.displayName !== undefined ? ri.item.displayName : ri.item.fileName))
          .fontSize(DesignTokens.font.bodyS)
          .fontColor($r('app.color.text_primary'))
          // 文件名最多两行，超长尾部截断（48vp 行高内垂直居中）
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .id('send_staged_edit_' + this.stagedHostKey(inSheet) + '_' + ri.index)
      }

      // 暂存文件真实大小（异步补全；未就绪时显示占位）
      Text(this.viewModel.getStagedFileSizeText(ri.index))
        .fontSize(DesignTokens.font.bodyS)
        .fontColor($r('app.color.text_secondary'))
        .margin({ left: DesignTokens.space.xxs })

      // 红底圆形移除按钮（热区 48vp）
      Row() {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(DesignTokens.font.iconXs)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('app.color.text_on_color')])
          .accessibilityLevel('no')
      }
      .width(DesignTokens.size.iconXs)
      .height(DesignTokens.size.iconXs)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .backgroundColor($r('app.color.danger_solid'))
      .borderRadius(DesignTokens.radius.max)
      .responseRegion({
        x: -16,
        y: -16,
        width: 48,
        height: 48
      })
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityText(this.removeFileLabel(ri.item))
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, this.stagedControlKey(inSheet, ri.item, 'remove'), (): void => {
          this.removeStagedAt(ri.index, inSheet);
        });
      })
      .onClick(() => {
        this.removeStagedAt(ri.index, inSheet);
      })
      .focusable(true)
      .id(this.stagedRemoveNodeId(inSheet, ri.index))
    }
    .width('100%')
    .constraintSize({ minHeight: STAGED_ROW_HEIGHT })
    .alignItems(VerticalAlign.Center)
    .onAppear(() => {
      // 视频缩略图懒生成（方法内部有类型与去重防护，非视频直接返回）
      this.viewModel.loadVideoPreview(ri.index);
    })
    .transition(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.scale({ x: 0.8, y: 0.8 }))
        .animation({
          duration: 300,
          curve: Curve.FastOutSlowIn,
          // 仅首屏若干条错峰入场：延迟按实际下标线性递增时，批量选入的文件越多末条越晚出现
          // （缩略图到达导致条目按 key 重建时也会重复这段等待）
          delay: Math.min(ri.index, MAX_STAGGERED_ITEM_COUNT) * DesignTokens.animation.listAppearDelay
        })
    )
    .id('send_staged_row_' + this.stagedHostKey(inSheet) + '_' + ri.index)
  }

  /** 暂存列表 Repeat 的稳定键：身份取稳定字段，缩略图/大小/显示名/动态照片就绪时重建对应行。 */
  private stagedItemKey(item: StagedFile): string {
    return item.uri + (item.previewPixelMap !== undefined ? '#p' : '') +
      (item.size !== undefined ? '#s' : '') + '#n' + (item.displayName ?? '') +
      '#d' + (item.displaySize ?? '') + '#l' + (item.isLivePhoto === true ? '1' : '0');
  }

  // 未占满时填充剩余高度的虚线提示区：非按钮样式、整区可点（PC/2in1 文案提示可拖入）
  @Builder
  continueAddHint() {
    Column() {
      Text(deviceInfo.deviceType === '2in1' ?
        $r('app.string.send_continue_add_hint_drop') :
        $r('app.string.send_continue_add_hint_touch'))
        .fontSize(DesignTokens.font.bodyS)
        .fontColor($r('app.color.text_tertiary'))
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(DesignTokens.radius.md)
    .border({
      width: DesignTokens.component.borderSlim,
      color: $r('app.color.border_medium'),
      style: BorderStyle.Dashed
    })
    .margin({ top: DesignTokens.space.xxs })
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'send_continue_add_area', (): void => {
        this.isShowPickerPopup = true;
      });
    })
    .onClick(() => {
      this.isShowPickerPopup = true;
    })
    .focusable(true)
    .id('send_continue_add_area')
  }

  /**
   * 窄屏暂存槽可见行数：
   * - 官方高宽比断点 HEIGHT_SM（高宽比 < 0.8，横向矮窗）：2 行；
   * - 官方高宽比断点 HEIGHT_MD（0.8 ~ 1.2，类方形窗口）：3 行；
   * - 大屏竖屏单栏（非窄屏宽度 + HEIGHT_LG，含 10 寸平板竖屏）：按窗口高度反算 4~8 行（13 寸约 8 行）；
   * - 手机竖屏：HEIGHT_LG（高宽比 ≥ 1.2）下仅 16:10 / 16:9 阔直屏用 3 行，其余 4 行。
   */
  private narrowVisibleRows(): number {
    if (this.breakpointInfo.heightBreakpoint === HeightBreakpoint.HEIGHT_SM) {
      return SEND_STAGED_LANDSCAPE_VISIBLE_ROWS;
    }
    if (this.breakpointInfo.heightBreakpoint === HeightBreakpoint.HEIGHT_MD) {
      return SEND_STAGED_COMPACT_VISIBLE_ROWS;
    }
    if (!isNarrowWidth(this.breakpointInfo.widthBreakpoint)) {
      return largePortraitStagedRows(this.windowHeightVp);
    }
    let compact: boolean = isNarrowWidth(this.breakpointInfo.widthBreakpoint) &&
      this.windowWidthVp > 0 && this.windowHeightVp > 0 &&
      isCompactSendHeight(this.windowHeightVp, this.windowWidthVp);
    return compact ? SEND_STAGED_COMPACT_VISIBLE_ROWS : SEND_STAGED_MAX_VISIBLE_ROWS;
  }

  /** 高宽比 < 0.8 的横向窗口：空态六格横排、暂存槽两行。 */
  private narrowIsLandscape(): boolean {
    return this.breakpointInfo.heightBreakpoint === HeightBreakpoint.HEIGHT_SM;
  }

  /** 六列一行面积判定所用的空态磁贴高度：实际窗口高度很小时取紧凑 80vp，否则按宽度断点取值。 */
  private narrowCompactTileHeight(): number {
    return isCompactSendWindowHeight(this.windowHeightVp) ? 80 :
      ACTION_TILE_HEIGHT.getValue(this.breakpointInfo.widthBreakpoint);
  }

  /** 空态入口是否使用六列一行：横向矮窗固定六列；其余按磁贴面积不小于手机竖屏磁贴判断。 */
  private narrowUsesSixColumns(): boolean {
    if (this.narrowIsLandscape()) {
      return true;
    }
    return shouldUseSixColumnEntry(this.zoneWidthVp, this.narrowCompactTileHeight());
  }

  /** 窄屏暂存卡片高度：卡片内边距 + 摘要行 + 可见行列表（标题在卡外，末行溢出时不额外占卡片高度）。 */
  private narrowCardHeight(): number {
    return CARD_PAD_V * 2 + DesignTokens.space.mini + CONTENT_SUMMARY_ROW_HEIGHT +
      DesignTokens.space.xxs + stagedListContentHeight(this.narrowVisibleRows(), STAGED_ROW_HEIGHT, STAGED_ROW_GAP);
  }

  /**
   * 窄屏空态磁贴高度：六列一行按宽度断点取磁贴高度（不低于手机竖屏 96vp）；
   * 实际窗口高度很小（手机横屏矮窗）时统一用紧凑 80vp，避免按高宽比断点判定时窗口宽度跨 0.8 比例导致磁贴高度跳变；
   * 三列两行在类方形/紧凑态仍用 80vp。
   */
  private narrowEmptyTileHeight(): number {
    // 按实际窗口高度判断紧凑矮窗，而非高宽比断点：宽度微小变化跨 0.8 比例时磁贴高度保持稳定
    if (isCompactSendWindowHeight(this.windowHeightVp)) {
      return 80;
    }
    if (this.narrowUsesSixColumns()) {
      return ACTION_TILE_HEIGHT.getValue(this.breakpointInfo.widthBreakpoint);
    }
    if (this.breakpointInfo.heightBreakpoint === HeightBreakpoint.HEIGHT_MD ||
      this.narrowVisibleRows() === SEND_STAGED_COMPACT_VISIBLE_ROWS) {
      return 80;
    }
    return ACTION_TILE_HEIGHT.getValue(this.breakpointInfo.widthBreakpoint);
  }

  /** 窄屏空态入口区高度：六列一行取单行磁贴高度，三列两行取两行加间距。 */
  private narrowEmptyGridHeight(): number {
    if (this.narrowUsesSixColumns()) {
      return this.narrowEmptyTileHeight();
    }
    return this.narrowEmptyTileHeight() * 2 + DesignTokens.space.inner;
  }

  /** 窄屏空态卡片高度：与暂存卡片高度拆开，空态按实际入口磁贴高度收高。 */
  private narrowEmptyCardHeight(): number {
    return CARD_PAD_V * 2 + this.narrowEmptyGridHeight();
  }

  /** 窄屏内容区整体高度：顶部间距 + 卡外标题行 + 标题到卡片间距 + 当前状态卡片高度。 */
  private narrowRootHeight(): number {
    let cardHeight: number = this.viewModel.stagedFiles.length === 0 ?
      this.narrowEmptyCardHeight() : this.narrowCardHeight();
    return DesignTokens.space.sm + CONTENT_TITLE_ROW_HEIGHT + DesignTokens.space.tiny + cardHeight;
  }

  /** 内容区根节点最小高度：仅窄屏固定槽需要保底，宽屏/落地形态由布局自身决定。 */
  private zoneRootMinHeight(): number {
    return this.wideLayout || this.wideLanding ? 0 : this.narrowRootHeight();
  }

  /** 窄屏暂存列表自然高度（1~可见行数；超出由调用处走溢出布局）。 */
  private narrowListHeight(): number {
    return stagedListContentHeight(this.viewModel.stagedFiles.length, STAGED_ROW_HEIGHT, STAGED_ROW_GAP);
  }

  /** 窄屏列表滚动条右侧预留：仅 2in1（会显示 Auto 滚动条）预留，手机/平板保持原行宽。 */
  private narrowScrollGutter(): number {
    return deviceInfo.deviceType === '2in1' ? SCROLLBAR_GUTTER : 0;
  }

  private narrowHasSpareSpace(): boolean {
    return hasStagedSpareSpace(this.viewModel.stagedFiles.length, this.narrowVisibleRows());
  }

  private narrowIsOverflow(): boolean {
    return isStagedListOverflow(this.viewModel.stagedFiles.length, this.narrowVisibleRows());
  }

  private wideVisibleCapacity(): number {
    return stagedVisibleRowCapacity(this.wideListAreaHeightVp, STAGED_ROW_HEIGHT, STAGED_ROW_GAP);
  }

  private wideHasSpareSpace(): boolean {
    return hasStagedSpareSpace(this.viewModel.stagedFiles.length, this.wideVisibleCapacity());
  }

  private wideSpareListHeight(): number {
    return stagedListContentHeight(this.viewModel.stagedFiles.length, STAGED_ROW_HEIGHT, STAGED_ROW_GAP);
  }

  /** 全量暂存列表半模态期望高度：固定结构高度 + 单卡片总高；超过系统最大高度时由系统钳制并内部滚动。 */
  private stagedSheetHeightVp(): number {
    return STAGED_SHEET_BASE_HEIGHT +
      stagedListContentHeight(this.viewModel.stagedFiles.length, STAGED_SHEET_CARD_HEIGHT, STAGED_SHEET_CARD_GAP);
  }

  private sheetLayout(): SheetLayout {
    return getSheetLayout(this.breakpointInfo.widthBreakpoint, this.windowWidthVp,
      isWidescreenSideBarActive(this.breakpointInfo.widthBreakpoint,
        this.breakpointInfo.heightBreakpoint, deviceInfo.deviceType));
  }

  /** 仅列表溢出（超过可见行数）时显示底部固定「查看全部」末行；正好满可见行数时不显示。 */
  private narrowShowsPinnedFooter(): boolean {
    return this.narrowIsOverflow();
  }

  // 固定吸底的半透明「查看全部」末行：独立占卡片底部一行，不压住文件行
  @Builder
  viewAllFooter() {
    Row() {
      Text($r('app.string.send_view_all_files', this.viewModel.stagedFiles.length))
        .fontSize(DesignTokens.font.bodyS)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_secondary'))
    }
    .width('100%')
    .constraintSize({ minHeight: VIEW_ALL_FOOTER_HEIGHT })
    .responseRegion({
      x: 0,
      y: 0,
      width: '100%',
      height: DesignTokens.size.thumbSm
    })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'send_view_all_files', (): void => {
        this.isShowStagedSheet = true;
      });
    })
    .onClick(() => {
      this.isShowStagedSheet = true;
    })
    .focusable(true)
    .id('send_view_all_files')
  }

  // 列表可视区底部极窄渐隐：只软化裁切边缘，不覆盖文件名/正文（不拦截触摸）
  @Builder
  listBottomFade() {
    Row()
      .width('100%')
      .height(LIST_EDGE_FADE_HEIGHT)
      .linearGradient({
        angle: 180,
        colors: [
          [$r('app.color.card_background_transparent'), 0],
          [$r('app.color.card_background'), 1]
        ]
      })
      .hitTestBehavior(HitTestMode.None)
  }

  // 窄屏固定槽内容区：未满可见行数用自然列表 + 虚线提示区；正好占满时列表填满底部；
  // 溢出时列表下方固定一行「查看全部」，列表底边仅保留一小段渐隐过渡
  @Builder
  narrowListArea() {
    Column() {
      if (this.narrowHasSpareSpace()) {
        List({ space: STAGED_ROW_GAP }) {
          Repeat(this.viewModel.stagedFiles)
            .each((ri: RepeatItem<StagedFile>) => {
              ListItem() {
                this.stagedRow(ri)
              }
              // PC 窄窗 / 2in1 显示滚动条时为条目右侧留出槽宽，避免压住移除按钮
              .padding({ left: this.narrowScrollGutter(), right: this.narrowScrollGutter() })
            })
            .key((item: StagedFile): string => this.stagedItemKey(item))
            .virtualScroll({ totalCount: this.viewModel.stagedFiles.length })
        }
        .width('100%')
        .height(this.narrowListHeight())
        .scrollBar(getPageScrollBarState())
        .edgeEffect(EdgeEffect.Spring)
        .cachedCount(STAGED_LIST_CACHED_COUNT)

        this.continueAddHint()
      } else {
        Stack({ alignContent: Alignment.Bottom }) {
          List({ space: STAGED_ROW_GAP }) {
            Repeat(this.viewModel.stagedFiles)
              .each((ri: RepeatItem<StagedFile>) => {
                ListItem() {
                  this.stagedRow(ri)
                }
                .padding({ left: this.narrowScrollGutter(), right: this.narrowScrollGutter() })
              })
              .key((item: StagedFile): string => this.stagedItemKey(item))
              .virtualScroll({ totalCount: this.viewModel.stagedFiles.length })
          }
          .width('100%')
          .height('100%')
          .scrollBar(getPageScrollBarState())
          .edgeEffect(EdgeEffect.Spring)
          .cachedCount(STAGED_LIST_CACHED_COUNT)
          // 为底部渐隐预留少量滚动余量，末条文件可完整滚到渐隐上方
          .contentEndOffset(this.narrowIsOverflow() ? LIST_EDGE_FADE_HEIGHT : 0)

          if (this.narrowIsOverflow()) {
            this.listBottomFade()
          }
        }
        .width('100%')
        .layoutWeight(1)

        if (this.narrowShowsPinnedFooter()) {
          this.viewAllFooter()
        }
      }
    }
    .width('100%')
    .layoutWeight(1)
    .margin({ top: DesignTokens.space.xxs })
  }

  // 窄屏暂存卡片：固定槽高，文件数量变化不改变卡片高度；标题在卡外，卡片只包摘要与列表
  @Builder
  narrowStagedCard() {
    Column() {
      this.summaryRow()
      this.narrowListArea()
    }
    .width('100%')
    .height(this.narrowCardHeight())
    .padding({
      left: CARD_PAD_H,
      right: CARD_PAD_H,
      top: CARD_PAD_V,
      bottom: CARD_PAD_V
    })
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    .margin({ top: DesignTokens.space.tiny })
  }

  // 窄屏空态卡片：与暂存卡片高度拆开，按实际入口磁贴高度收高；标题在卡外
  @Builder
  narrowEmptyCard() {
    Column() {
      Column() {
        if (this.narrowUsesSixColumns()) {
          this.typePickerSixColumns()
        } else {
          this.typePicker(false)
        }
      }
      .width('100%')
      .height(this.narrowEmptyGridHeight())
    }
    .width('100%')
    .height(this.narrowEmptyCardHeight())
    .padding({
      left: CARD_PAD_H,
      right: CARD_PAD_H,
      top: CARD_PAD_V,
      bottom: CARD_PAD_V
    })
    .justifyContent(FlexAlign.Center)
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    .margin({ top: DesignTokens.space.tiny })
  }

  @Builder
  narrowBody() {
    Column() {
      // 区标题与「目标设备」同级在卡外，和宽屏一致
      this.contentHeader()
      if (this.viewModel.stagedFiles.length === 0) {
        this.narrowEmptyCard()
      } else {
        this.narrowStagedCard()
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // ── 宽屏左栏工作台 ──

  // 宽屏暂存卡片：卡片只包摘要与列表内容，标题在卡外；未占满时下方显示拖放/点击提示区，占满后列表内部滚动
  @Builder
  wideStagedCard() {
    Column() {
      // 摘要收进卡片顶部：左右区标题行同为单行，两栏卡片顶边保持齐平
      this.summaryRow()
      Column() {
        if (this.wideHasSpareSpace()) {
          List({ space: STAGED_ROW_GAP, scroller: this.scroller }) {
            Repeat(this.viewModel.stagedFiles)
              .each((ri: RepeatItem<StagedFile>) => {
                ListItem() {
                  this.stagedRow(ri)
                }
                // 宽屏列表可能在 PC/2in1 显示滚动条：左右同步预留槽宽，保证条目相对卡片左右留白对称且不压移除按钮
                .padding({ left: SCROLLBAR_GUTTER, right: SCROLLBAR_GUTTER })
              })
              .key((item: StagedFile): string => this.stagedItemKey(item))
              .virtualScroll({ totalCount: this.viewModel.stagedFiles.length })
          }
          .width('100%')
          .height(this.wideSpareListHeight())
          .scrollBar(getPageScrollBarState())
          .edgeEffect(EdgeEffect.Spring)
          .cachedCount(STAGED_LIST_CACHED_COUNT)

          this.continueAddHint()
        } else {
          List({ space: STAGED_ROW_GAP, scroller: this.scroller }) {
            Repeat(this.viewModel.stagedFiles)
              .each((ri: RepeatItem<StagedFile>) => {
                ListItem() {
                  this.stagedRow(ri)
                }
                // 滚动条位于列表右缘：左右同步留槽，条目相对卡片左右对称且移除按钮不被压住
                .padding({ left: SCROLLBAR_GUTTER, right: SCROLLBAR_GUTTER })
              })
              .key((item: StagedFile): string => this.stagedItemKey(item))
              .virtualScroll({ totalCount: this.viewModel.stagedFiles.length })
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(getPageScrollBarState())
          .edgeEffect(EdgeEffect.Spring)
          .cachedCount(STAGED_LIST_CACHED_COUNT)
        }
      }
      .width('100%')
      .layoutWeight(1)
      .margin({ top: DesignTokens.space.xxs })
      // 以列表内容区实际高度换算容量（扣除摘要行，避免容量高估一行）
      .onAreaChange((_oldValue: Area, newValue: Area) => {
        if (typeof newValue.height === 'number') {
          this.wideListAreaHeightVp = newValue.height;
        }
      })
    }
    .width('100%')
    .layoutWeight(1)
    // 卡片水平内边距只留极窄一档给滚动条与圆角描边留缝；条目左右缩进由 ListItem 的 SCROLLBAR_GUTTER 对称承担
    .padding({
      left: DesignTokens.space.xxs,
      right: DesignTokens.space.xxs,
      top: CARD_PAD_V,
      bottom: CARD_PAD_V
    })
    .margin({ top: DesignTokens.space.sm })
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    .clip(true)
  }

  @Builder
  wideBody() {
    Column() {
      this.contentHeader()
      this.wideStagedCard()
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // 宽屏 0 文件落地形态：六格入口六列一行横向排开，卡片按内容收高，避免整栏大白块
  @Builder
  wideLandingBody() {
    Column() {
      this.contentHeader()
      Column() {
        Column() {
          this.typePickerSixColumns()
        }
        .width('100%')
        .height(ACTION_TILE_HEIGHT.getValue(this.breakpointInfo.widthBreakpoint))
      }
      .width('100%')
      .padding(DesignTokens.space.md)
      .margin({ top: DesignTokens.space.sm })
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(DesignTokens.radius.lg)
      .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // ── 全量暂存列表半模态（窄屏溢出的「查看全部」） ──

  @Builder
  stagedSheetBuilder() {
    Column({ space: DesignTokens.space.sm }) {
      Row({ space: DesignTokens.space.xxs }) {
        if (this.showStagingLoading) {
          LoadingProgress()
            .width(DesignTokens.size.iconXs)
            .height(DesignTokens.size.iconXs)
            .color($r('app.color.brand_solid'))
            .accessibilityText($r('app.string.a11y_loading'))
        }
        Text(this.stagedSummaryText())
          .fontSize(DesignTokens.font.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .layoutWeight(1)
      }
      .width('100%')
      .padding({
        left: getPageMargin(this.breakpointInfo.widthBreakpoint),
        right: getPageMargin(this.breakpointInfo.widthBreakpoint)
      })
      .alignItems(VerticalAlign.Center)

      // 任务列表同款：List 铺满弹窗宽度并在左右留出边距，每个文件为独立卡片；
      // 卡片与 List 边缘的留白即滚动条槽位，不再用外层大卡片包住滚动区
      List({ space: STAGED_SHEET_CARD_GAP }) {
        Repeat(this.viewModel.stagedFiles)
          .each((ri: RepeatItem<StagedFile>) => {
            ListItem() {
              Column() {
                this.stagedRow(ri, true)
              }
              .width('100%')
              .padding({
                left: DesignTokens.space.md,
                right: DesignTokens.space.md,
                top: DesignTokens.space.tiny,
                bottom: DesignTokens.space.tiny
              })
              .backgroundColor($r('app.color.card_background'))
              .borderRadius(DesignTokens.radius.lg)
              .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
            }
          })
          .key((item: StagedFile): string => this.stagedItemKey(item))
          .virtualScroll({ totalCount: this.viewModel.stagedFiles.length })
      }
      .width('100%')
      .layoutWeight(1)
      // 弹窗可能承载全量长列表：按超长列表策略开启滚动条（手机/平板滚动时按需显示，PC/2in1 常按需显示）
      .scrollBar(getPageScrollBarState(true))
      .edgeEffect(EdgeEffect.Spring)
      .cachedCount(STAGED_LIST_CACHED_COUNT)
      .padding({
        left: getPageMargin(this.breakpointInfo.widthBreakpoint),
        right: getPageMargin(this.breakpointInfo.widthBreakpoint),
        bottom: DesignTokens.space.md
      })
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Column() {
      if (this.wideLanding) {
        this.wideLandingBody()
      } else if (this.wideLayout) {
        this.wideBody()
      } else {
        this.narrowBody()
      }
    }
    .width('100%')
    .height(this.wideLanding ? 'auto' : this.wideLayout ? '100%' : 'auto')
    .constraintSize({ minHeight: this.zoneRootMinHeight() })
    .padding({ top: this.wideLayout ? 0 : DesignTokens.space.sm })
    .alignItems(HorizontalAlign.Start)
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      if (typeof newValue.width === 'number') {
        this.zoneWidthVp = newValue.width;
      }
    })
    // 全量暂存列表半模态：挂内容区根节点，高度随文件行数自适应；超过系统最大高度时由系统钳制并在列表内部滚动
    .bindSheet($$this.isShowStagedSheet, this.stagedSheetBuilder(), {
      height: this.stagedSheetHeightVp(),
      width: this.sheetLayout().width,
      preferType: this.sheetLayout().preferCenter ? SheetType.CENTER : SheetType.BOTTOM,
      blurStyle: BlurStyle.Regular,
      title: {
        title: $r('app.string.send_all_files_title')
      },
      showClose: true,
      onDisappear: (): void => {
        requestFocusAfterLayout(this, this.sheetDismissFocusId(), 150);
      }
    })
    .id('send_content_zone')
  }
}
