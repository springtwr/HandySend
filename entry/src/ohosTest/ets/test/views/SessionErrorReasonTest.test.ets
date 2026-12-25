// SessionErrorReason 失败原因展示解析测试。
// 覆盖阶段过滤、错误码本地化映射优先于 errorMessage、未知码回退、空值兜底与句末标点清理。
import { describe, it, expect } from '@ohos/hypium'
import {
  normalizeSessionErrorReasonText,
  resolveSessionErrorReason,
  SessionErrorReasonView
} from '../../../../main/ets/views/transfer/SessionErrorReason'
import { SessionStage } from '../../../../main/ets/model/transfer/TransferSession'

function expectResourceId(view: SessionErrorReasonView, expected: Resource): void {
  expect(view.show).assertTrue()
  expect(typeof view.text === 'string').assertFalse()
  if (typeof view.text !== 'string') {
    expect(view.text.id).assertEqual(expected.id)
  }
}

export default function SessionErrorReasonTest() {
  describe('SessionErrorReasonTest', () => {
    it('non_failed_stages_hide_reason', 0, () => {
      // 仅失败/部分失败阶段展示失败原因，其余阶段一律隐藏
      let stages: Array<SessionStage> = [
        SessionStage.succeeded,
        SessionStage.cancelled,
        SessionStage.declined,
        SessionStage.active,
        SessionStage.awaitingConfirmation
      ]
      for (let i = 0; i < stages.length; i++) {
        let view: SessionErrorReasonView = resolveSessionErrorReason(stages[i], 'timeout', '原始原因');
        expect(view.show).assertFalse();
        expect(view.text).assertEqual('');
      }
    })

    it('known_error_codes_map_to_localized_resources', 0, () => {
      // 已知错误码命中资源映射，且不被原始 errorMessage 覆盖
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'timeout', 'raw timeout'),
        $r('app.string.session_error_reason_timeout'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'recipientBusy', 'busy'),
        $r('app.string.session_error_reason_busy'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'tooManyAttempts', '429'),
        $r('app.string.session_error_reason_too_many_attempts'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'pinRequired', '401'),
        $r('app.string.session_error_reason_pin_required'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'finishedWithErrors', 'HTTP 500'),
        $r('app.string.session_error_reason_finished_with_errors'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'declined', 'declined'),
        $r('app.string.session_error_reason_declined'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'rejected', 'user refuse'),
        $r('app.string.session_error_reason_declined'));
      expectResourceId(resolveSessionErrorReason(SessionStage.partiallyFailed, 'partial', 'partial'),
        $r('app.string.session_error_reason_partial'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'failed', '组网失败'),
        $r('app.string.session_error_reason_failed'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'app_killed', '应用异常退出'),
        $r('app.string.session_error_reason_app_killed'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'app_killed_before_start', ''),
        $r('app.string.session_error_reason_app_killed_before_start'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'pending_timeout', '待确认超时'),
        $r('app.string.session_error_reason_pending_timeout'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'text_save_timeout', '文本落盘超时'),
        $r('app.string.session_error_reason_text_save_timeout'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'request_lost', '接收请求已失效'),
        $r('app.string.session_error_reason_request_lost'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'peer_idle', '对端长时间无数据'),
        $r('app.string.session_error_reason_peer_idle'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'peer_no_upload', '对方未上传'),
        $r('app.string.session_error_reason_peer_no_upload'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'no_progress', '长时间无进展（60000ms）'),
        $r('app.string.session_error_reason_no_progress'));
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'transfer_interrupted', '传输中断'),
        $r('app.string.session_error_reason_transfer_interrupted'));
      expectResourceId(resolveSessionErrorReason(SessionStage.partiallyFailed, 'upload_session_ended', '网页已关闭'),
        $r('app.string.session_error_reason_upload_session_ended'));
    })

    it('unknown_code_falls_back_to_error_message', 0, () => {
      // 未知错误码回退到非空 errorMessage；prepare_failed 保留携带的具体原因
      let unknown: SessionErrorReasonView = resolveSessionErrorReason(SessionStage.failed, 'E42', 'boom');
      expect(unknown.show).assertTrue();
      expect(unknown.text).assertEqual('boom');
      let prepare: SessionErrorReasonView = resolveSessionErrorReason(SessionStage.failed, 'prepare_failed',
        '存储空间不足：可用 1 MB，需要 2 MB（含预留）');
      expect(prepare.show).assertTrue();
      expect(prepare.text).assertEqual('存储空间不足：可用 1 MB，需要 2 MB（含预留）');
    })

    it('trailing_punctuation_is_removed_from_display_reason', 0, () => {
      // 展示文案统一去除句子末尾标点，保留句子内部标点
      expect(normalizeSessionErrorReasonText('存储空间不足，请清理后重试。')).assertEqual('存储空间不足，请清理后重试');
      expect(normalizeSessionErrorReasonText('Device did not respond. Try again.')).assertEqual('Device did not respond. Try again');
      expect(normalizeSessionErrorReasonText(' 传输失败！?  ')).assertEqual('传输失败');
      expect(normalizeSessionErrorReasonText('请稍后重试……')).assertEqual('请稍后重试');
      expect(normalizeSessionErrorReasonText('失败；')).assertEqual('失败');
      // 回退 errorMessage 时同样清理句末标点
      let prepared: SessionErrorReasonView = resolveSessionErrorReason(SessionStage.failed, 'prepare_failed',
        '存储空间不足：可用 1 MB，需要 2 MB（含预留）。');
      expect(prepared.show).assertTrue();
      expect(prepared.text).assertEqual('存储空间不足：可用 1 MB，需要 2 MB（含预留）');
      // 清理后为空则按无错误消息回退阶段通用文案
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, 'E42', '。。'), $r('app.string.session_error_reason_failed'));
      expectResourceId(resolveSessionErrorReason(SessionStage.partiallyFailed, '', '…'), $r('app.string.session_error_reason_partial'));
    })

    it('empty_code_and_message_use_stage_fallback', 0, () => {
      // 空码且空消息时按阶段回退通用失败文案；空串安全
      expectResourceId(resolveSessionErrorReason(SessionStage.failed, '', ''),
        $r('app.string.session_error_reason_failed'));
      expectResourceId(resolveSessionErrorReason(SessionStage.partiallyFailed, '', ''),
        $r('app.string.session_error_reason_partial'));
      let empty: SessionErrorReasonView = resolveSessionErrorReason(SessionStage.succeeded, '', '');
      expect(empty.show).assertFalse();
      expect(empty.text).assertEqual('');
    })
  })
}
