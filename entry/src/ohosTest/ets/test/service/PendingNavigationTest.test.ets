// PendingNavigationTest：一次性导航信号测试
// 覆盖系统分享回发送页目标、任务详情会话标识透传、读取即清空与后写覆盖。
import { describe, it, expect } from '@ohos/hypium'
import {
  consumePendingNavigation,
  setPendingNavigation,
  NAV_TARGET_SEND
} from '../../../../main/ets/service/AppService'
import {
  NAV_TARGET_SESSION_DETAIL,
  NAV_TARGET_TRANSFER_CENTER
} from '../../../../main/ets/utils/WantAgentUtil'

export default function PendingNavigationTest() {
  describe('PendingNavigationTest', () => {
    it('consume_is_one_shot', 0, () => {
      setPendingNavigation(NAV_TARGET_SEND)
      let first = consumePendingNavigation()
      expect(first.target).assertEqual(NAV_TARGET_SEND)
      expect(first.sessionId).assertEqual('')
      let second = consumePendingNavigation()
      expect(second.target).assertEqual('')
      expect(second.sessionId).assertEqual('')
    })

    it('session_detail_keeps_session_id', 0, () => {
      setPendingNavigation(NAV_TARGET_SESSION_DETAIL, 'session-1')
      let pending = consumePendingNavigation()
      expect(pending.target).assertEqual(NAV_TARGET_SESSION_DETAIL)
      expect(pending.sessionId).assertEqual('session-1')
    })

    it('latest_signal_wins', 0, () => {
      setPendingNavigation(NAV_TARGET_TRANSFER_CENTER)
      setPendingNavigation(NAV_TARGET_SEND)
      let pending = consumePendingNavigation()
      expect(pending.target).assertEqual(NAV_TARGET_SEND)
    })
  })
}
