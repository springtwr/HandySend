# 错误与警告消息本地化映射

> 本文只记错误码/触发条件 → 资源键的映射与展示规则。三语文案的事实源（SSOT）为
> `entry/src/main/resources/{base,zh_CN,zh_Hant}/element/string.json`，浏览器单页文案的事实源为
> `handysend_core/rust/bridge/web/i18n.rs`；文案取值、键集合与占位符以源码为准，不在本文镜像。
>
> 诊断日志按项目日志约定使用简体中文（见 [DEBUG_LOG_INVENTORY.md](DEBUG_LOG_INVENTORY.md)），不属于界面本地化范围；原始 `errorCode` / `errorMessage` 字段继续保留在会话、历史与日志中。

## 展示与清理规则

- 详情页失败原因仅在 `failed` / `partiallyFailed` 阶段展示：已知错误码优先取资源文案，未知码或空码回退非空 `errorMessage`，均为空（或仅剩标点/空白）时按阶段回退 `session_error_reason_failed` / `session_error_reason_partial`。
- 发送失败浮卡按已知错误码映射，未命中时回退 `errorMessage`，不额外改写内容。
- 展示文案统一去除句末标点（中英文句号、感叹号、问号、分号、省略号），覆盖错误码资源、回退 `errorMessage` 与失败文件名单中的原因；归档原文不改。
- 详情页与发送页的完整展示条件见 [architecture/session-detail-ui.md](../architecture/session-detail-ui.md) §1、[architecture/session-engine.md](../architecture/session-engine.md) §11。

## 1. 会话错误码映射（`SessionErrorReason.ets`）

| 错误码 | 来源 / 触发 | 资源键 |
|---|---|---|
| `timeout` | LocalSend 发送超时 | `session_error_reason_timeout` |
| `finishedWithErrors` | LocalSend 发送完成但有错误 | `session_error_reason_finished_with_errors` |
| `recipientBusy` | LocalSend 对方忙 | `session_error_reason_busy` |
| `tooManyAttempts` | LocalSend PIN 错误次数过多 | `session_error_reason_too_many_attempts` |
| `pinRequired` | LocalSend 对方要求 PIN | `session_error_reason_pin_required` |
| `declined` | LocalSend 对方拒收 | `session_error_reason_declined` |
| `rejected` | MTA 对方拒收 | `session_error_reason_declined` |
| `partial` | MTA 部分完成 / MTA 接收部分失败 / 网页下载部分失败 | `session_error_reason_partial` |
| `failed` | MTA 失败 / MTA 接收失败 / 网页下载失败 | `session_error_reason_failed` |
| `app_killed` | 强杀恢复：传输中应用退出 | `session_error_reason_app_killed` |
| `app_killed_before_start` | 强杀恢复：开始前应用退出 | `session_error_reason_app_killed_before_start` |
| `no_progress` | 发送侧无进展看门狗 | `session_error_reason_no_progress` |
| `pending_timeout` | 等待确认超时 | `session_error_reason_pending_timeout` |
| `text_save_timeout` | MTA 文本持久化写入超时 | `session_error_reason_text_save_timeout` |
| `request_lost` | MTA 接收请求失效 | `session_error_reason_request_lost` |
| `peer_idle` | 网页上传对端长时间无数据 | `session_error_reason_peer_idle` |
| `peer_no_upload` | 网页上传对方未上传文件 | `session_error_reason_peer_no_upload` |
| `transfer_interrupted` | 接收传输中断 | `session_error_reason_transfer_interrupted` |
| `upload_session_ended` | 网页上传会话结束（部分已上传） | `session_error_reason_upload_session_ended` |

无资源映射的错误码：

- `prepare_failed`：回退 `errorMessage`；该字段由接收准备链路以当前语言资源生成（存储不足、路径非法、文件过多等具体原因）。
- `cancelled` / `user_cancelled`：仅落在已取消阶段，错误行不展示；若异常进入失败阶段则回退 `errorMessage` 或通用失败文案。

## 2. 发送结果错误映射（`SendRepository.sendResultErrorMessage`）

发送异常按状态/错误类别转本地化消息；未知或底层动态错误保留原始 `message` 供日志诊断，界面另经错误码映射（如 `finishedWithErrors`）作为最终保障。

| 触发条件 | 映射结果 |
|---|---|
| HTTP 401 | `send_error_unauthorized` |
| HTTP 403 | `send_error_declined` |
| HTTP 429 | `send_error_too_many` |
| HTTP 409 | `send_error_busy` |
| HTTP 其他状态码 + 有 message | 原始 `message`（诊断保留；界面按 `finishedWithErrors` 映射） |
| HTTP 其他状态码，无 message | `HTTP <状态码>` |
| `kind = cancelled`（无论是否有 message） | `send_error_cancelled` |
| `kind = partialFailure` | `session_error_reason_finished_with_errors` |
| `kind = reqwest` 且消息含超时/连接关键词 | `send_error_timeout` |
| `kind = reqwest` 其他错误 | 原始 `message`（诊断保留；界面按错误码映射） |
| 其他类别 + 有 message | 原始 `message`（诊断保留；界面按错误码映射） |
| 其他类别无 message | `send_error_connection` |
| 协议 TLS/明文不匹配 | `protocol_mismatch_error` |
| PIN 输入错误 | `pin_dialog_error` |
| 服务器启动：端口占用 | `port_in_use_error` |
| 服务器启动：其他失败 | `notice_server_start_failed`（拼接 `%s` 系统原因） |

## 3. 其他界面文案资源

发送结果、失败反馈、风险确认、前置校验与拦截、网络/权限/服务/设置警告、设置与表单校验、操作失败与终态状态消息的文案键与三语取值，统一以
`entry/src/main/resources/{base,zh_CN,zh_Hant}/element/string.json` 为准；按用途检索对应键名，不在本文复制。

## 4. 浏览器网页（Rust 内置页面）错误/警告文案

浏览器单页由 `handysend_core/rust/bridge/web/i18n.rs` 的 `web_page_i18n(locale)` 按简体中文 / 繁體中文 / English 三语返回；
文案键均为 `WebPageI18n` 字段名（Rust 源码 snake_case），经 `/i18n.json` 下发及页面 `t(key)` 使用 camelCase（如 `upload_size_mismatch` 对应 `uploadSizeMismatch`），
错误/警告/受限提示键以 `i18n.rs` 为准。

上传失败/终结原因码由服务端经 `/web/prepare-upload` 失败响应、`/web/upload-status` 的 404 JSON、
`/web/upload` 失败响应或 SSE `session-end` 下发，单页按原因码映射页面文案键，与 App 会话错误码采用一致的判定规则：

- `declined` → `rejected`（对方拒绝接收），`pending_timeout` → `confirmTimeoutRetry`，`peer_no_upload` / `page_closed` → `restoreInterrupted`
- `peer_idle` → `uploadPeerIdle`，`user_cancelled` → `uploadCancelled`，`share_ended` → `shareEndedRetry`，`upload_disabled` → `uploadOffHint`
- `save_failed` → `uploadSaveFailed`，`size_mismatch` → `uploadSizeMismatch`，`too_many_files` → `tooManyFiles`，`interrupted` → `uploadInterrupted`
- 未命中原因码时回退页面文案键 `uploadFailedRetry`；准备阶段另有 `requestFailedRetry` / `shareEndedRetry` 作为最终保障。

## 5. 新增文案操作指南

- 三份语言资源 `entry/src/main/resources/{base,zh_CN,zh_Hant}/element/string.json` 的字符串键集合保持一致；新增界面错误/警告文案时同步补齐三语资源并核对占位符。
- 横幅文案采用「短标题 + 一句说明」两层：长句拆为标题与说明两个资源键（如 `no_wifi_warning` / `no_wifi_warning_desc`），说明不重复标题内容、尽量控制在一行内。
- 新增或调整会话错误码映射时，同步更新 `SessionErrorReason.ets` 映射、对应的三语资源键以及本文 §1 表格。
- 详情页失败原因与失败文件名单统一经 `SessionErrorReason.ets` 解析并在展示层清理句末标点，不在页面直接展示原始 `errorCode` 或未清理的 `errorMessage`。
