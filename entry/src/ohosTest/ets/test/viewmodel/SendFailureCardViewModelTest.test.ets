import { describe, it, expect } from '@ohos/hypium'
import { SendFailureCardViewModel } from '../../../../main/ets/viewmodel/SendFailureCardViewModel'
import { SendFailureNotice } from '../../../../main/ets/viewmodel/SendViewModel'

function failureNotice(sessionId: string, alias: string, suggestRefresh: boolean = false): SendFailureNotice {
  let notice: SendFailureNotice = {
    sessionId: sessionId,
    alias: alias,
    errorCode: '',
    message: '',
    suggestRefresh: suggestRefresh
  }
  return notice
}

export default function sendFailureCardViewModelTest() {
  describe('SendFailureCardViewModelTest', () => {
    it('singleFailure_showsCardWithDetailTarget', 0, () => {
      let viewModel = new SendFailureCardViewModel()
      expect(viewModel.visible).assertFalse()
      viewModel.record(failureNotice('s1', '设备A', true), '连接超时')
      expect(viewModel.visible).assertTrue()
      expect(viewModel.count).assertEqual(1)
      expect(viewModel.alias).assertEqual('设备A')
      expect(viewModel.message).assertEqual('连接超时')
      expect(viewModel.mixed).assertFalse()
      expect(viewModel.suggestRefresh).assertTrue()
      expect(viewModel.sessionId).assertEqual('s1')
    })

    it('multiFailure_sameReason_mergesAndUsesLatestRefreshFlag', 0, () => {
      let viewModel = new SendFailureCardViewModel()
      viewModel.record(failureNotice('s1', '设备A', false), '连接超时')
      viewModel.record(failureNotice('s2', '设备B', true), '连接超时')
      expect(viewModel.count).assertEqual(2)
      expect(viewModel.alias).assertEqual('设备A')
      expect(viewModel.sessionId).assertEqual('s1')
      expect(viewModel.mixed).assertFalse()
      expect(viewModel.suggestRefresh).assertTrue()
      // 原因保持一致时刷新入口仍由本次失败类型决定
      viewModel.record(failureNotice('s3', '设备C', false), '连接超时')
      expect(viewModel.count).assertEqual(3)
      expect(viewModel.suggestRefresh).assertFalse()
    })

    it('multiFailure_mixedReason_disablesRefreshAndShowsMixedBody', 0, () => {
      let viewModel = new SendFailureCardViewModel()
      viewModel.record(failureNotice('s1', '设备A', true), '连接超时')
      viewModel.record(failureNotice('s2', '设备B', true), '对方拒收')
      expect(viewModel.count).assertEqual(2)
      expect(viewModel.mixed).assertTrue()
      expect(viewModel.suggestRefresh).assertFalse()
      expect(viewModel.message).assertEqual('对方拒收')
      expect(viewModel.sessionId).assertEqual('s1')
    })

    it('dismiss_resetsAggregationForNextFailure', 0, () => {
      let viewModel = new SendFailureCardViewModel()
      viewModel.record(failureNotice('s1', '设备A'), '连接超时')
      viewModel.record(failureNotice('s2', '设备B'), '对方拒收')
      viewModel.dismiss()
      expect(viewModel.visible).assertFalse()
      expect(viewModel.count).assertEqual(0)
      expect(viewModel.alias).assertEqual('')
      expect(viewModel.message).assertEqual('')
      expect(viewModel.mixed).assertFalse()
      expect(viewModel.suggestRefresh).assertFalse()
      expect(viewModel.sessionId).assertEqual('')
      viewModel.record(failureNotice('s3', '设备C'), '对方拒收')
      expect(viewModel.visible).assertTrue()
      expect(viewModel.count).assertEqual(1)
      expect(viewModel.alias).assertEqual('设备C')
      expect(viewModel.sessionId).assertEqual('s3')
      expect(viewModel.mixed).assertFalse()
    })
  })
}
