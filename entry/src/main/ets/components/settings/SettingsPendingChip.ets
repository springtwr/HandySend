/**
 * SettingsPendingChip.ets — 应用外壳设置待生效提示
 *
 * 提供“重启服务”动作；存在 LocalSend 传输时不禁用，
 * 点击后先确认 LocalSend 传输将中断，确认后再重启。
 * 卡片外观与排版统一由 NoticeBanner 的紧凑布局提供（带浮层阴影）；
 * 重启中在主操作位置显示加载环，标题与说明不再被操作按钮挤窄。
 */

import { DesignTokens } from '../../common/DesignTokens';
import { NoticeBanner, NoticeBannerTone } from '../NoticeBanner';

@ComponentV2
export struct SettingsPendingChip {
  @Param aliasOnly: boolean = false
  @Param reasonCount: number = 0
  @Param busy: boolean = false
  @Param restarting: boolean = false
  @Param onRestart: () => void = (): void => {
  }

  build() {
    NoticeBanner({
      tone: NoticeBannerTone.warning,
      title: this.aliasOnly ? $r('app.string.nickname_pending_title') :
        $r('app.string.settings_pending_title', this.reasonCount),
      bodyText: this.aliasOnly ? $r('app.string.nickname_pending_effect') :
        $r('app.string.settings_pending_effect'),
      hintText: this.busy && !this.restarting ? $r('app.string.settings_pending_interrupt_hint') : undefined,
      // 卡片内使用短文案，完整“重启服务”见确认弹窗与设置页状态行
      primaryText: this.restarting ? undefined : $r('app.string.restart_server_short'),
      // 两字短文案加宽水平内边距，保持胶囊比例
      primaryHorizontalPadding: DesignTokens.space.md,
      primaryLoading: this.restarting,
      onPrimary: (): void => {
        this.onRestart();
      },
      elevated: true,
      primaryId: 'settings_pending_restart_btn',
      loadingId: 'settings_pending_restarting',
      announceOnAppear: true,
      announceKey: 'settings_pending'
    })
      .id('settings_pending_chip')
  }
}
