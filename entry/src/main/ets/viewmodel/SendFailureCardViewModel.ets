/**
 * SendFailureCardViewModel.ets — 发送失败浮卡状态与聚合
 *
 * 发送页记录失败，应用外壳根 Stack 浮层渲染；连续失败合并为同一张卡（按任务数累计，不按设备去重），
 * 关闭后复位，下次失败从单条重新计数。
 */

import { SendFailureNotice } from './SendViewModel'

@ObservedV2
export class SendFailureCardViewModel {
  /** 是否显示失败浮卡 */
  @Trace public visible: boolean = false
  /** 累计失败任务数（> 1 即多条合并） */
  @Trace public count: number = 0
  /** 单条失败的目标设备名（标题使用；多条时标题只展示任务数） */
  @Trace public alias: string = ''
  /** 本次失败原因（多条且原因不一致时正文改用混合原因引导文案） */
  @Trace public message: string = ''
  /** 多条失败且原因不一致：正文只引导去任务页查看 */
  @Trace public mixed: boolean = false
  /** 是否提供“刷新设备列表”：仅原因一致且本次为网络类失败 */
  @Trace public suggestRefresh: boolean = false
  /** 单条失败的会话标识（主操作直达该会话详情） */
  public sessionId: string = ''
  private lastMessage: string = ''
  // 多条失败原因是否仍一致（一旦出现不同原因保持 false）
  private uniform: boolean = true

  /** 记录一次发送失败：单条保存会话与设备名，多条累计并判定原因是否一致。 */
  record(notice: SendFailureNotice, message: string): void {
    this.count = this.count + 1
    let multi: boolean = this.count > 1
    if (!multi) {
      this.uniform = true
      this.sessionId = notice.sessionId
      this.alias = notice.alias
    } else {
      this.uniform = this.uniform && message === this.lastMessage
    }
    this.lastMessage = message
    this.suggestRefresh = this.uniform && notice.suggestRefresh
    this.mixed = multi && !this.uniform
    this.message = message
    this.visible = true
  }

  /** 关闭浮卡并清空聚合状态（下次失败从单条重新开始）。 */
  dismiss(): void {
    this.visible = false
    this.count = 0
    this.alias = ''
    this.message = ''
    this.mixed = false
    this.suggestRefresh = false
    this.sessionId = ''
    this.lastMessage = ''
    this.uniform = true
  }
}
