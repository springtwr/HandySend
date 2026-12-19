/**
 * SessionErrorReason.ets — 详情页失败原因展示解析
 *
 * 失败/部分失败阶段只展示一行本地化失败原因：
 * - 已知 errorCode 映射到对应文案资源，不让原始 errorMessage 覆盖；
 * - 未知错误码或空码回退到非空 errorMessage；
 * - 两者都为空（或仅剩标点/空白）时按阶段回退通用失败文案。
 * 展示文案统一去除句子末尾标点（中英文句号、感叹号、问号、分号、省略号），
 * 覆盖错误码资源、回退 errorMessage 与失败文件原因；归档原文不做修改。
 * 其他阶段一律不展示（成功/已取消/已拒绝/进行中/待确认不显示错误行）。
 * 原始 errorCode 不在主界面展示；errorMessage 仅在无错误码映射时经清理后回退展示，
 * 两者继续保留在会话/历史/日志中。
 * `prepare_failed` 的 errorMessage 已携带具体本地化原因（存储不足、路径非法、文件过多等），
 * 不进入映射表，交由 errorMessage 回退展示，避免被通用文案覆盖。
 */

import { SessionStage } from '../../model/transfer/TransferSession';

// 句子末尾需要去除的标点：中英文句号、感叹号、问号、分号与省略号
const ERROR_REASON_TRAILING_PUNCTUATION: string = '。．.！!？?；;…⋯';
// 处理尾部标点时一并跳过的空白字符（含全角空格）
const ERROR_REASON_WHITESPACE: string = ' \t\n\r\u3000';

export interface SessionErrorReasonView {
  show: boolean
  text: ResourceStr
}

/** 统一错误原因展示文案：去除首尾空白与句子末尾标点，内部标点保留。 */
export function normalizeSessionErrorReasonText(text: string): string {
  let end: number = text.length;
  while (end > 0) {
    let ch: string = text.charAt(end - 1);
    if (ERROR_REASON_WHITESPACE.indexOf(ch) >= 0 ||
      ERROR_REASON_TRAILING_PUNCTUATION.indexOf(ch) >= 0) {
      end--;
    } else {
      break;
    }
  }
  return text.slice(0, end).trim();
}

/** 已知错误码 → 本地化文案资源；未命中返回 undefined（供详情页与失败浮卡共用）。 */
export function resolveSessionErrorCodeResource(errorCode: string): Resource | undefined {
  switch (errorCode) {
    case 'timeout':
      return $r('app.string.session_error_reason_timeout');
    case 'recipientBusy':
      return $r('app.string.session_error_reason_busy');
    case 'tooManyAttempts':
      return $r('app.string.session_error_reason_too_many_attempts');
    case 'pinRequired':
      return $r('app.string.session_error_reason_pin_required');
    case 'finishedWithErrors':
      return $r('app.string.session_error_reason_finished_with_errors');
    case 'declined':
    case 'rejected':
      return $r('app.string.session_error_reason_declined');
    case 'partial':
      return $r('app.string.session_error_reason_partial');
    case 'failed':
      return $r('app.string.session_error_reason_failed');
    case 'app_killed':
      return $r('app.string.session_error_reason_app_killed');
    case 'app_killed_before_start':
      return $r('app.string.session_error_reason_app_killed_before_start');
    case 'pending_timeout':
      return $r('app.string.session_error_reason_pending_timeout');
    case 'text_save_timeout':
      return $r('app.string.session_error_reason_text_save_timeout');
    case 'request_lost':
      return $r('app.string.session_error_reason_request_lost');
    case 'peer_idle':
      return $r('app.string.session_error_reason_peer_idle');
    case 'peer_no_upload':
      return $r('app.string.session_error_reason_peer_no_upload');
    case 'no_progress':
      return $r('app.string.session_error_reason_no_progress');
    case 'transfer_interrupted':
      return $r('app.string.session_error_reason_transfer_interrupted');
    case 'upload_session_ended':
      return $r('app.string.session_error_reason_upload_session_ended');
    default:
      return undefined;
  }
}

/** 解析详情页失败原因展示：仅失败/部分失败阶段显示。 */
export function resolveSessionErrorReason(stage: SessionStage, errorCode: string,
  errorMessage: string): SessionErrorReasonView {
  if (stage !== SessionStage.failed && stage !== SessionStage.partiallyFailed) {
    return { show: false, text: '' };
  }
  let mapped: Resource | undefined = resolveSessionErrorCodeResource(errorCode);
  if (mapped !== undefined) {
    return { show: true, text: mapped };
  }
  if (errorMessage.length > 0) {
    let normalized: string = normalizeSessionErrorReasonText(errorMessage);
    if (normalized.length > 0) {
      return { show: true, text: normalized };
    }
  }
  return {
    show: true,
    text: stage === SessionStage.partiallyFailed ?
      $r('app.string.session_error_reason_partial') :
      $r('app.string.session_error_reason_failed')
  };
}
