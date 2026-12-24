import { DesignTokens } from '../../common/DesignTokens';
import { SettingsViewModel } from '../../viewmodel/SettingsViewModel';

// 传输方式总览分组（单卡片）：LocalSend / 互传 / 网页传输三个协议总开关。
// 开关状态与二次确认、持久化副作用全部由 SettingsViewModel 现有方法处理，本组件只转发开关变更。
@ComponentV2
export struct TransferModeOverviewSection {
  @Require @Param viewModel: SettingsViewModel

  build() {
    Column() {
      // LocalSend 总开关
      Row() {
        Text($r('app.string.localsend_enabled_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.localSendEnabled })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .onChange((isOn: boolean) => {
            this.viewModel.setLocalSendEnabledValue(isOn);
          })
          .id('settings_localsend_enabled_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_localsend_enabled_toggle',
        actionControllerId: 'settings_localsend_enabled_toggle'
      })

      Divider().color($r('app.color.border_light'))

      // 互传联盟总开关
      Row() {
        Text($r('app.string.mta_enabled_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.mtaEnabled })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .onChange((isOn: boolean) => {
            this.viewModel.setMtaEnabledValue(isOn);
          })
          .id('settings_mta_enabled_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_mta_enabled_toggle',
        actionControllerId: 'settings_mta_enabled_toggle'
      })

      Divider().color($r('app.color.border_light'))

      // 网页传输总开关
      Row() {
        Text($r('app.string.web_send_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.viewModel.webSendAllowed })
          .responseRegion({
            x: -8,
            y: -14,
            width: 52,
            height: DesignTokens.size.thumbSm
          })
          .onChange((isOn: boolean) => {
            this.viewModel.setWebSendAllowedValue(isOn);
          })
          .id('settings_web_send_toggle')
      }
      .width('100%')
      .padding({ top: DesignTokens.space.tiny, bottom: DesignTokens.space.tiny })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true, {
        stateControllerId: 'settings_web_send_toggle',
        actionControllerId: 'settings_web_send_toggle'
      })
    }
    .width('100%')
    .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
    .borderRadius(DesignTokens.radius.lg)
    .backgroundColor($r('app.color.card_background'))
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
  }
}
