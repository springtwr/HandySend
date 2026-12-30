/**
 * SendFailureCard.ets — 发送失败浮卡
 *
 * 由应用外壳根 Stack 浮层承载并定位，内容复用 NoticeBanner 三段式卡片（自带底色、描边与阴影）；
 * 位于页面组件树内，深浅色主题切换时由资源系统自动刷新已有浮卡颜色。
 */

import { NoticeBanner, NoticeBannerTone } from '../NoticeBanner'
import { SendFailureCardViewModel } from '../../viewmodel/SendFailureCardViewModel'
import { getStringSync } from '../../utils/ResourceUtil'

@ComponentV2
export struct SendFailureCard {
  @Require @Param model: SendFailureCardViewModel
  /** 主操作：单条失败进该会话详情，多条失败进任务页 */
  @Event onOpenTarget: () => void = (): void => {
  }
  /** 次要操作：刷新设备列表 */
  @Event onRefresh: () => void = (): void => {
  }
  /** 关闭浮卡 */
  @Event onDismiss: () => void = (): void => {
  }

  /** 标题：单条带设备名，多条只展示累计任务数。 */
  private titleText(): string {
    if (this.model.count > 1) {
      return getStringSync(this.getUIContext(), $r('app.string.send_failure_card_title_multi'))
        .replace('%s', this.model.count.toString())
    }
    return getStringSync(this.getUIContext(), $r('app.string.send_failure_card_title'))
      .replace('%s', this.model.alias)
  }

  /** 正文：多条且原因不一致时只提示去任务页查看；原因为空时返回 undefined 由横幅省略正文行。 */
  private bodyText(): string | undefined {
    if (this.model.mixed) {
      return getStringSync(this.getUIContext(), $r('app.string.send_failure_card_mixed'))
    }
    return this.model.message.length > 0 ? this.model.message : undefined
  }

  build() {
    NoticeBanner({
      tone: NoticeBannerTone.danger,
      title: this.titleText(),
      bodyText: this.bodyText(),
      primaryText: this.model.count > 1 ? $r('app.string.send_failure_card_action_tasks') :
        $r('app.string.send_failure_card_action_detail'),
      onPrimary: (): void => {
        this.onOpenTarget()
      },
      secondaryText: this.model.suggestRefresh ? $r('app.string.send_failure_card_action_refresh') : undefined,
      onSecondary: (): void => {
        this.onRefresh()
      },
      dismissible: true,
      onDismiss: (): void => {
        this.onDismiss()
      },
      elevated: true,
      primaryId: 'send_failure_action',
      secondaryId: 'send_failure_refresh',
      dismissId: 'send_failure_close'
      // 发送失败终态统一由 TransferCenterViewModel 按会话播报一次，浮卡出现不再重复播报
    })
      .id('send_failure_card')
  }
}
