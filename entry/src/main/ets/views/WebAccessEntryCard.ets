import { SymbolGlyphModifier } from '@kit.ArkUI';
import { DesignTokens } from '../common/DesignTokens';
import { WebAddress } from '../model/WebAddress';
import { NetworkType } from '../model/Types';
import { networkTypeLabel } from '../utils/NetworkPresentation';
import { getStringSync } from '../utils/ResourceUtil';
import {
  a11yFocusBoxStyle,
  clearComponentAccessibilityState,
  handleKeyboardActivation
} from '../utils/AccessibilityUtil';

/**
 * WebAccessEntryCard — 网页服务入口区。
 *
 * 常规布局：访问码组在上（访问码与手动访问地址），二维码组在下。
 * 矮窗紧凑布局（compact=true）：只出示左对齐的访问信息卡片，二维码由页面单独排布。
 * 手动地址：多网卡时单击打开接口下拉菜单，长按/双击复制；
 * 单网卡时单击复制。能力令牌只存在于二维码链接中，普通用户无需感知。
 */
@ComponentV2
export struct WebAccessEntryCard {
  @Param url: string = ''
  // 本次分享的访问码：仅用于无令牌地址手动输入，点击可复制
  @Param accessCode: string = ''
  // 二维码边长：随窗口断点放大，避免大屏上过小
  @Param qrSize: number = DesignTokens.size.qrCodeSize
  // 是否使用矮窗紧凑布局的卡片式访问信息（左对齐、不含二维码）
  @Param compact: boolean = false
  // 可展示的网页地址；多于一个时出现地址选择器
  @Param addresses: Array<WebAddress> = []
  // 上次选择/当前展示的地址 IP；为空时取排序后的第一个
  @Param selectedAddressIp: string = ''
  @Event onCopy: (url: string) => void = (_url: string) => {
  }
  @Event onCopyAccessCode: (code: string) => void = (_code: string) => {
  }
  @Event onSelectAddress: (ip: string) => void = (_ip: string) => {
  }
  // 多网卡地址菜单显隐：点击、读屏与键盘确认键统一走该状态打开菜单
  @Local addressMenuShown: boolean = false
  // 单地址手动链接文本实际布局高度（vp）：用于按内容自适应扩展热区，兼顾紧凑行距与大字体换行
  @Local manualUrlHeight: number = 0

  /** 手动链接文本尚未完成首次测量时的单行高度估算（vp），按当前字号动态计算。 */
  private manualUrlFallbackHeight(): number {
    return Math.ceil(DesignTokens.regularFont.bodyS * 1.5);
  }

  /** 单地址链接触控热区：至少 48vp 且随换行后的实际文本高度增长，不改变布局间距。 */
  private manualUrlTouchRegion(): Rectangle {
    let actualHeight: number = this.manualUrlHeight > 0 ? this.manualUrlHeight :
      this.manualUrlFallbackHeight();
    let regionHeight: number = Math.max(DesignTokens.size.thumbSm, actualHeight);
    return {
      x: 0,
      y: (actualHeight - regionHeight) / 2,
      width: '100%',
      height: regionHeight
    };
  }

  /** 手动访问用的无令牌地址：去掉二维码链接里的能力令牌参数。 */
  private manualUrl(): string {
    let index: number = this.url.indexOf('?t=');
    return index >= 0 ? this.url.substring(0, index) : this.url;
  }

  /** 访问码复制按钮的无障碍名称，包含当前访问码。 */
  private copyAccessCodeLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_copy_access_code'))
      .replace('%s', this.accessCode);
  }

  /** 手动地址复制按钮的无障碍名称，包含当前地址。 */
  private copyManualUrlLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_copy_manual_url'))
      .replace('%s', this.manualUrl());
  }

  /** 多网卡地址切换按钮的无障碍名称，包含当前展示地址。 */
  private switchAddressLabel(): string {
    return getStringSync(this.getUIContext(), $r('app.string.a11y_web_address_switch'))
      .replace('%s', this.manualUrl());
  }

  private selectedAddress(): WebAddress | undefined {
    for (let i = 0; i < this.addresses.length; i++) {
      if (this.addresses[i].ip === this.selectedAddressIp) {
        return this.addresses[i];
      }
    }
    return this.addresses.length > 0 ? this.addresses[0] : undefined;
  }

  private isAddressSelected(address: WebAddress): boolean {
    let selected = this.selectedAddress();
    return selected !== undefined && selected.ip === address.ip;
  }

  private interfaceLabel(type: NetworkType): string {
    let label: ResourceStr = networkTypeLabel(type);
    return typeof label === 'string' ? label : getStringSync(this.getUIContext(), label);
  }

  /** 地址所属网络类型文案：热点接口标注「热点」，其余按网络类型（如 Wi-Fi）。 */
  private addressTypeLabel(address: WebAddress): string {
    if (address.isHotspot) {
      return getStringSync(this.getUIContext(), $r('app.string.network_type_hotspot'));
    }
    return this.interfaceLabel(address.type);
  }

  private checkModifier(address: WebAddress): SymbolGlyphModifier | undefined {
    return this.isAddressSelected(address) ?
      new SymbolGlyphModifier($r('sys.symbol.checkmark')) : undefined;
  }

  private addressMenuLabel(address: WebAddress): string {
    return this.addressTypeLabel(address) + ' · ' + address.ip;
  }

  @Builder
  addressMenu() {
    Menu() {
      ForEach(this.addresses, (address: WebAddress) => {
        MenuItem({
          content: this.addressMenuLabel(address),
          symbolEndIcon: this.checkModifier(address)
        })
          .accessibilityText(this.addressMenuLabel(address))
          .onClick(() => {
            this.onSelectAddress(address.ip);
          })
      }, (address: WebAddress) => address.name + address.ip)
      // 显式复制入口替代仅长按/双击的手势，键盘与屏幕朗读用户可操作
      MenuItem({ content: $r('app.string.a11y_copy_current_url') })
        .accessibilityText($r('app.string.a11y_copy_current_url'))
        .onClick(() => {
          this.onCopy(this.manualUrl());
        })
    }
  }

  @Builder
  accessCodeGroup() {
    Column({ space: DesignTokens.space.xxs }) {
      Row({ space: DesignTokens.space.xxs }) {
        Text($r('app.string.web_access_code_label'))
          .fontSize(DesignTokens.regularFont.bodyM)
          .fontColor($r('app.color.text_on_color'))

        Text(this.accessCode)
          .fontSize(DesignTokens.regularFont.titleM)
          .fontColor($r('app.color.text_on_color'))
          .fontWeight(FontWeight.Medium)
      }
      .padding({
        left: DesignTokens.space.md,
        right: DesignTokens.space.md,
        top: DesignTokens.space.mini,
        bottom: DesignTokens.space.mini
      })
      .constraintSize({ minHeight: DesignTokens.size.thumbSm })
      .alignItems(VerticalAlign.Center)
      // 访问码块使用官方品牌蓝实底 + 反色白字 + 胶囊圆角：深浅色下都明显可见，与主按钮同一套品牌色
      .backgroundColor($r('app.color.brand_solid'))
      .borderRadius(DesignTokens.radius.max)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityText(this.copyAccessCodeLabel())
      .focusBox(a11yFocusBoxStyle())
      .onKeyEvent((event: KeyEvent): void => {
        handleKeyboardActivation(event, this, 'web_access_code', (): void => {
          this.onCopyAccessCode(this.accessCode);
        });
      })
      .onClick(() => {
        this.onCopyAccessCode(this.accessCode);
      })
      .focusable(true)
      .id('web_access_code')

      Text($r('app.string.web_access_code_hint'))
        .fontSize(DesignTokens.regularFont.bodyS)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)

      // 手动访问地址：多网卡时单击打开接口菜单，长按/双击复制；单网卡时单击复制
      if (this.addresses.length > 1) {
        Column({ space: DesignTokens.space.xxs }) {
          Row({ space: DesignTokens.space.mini }) {
            Text(this.manualUrl())
              .fontSize(DesignTokens.regularFont.bodyS)
              .fontColor($r('app.color.brand_text'))
              .id('web_access_manual_url')

            SymbolGlyph($r('sys.symbol.chevron_down'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.font.iconXs)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_tertiary')])
          }
          .padding(DesignTokens.space.mini)
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .borderRadius(DesignTokens.radius.sm)
          .alignItems(VerticalAlign.Center)
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'web_access_address_selector', (): void => {
              this.addressMenuShown = true;
            });
          })
          .onClick(() => {
            this.addressMenuShown = true;
          })
          .focusable(true)
          .bindMenu(this.addressMenuShown, this.addressMenu, {
            onDisappear: () => {
              this.addressMenuShown = false;
            }
          })
          .gesture(LongPressGesture().onAction(() => {
            this.onCopy(this.manualUrl());
          }))
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText(this.switchAddressLabel())
          .id('web_access_address_selector')

          // 多接口时提示网络一致性：与他人不在同一网络时扫码打不开网页
          Text($r('app.string.web_address_multi_hint'))
            .fontSize(DesignTokens.regularFont.bodyS)
            .fontColor($r('app.color.warning_text'))
            .textAlign(TextAlign.Center)
            .padding({ left: DesignTokens.space.md, right: DesignTokens.space.md })
            .id('web_access_address_hint')
        }
        .alignItems(HorizontalAlign.Center)
      } else {
        Text(this.manualUrl())
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.brand_text'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .onAreaChange((_oldValue: Area, newValue: Area) => {
            if (typeof newValue.height === 'number') {
              this.manualUrlHeight = newValue.height;
            }
          })
          // 热区按实测文本高度自适应（最小 48vp）且不改布局间距；焦点框随文本布局高度
          .responseRegion(this.manualUrlTouchRegion())
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText(this.copyManualUrlLabel())
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'web_access_manual_url', (): void => {
              this.onCopy(this.manualUrl());
            });
          })
          .onClick(() => {
            this.onCopy(this.manualUrl());
          })
          .focusable(true)
          .id('web_access_manual_url')
      }
    }
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  qrGroup() {
    Column() {
      Column() {
        // 二维码前景/背板固定黑白两态同值（约束见 WebQrCodeCard 文件头），避免深色主题下二维码发白不可扫
        QRCode(this.url)
          .width(this.qrSize)
          .height(this.qrSize)
          .color($r('app.color.qr_code_foreground'))
          .backgroundColor($r('app.color.qr_code_background'))
          .accessibilityLevel('no')
      }
      .width(this.qrSize + DesignTokens.space.md * 2)
      .height(this.qrSize + DesignTokens.space.md * 2)
      .backgroundColor($r('app.color.qr_code_background'))
      .borderRadius(DesignTokens.radius.md)
      .justifyContent(FlexAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.QRCODE)
      .accessibilityLevel('yes')
      .accessibilityText($r('app.string.a11y_web_qr_code'))
      .focusBox(a11yFocusBoxStyle())
      .focusable(true)
      .id('web_access_qr')

      Text($r('app.string.share_link_qr_hint'))
        .fontSize(DesignTokens.regularFont.bodyS)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
        .width('100%')
        .margin({ top: DesignTokens.space.sm })
        .accessibilityLevel('no')
    }
    .alignItems(HorizontalAlign.Center)
    .width('100%')
  }

  /** 矮窗紧凑布局访问信息卡片：访问码行与手动访问区左对齐，统一卡片内边距。 */
  @Builder
  compactCard() {
    Column() {
      if (this.accessCode.length > 0) {
        // 访问码行：点击复制
        Row() {
          Row({ space: DesignTokens.space.xxs }) {
            Text($r('app.string.web_access_code_label'))
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.text_on_color'))

            Text(this.accessCode)
              .fontSize(DesignTokens.regularFont.titleS)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_on_color'))
          }
          .padding({
            left: DesignTokens.space.md,
            right: DesignTokens.space.md,
            top: DesignTokens.space.tiny,
            bottom: DesignTokens.space.tiny
          })
          // 访问码块使用官方品牌蓝实底 + 反色白字：深浅色下都明显可见，与主按钮同一套品牌色
          .backgroundColor($r('app.color.brand_solid'))
          .borderRadius(DesignTokens.radius.max)
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
        .constraintSize({ minHeight: DesignTokens.size.thumbSm })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityText(this.copyAccessCodeLabel())
        .focusBox(a11yFocusBoxStyle())
        .onKeyEvent((event: KeyEvent): void => {
          handleKeyboardActivation(event, this, 'web_access_code_2', (): void => {
            this.onCopyAccessCode(this.accessCode);
          });
        })
        .onClick(() => {
          this.onCopyAccessCode(this.accessCode);
        })
        .focusable(true)
        .id('web_access_code')

        Divider()
          .color($r('app.color.border_light'))
          .margin({ top: DesignTokens.space.sm, bottom: DesignTokens.space.sm })
      }

      Column({ space: DesignTokens.space.xxs }) {
        Text($r('app.string.web_access_code_hint'))
          .fontSize(DesignTokens.regularFont.bodyS)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')

        if (this.addresses.length > 1) {
          Row({ space: DesignTokens.space.xxs }) {
            Text(this.manualUrl())
              .fontSize(DesignTokens.regularFont.bodyM)
              .fontColor($r('app.color.brand_text'))
              .wordBreak(WordBreak.BREAK_ALL)
              .constraintSize({ maxWidth: '88%' })
              .id('web_access_manual_url')

            SymbolGlyph($r('sys.symbol.chevron_down'))
              .accessibilityLevel('no')
              .fontSize(DesignTokens.font.iconXs)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([$r('app.color.text_tertiary')])
          }
          .width('100%')
          .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
          .constraintSize({ minHeight: DesignTokens.size.thumbSm })
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)
          .focusBox(a11yFocusBoxStyle())
          .onKeyEvent((event: KeyEvent): void => {
            handleKeyboardActivation(event, this, 'web_access_address_selector_2', (): void => {
              this.addressMenuShown = true;
            });
          })
          .onClick(() => {
            this.addressMenuShown = true;
          })
          .focusable(true)
          .bindMenu(this.addressMenuShown, this.addressMenu, {
            onDisappear: () => {
              this.addressMenuShown = false;
            }
          })
          .gesture(LongPressGesture().onAction(() => {
            this.onCopy(this.manualUrl());
          }))
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText(this.switchAddressLabel())
          .id('web_access_address_selector')

          // 多接口时提示网络一致性：与他人不在同一网络时扫码打不开网页
          Text($r('app.string.web_address_multi_hint'))
            .fontSize(DesignTokens.regularFont.bodyS)
            .fontColor($r('app.color.warning_text'))
            .width('100%')
            .id('web_access_address_hint')
        } else {
          Text(this.manualUrl())
            .fontSize(DesignTokens.regularFont.bodyM)
            .fontColor($r('app.color.brand_text'))
            .wordBreak(WordBreak.BREAK_ALL)
            .width('100%')
            .padding({ top: DesignTokens.space.xxs, bottom: DesignTokens.space.xxs })
            .constraintSize({ minHeight: DesignTokens.size.thumbSm })
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText(this.copyManualUrlLabel())
            .focusBox(a11yFocusBoxStyle())
            .onKeyEvent((event: KeyEvent): void => {
              handleKeyboardActivation(event, this, 'web_access_manual_url_2', (): void => {
                this.onCopy(this.manualUrl());
              });
            })
            .onClick(() => {
              this.onCopy(this.manualUrl());
            })
            .focusable(true)
            .id('web_access_manual_url')
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding(DesignTokens.space.md)
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(DesignTokens.radius.lg)
    .border({ width: DesignTokens.component.borderSlim, color: $r('app.color.border_light') })
  }


  aboutToDisappear(): void {
    clearComponentAccessibilityState(this);
  }
  build() {
    Column() {
      if (this.compact) {
        this.compactCard()
      } else {
        if (this.accessCode.length > 0) {
          this.accessCodeGroup()
        }

        Column() {
          this.qrGroup()
        }
        .width('100%')
        .margin({ top: this.accessCode.length > 0 ? DesignTokens.space.lg : 0 })
      }
    }
    .width('100%')
    .alignItems(this.compact ? HorizontalAlign.Start : HorizontalAlign.Center)
  }
}
