import { LengthMetrics } from '@kit.ArkUI';
import { DesignTokens } from '../common/DesignTokens';
import { SendViewModel } from '../viewmodel/SendViewModel';
import { DeviceItemViewModel } from '../viewmodel/DeviceItemViewModel';
import { getDeviceIconResource } from '../utils/DeviceIconUtil';
import { getStringSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../utils/AccessibilityUtil';
import { canFavoriteDevice, favoriteKeyOf } from '../model/DeviceIdentity';

// 徽标统一样式（IP 短码 / 型号 / MTA 来源 / 品牌四个徽标共用，保证样式与 DesignToken 完全一致）。
// 必须是子组件而非组件内 @Builder：@Builder 按值传参时其内部 UI 不随参数变化刷新，
// 节点复用时徽标会显示上一行的陈旧值（品牌徽标在两条目间跳变）。
@ComponentV2
struct DeviceBadge {
  @Require @Param text: ResourceStr

  build() {
    Text(this.text)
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
      .constraintSize({ maxWidth: '100%' })
  }
}

// 发送页设备列表项（从 SendContent 的 Repeat 拆出）。
// 设备卡片 + 发送状态 + 收藏交互（心形图标一键收藏/取消收藏）；
// 发送/详情导航经回调上抛（父组件持有 UIContext 路由）。
@ComponentV2
export struct DeviceListItem {
  @Param device: DeviceItemViewModel = new DeviceItemViewModel({
    alias: '',
    ip: '',
    port: 0,
    fingerprint: '',
    version: '',
    deviceModel: '',
    deviceType: 'mobile',
    protocol: 'http',
    lastSeen: 0,
    channels: []
  })
  @Require @Param viewModel: SendViewModel
  @Event onSend: (device: DeviceItemViewModel) => void = (_device: DeviceItemViewModel) => {
  }
  @Event onInfo: (device: DeviceItemViewModel) => void = (_device: DeviceItemViewModel) => {
  }

  private isDeviceFavorite(): boolean {
    let key: string = favoriteKeyOf(this.device.item);
    for (let i = 0; i < this.viewModel.favoriteDevices.length; i++) {
      if (this.viewModel.favoriteDevices[i].fingerprint === key) {
        return true;
      }
    }
    return false;
  }

  private canFavorite(): boolean {
    return canFavoriteDevice(this.device.item);
  }

  /** 整卡发送按钮的无障碍名称，包含设备名便于区分多个卡片。 */
  private sendToLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_send_to_device'))
      .replace('%s', this.device.alias);
  }

  /** 收藏按钮随收藏状态切换动作名称。 */
  private favoriteLabel(): string {
    let resource: Resource = this.isDeviceFavorite() ?
      $r('app.string.a11y_unfavorite_device_named') : $r('app.string.a11y_favorite_device_named');
    return getStringSync(this.getUIContext(), resource).replace('%s', this.device.alias);
  }

  /** 信息按钮的无障碍名称，包含设备名。 */
  private deviceDetailsLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_device_details_named'))
      .replace('%s', this.device.alias);
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    Column() {
      Row({ space: DesignTokens.space.sm }) {
        if (this.device.isMta) {
          // MTA 设备：对端手机品牌彩色图标，保持原图形色彩（不套 fillColor）
          Image(this.device.mtaPhoneBrandIcon)
            .width(DesignTokens.size.iconLg).height(DesignTokens.size.iconLg)
            .accessibilityLevel('no')
        } else {
          Image(getDeviceIconResource(this.device.deviceType))
            .width(DesignTokens.size.iconLg).height(DesignTokens.size.iconLg)
            .fillColor($r('app.color.text_primary'))
            .accessibilityLevel('no')
        }

        Column() {
          Text(this.device.alias)
            .fontSize(DesignTokens.font.subtitleM)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .id('send_device_alias')

          // 操作区占用 48×48 容器后剩余宽度变窄，徽标行允许换行且单徽标单行省略
          Flex({
            wrap: FlexWrap.Wrap,
            space: {
              main: LengthMetrics.vp(DesignTokens.space.tiny),
              cross: LengthMetrics.vp(DesignTokens.space.xxs)
            }
          }) {
            if (this.device.isMta) {
              // MTA 设备：本地化来源徽标 + 品牌徽标（无 IP；品牌未知时回退 Android）
              DeviceBadge({ text: $r('app.string.mta_source_badge') })
              DeviceBadge({ text: this.device.mtaBrandBadge })
            } else {
              DeviceBadge({ text: '#' + (this.device.ip.split('.').pop() ?? '') })
              DeviceBadge({ text: this.device.deviceModel })
            }
          }
          .width('100%')
          .margin({ top: DesignTokens.space.tiny })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        // 收藏与信息按钮各用 48×48 布局容器承接热区，焦点框居中且相邻热区不重叠
        Row() {
          if (this.canFavorite()) {
            Row() {
              SymbolGlyph(
                this.isDeviceFavorite() ? $r('sys.symbol.heart_fill') : $r('sys.symbol.heart'))
                .fontSize(DesignTokens.size.iconSm)
                .fontColor([this.isDeviceFavorite() ? $r('app.color.danger_text') :
                  $r('app.color.text_secondary')])
                .accessibilityLevel('no')
            }
            .width(DesignTokens.size.thumbSm)
            .height(DesignTokens.size.thumbSm)
            .justifyContent(FlexAlign.Center)
            .alignItems(VerticalAlign.Center)
            .accessibilityGroup(true)
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText(this.favoriteLabel())
            .accessibilityLevel('yes')
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'send_device_favorite', (): void => {
                this.viewModel.toggleFavorite(this.device.item);
              });
            })
            .onClick(() => {
              this.viewModel.toggleFavorite(this.device.item);
            })
            .focusable(true)
            .id('send_device_favorite')
          }

          Row() {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(DesignTokens.size.iconSm)
              .fontColor([$r('app.color.text_secondary')])
              .accessibilityLevel('no')
          }
          .width(DesignTokens.size.thumbSm)
          .height(DesignTokens.size.thumbSm)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText(this.deviceDetailsLabel())
          .accessibilityLevel('yes')
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'send_device_info', (): void => {
              this.onInfo(this.device);
            });
          })
          .onClick(() => {
            this.onInfo(this.device);
          })
          .focusable(true)
          .id('send_device_info')
        }
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(DesignTokens.radius.lg)
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
    .focusBox(a11yFocusBoxStyle())
    .onKeyEvent((event: KeyEvent): void => {
      handleKeyboardActivation(event, this, 'send_device_item', (): void => {
        this.onSend(this.device);
      }, false);
    })
    .onClick(() => {
      this.onSend(this.device);
    })
    .focusable(true)
    .tabStop(true)
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .accessibilityText(this.sendToLabel())
    .id('send_device_item')
  }
}
