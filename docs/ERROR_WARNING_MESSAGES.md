# 错误与警告消息本地化映射

> 本文汇总应用用户可见的错误、失败、校验与风险警告消息及其三语映射，供新增错误码/文案时查阅。
>
> 诊断日志按项目日志约定使用简体中文（见 [DEBUG_LOG_INVENTORY.md](DEBUG_LOG_INVENTORY.md)），不属于界面本地化范围；原始 `errorCode` / `errorMessage` 字段继续保留在会话、历史与日志中。详情页展示优先按已知错误码映射本地化文案，未命中时回退经展示清理（去除句末标点）的 `errorMessage`；发送失败浮卡按已知错误码映射，未命中时回退 `errorMessage`，不额外改写内容。
>
> 会话详情页错误展示规则见 [architecture/session-detail-ui.md](architecture/session-detail-ui.md) §1，发送页失败浮卡规则见 [architecture/session-engine.md](architecture/session-engine.md) §11。

## 1. 会话错误码映射（`SessionErrorReason.ets`）

仅 `failed` / `partiallyFailed` 阶段展示失败原因；已知错误码优先取资源文案，未知码或空码回退非空 `errorMessage`，均为空（或仅剩标点/空白）时按阶段回退 `session_error_reason_failed` / `session_error_reason_partial`。展示文案统一去除句子末尾标点（中英文句号、感叹号、问号、分号、省略号），覆盖错误码资源、回退 `errorMessage` 与失败文件名单中的原因；归档原文不改。

| 错误码 | 来源 / 触发 | 资源键 | English (base) | 简体中文 (zh_CN) | 繁體中文 (zh_Hant) |
|---|---|---|---|---|---|
| `timeout` | LocalSend 发送超时 | `session_error_reason_timeout` | Device did not respond. Make sure it is online and try again | 设备未响应，请确认对方在线后重试 | 裝置未回應，請確認對方在線後重試 |
| `finishedWithErrors` | LocalSend 发送完成但有错误 | `session_error_reason_finished_with_errors` | Some files failed to send | 部分文件发送失败 | 部分檔案傳送失敗 |
| `recipientBusy` | LocalSend 对方忙 | `session_error_reason_busy` | The other device is busy. Try again later | 对方设备正忙，请稍后重试 | 對方裝置正忙，請稍後重試 |
| `tooManyAttempts` | LocalSend PIN 错误次数过多 | `session_error_reason_too_many_attempts` | Too many wrong PIN attempts. Restart the receiving app or switch networks and try again | PIN 错误次数过多，请重启接收端应用或切换网络后重试 | PIN 錯誤次數過多，請重啟接收端應用或切換網路後重試 |
| `pinRequired` | LocalSend 对方要求 PIN | `session_error_reason_pin_required` | The receiver requires a PIN | 对方要求输入 PIN 码 | 對方要求輸入 PIN 碼 |
| `declined` | LocalSend 对方拒收 | `session_error_reason_declined` | The receiver declined the transfer | 对方拒绝接收 | 對方拒絕接收 |
| `rejected` | MTA 对方拒收 | `session_error_reason_declined` | The receiver declined the transfer | 对方拒绝接收 | 對方拒絕接收 |
| `partial` | MTA 部分完成 / MTA 接收部分失败 / 网页下载部分失败 | `session_error_reason_partial` | Some files were not completed | 部分文件未完成 | 部分檔案未完成 |
| `failed` | MTA 失败 / MTA 接收失败 / 网页下载失败 | `session_error_reason_failed` | Transfer failed. Try again | 传输失败，请重试 | 傳輸失敗，請重試 |
| `app_killed` | 强杀恢复：传输中应用退出 | `session_error_reason_app_killed` | The app was closed and the transfer was interrupted | 应用被关闭，传输已中断 | 應用程式被關閉，傳輸已中斷 |
| `app_killed_before_start` | 强杀恢复：开始前应用退出 | `session_error_reason_app_killed_before_start` | The app was closed before the transfer started | 应用在传输开始前被关闭 | 應用程式在傳輸開始前被關閉 |
| `no_progress` | 发送侧无进展看门狗 | `session_error_reason_no_progress` | No progress for too long. The transfer was interrupted | 长时间无进展，传输已中断 | 長時間無進展，傳輸已中斷 |
| `pending_timeout` | 等待确认超时 | `session_error_reason_pending_timeout` | Timed out waiting for confirmation | 等待确认超时 | 等待確認逾時 |
| `text_save_timeout` | MTA 文本落盘超时 | `session_error_reason_text_save_timeout` | Timed out saving the text | 文本保存超时 | 文字儲存逾時 |
| `request_lost` | MTA 接收请求失效 | `session_error_reason_request_lost` | The receive request is no longer valid | 接收请求已失效 | 接收請求已失效 |
| `peer_idle` | 网页上传对端长时间无数据 | `session_error_reason_peer_idle` | The other device sent no data for too long | 对端长时间无数据，传输已中断 | 對端長時間無資料，傳輸已中斷 |
| `peer_no_upload` | 网页上传对方未上传文件 | `session_error_reason_peer_no_upload` | The other device did not upload any files | 对方未上传任何文件 | 對方未上傳任何檔案 |
| `transfer_interrupted` | 接收传输中断 | `session_error_reason_transfer_interrupted` | The transfer was interrupted and unfinished files were cleaned up | 传输中断，未完成的文件已清理 | 傳輸中斷，未完成的檔案已清理 |
| `upload_session_ended` | 网页上传会话结束（部分已上传） | `session_error_reason_upload_session_ended` | The web page was closed. Some files were uploaded | 网页已关闭，部分文件已上传 | 網頁已關閉，部分檔案已上傳 |

| 错误码 | 处理方式 |
|---|---|
| `prepare_failed` | 不进资源映射，回退 `errorMessage`；该字段由接收准备链路以当前语言资源生成（存储不足、路径非法、文件过多等具体原因） |
| `cancelled` / `user_cancelled` | 仅落在已取消阶段，错误行不展示；不提供资源映射，若异常进入失败阶段则回退 `errorMessage`/通用失败文案 |

## 2. 发送结果错误映射（`SendRepository.sendResultErrorMessage`）

发送异常按状态/错误类别转本地化消息；未知或底层动态错误保留原始 `message` 供日志诊断，界面另经错误码映射（如 `finishedWithErrors`）兜底。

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

## 3. 发送结果、失败反馈与风险确认

| 资源键 | English (base) | 简体中文 (zh_CN) | 繁體中文 (zh_Hant) |
|---|---|---|---|
| `protocol_mismatch_error` | The receiver has encryption disabled. Device "%s" uses HTTP. Disable encrypted transfer in settings, or ask the receiver to enable it | 接收端未启用加密传输。设备 "%s" 使用的是 HTTP 协议。请在设置中关闭加密传输，或让对方启用加密 | 接收端未啟用加密傳輸。裝置 "%s" 使用的是 HTTP 協定。請在設定中關閉加密傳輸，或讓對方啟用加密 |
| `pin_dialog_error` | Incorrect PIN, please try again | PIN 码错误，请重试 | PIN 碼錯誤，請重試 |
| `send_error_unauthorized` | PIN required | 对方要求输入 PIN | 對方要求輸入 PIN |
| `send_error_declined` | Receiver declined | 对方拒绝接收 | 對方拒絕接收 |
| `send_error_too_many` | Too many wrong PIN attempts. Restart the receiving app or switch networks and try again | PIN 错误次数过多，请在接收端重启应用或更换网络后重试 | PIN 錯誤次數過多，請在接收端重新啟動應用程式或更換網路後重試 |
| `send_error_busy` | Recipient is busy, please try again later | 对方忙，请稍后重试 | 對方忙，請稍後再試 |
| `send_error_cancelled` | Transfer cancelled by receiver | 对方已取消接收 | 對方已取消接收 |
| `send_error_timeout` | Receiver did not respond. Make sure the other device is open; if its network changed, refresh the device list and retry | 接收方未响应，请确认对方已打开应用；若对方更换过网络，请刷新设备列表后重试 | 接收方未回應，請確認對方已開啟應用；若對方更換過網路，請重新整理裝置列表後再試 |
| `send_error_connection` | Connection failed | 连接失败 | 連線失敗 |
| `send_failure_card_title` | Cannot send to "%s" | 无法发送到「%s」 | 無法傳送至「%s」 |
| `send_failure_card_title_multi` | %s tasks failed | %s 个任务失败 | %s 個任務失敗 |
| `send_failure_card_mixed` | The devices failed for different reasons. See the task page for details. | 各设备失败原因不同，请到任务页查看 | 各裝置失敗原因不同，請到任務頁查看 |
| `send_plaintext_confirm_title` | Encryption is off on the receiver | 对方未启用加密传输 | 對方未啟用加密傳輸 |
| `send_plaintext_confirm_point_plaintext` | Files will be sent in plain text. Others on the same local network may view or tamper with them. | 文件将以明文传输，同一局域网内的其他人可能查看或篡改 | 檔案將以明文傳輸，同一區域網路內的其他使用者可能檢視或竄改 |
| `send_plaintext_confirm_point_trusted` | Continue only on a trusted network, such as home Wi-Fi or a personal hotspot. | 建议仅在可信网络（如家庭 Wi-Fi、个人热点）中继续 | 建議僅在可信網路（如家用 Wi-Fi、個人熱點）中繼續 |
| `send_plaintext_confirm_point_avoid` | To avoid this prompt, ask the receiver to enable encrypted transfer, or disable it in your settings (not recommended). | 如不希望再出现此提示，可让对方启用加密传输，或在本机设置中关闭加密传输（不推荐） | 如不希望再出現此提示，可請對方啟用加密傳輸，或在本機設定中關閉加密傳輸（不建議） |
| `large_file_send_confirm_title` | Send large file? | 发送大文件？ | 傳送大檔案？ |
| `large_file_send_confirm_message` | Total size %s exceeds 10 GB. Large transfers may fail (timeout, disconnection, or declined by receiver). Send anyway? | 文件总大小 %s，已超过 10GB，大文件传输可能失败（超时/断连/对方拒收），仍要继续发送吗？ | 檔案總大小 %s，已超過 10GB，大檔案傳輸可能失敗（超時/斷連/對方拒收），仍要繼續傳送嗎？ |
| `large_file_receive_hint` | Large transfer (10 GB+), may fail | 大文件（10GB 以上）传输可能失败 | 大檔案（10GB 以上）傳輸可能失敗 |

## 4. 发送与接收前置校验 / 拦截消息

| 资源键 | English (base) | 简体中文 (zh_CN) | 繁體中文 (zh_Hant) |
|---|---|---|---|
| `send_device_busy` | A transfer to this device is already in progress. Please try again later. | 该设备已有发送进行中，请稍后重试 | 該裝置已有傳送進行中，請稍後重試 |
| `send_select_file_first` | Please select files to send first | 请先选择要发送的文件 | 請先選擇要傳送的檔案 |
| `send_preparing_files` | Preparing files, please try again shortly | 文件准备中，请稍后再点击发送 | 檔案準備中，請稍後再點擊傳送 |
| `send_clipboard_empty` | Clipboard is empty | 剪贴板为空 | 剪貼簿為空 |
| `send_batch_over_limit` | At most %d files per send; compress the folder first | 单次最多发送 %d 个文件，建议压缩后发送 | 單次最多傳送 %d 個檔案，建議壓縮後傳送 |
| `send_batch_unsupported` | Folder selection is not supported below HarmonyOS 7.0 | 鸿蒙7.0以下设备不支持选择文件夹 | 鴻蒙7.0以下裝置不支援選擇資料夾 |
| `send_folder_empty` | No files to send in this folder | 文件夹中没有可发送的文件 | 資料夾中沒有可傳送的檔案 |
| `send_folder_scan_failed` | Failed to scan the folder; try again | 扫描文件夹失败，请重试 | 掃描資料夾失敗，請重試 |
| `send_folder_too_many` | Folder has more than %d files; compress it before sending | 文件夹文件数超过单次上限 %d，建议压缩后发送 | 資料夾檔案數超過單次上限 %d，建議壓縮後傳送 |
| `send_batch_soft_hint` | %d files selected; compressing the folder is recommended | 文件较多（%d 个），建议压缩目录后发送 | 檔案較多（%d 個），建議壓縮資料夾後傳送 |
| `send_mta_folder_unsupported` | MTA does not support sending folders; use LocalSend | 互传暂不支持发送文件夹，请使用 LocalSend | 互傳暫不支援傳送資料夾，請使用 LocalSend |
| `mta_transfer_busy` | An MTA transfer is already in progress. Please try again later. | 已有互传联盟发送进行中，请稍后再试 | 已有互傳聯盟傳送進行中，請稍後再試 |
| `mta_transfer_no_content` | Nothing to send | 暂无可发送的内容 | 暫無可傳送的內容 |
| `drag_drop_unsupported` | This content type is not supported | 暂不支持此类内容 | 暫不支持此類內容 |
| `drag_drop_reliability_message` | Do not close the transfer station during file transfer, or the transfer may fail | 文件传输期间请勿关闭中转站，否则将导致传输失败 | 檔案傳輸期間請勿關閉中轉站，否則將導致傳輸失敗 |
| `favorites_mta_offline` | This MTA device is not nearby. Make sure it is nearby with MTA enabled. | 附近未发现该互传设备，请确认对方已开启互传并处于附近 | 附近未發現該互傳裝置，請確認對方已開啟互傳並處於附近 |
| `favorites_probe_failed` | Device unreachable. Check the network; if the device changed networks or IP, refresh the device list and try again. | 无法连接到该设备，请检查网络；若对方更换过网络或 IP，请刷新设备列表后重试 | 無法連線到該裝置，請檢查網路；若對方更換過網路或 IP，請重新整理裝置列表後再試 |
| `favorites_restore_default_unavailable` | Available after the device is discovered online | 设备在线被发现后可用 | 裝置線上被發現後可用 |
| `mta_bluetooth_off` | Bluetooth is off. Turn it on and try again. | 本机蓝牙未开启，请开启蓝牙后重试 | 本機藍牙未開啟，請開啟藍牙後重試 |
| `receive_directory_pick_failed` | Failed to set save location | 设置保存目录失败 | 設定儲存目錄失敗 |
| `receive_directory_unsupported` | Custom save locations are only supported on HarmonyOS 7.0 and later | 仅鸿蒙7.0及以上设备支持自定义保存目录 | 僅鴻蒙7.0及以上裝置支援自訂儲存目錄 |
| `receive_directory_fallback_toast` | The previous save location is unavailable. Files are saved to:<br>Download/HandySend | 原保存目录不可用，已改为默认目录：<br>Download/便捷快传 | 原儲存目錄無法使用，已改為預設目錄：<br>Download/便捷快傳 |
| `receive_folder_invalid_path` | The sender provided an invalid file path; the transfer was rejected | 发送方提供的文件路径不合法，已拒绝接收 | 傳送方提供的檔案路徑不合法，已拒絕接收 |
| `receive_folder_too_many_files` | The incoming folder has more than %s files and was rejected | 发送方文件夹超过 %s 个文件，已拒绝接收 | 傳送方資料夾超過 %s 個檔案，已拒絕接收 |
| `receive_folder_reserved_name` | The sender folder contains a reserved temporary directory name; the transfer was rejected | 发送方文件夹包含应用保留的临时目录名，已拒绝接收 | 傳送方資料夾包含應用保留的暫存目錄名稱，已拒絕接收 |
| `storage_insufficient_message` | Insufficient storage: %s available, %s required (including reserve) | 存储空间不足：可用 %s，需要 %s（含预留） | 儲存空間不足：可用 %s，需要 %s（含預留） |
| `accept_targets_failed` | Failed to prepare receive targets | 准备接收文件失败 | 準備接收檔案失敗 |
| `transfer_interrupted_message` | Transfer interrupted; unfinished files were removed | 传输中断，未完成的文件已清理 | 傳輸中斷，未完成的檔案已清理 |

## 5. 网络 / 权限 / 服务 / 设置警告

| 资源键 | English (base) | 简体中文 (zh_CN) | 繁體中文 (zh_Hant) |
|---|---|---|---|
| `all_interfaces_disabled_warning` | All network interfaces are off | 所有网络接口均已关闭 | 所有網路介面均已關閉 |
| `all_interfaces_disabled_warning_desc` | Enable one in Settings > LocalSend > Advanced Settings > Network Interfaces | 请到 设置 > LocalSend > 高级设置 > 网络接口 中开启 | 請到 設定 > LocalSend > 進階設定 > 網路介面 中開啟 |
| `no_wifi_warning` | Not connected to a LAN | 未连接局域网 | 未連接區域網 |
| `no_wifi_warning_desc` | LocalSend devices may not discover this device | LocalSend 设备可能无法发现本机 | LocalSend 裝置可能無法發現本機 |
| `wifi_off_lan_and_mta_warning` | WLAN is off | WLAN 未开启 | WLAN 未開啟 |
| `wifi_off_lan_and_mta_warning_desc` | LocalSend and MTA cannot be used. Turn on WLAN | LocalSend 与互传无法使用，请开启 WLAN | LocalSend 與互傳無法使用，請開啟 WLAN |
| `mta_bluetooth_off_warning` | Bluetooth is off | 蓝牙未开启 | 藍牙未開啟 |
| `mta_bluetooth_off_warning_desc` | MTA cannot be used. Turn on Bluetooth | 互传无法使用，请开启蓝牙 | 互傳無法使用，請開啟藍牙 |
| `mta_bt_wifi_off_warning` | Bluetooth and WLAN are both off | 蓝牙与 WLAN 均未开启 | 藍牙與 WLAN 均未開啟 |
| `mta_bt_wifi_off_warning_desc` | MTA cannot be used. Turn them on and try again | 互传无法使用，请开启后重试 | 互傳無法使用，請開啟後重試 |
| `mta_wifi_off_lan_ok_warning` | WLAN is off | WLAN 未开启 | WLAN 未開啟 |
| `mta_wifi_off_lan_ok_warning_desc` | MTA devices can be discovered but cannot transfer. Turn on WLAN | 互传设备可被发现但无法传输，请开启 WLAN | 互傳裝置可被發現但無法傳輸，請開啟 WLAN |
| `mta_wifi_off_standalone_warning` | WLAN is off | WLAN 未开启 | WLAN 未開啟 |
| `mta_wifi_off_standalone_warning_desc` | MTA cannot be used. Turn on WLAN | 互传无法使用，请开启 WLAN | 互傳無法使用，請開啟 WLAN |
| `server_offline_warning` | LocalSend is not running | LocalSend 服务未运行 | LocalSend 服務未執行 |
| `server_status_offline` | Server offline | 服务器离线 | 伺服器離線 |
| `service_status_no_interface` | Unavailable (no network interface) | 异常（无可用网络接口） | 異常（無可用網路介面） |
| `network_interface_empty` | No network interfaces detected | 未检测到网络接口 | 未偵測到網路介面 |
| `web_access_unavailable` | Web service not ready yet | 网页服务暂未就绪 | 網頁服務暫未就緒 |
| `web_access_no_interface` | No available network interface. Web transfer is unavailable. | 没有可用的网络接口，网页传输不可用 | 沒有可用的網路介面，網頁傳輸不可用 |
| `web_access_no_file_warning` | No file selected to send. | 尚未选择要发送的文件 | 尚未選擇要傳送的檔案 |
| `web_address_multi_hint` | Multiple network interfaces detected. Make sure the selected network interface is on the same network as the other device. | 检测到多个网络接口，请确保所选网络接口与其他人处于同一网络 | 偵測到多個網路介面，請確保所選網路介面與其他人處於同一網路 |
| `web_share_https_title` | Encrypted connection may be blocked | 加密连接可能被浏览器拦截 | 加密連線可能被瀏覽器攔截 |
| `web_share_https_hint` | Uses a self-signed certificate. If downloads fail, turn off encrypted transfer or disable related extensions and try again | 使用自签名证书，下载失败时可关闭加密传输或禁用相关扩展后重试 | 使用自簽憑證，下載失敗時可關閉加密傳輸或停用相關擴充功能後重試 |
| `web_port_fallback_title` | Port %d is in use | 端口 %d 被占用 | 連接埠 %d 被佔用 |
| `web_port_fallback_warning` | Using %d instead. Change it in Web settings | 已改用 %d，可在网页设置中更换端口 | 已改用 %d，可在網頁設定中更換連接埠 |
| `web_port_fallback_value` | Current port %d (default %d in use) | 当前端口 %d（默认 %d 被占用） | 目前連接埠 %d（預設 %d 被佔用） |
| `share_link_disabled_hint` | Web service is off. | 网页服务已关闭 | 網頁服務已關閉 |
| `send_all_protocols_disabled_title` | All transfer methods off | 所有传输方式均已关闭 | 所有傳輸方式均已關閉 |
| `send_all_protocols_disabled_hint` | Enable one method to continue | 开启一种传输方式即可使用 | 開啟一種傳輸方式即可使用 |
| `send_partial_protocols_disabled_title` | %s is off | %s 已关闭 | %s 已關閉 |
| `send_partial_protocols_disabled_hint` | Related devices and entries are hidden | 相关设备与入口不再显示 | 相關裝置與入口不再顯示 |
| `background_receive_desc_notification_required` | Notification permission is required to use this feature | 使用此功能需要开启通知权限 | 使用此功能需要開啟通知權限 |
| `auto_confirm_on_warning` | Auto-accepting all file transfer requests. Note that this allows anyone on this network to send you files | 自动接受所有文件传输请求。请注意，这会让此网络中的所有人都可以向你发送文件 | 自動接受所有檔案傳輸請求。請注意，這會讓此網路中的所有人都可以向你傳送檔案 |
| `auto_confirm_paired_warning` | Auto-accepting file requests from favorite devices. Note that while this is not absolutely secure —— someone who knows your favorites list could impersonate a device and send you files — it is safer than allowing any device | 自动接受收藏夹中设备的文件请求。请注意，开启此选项并非绝对安全，但它比"允许任何设备"更安全 | 自動接受收藏夾中裝置的檔案請求。請注意，開啟此選項並非絕對安全，但牠比「允許任何裝置」更安全 |
| `mta_auto_confirm_on_warning` | Auto-accepting all MTA requests. Anyone nearby can send you files without confirmation. | 将自动接收所有互传请求。附近任何人都可以在不确认的情况下向你发送文件。 | 將自動接收所有互傳請求。附近任何人都可以在不確認的情況下向你傳送檔案。 |
| `mta_auto_confirm_paired_warning` | Auto-accepting file requests from favorite MTA devices. This is not absolutely secure. If the sender cannot be confirmed as a favorite, you will still need to confirm manually; some devices change their identity after a restart and may need to be favorited again. | 自动接收收藏夹中互传设备的文件请求。请注意，这并非绝对安全；无法确认对方是收藏设备时仍会要求手动确认。部分设备重启后会更换身份标识，可能需要重新收藏。 | 自動接收收藏夾中互傳裝置的檔案請求。請注意，這並非絕對安全；無法確認對方是收藏裝置時仍會要求手動確認。部分裝置重新啟動後會更換身分識別，可能需要重新收藏。 |
| `settings_pending_title` | %d settings not applied | %d 项设置尚未生效 | %d 項設定尚未生效 |
| `settings_pending_effect` | Takes effect after restart | 重启服务后生效 | 重新啟動服務後生效 |
| `settings_pending_interrupt_hint` | Interrupts active transfers | 重启将中断进行中的传输 | 重新啟動將中斷進行中的傳輸 |
| `nickname_pending_title` | New nickname not applied | 新昵称尚未生效 | 新暱稱尚未生效 |
| `nickname_pending_effect` | Takes effect after restart | 重启服务后生效 | 重新啟動服務後生效 |
| `protocol_disable_confirm_title` | Turn off %s? | 关闭 %s？ | 關閉 %s？ |
| `protocol_disable_confirm_message` | Transfers in progress will be interrupted:<br><br>%s | 进行中的传输将被中断：<br><br>%s | 進行中的傳輸將被中斷：<br><br>%s |
| `portal_risk_title` | Third-party site risk notice | 使用第三方站点的风险提示 | 使用第三方站點的風險提示 |
| `portal_risk_intro` | Remote file transfer services are provided by the third-party sites built into the app. Tapping a site opens it in your system browser. Before continuing, please confirm you understand: | 远程文件传输服务由应用内置列表中的第三方站点提供，点击站点后会跳转到系统浏览器打开。继续使用前，请确认你已了解： | 遠端檔案傳輸服務由應用內建列表中的第三方站點提供，點擊站點後會跳轉到系統瀏覽器開啟。繼續使用前，請確認你已了解： |
| `portal_risk_1` | Site content, account, and file security are the responsibility of the third-party site. The app is not responsible for site availability, security, or data storage. | 站点内容、账号与文件安全由第三方站点负责，应用不对站点的可用性、安全性和数据保存承担责任。 | 站點內容、帳號與檔案安全由第三方站點負責，應用不對站點的可用性、安全性和資料保存承擔責任。 |
| `portal_risk_2` | Transferred files may be stored or forwarded by the third-party site. Do not transfer sensitive information. | 传输的文件可能由第三方站点保存或转发，请勿传输敏感信息。 | 傳輸的檔案可能由第三方站點保存或轉發，請勿傳輸敏感資訊。 |
| `portal_risk_3` | Sites may change, become unavailable, or adjust their rules. Follow the instructions on the site. | 站点可能变更、失效或调整规则，请以站点内的说明为准。 | 站點可能變更、失效或調整規則，請以站點內的說明為準。 |

## 6. 设置 / 表单校验错误

| 资源键 | English (base) | 简体中文 (zh_CN) | 繁體中文 (zh_Hant) |
|---|---|---|---|
| `port_invalid` | Enter a port between 1 and 65535 | 请输入 1–65535 之间的端口 | 請輸入 1–65535 之間的連接埠 |
| `port_warning` | Non-default port may not be compatible with other LocalSend devices | 非默认端口可能与其他 LocalSend 设备不兼容 | 非預設連接埠可能與其他 LocalSend 裝置不相容 |
| `port_in_use_error` | Port %d is already in use. Please change the port in settings or close the application using this port | 端口 %d 已被占用，请在设置中更换端口或关闭占用该端口的应用 | 連接埠 %d 已被佔用，請在設定中更換連接埠或關閉佔用該連接埠的應用程式 |
| `notice_server_start_failed` | Server start failed: %s | 服务器启动失败：%s | 伺服器啟動失敗：%s |
| `multicast_group_invalid` | Enter a valid multicast address (224.0.0.0–239.255.255.255) | 请输入有效的组播地址（224.0.0.0–239.255.255.255） | 請輸入有效的群播位址（224.0.0.0–239.255.255.255） |
| `multicast_warning` | Non-default multicast address may not discover other LocalSend devices | 非默认组播地址可能无法发现其他 LocalSend 设备 | 非預設群播位址可能無法探索其他 LocalSend 裝置 |
| `discovery_timeout_invalid` | Enter an integer greater than 0 (ms) | 请输入大于 0 的整数（毫秒） | 請輸入大於 0 的整數（毫秒） |
| `web_port_invalid` | Enter a port between 1024 and 65535 | 请输入 1024–65535 之间的端口 | 請輸入 1024–65535 之間的連接埠 |
| `web_port_conflict` | The port must differ from the LocalSend port | 端口不能与 LocalSend 端口相同 | 連接埠不能與 LocalSend 連接埠相同 |
| `portal_name_required` | Enter a name | 请填写名称 | 請填寫名稱 |
| `portal_invalid_url` | Address must start with http:// or https:// | 地址必须以 http:// 或 https:// 开头 | 位址必須以 http:// 或 https:// 開頭 |
| `portal_duplicate_url` | This address is already added | 该地址已添加 | 該位址已新增 |
| `portal_limit_reached` | You can add up to 30 sites | 最多添加 30 个站点 | 最多新增 30 個站點 |
| `portal_site_missing` | The site no longer exists. Refresh the list. | 站点不存在，请刷新列表 | 站點不存在，請重新整理列表 |
| `portal_open_failed` | Could not open the site | 无法打开该站点 | 無法開啟該站點 |
| `portal_restore_failed` | Could not restore defaults. Please try again later. | 恢复失败，请稍后重试 | 恢復失敗，請稍後重試 |

## 7. 操作失败、预览/历史与终态状态消息

| 资源键 | English (base) | 简体中文 (zh_CN) | 繁體中文 (zh_Hant) |
|---|---|---|---|
| `clear_cache_busy` | A transfer or save operation is in progress. Please try again later | 有传输或保存操作正在进行，请稍后再试 | 有傳輸或儲存操作正在進行，請稍後再試 |
| `clear_cache_failed` | Failed to clear the cache. Please try again later | 清除缓存失败，请稍后重试 | 清除快取失敗，請稍後再試 |
| `clear_cache_empty` | There is no cache to clear | 没有需要清理的缓存 | 沒有需要清理的快取 |
| `reset_cert_busy` | A transfer is in progress. Please wait for it to finish before resetting | 有传输正在进行，请等待完成后再重置 | 有傳輸正在進行，請等待完成後再重設 |
| `reset_cert_failed` | Reset failed. Please try again later | 重置失败，请稍后重试 | 重設失敗，請稍後再試 |
| `reset_cert_confirm_content` | Resetting generates a new TLS certificate and key. The LocalSend device fingerprint changes, so previously verified devices must verify again; encrypted web transfer uses the new certificate and refreshes the access code. Cannot reset while transfer tasks are running. Continue? | 重置后将生成新的 TLS 证书与密钥，LocalSend 设备指纹会变化，之前验证过的设备需重新确认；网页加密传输会换用新证书并刷新访问码。有传输任务时无法重置，确认继续？ | 重設後將產生新的 TLS 憑證與金鑰，LocalSend 裝置指紋會變化，之前驗證過的裝置需重新確認；網頁加密傳輸會換用新憑證並更新存取碼。有傳輸任務時無法重設，確定要繼續嗎？ |
| `restart_server_failed` | Failed to restart service | 重启服务失败 | 重新啟動服務失敗 |
| `save_failed` | Save failed | 保存失败 | 保存失敗 |
| `gallery_save_failed` | Failed to save to gallery | 保存到相册失败 | 儲存至相簿失敗 |
| `copy_failed` | Copy failed | 复制失败 | 複製失敗 |
| `clipboard_read_failed` | Failed to read clipboard | 读取剪贴板失败 | 讀取剪貼簿失敗 |
| `copy_truncated_message` | Content too long, only the first %s was copied | 内容过长，仅复制了前 %s | 內容過長，僅複製了前 %s |
| `share_truncated_title` | Some shared items were not imported | 部分分享内容未导入 | 部分分享內容未匯入 |
| `share_truncated_message` | Up to %d items; %d were skipped | 最多支持 %d 个，已忽略 %d 个 | 最多支援 %d 個，已略過 %d 個 |
| `share_text_truncated_message` | Up to %d texts or %d characters; %d were skipped | 最多支持 %d 条文本或 %d 个字符，已忽略 %d 条 | 最多支援 %d 則文字或 %d 個字元，已略過 %d 則 |
| `log_file_unavailable` | File logging unavailable; showing temporary memory logs | 文件日志不可用，当前显示临时内存日志 | 檔案日誌不可用，目前顯示暫存記憶體日誌 |
| `history_open_file_missing` | File has been moved or deleted | 文件已被移动或删除 | 檔案已被移動或刪除 |
| `history_open_file_access_denied` | File is temporarily unavailable. Please try again later | 文件暂不可用，请稍后重试 | 檔案暫不可用，請稍後重試 |
| `history_open_dir_failed` | Cannot open containing folder | 无法打开所在目录 | 無法開啟所在目錄 |
| `session_file_open_failed` | Failed to open the file | 打开文件失败 | 開啟檔案失敗 |
| `session_file_preview_unavailable` | Content unavailable | 内容不可用 | 內容無法使用 |
| `session_file_preview_over_limit` | Content too long, showing first 128 KB only | 内容过长，仅显示前 128KB | 內容過長，僅顯示前 128KB |
| `session_folder_failed_files` | View failed files | 查看失败文件 | 檢視失敗檔案 |
| `session_folder_failed_more` | %d more failed files | 另有 %d 个失败文件 | 另有 %d 個失敗檔案 |
| `session_detail_unavailable` | This transfer is no longer available | 该传输已不可用 | 該傳輸已無法使用 |
| `file_status_failed` | Failed | 传输失败 | 傳輸失敗 |
| `file_status_cancelled` | Cancelled | 已取消 | 已取消 |
| `session_stage_failed` | Failed | 失败 | 失敗 |
| `session_stage_cancelled` | Cancelled | 已取消 | 已取消 |
| `session_stage_declined` | Declined | 已拒绝 | 已拒絕 |
| `session_stage_partial` | Partially failed | 部分失败 | 部分失敗 |
| `session_detail_timeline_failed` | Failed | 已失败 | 已失敗 |
| `session_detail_timeline_cancelled` | Cancelled | 已取消 | 已取消 |
| `session_detail_timeline_declined` | Declined | 已拒绝 | 已拒絕 |
| `bg_transfer_title_failed` | Transfer failed | 传输失败 | 傳輸失敗 |
| `bg_transfer_title_partial` | Transfer complete (some files failed) | 传输完成（部分失败） | 傳輸完成（部分失敗） |
| `transfer_center_select_not_deletable` | Ongoing and pending tasks can't be deleted | 进行中与待确认的任务无法删除 | 進行中與待確認的任務無法刪除 |
| `mta_send_stage_failed` | Send failed | 发送失败 | 傳送失敗 |
| `mta_send_stage_rejected` | Declined by peer | 对方拒绝接收 | 對方拒絕接收 |
| `mta_send_stage_cancelled` | Cancelled | 已取消 | 已取消 |
| `mta_send_stage_partial` | Partially completed (only some files received) | 部分完成（仅接收部分文件） | 部分完成（僅接收部分檔案） |

## 8. 浏览器网页（Rust 内置页面）错误/警告文案

浏览器单页由 `handysend_core/rust/bridge/web/i18n.rs` 的 `web_page_i18n(locale)` 按简体中文 / 繁體中文 / English 三语返回；
以下键名均为 `WebPageI18n` 字段名（Rust 源码 snake_case），经 `/i18n.json` 下发及页面 `t(key)` 使用 camelCase（如 `upload_size_mismatch` 对应 `uploadSizeMismatch`），
所列均为错误/警告/受限提示：

`stopped_note`、`request_failed_retry`、`network_error_retry`、`upload_off_hint`、`upload_failed_retry`、`upload_interrupted`、`upload_peer_idle`、`upload_cancelled`、`upload_save_failed`、`upload_size_mismatch`、`too_many_files`、`restore_interrupted`、`pin_error`、`auth_too_many_countdown`、`access_ended_reload`、`access_link_required`、`access_link_invalid`、`preview_unavailable`、`share_updated_retry`、`https_hint`、`wechat_guide_copy_failed`、`nothing_to_send`、`rejected`、`confirm_timeout_retry`、`share_ended_retry`。

上传失败/终结原因码由服务端经 `/web/prepare-upload` 失败响应、`/web/upload-status` 的 404 JSON、
`/web/upload` 失败响应或 SSE `session-end` 下发，单页按原因码映射页面文案键，与 App 会话错误码口径对齐：
`declined` → `rejected`（对方拒绝接收），`pending_timeout` → `confirmTimeoutRetry`，`peer_no_upload`/`page_closed` → `restoreInterrupted`，
`peer_idle` → `uploadPeerIdle`，`user_cancelled` → `uploadCancelled`，`share_ended` → `shareEndedRetry`，`upload_disabled` → `uploadOffHint`，
`save_failed` → `uploadSaveFailed`，`size_mismatch` → `uploadSizeMismatch`，`too_many_files` → `tooManyFiles`（单次上传文件数超限），
`interrupted` → `uploadInterrupted`；
未命中原因码时回退页面文案键 `uploadFailedRetry`（准备阶段另有 `requestFailedRetry`/`shareEndedRetry` 兜底）。

## 9. 维护约定

- 三份语言资源 `entry/src/main/resources/{base,zh_CN,zh_Hant}/element/string.json` 的字符串键集合保持一致；新增界面错误/警告文案时同步补齐三语资源。
- 横幅文案采用「短标题 + 一句说明」两层：长句拆为标题与说明两个资源键（如 `no_wifi_warning` / `no_wifi_warning_desc`），说明不重复标题内容、尽量控制在一行内；新增或调整横幅文案时同步更新本文表格。
- 新增或调整会话错误码映射时，同步更新 `SessionErrorReason.ets` 映射、对应的三语资源键以及本文 §1 表格。
- 详情页失败原因与失败文件名单统一经 `SessionErrorReason.ets` 解析并在展示层清理句末标点，不在页面直接展示原始 `errorCode` 或未清理的 `errorMessage`。
