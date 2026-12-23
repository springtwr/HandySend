/**
 * TransferCenterList.ets — 任务会话列表
 *
 * 单一「会话」列表：进行中 / 待确认 / 终态可见窗口内会话与持久化历史合并展示，
 * 按会话创建时间倒序排列（历史条目无创建时间时回退完成时间）。
 * 进行中与待确认会话使用放大卡片展示更多实时信息（当前文件、进度、速度与剩余时间），
 * 终态与持久化历史保持紧凑卡片。
 * 行序列（条目 / 空态）在 ViewModel 于数据变更时一次性构建并缓存，
 * 本组件通过**单一** `Repeat(virtualScroll)` 直接渲染该缓存，不在 build 中重算行模型、
 * 也不逐行同步读取资源（不使用 ListItemGroup，避免嵌套分组导致的滚动卡死）。
 * 列表标题与入口由外层标题栏承载，页内不再重复。
 */

import { DesignTokens } from '../../common/DesignTokens';
import { getPageScrollBarState } from '../../common/ScrollBarUtil';
import { EmptyState } from '../../components/EmptyState';
import { hasDisplayText } from '../../service/transfer/adapters/SessionAdapter';
import { getFileTypeIconResource } from '../../utils/FileTypeIconUtil';
import {
  CenterRow,
  ROW_EMPTY,
  ROW_SESSION,
  SessionRowAccessibilityParts,
  SessionRowModel,
  TransferCenterViewModel,
  composeSessionRowAccessibilityText,
  directionIconFor,
  rowActions,
  rowCurrentFileInfo,
  rowDeletable,
  rowDisplayStage,
  rowHasByteProgress,
  rowIsActive,
  rowIsAwaitingDisplay,
  rowIsExpanded,
  rowIsTextMessage,
  rowIsTextSession,
  rowNeedsLargeHint,
  rowPercent,
  rowStage,
  rowStageText,
  rowTextCurrentLine,
  rowTotalSizeText
} from '../../viewmodel/TransferCenterViewModel';
import { SessionStatusBadge, sessionBadgeText } from './SessionStatusBadge';
import { copyText } from '../../utils/ClipboardUtil';
import { resolveTextSync } from '../../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  announceResource,
  clearComponentAccessibilityState,
  handleKeyboardActivation,
  stopActivationKeyBubble
} from '../../utils/AccessibilityUtil';

// 放大卡片动作按钮高度（vp）：与全局触控热区一致
const EXPANDED_ACTION_BUTTON_HEIGHT: number = DesignTokens.size.thumbSm;

@ComponentV2
export struct TransferCenterList {
  @Require @Param viewModel: TransferCenterViewModel
  // 滚动控制器由壳层下传：壳层需将它绑定到导航组件（驱动标题栏滚动模糊）与页签控制器
  @Require @Param scroller: Scroller
  // 列表内层左右留白（vp）：壳层按内容限宽居中偏移 + 断点页边距下发，List 本体铺满可用宽度
  @Param contentSidePadding: number = DesignTokens.space.md
  @Event onOpenSession: (sessionId: string) => void = (_sessionId: string) => {
  }
  // 滚动增量上抛（供主页页签栏滚动感知隐藏动画）
  @Event onScrollDelta: (deltaY: number, absY: number) => void = (_deltaY: number, _absY: number) => {
  }
  // 首个可见行下标上抛：壳层据此判断最新任务行是否仍在视口内（失败浮卡的抑制条件）
  @Event onFirstVisibleIndexChange: (index: number) => void = (_index: number) => {
  }

  /** 会话条目行不在组件内以「对象参数构建方法」产出：行 UI 直接内联在列表行迭代器内，
   * 由本行数据（ri.item.session）在行作用域内逐字段构建，避免与虚拟滚动的节点复用
   * 叠加时把同一份构建结果串用到多行。来源协议徽标等行内子块同样就地内联。 */

  /** 构建单行会话的无障碍摘要：方向、设备、状态、当前内容、进度、数量、大小与时间。 */
  private rowAccessibilityText(row: SessionRowModel): string {
    let stage: ResourceStr = sessionBadgeText(rowDisplayStage(row), rowStageText(row));
    let currentFile: string = '';
    if (rowIsTextMessage(row)) {
      currentFile = resolveTextSync(this.getUIContext(), rowTextCurrentLine(row));
    } else {
      let info = rowCurrentFileInfo(row);
      if (info !== undefined) {
        currentFile = info.fileName;
        if (info.countLabel !== undefined) {
          currentFile = currentFile + ' ' + resolveTextSync(this.getUIContext(), info.countLabel);
        }
      }
    }
    let progress: string = rowHasByteProgress(row) ? Math.round(rowPercent(row)) + '%' : '';
    let peerName: string = row.peerName.length > 0 ? row.peerName :
      resolveTextSync(this.getUIContext(), $r('app.string.session_peer_unknown_device'));
    let parts: SessionRowAccessibilityParts = {
      direction: resolveTextSync(this.getUIContext(), row.directionLabel),
      peerName: peerName,
      stage: resolveTextSync(this.getUIContext(), stage),
      currentFile: currentFile,
      progress: progress,
      fileCount: resolveTextSync(this.getUIContext(), row.fileCountText),
      totalSize: rowTotalSizeText(row),
      time: row.timeText
    };
    return composeSessionRowAccessibilityText(parts);
  }

  /**
   * 列表行文本消息复制：写入剪贴板成功后按接受收尾；
   * 写入失败仅提示且不改变会话状态。
   */
  private copyTextInRow(textPreview: string, sessionId: string): void {
    if (textPreview.length === 0) {
      return;
    }
    if (!copyText(textPreview)) {
      let failed = $r('app.string.copy_failed');
      this.getUIContext()
        .getPromptAction()
        .showToast({ message: failed, duration: 2000 });
      announceResource(this.getUIContext(), failed);
      return;
    }
    this.viewModel.confirm(sessionId);
    let success = $r('app.string.copy_success');
    this.getUIContext()
      .getPromptAction()
      .showToast({ message: success, duration: 2000 });
    announceResource(this.getUIContext(), success);
  }

  /** 空态（合并列表无任何条目）：与条目并列的列表行级空态，套用同款卡片。 */
  @Builder
  emptyBlock() {
    EmptyState({
      mainText: $r('app.string.transfer_center_empty_title'),
      hintText: $r('app.string.transfer_center_empty_hint'),
      useCard: true,
      focusId: 'transfer_center_empty_state'
    })
  }

  /**
   * 多选模式下点击不可勾选行（进行中 / 待确认会话）的提示：
   * 这类会话尚在运行，「删除」对其无意义（对应动作是取消 / 拒绝），故明确说明而非静默无响应。
   * 提示居屏幕中央（对齐方式取 Alignment.Center）：默认 toast 靠屏幕下方，
   * 在本场景中与刚被点击的行距离较远，居中更贴近视线焦点。
   */
  private showNotDeletableHint(): void {
    try {
      this.getUIContext()
        .getPromptAction()
        .showToast({
          message: $r('app.string.transfer_center_select_not_deletable'),
          duration: 2000,
          alignment: Alignment.Center
        });
      announceResource(this.getUIContext(), $r('app.string.transfer_center_select_not_deletable'));
    } catch (_e) {
      // 提示展示失败不影响流程
    }
  }

  /** 行点击/键盘确认：多选模式下切换勾选并播报数量；不可勾选行给出提示；否则打开会话。 */
  private activateSessionRow(row: SessionRowModel | undefined): void {
    if (row === undefined) {
      return;
    }
    let sessionId: string = row.sessionId;
    if (this.viewModel.selectionMode) {
      if (rowDeletable(row)) {
        this.viewModel.toggleSelect(sessionId);
        announceResource(this.getUIContext(),
          $r('app.string.multi_select_count', this.viewModel.selectedCount));
      } else {
        this.showNotDeletableHint();
      }
    } else {
      this.onOpenSession(sessionId);
    }
  }

  /** 放大卡片是否渲染底部动作区：多选模式与无可用动作时不渲染，避免占位留白。 */
  private hasExpandedActions(row?: SessionRowModel): boolean {
    if (row === undefined || this.viewModel.selectionMode) {
      return false;
    }
    let actions = rowActions(row);
    return actions.canConfirm || actions.canDecline || actions.canCancel;
  }

  /** 会话行当前是否含可聚焦的行内动作按钮。 */
  private rowHasFocusableAction(row?: SessionRowModel): boolean {
    return row !== undefined && rowIsExpanded(row) && this.hasExpandedActions(row);
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    Column() {
      List({ space: DesignTokens.space.tiny, scroller: this.scroller }) {
      // 筛选 / 条目 / 空态同处一个顶层 Repeat 的直接子级 ListItem 序列，
      // 不使用 ListItemGroup，避免嵌套分组在虚拟滚动下的卡死。
      Repeat(this.viewModel.rows)
        .each((ri: RepeatItem<CenterRow>) => {
          ListItem() {
            // 单一构造路径：空态行交无参构建方法产出；会话条目行在本行作用域内由本行数据内联产出。
            // 不再出现「类别分支内再嵌类别分支」，也不以对象参数调用组件内构建方法。
            if (ri.item.kind === ROW_EMPTY) {
              this.emptyBlock()
            } else if (ri.item.kind === ROW_SESSION && ri.item.session !== undefined) {
              Row({ space: DesignTokens.space.sm }) {
                // 多选模式下所有行一致展示复选框，保持行形态统一；
                // 点击交由整行处理（指示器不拦截触摸，避免双次切换）。
                // 不可勾选行（进行中 / 待确认）复选框置灰，点击由整行给出明确提示。
                if (this.viewModel.selectionMode) {
                  Checkbox()
                    .select(this.viewModel.isSelected(ri.item.session.sessionId))
                    .shape(CheckBoxShape.ROUNDED_SQUARE)
                    .margin(0)
                    .enabled(rowDeletable(ri.item.session))
                    .hitTestBehavior(HitTestMode.None)
                    .focusable(false)
                    .id('transfer_center_session_checkbox_' + ri.item.session.sessionId)
                }

                if (rowIsExpanded(ri.item.session)) {
                  // ── 放大卡片（进行中 / 待确认）：统一结构承载方向、设备、当前文件、进度与底行动作 ──
                  Column({ space: DesignTokens.space.tiny }) {
                    // 首行：方向图标底块 + 方向文案；右侧来源协议徽标 + 状态徽标（阶段大类）
                    Row({ space: DesignTokens.space.tiny }) {
                      Row() {
                        SymbolGlyph(directionIconFor(ri.item.session.dataFlow))
                          .fontSize(DesignTokens.font.bodyL)
                          .fontColor([rowIsAwaitingDisplay(ri.item.session) ? $r('app.color.warning_text') :
                            $r('app.color.brand_text')])
                          .accessibilityLevel('no')
                      }
                      .width(28)
                      .height(28)
                      .justifyContent(FlexAlign.Center)
                      .alignItems(VerticalAlign.Center)
                      .backgroundColor(rowIsAwaitingDisplay(ri.item.session) ? $r('app.color.warning_bg') :
                        $r('app.color.brand_soft_bg'))
                      .borderRadius(DesignTokens.radius.md)

                      Text(ri.item.session.directionLabel)
                        .fontSize(DesignTokens.font.bodyM)
                        .fontColor($r('app.color.text_secondary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)

                      // 来源协议文字徽标（与右侧非紧凑状态徽标同字号同内边距，保持两徽标等高）
                      Text(ri.item.session.sourceLabel)
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor($r('app.color.brand_text'))
                        .backgroundColor($r('app.color.brand_soft_bg'))
                        .padding({
                          left: DesignTokens.space.tiny,
                          right: DesignTokens.space.tiny,
                          top: DesignTokens.space.mini,
                          bottom: DesignTokens.space.mini
                        })
                        .borderRadius(DesignTokens.radius.sm)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })

                      // 状态徽标统一显示展示状态（传输中 / 待确认）；
                      // 本地发起的外发文件在对方确认前尚无传输进度，展示为待确认（见 rowDisplayStage）；
                      // 离散阶段文案（建立连接 / 协商中 / 正在计算校验和等）由内容区提示胶囊承载，避免同一文案出现两次
                      SessionStatusBadge({
                        stage: rowDisplayStage(ri.item.session),
                        stageText: ''
                      })
                        .accessibilityLevel('no')
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    // 设备昵称行：网页传输的 IP 等长名称可换行完整显示（最多两行）；
                    // 右端展示会话总大小（不新增行，避免挤压底行动作按钮；文本消息与未知大小不显示）
                    Row({ space: DesignTokens.space.tiny }) {
                      Text(ri.item.session.peerName.length > 0 ? ri.item.session.peerName :
                        $r('app.string.session_peer_unknown_device'))
                        .fontSize(DesignTokens.font.subtitleL)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.text_primary'))
                        .maxLines(2)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .wordBreak(WordBreak.BREAK_ALL)
                        .layoutWeight(1)
                      if (rowTotalSizeText(ri.item.session).length > 0) {
                        Text(rowTotalSizeText(ri.item.session))
                          .fontSize(DesignTokens.font.bodyS)
                          .fontColor($r('app.color.text_secondary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    // 当前文件行（所有放大卡片统一展示，浅灰底圆角条与卡片白底分层）：
                    // 文本消息会话显示收发的文本（内容预览优先，无预览回退「文本」标签），其余显示当前/首个文件
                    if (rowIsTextMessage(ri.item.session)) {
                      Row({ space: DesignTokens.space.tiny }) {
                        Image(getFileTypeIconResource(true, '', ''))
                          .width(DesignTokens.size.iconSm)
                          .height(DesignTokens.size.iconSm)
                          .accessibilityLevel('no')
                        Text(rowTextCurrentLine(ri.item.session))
                          .fontSize(DesignTokens.font.bodyM)
                          .fontColor($r('app.color.text_primary'))
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .layoutWeight(1)
                      }
                      .width('100%')
                      .padding(DesignTokens.space.tiny)
                      .backgroundColor($r('app.color.bg_inset'))
                      .borderRadius(DesignTokens.radius.md)
                      .alignItems(VerticalAlign.Center)
                    } else if (rowCurrentFileInfo(ri.item.session) !== undefined) {
                      Row({ space: DesignTokens.space.tiny }) {
                        Image(getFileTypeIconResource(false,
                          rowCurrentFileInfo(ri.item.session)?.fileName ?? '',
                          rowCurrentFileInfo(ri.item.session)?.fileType ?? ''))
                          .width(DesignTokens.size.iconSm)
                          .height(DesignTokens.size.iconSm)
                          .accessibilityLevel('no')
                        Text(rowCurrentFileInfo(ri.item.session)?.fileName ?? '')
                          .fontSize(DesignTokens.font.bodyM)
                          .fontColor($r('app.color.text_primary'))
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .layoutWeight(1)
                        if (rowCurrentFileInfo(ri.item.session)?.countLabel !== undefined) {
                          Text(rowCurrentFileInfo(ri.item.session)?.countLabel ?? '')
                            .fontSize(DesignTokens.font.bodyS)
                            .fontColor($r('app.color.text_secondary'))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                        }
                      }
                      .width('100%')
                      .padding(DesignTokens.space.tiny)
                      .backgroundColor($r('app.color.bg_inset'))
                      .borderRadius(DesignTokens.radius.md)
                      .alignItems(VerticalAlign.Center)
                    }

                    // 大文件提示行：非终态且总量达阈值（行内确认绕过详情页，故行内同样提示）
                    if (rowNeedsLargeHint(ri.item.session)) {
                      Text($r('app.string.large_file_receive_hint'))
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor($r('app.color.warning_text'))
                        .maxLines(2)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .width('100%')
                        .id('transfer_center_large_file_hint')
                    }

                    // 进行中专属内容区（按真实 stage=active）：离散阶段提示 → 进度区；
                    // 真实待确认（stage=awaitingConfirmation）不渲染，本地外发展示待确认但实际 active 时仍可展示离散阶段提示
                    if (rowIsActive(ri.item.session)) {
                      // 离散阶段提示（适配器提供阶段文案时）：如建立连接 / 协商中 / 正在计算校验和
                      if (hasDisplayText(rowStageText(ri.item.session))) {
                        Text(rowStageText(ri.item.session))
                          .fontSize(DesignTokens.font.bodyS)
                          .fontWeight(FontWeight.Medium)
                          .fontColor($r('app.color.brand_text'))
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .padding({
                            left: DesignTokens.space.tiny,
                            right: DesignTokens.space.tiny,
                            top: DesignTokens.space.mini,
                            bottom: DesignTokens.space.mini
                          })
                          .backgroundColor($r('app.color.brand_soft_bg'))
                          .borderRadius(DesignTokens.radius.sm)
                      }

                      // 进度区：仅具备字节进度时展示（无字节进度协议不虚构 0%）
                      if (rowHasByteProgress(ri.item.session)) {
                        // 进度信息行：左侧大号百分比，右侧实时速度与剩余时间（不可用时不展示陈旧值）
                        Row({ space: DesignTokens.space.tiny }) {
                          Text(Math.round(rowPercent(ri.item.session)) + '%')
                            .fontSize(DesignTokens.font.titleM)
                            .fontWeight(FontWeight.Medium)
                            .fontColor($r('app.color.brand_text'))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          Blank()
                          if (this.viewModel.liveSpeedText(ri.item.session).length > 0) {
                            Text(this.viewModel.liveSpeedText(ri.item.session))
                              .fontSize(DesignTokens.font.bodyS)
                              .fontColor($r('app.color.text_secondary'))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }
                          if (this.viewModel.liveSpeedText(ri.item.session).length > 0 &&
                            this.viewModel.liveEtaText(ri.item.session).length > 0) {
                            Text('·')
                              .fontSize(DesignTokens.font.bodyS)
                              .fontColor($r('app.color.text_tertiary'))
                          }
                          if (this.viewModel.liveEtaText(ri.item.session).length > 0) {
                            Text($r('app.string.transfer_center_eta',
                              this.viewModel.liveEtaText(ri.item.session)))
                              .fontSize(DesignTokens.font.bodyS)
                              .fontColor($r('app.color.text_secondary'))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }
                        }
                        .width('100%')
                        .alignItems(VerticalAlign.Center)

                        Progress({
                          value: rowPercent(ri.item.session),
                          total: 100,
                          type: ProgressType.Linear
                        })
                          .accessibilityLevel('no')
                          .width('100%')
                          .height(DesignTokens.size.progressBarHeightLarge)
                          .color($r('app.color.brand_solid'))
                          .backgroundColor($r('app.color.border_light'))
                      }
                    }

                    // 底行：左侧时间，右侧动作按钮（文件数量由上方当前文件行承载，不占用按钮空间）
                    // 多选模式下动作不渲染，仅保留左侧时间；时间与按钮同行使卡片底边整齐
                    Row({ space: DesignTokens.space.tiny }) {
                      Text(ri.item.session.timeText)
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor($r('app.color.text_secondary'))
                        .maxFontScale(1)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)

                      if (this.hasExpandedActions(ri.item.session)) {
                        if (rowIsTextSession(ri.item.session)) {
                          // 文本消息会话：待确认时的「关闭」+「复制」；其余阶段仅取消
                          if (rowActions(ri.item.session).canConfirm) {
                            Button($r('app.string.close'))
                              .fontSize(DesignTokens.font.bodyS)
                              .constraintSize({ minHeight: EXPANDED_ACTION_BUTTON_HEIGHT })
                              .labelStyle({ maxLines: 2 })
                              .accessibilityLevel('yes')
                              .padding({
                                left: DesignTokens.space.md,
                                right: DesignTokens.space.md,
                                top: DesignTokens.space.xxs,
                                bottom: DesignTokens.space.xxs
                              })
                              .backgroundColor($r('app.color.bg_inset'))
                              .fontColor($r('app.color.text_secondary'))
                              .onKeyEvent((event: KeyEvent): void => {
                                stopActivationKeyBubble(event);
                              })
                              .onClick(() => {
                                this.viewModel.confirm(ri.item.session?.sessionId ?? '');
                              })
                            Button($r('app.string.copy'))
                              .fontSize(DesignTokens.font.bodyS)
                              .constraintSize({ minHeight: EXPANDED_ACTION_BUTTON_HEIGHT })
                              .labelStyle({ maxLines: 2 })
                              .accessibilityLevel('yes')
                              .padding({
                                left: DesignTokens.space.md,
                                right: DesignTokens.space.md,
                                top: DesignTokens.space.xxs,
                                bottom: DesignTokens.space.xxs
                              })
                              .onKeyEvent((event: KeyEvent): void => {
                                stopActivationKeyBubble(event);
                              })
                              .onClick(() => {
                                this.copyTextInRow(ri.item.session?.textPreview ?? '',
                                  ri.item.session?.sessionId ?? '');
                              })
                          } else if (rowActions(ri.item.session).canCancel) {
                            Button($r('app.string.session_detail_cancel'))
                              .fontSize(DesignTokens.font.bodyS)
                              .constraintSize({ minHeight: EXPANDED_ACTION_BUTTON_HEIGHT })
                              .labelStyle({ maxLines: 2 })
                              .accessibilityLevel('yes')
                              .padding({
                                left: DesignTokens.space.md,
                                right: DesignTokens.space.md,
                                top: DesignTokens.space.xxs,
                                bottom: DesignTokens.space.xxs
                              })
                              .backgroundColor($r('app.color.bg_inset'))
                              .fontColor($r('app.color.danger_text'))
                              .onKeyEvent((event: KeyEvent): void => {
                                stopActivationKeyBubble(event);
                              })
                              .onClick(() => {
                                this.viewModel.cancelSession(ri.item.session?.sessionId ?? '');
                              })
                              .id('transfer_center_session_text_cancel_btn')
                          }
                        } else if (rowActions(ri.item.session).canDecline ||
                          rowActions(ri.item.session).canConfirm) {
                          // 待确认文件会话：「接受」+「拒绝」
                          Button($r('app.string.session_detail_confirm'))
                            .fontSize(DesignTokens.font.bodyS)
                            .constraintSize({ minHeight: EXPANDED_ACTION_BUTTON_HEIGHT })
                            .labelStyle({ maxLines: 2 })
                            .accessibilityLevel('yes')
                            .padding({
                              left: DesignTokens.space.md,
                              right: DesignTokens.space.md,
                              top: DesignTokens.space.xxs,
                              bottom: DesignTokens.space.xxs
                            })
                            .onKeyEvent((event: KeyEvent): void => {
                              stopActivationKeyBubble(event);
                            })
                            .onClick(() => {
                              this.viewModel.confirm(ri.item.session?.sessionId ?? '');
                            })
                          Button($r('app.string.session_detail_decline'))
                            .fontSize(DesignTokens.font.bodyS)
                            .constraintSize({ minHeight: EXPANDED_ACTION_BUTTON_HEIGHT })
                            .labelStyle({ maxLines: 2 })
                            .accessibilityLevel('yes')
                            .padding({
                              left: DesignTokens.space.md,
                              right: DesignTokens.space.md,
                              top: DesignTokens.space.xxs,
                              bottom: DesignTokens.space.xxs
                            })
                            .backgroundColor($r('app.color.bg_inset'))
                            .fontColor($r('app.color.text_secondary'))
                            .onKeyEvent((event: KeyEvent): void => {
                              stopActivationKeyBubble(event);
                            })
                            .onClick(() => {
                              this.viewModel.decline(ri.item.session?.sessionId ?? '');
                            })
                        } else if (rowActions(ri.item.session).canCancel) {
                          // 任意方向进行中（含发送「等待对端接收/确认」）：单键「取消传输」
                          Button($r('app.string.session_detail_cancel'))
                            .fontSize(DesignTokens.font.bodyS)
                            .constraintSize({ minHeight: EXPANDED_ACTION_BUTTON_HEIGHT })
                            .labelStyle({ maxLines: 2 })
                            .accessibilityLevel('yes')
                            .padding({
                              left: DesignTokens.space.md,
                              right: DesignTokens.space.md,
                              top: DesignTokens.space.xxs,
                              bottom: DesignTokens.space.xxs
                            })
                            .backgroundColor($r('app.color.bg_inset'))
                            .fontColor($r('app.color.danger_text'))
                            .onKeyEvent((event: KeyEvent): void => {
                              stopActivationKeyBubble(event);
                            })
                            .onClick(() => {
                              this.viewModel.cancelSession(ri.item.session?.sessionId ?? '');
                            })
                            .id('transfer_center_session_cancel_btn')
                        }
                      }
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                } else {
                  // ── 紧凑卡片（终态 / 持久化历史）：保持既有三行结构 ──
                  Column({ space: DesignTokens.space.mini }) {
                    // 第一行：传输方向图标 + 文案
                    Row({ space: DesignTokens.space.xxs }) {
                      SymbolGlyph(directionIconFor(ri.item.session.dataFlow))
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor([$r('app.color.text_secondary')])
                        .accessibilityLevel('no')
                      Text(ri.item.session.directionLabel)
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor($r('app.color.text_secondary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    // 第二行：设备昵称 + 来源协议徽标 + 状态徽标（终态为结果徽标）
                    Row({ space: DesignTokens.space.tiny }) {
                      Text(ri.item.session.peerName.length > 0 ? ri.item.session.peerName :
                        $r('app.string.session_peer_unknown_device'))
                        .fontSize(DesignTokens.font.subtitleM)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.text_primary'))
                        .maxLines(2)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                      Text(ri.item.session.sourceLabel)
                        .fontSize(DesignTokens.font.captionM)
                        .fontColor($r('app.color.brand_text'))
                        .backgroundColor($r('app.color.brand_soft_bg'))
                        .padding({
                          left: DesignTokens.space.tiny,
                          right: DesignTokens.space.tiny,
                          top: DesignTokens.space.mini,
                          bottom: DesignTokens.space.mini
                        })
                        .borderRadius(DesignTokens.radius.sm)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      SessionStatusBadge({
                        stage: rowStage(ri.item.session),
                        stageText: rowStageText(ri.item.session),
                        compact: true
                      })
                        .accessibilityLevel('no')
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    // 第三行：时间（精确到秒）+ 文件数量；最右端展示会话总大小（文本消息与未知大小不显示）
                    Row({ space: DesignTokens.space.xxs }) {
                      Text(ri.item.session.timeText)
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor($r('app.color.text_secondary'))
                        .maxFontScale(1)
                      Text('·')
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor($r('app.color.text_tertiary'))
                      Text(ri.item.session.fileCountText)
                        .fontSize(DesignTokens.font.bodyS)
                        .fontColor($r('app.color.text_secondary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                      if (rowTotalSizeText(ri.item.session).length > 0) {
                        Text(rowTotalSizeText(ri.item.session))
                          .fontSize(DesignTokens.font.bodyS)
                          .fontColor($r('app.color.text_secondary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                }
              }
              .width('100%')
              .padding(DesignTokens.space.md)
              .backgroundColor($r('app.color.card_background'))
              .borderRadius(DesignTokens.radius.lg)
              .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
              .alignItems(rowIsExpanded(ri.item.session) ? VerticalAlign.Top : VerticalAlign.Center)
              .focusBox(a11yFocusBoxStyle())
              .onKeyEvent((event: KeyEvent): void => {
                handleKeyboardActivation(event, this,
                  'transfer_center_session_item_' + (ri.item.session !== undefined ? ri.item.session.sessionId : ''),
                  (): void => {
                    this.activateSessionRow(ri.item.session);
                  }, !this.rowHasFocusableAction(ri.item.session));
              })
              .onClick(() => {
                this.activateSessionRow(ri.item.session);
              })
              .focusable(true)
              .tabStop(this.rowHasFocusableAction(ri.item.session))
              // 长按进入多选模式（可勾选行同时选中自身），已在多选模式中时不重复响应
              .gesture(LongPressGesture().onAction(() => {
                if (!this.viewModel.selectionMode) {
                  this.viewModel.enterSelection(ri.item.session?.sessionId ?? '');
                  announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_entered'));
                }
              }))
              // PC/2in1：鼠标右键与触摸长按等价，右键点击（抬起）即进入多选；其他按键不处理
              .onMouse((event: MouseEvent) => {
                if (event.button === MouseButton.Right && event.action === MouseAction.Release &&
                  !this.viewModel.selectionMode) {
                  this.viewModel.enterSelection(ri.item.session?.sessionId ?? '');
                  announceResource(this.getUIContext(), $r('app.string.a11y_multi_select_entered'));
                }
              })
              // 多选态由复选框子组件提供 checked 状态；非多选态无复选框，不显式设置 checked 语义
              .accessibilityGroup(true, {
                stateControllerId: 'transfer_center_session_checkbox_' + ri.item.session.sessionId
              })
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .accessibilityText(this.rowAccessibilityText(ri.item.session))
              .accessibilityStateDescription(this.viewModel.selectionMode && !rowDeletable(ri.item.session) ?
                $r('app.string.transfer_center_select_not_deletable') : undefined)
              .id('transfer_center_session_item_' + ri.item.session.sessionId)
            }
          }
        })
        .key((item: CenterRow) => item.key)
        .virtualScroll()
      }
      .width('100%')
      .layoutWeight(1)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .scrollBar(getPageScrollBarState(true))
      // 内容不足一屏也保持回弹（alwaysEnabled）
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      // 滚动容器不裁剪：滚动中的条目可绘制到标题栏区域内，使毛玻璃背板有内容可透出
      .clip(false)
      // 渲染范围控制：Repeat 开启 virtualScroll 后按显示区 + 预加载区懒加载，cachedCount 控制预加载条目数；
      // 第二个入参置真让预加载条目一并参与绘制，使穿透到标题栏下方的条目不会因超出缓存范围而消失
      .cachedCount(4, true)
      // 悬浮页签（barOverlap + barFloatingStyle）下，列表内容应能延伸到页签背后以保持
      // 悬浮观感：不用底部 padding（避免压缩内容区导致页签背后空白），改用 contentEndOffset
      // 精确控制滚动到底时末条与显示区底边的距离，保证末条不被页签遮挡
      // 列表内容与标题栏的顶部间距：原先由页内顶部操作行的行内边距提供，
      // 该操作行移除后需在此补回，保证与发送页、设置页的首元素间距一致
      .padding({
        left: this.contentSidePadding,
        right: this.contentSidePadding,
        top: DesignTokens.space.md
      })
      .contentEndOffset(DesignTokens.size.tabBarClearance)
      // List 走通用滚动接口，onDidScroll 回调为 (本帧滚动增量, 滚动状态)；
      // 第 2 参是 ScrollState（仅 0/1/2），不能当作增量上抛，
      // 取第 1 参（内容向上滚动为正、向下为负）与壳层 onScrollDelta(deltaY, absY) 契约一致
      .onDidScroll((scrollOffset: number, _scrollState: ScrollState) => {
        let offset = this.scroller.currentOffset();
        this.onScrollDelta(scrollOffset, offset.yOffset);
      })
      // 首条可见行下标变化时上抛：第 0 行是最新任务，仍在视口内即无需浮卡提醒
      .onScrollIndex((first: number, _last: number) => {
        this.onFirstVisibleIndexChange(first);
      })
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
