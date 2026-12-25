// NativeEventParseTest：NativeTypes 事件解析函数测试
// 覆盖 parseNativeEvent 及各子类型（camelCase 契约，与 Rust
// BridgeEvent 序列化一致，见 bridge/event.rs rename_all_fields）：
//   serverStarted、serverStopped、register、prepareUpload、prepareUploadAborted、
//   cancelReceived、uploadProgress、sessionEnd、fileUpload、deviceFound、
//   deviceLost、webSendPrepareDownload、webSendFileDownload、webSendSessionEnd、error
// 边界条件：缺少可选字段、null 值、空数组、无法识别的事件类型、无效 JSON
import { describe, it, expect } from '@ohos/hypium'
import {
  parseNativeEvent,
  NativeEvent,
  NativeServerStartedEvent,
  NativeServerStoppedEvent,
  NativeRegisterEvent,
  NativePrepareUploadEvent,
  NativePrepareUploadAbortedEvent,
  NativeCancelReceivedEvent,
  NativeSendPrepareAcceptedEvent,
  NativeProgressEvent,
  NativeSessionEndEvent,
  NativeFileUploadEvent,
  NativeDeviceFoundEvent,
  NativeDeviceLostEvent,
  NativeWebAccessEvent,
  NativeWebDownloadStartedEvent,
  NativeWebDownloadProgressEvent,
  NativeWebDownloadFileDoneEvent,
  NativeWebDownloadEndedEvent,
  NativeWebUploadPrepareEvent,
  NativeWebSendSessionEndEvent,
  NativeMtaReceiveProgressEvent,
  NativeErrorEvent
} from '../../../../main/ets/model/NativeTypes'

export default function NativeEventParseTest() {
  describe('NativeEventParseTest', () => {
    // ── serverStarted 事件 ──

    it('parse_server_started_event', 0, () => {
      let json = '{"type":"serverStarted","payload":{"port":53317}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeServerStartedEvent = event as NativeServerStartedEvent
      expect(e.type === 'serverStarted').assertTrue()
      expect(e.port === 53317).assertTrue()
    })

    // ── serverStopped 事件（unit variant，无 payload）──

    it('parse_server_stopped_event', 0, () => {
      let json = '{"type":"serverStopped"}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeServerStoppedEvent = event as NativeServerStoppedEvent
      expect(e.type === 'serverStopped').assertTrue()
    })

    // ── register 事件 ──

    it('parse_register_event', 0, () => {
      let json =
        '{"type":"register","payload":{"ip":"192.168.1.100","info":{"alias":"TestPC","version":"2.2","fingerprint":"abc123","download":true,"port":53317,"protocol":"http"}}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeRegisterEvent = event as NativeRegisterEvent
      expect(e.type === 'register').assertTrue()
      expect(e.ip === '192.168.1.100').assertTrue()
      expect(e.info.alias === 'TestPC').assertTrue()
      expect(e.info.version === '2.2').assertTrue()
      expect(e.info.fingerprint === 'abc123').assertTrue()
      expect(e.info.download).assertTrue()
      expect(e.info.port === 53317).assertTrue()
      expect(e.info.protocol === 'http').assertTrue()
    })

    it('parse_register_event_with_optional_fields', 0, () => {
      let json =
        '{"type":"register","payload":{"ip":"192.168.1.100","info":{"alias":"TestPC","version":"2.2","deviceModel":"Desktop","deviceType":"desktop","fingerprint":"abc123","download":true,"port":53317,"protocol":"https"}}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeRegisterEvent = event as NativeRegisterEvent
      expect(e.info.deviceModel === 'Desktop').assertTrue()
      expect(e.info.deviceType === 'desktop').assertTrue()
      expect(e.info.protocol === 'https').assertTrue()
    })

    it('parse_register_event_missing_optional_info_fields', 0, () => {
      let json =
        '{"type":"register","payload":{"ip":"192.168.1.100","info":{"alias":"TestPC","version":"2.2","fingerprint":"abc123","download":false,"port":53317}}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeRegisterEvent = event as NativeRegisterEvent
      // 可选字段缺失时应有默认值
      expect(e.info.download).assertFalse()
      expect(e.info.deviceModel === undefined).assertTrue()
      expect(e.info.deviceType === undefined).assertTrue()
      // protocol 缺失时默认 'https'
      expect(e.info.protocol === 'https').assertTrue()
    })

    // ── prepareUpload 事件 ──

    it('parse_prepare_upload_event', 0, () => {
      let json =
        '{"type":"prepareUpload","payload":{"sessionId":"session_001","senderIp":"192.168.1.100","senderAlias":"SenderPC","senderFingerprint":"sender_fp","senderDeviceType":"mobile","senderDeviceModel":"HarmonyOS","certFingerprint":"","files":[{"id":"file_1","fileName":"test.txt","size":100,"fileType":"text/plain"}]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativePrepareUploadEvent = event as NativePrepareUploadEvent
      expect(e.type === 'prepareUpload').assertTrue()
      expect(e.sessionId === 'session_001').assertTrue()
      expect(e.senderIp === '192.168.1.100').assertTrue()
      expect(e.senderAlias === 'SenderPC').assertTrue()
      expect(e.senderFingerprint === 'sender_fp').assertTrue()
      expect(e.senderDeviceType === 'mobile').assertTrue()
      expect(e.senderDeviceModel === 'HarmonyOS').assertTrue()
      expect(e.files.length === 1).assertTrue()
      expect(e.files[0].fileId === 'file_1').assertTrue()
      expect(e.files[0].fileName === 'test.txt').assertTrue()
      expect(e.files[0].size === 100).assertTrue()
      expect(e.files[0].fileType === 'text/plain').assertTrue()
    })

    it('parse_prepare_upload_event_with_cert_fingerprint', 0, () => {
      let json =
        '{"type":"prepareUpload","payload":{"sessionId":"session_002","senderIp":"192.168.1.100","senderAlias":"SenderPC","senderFingerprint":"sender_fp","senderDeviceType":"mobile","senderDeviceModel":"HarmonyOS","certFingerprint":"cert_sha256_hash","files":[{"id":"file_1","fileName":"photo.jpg","size":2048,"fileType":"image/jpeg"}]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativePrepareUploadEvent = event as NativePrepareUploadEvent
      expect(e.certFingerprint === 'cert_sha256_hash').assertTrue()
      expect(e.files[0].fileName === 'photo.jpg').assertTrue()
      expect(e.files[0].size === 2048).assertTrue()
    })

    it('parse_prepare_upload_with_empty_files', 0, () => {
      let json =
        '{"type":"prepareUpload","payload":{"sessionId":"session_003","senderIp":"192.168.1.100","senderAlias":"PC","senderFingerprint":"fp","senderDeviceType":"mobile","senderDeviceModel":"M","certFingerprint":"","files":[]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativePrepareUploadEvent = event as NativePrepareUploadEvent
      expect(e.sessionId === 'session_003').assertTrue()
      // 空文件列表应解析为 length === 0，而非 undefined
      expect(e.files.length === 0).assertTrue()
    })

    it('parse_prepare_upload_null_optional_fields', 0, () => {
      // Rust Option::None 序列化为 JSON null（如文件选择器选取的 txt 无 preview），
      // 可选字段须归一为 undefined，防止下游「!== undefined && .length」判断被 null 穿透
      let json =
        '{"type":"prepareUpload","payload":{"sessionId":"session_004","senderIp":"192.168.1.100","senderAlias":"PC","senderFingerprint":"fp","senderDeviceType":"mobile","senderDeviceModel":"M","certFingerprint":"","files":[{"id":"file_1","fileName":"note.txt","size":50,"fileType":"text/plain","preview":null,"sha256":null}]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativePrepareUploadEvent = event as NativePrepareUploadEvent
      expect(e.files.length === 1).assertTrue()
      expect(e.files[0].preview === undefined).assertTrue()
      expect(e.files[0].sha256 === undefined).assertTrue()
    })

    // ── prepareUploadAborted 事件 ──

    it('parse_prepare_upload_aborted_event', 0, () => {
      let json = '{"type":"prepareUploadAborted","payload":{"sessionId":"session_001"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativePrepareUploadAbortedEvent = event as NativePrepareUploadAbortedEvent
      expect(e.type === 'prepareUploadAborted').assertTrue()
      expect(e.sessionId === 'session_001').assertTrue()
    })

    // ── cancelReceived 事件 ──

    it('parse_cancel_received_event', 0, () => {
      let json = '{"type":"cancelReceived","payload":{"ip":"192.168.1.100","sessionId":"session_001"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeCancelReceivedEvent = event as NativeCancelReceivedEvent
      expect(e.type === 'cancelReceived').assertTrue()
      expect(e.ip === '192.168.1.100').assertTrue()
      expect(e.sessionId === 'session_001').assertTrue()
    })

    // ── sendPrepareAccepted 事件（对端确认 prepare-upload，开始上传前）──

    it('parse_send_prepare_accepted_event', 0, () => {
      let json =
        '{"type":"sendPrepareAccepted","payload":{"sendKey":"send_123","sessionId":"remote_session_1"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeSendPrepareAcceptedEvent = event as NativeSendPrepareAcceptedEvent
      expect(e.type === 'sendPrepareAccepted').assertTrue()
      expect(e.sendKey === 'send_123').assertTrue()
      expect(e.sessionId === 'remote_session_1').assertTrue()
    })

    // ── uploadProgress 事件（新事件仅携带 progress/speed）──

    it('parse_upload_progress_event', 0, () => {
      let json =
        '{"type":"uploadProgress","payload":{"sessionId":"session_001","fileId":"file_1","direction":"recv","progress":0.5,"speed":1024}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeProgressEvent = event as NativeProgressEvent
      expect(e.type === 'uploadProgress').assertTrue()
      expect(e.direction === 'recv').assertTrue()
      expect(e.sessionId === 'session_001').assertTrue()
      expect(e.fileId === 'file_1').assertTrue()
      expect(e.progress === 0.5).assertTrue()
      expect(e.speed === 1024).assertTrue()
    })

    it('parse_upload_progress_send_direction', 0, () => {
      let json =
        '{"type":"uploadProgress","payload":{"sessionId":"session_dl","fileId":"f1","direction":"send","progress":1,"speed":0}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeProgressEvent = event as NativeProgressEvent
      expect(e.direction === 'send').assertTrue()
      expect(e.progress === 1).assertTrue()
    })

    // ── sessionEnd 事件（reason: finished/cancelled）──

    it('parse_session_end_event', 0, () => {
      let json = '{"type":"sessionEnd","payload":{"sessionId":"session_001","reason":"finished"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeSessionEndEvent = event as NativeSessionEndEvent
      expect(e.type === 'sessionEnd').assertTrue()
      expect(e.sessionId === 'session_001').assertTrue()
      expect(e.reason === 'finished').assertTrue()
    })

    it('parse_session_end_cancelled', 0, () => {
      let json = '{"type":"sessionEnd","payload":{"sessionId":"session_002","reason":"cancelled"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeSessionEndEvent = event as NativeSessionEndEvent
      expect(e.reason === 'cancelled').assertTrue()
    })

    // ── fileUpload 事件（fileName/size 展平在 payload 顶层，与 Rust 一致）──

    it('parse_file_upload_event', 0, () => {
      let json =
        '{"type":"fileUpload","payload":{"sessionId":"session_001","fileId":"file_1","fileName":"test.txt","size":100}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeFileUploadEvent = event as NativeFileUploadEvent
      expect(e.type === 'fileUpload').assertTrue()
      expect(e.sessionId === 'session_001').assertTrue()
      expect(e.fileId === 'file_1').assertTrue()
      expect(e.fileName === 'test.txt').assertTrue()
      expect(e.size === 100).assertTrue()
    })

    // ── deviceFound 事件（device 为结构化 NativeDiscoveredDevice）──

    it('parse_device_found_event', 0, () => {
      let json =
        '{"type":"deviceFound","payload":{"device":{"alias":"Device2","fingerprint":"fp_002","version":"2.2","deviceModel":"Pixel","deviceType":"mobile","download":true,"host":"192.168.1.60","port":53317,"protocol":"http","channels":[{"host":"192.168.1.60","port":53317,"protocol":"http"}]}}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeDeviceFoundEvent = event as NativeDeviceFoundEvent
      expect(e.type === 'deviceFound').assertTrue()
      expect(e.device.alias === 'Device2').assertTrue()
      expect(e.device.fingerprint === 'fp_002').assertTrue()
      expect(e.device.host === '192.168.1.60').assertTrue()
      expect(e.device.port === 53317).assertTrue()
      expect(e.device.channels.length === 1).assertTrue()
      expect(e.device.channels[0].protocol === 'http').assertTrue()
    })

    it('parse_device_found_null_optional_fields', 0, () => {
      // Rust Option::None 序列化为 JSON null（对端广播不带型号/类型时），
      // 可选字段须归一为 undefined，防止下游「!== undefined && .length」判断被 null 穿透
      let json =
        '{"type":"deviceFound","payload":{"device":{"alias":"Device3","fingerprint":"fp_004","version":"2.2","deviceModel":null,"deviceType":null,"download":true,"host":"192.168.1.61","port":53317,"protocol":"http","channels":[]}}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeDeviceFoundEvent = event as NativeDeviceFoundEvent
      expect(e.device.deviceModel === undefined).assertTrue()
      expect(e.device.deviceType === undefined).assertTrue()
      expect(e.device.alias === 'Device3').assertTrue()
    })

    // ── deviceLost 事件 ──

    it('parse_device_lost_event', 0, () => {
      let json = '{"type":"deviceLost","payload":{"fingerprint":"fp_003"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeDeviceLostEvent = event as NativeDeviceLostEvent
      expect(e.type === 'deviceLost').assertTrue()
      expect(e.fingerprint === 'fp_003').assertTrue()
    })

    // ── webAccess / webDownload* 事件 ──

    it('parse_web_access_event', 0, () => {
      let json =
        '{"type":"webAccess","payload":{"ip":"192.168.1.200","userAgent":"Mozilla/5.0","fileCount":2}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebAccessEvent = event as NativeWebAccessEvent
      expect(e.type === 'webAccess').assertTrue()
      expect(e.ip === '192.168.1.200').assertTrue()
      expect(e.userAgent === 'Mozilla/5.0').assertTrue()
      expect(e.fileCount === 2).assertTrue()
    })

    it('parse_web_access_null_user_agent', 0, () => {
      // 浏览器可不带 User-Agent（或头含非 ASCII 字节）：Rust 侧为 None，
      // 序列化为 null，须归一为 undefined
      let json = '{"type":"webAccess","payload":{"ip":"192.168.1.201","userAgent":null,"fileCount":1}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebAccessEvent = event as NativeWebAccessEvent
      expect(e.ip === '192.168.1.201').assertTrue()
      expect(e.userAgent === undefined).assertTrue()
    })

    it('parse_web_download_started_event', 0, () => {
      let json =
        '{"type":"webDownloadStarted","payload":{"batchId":"b1","ip":"192.168.1.200","userAgent":"Mozilla/5.0","files":[{"id":"f1","fileName":"a.txt","fileType":"text/plain","size":3}]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebDownloadStartedEvent = event as NativeWebDownloadStartedEvent
      expect(e.batchId === 'b1').assertTrue()
      expect(e.ip === '192.168.1.200').assertTrue()
      expect(e.files.length === 1).assertTrue()
      expect(e.files[0].fileId === 'f1').assertTrue()
      expect(e.files[0].fileName === 'a.txt').assertTrue()
    })

    it('parse_web_download_started_null_user_agent', 0, () => {
      let json =
        '{"type":"webDownloadStarted","payload":{"batchId":"b3","ip":"192.168.1.202","userAgent":null,"files":[{"id":"f1","fileName":"a.txt","fileType":"text/plain","size":3}]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebDownloadStartedEvent = event as NativeWebDownloadStartedEvent
      expect(e.batchId === 'b3').assertTrue()
      expect(e.userAgent === undefined).assertTrue()
      expect(e.files.length === 1).assertTrue()
    })

    it('parse_web_download_progress_event', 0, () => {
      let json =
        '{"type":"webDownloadProgress","payload":{"batchId":"b1","fileId":"f1","sentBytes":5,"totalBytes":10}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebDownloadProgressEvent = event as NativeWebDownloadProgressEvent
      expect(e.batchId === 'b1').assertTrue()
      expect(e.fileId === 'f1').assertTrue()
      expect(e.sentBytes === 5).assertTrue()
      expect(e.totalBytes === 10).assertTrue()
    })

    it('parse_web_download_file_done_event', 0, () => {
      let json =
        '{"type":"webDownloadFileDone","payload":{"batchId":"b1","fileId":"f1","totalBytes":10}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebDownloadFileDoneEvent = event as NativeWebDownloadFileDoneEvent
      expect(e.batchId === 'b1').assertTrue()
      expect(e.fileId === 'f1').assertTrue()
      expect(e.totalBytes === 10).assertTrue()
    })

    it('parse_web_download_ended_event', 0, () => {
      let json =
        '{"type":"webDownloadEnded","payload":{"batchId":"b1","outcome":"failed","error":"network"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebDownloadEndedEvent = event as NativeWebDownloadEndedEvent
      expect(e.batchId === 'b1').assertTrue()
      expect(e.outcome === 'failed').assertTrue()
      expect(e.error === 'network').assertTrue()
    })

    it('parse_web_download_ended_null_error', 0, () => {
      // 下载成功（或取消）时 Rust 的 error 为 None，序列化为 JSON null；
      // 可选字段须归一为 undefined，防止下游「!== undefined && .length」判断被 null 穿透
      let json =
        '{"type":"webDownloadEnded","payload":{"batchId":"b2","outcome":"succeeded","error":null}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebDownloadEndedEvent = event as NativeWebDownloadEndedEvent
      expect(e.batchId === 'b2').assertTrue()
      expect(e.outcome === 'succeeded').assertTrue()
      expect(e.error === undefined).assertTrue()
    })

    // ── webSendSessionEnd 事件 ──

    it('parse_web_send_session_end_event', 0, () => {
      let json = '{"type":"webSendSessionEnd","payload":{"sessionId":"web_session_001"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebSendSessionEndEvent = event as NativeWebSendSessionEndEvent
      expect(e.type === 'webSendSessionEnd').assertTrue()
      expect(e.sessionId === 'web_session_001').assertTrue()
    })

    // ── webUploadPrepare 事件 ──

    it('parse_web_upload_prepare_event', 0, () => {
      let json =
        '{"type":"webUploadPrepare","payload":{"token":"t1","ip":"192.168.1.203","userAgent":"Mozilla/5.0","files":[{"id":"f1","fileName":"a.txt","fileType":"text/plain","size":3,"preview":null}]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebUploadPrepareEvent = event as NativeWebUploadPrepareEvent
      expect(e.token === 't1').assertTrue()
      expect(e.ip === '192.168.1.203').assertTrue()
      expect(e.userAgent === 'Mozilla/5.0').assertTrue()
      expect(e.files.length === 1).assertTrue()
      expect(e.files[0].fileId === 'f1').assertTrue()
      expect(e.files[0].preview === undefined).assertTrue()
    })

    it('parse_web_upload_prepare_null_user_agent', 0, () => {
      // User-Agent 是可选协议头，不得列为必需字段：条件为 null 时整条事件
      // 仍须保留并进入上传确认链路（否则浏览器上传等满 60s 后超时）
      let json =
        '{"type":"webUploadPrepare","payload":{"token":"t2","ip":"192.168.1.204","userAgent":null,"files":[{"id":"f2","fileName":"b.txt","fileType":"text/plain","size":5}]}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeWebUploadPrepareEvent = event as NativeWebUploadPrepareEvent
      expect(e.token === 't2').assertTrue()
      expect(e.userAgent === undefined).assertTrue()
      expect(e.files.length === 1).assertTrue()
      expect(e.files[0].fileName === 'b.txt').assertTrue()
    })

    // ── error 事件 ──

    it('parse_error_event', 0, () => {
      let json = '{"type":"error","payload":{"context":"upload:s1:f1","message":"connection reset"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeErrorEvent = event as NativeErrorEvent
      expect(e.type === 'error').assertTrue()
      expect(e.context === 'upload:s1:f1').assertTrue()
      expect(e.message === 'connection reset').assertTrue()
    })

    // ── 边界条件 ──

    it('parse_invalid_json_returns_undefined', 0, () => {
      let event: NativeEvent | undefined = parseNativeEvent('not valid json {{{')
      expect(event === undefined).assertTrue()
    })

    it('parse_unknown_event_type_returns_undefined', 0, () => {
      let json = '{"type":"unknown_type_xyz"}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event === undefined).assertTrue()
    })

    it('parse_empty_object_returns_undefined', 0, () => {
      let json = '{}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      // 空 JSON 无 type 字段——应返回 undefined
      expect(event === undefined).assertTrue()
    })

    it('parse_missing_type_returns_undefined', 0, () => {
      let json = '{"ip":"192.168.1.1"}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event === undefined).assertTrue()
    })

    it('parse_empty_string_returns_undefined', 0, () => {
      let event: NativeEvent | undefined = parseNativeEvent('')
      expect(event === undefined).assertTrue()
    })

    it('parse_register_with_null_optional_fields', 0, () => {
      let json =
        '{"type":"register","payload":{"ip":"192.168.1.100","info":{"alias":"TestPC","version":"2.2","deviceModel":null,"deviceType":null,"fingerprint":"abc123","download":false,"port":53317,"protocol":null}}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeRegisterEvent = event as NativeRegisterEvent
      // null 可选字段应被解析为 undefined（非字符串 "null"）
      expect(e.info.deviceModel === undefined).assertTrue()
      expect(e.info.deviceType === undefined).assertTrue()
      // protocol 为 null 时应回退到默认值 'https'
      expect(e.info.protocol === 'https').assertTrue()
    })

    it('parse_register_with_null_info_returns_defaults', 0, () => {
      // info 为 null 时 parseRegisterInfo 应返回默认值
      let json = '{"type":"register","payload":{"ip":"192.168.1.1","info":null}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeRegisterEvent = event as NativeRegisterEvent
      expect(e.info.alias === '').assertTrue()
      expect(e.info.version === '').assertTrue()
      expect(e.info.fingerprint === '').assertTrue()
      expect(e.info.download).assertFalse()
      expect(e.info.port === 0).assertTrue()
      expect(e.info.protocol === 'https').assertTrue()
    })

    // ── 必选字段缺失 / null 丢弃（自 Local Test 并入）──

    it('missing_required_field_dropped', 0, () => {
      // uploadProgress 缺失 sessionId/direction/progress/speed 等必选字段，事件应整体丢弃
      let event: NativeEvent | undefined = parseNativeEvent('{"type":"uploadProgress","payload":{"fileId":"f1"}}')
      expect(event === undefined).assertTrue()
    })

    it('null_required_field_dropped', 0, () => {
      // sessionEnd 的必选字段 sessionId 为 null，事件应整体丢弃
      let json = '{"type":"sessionEnd","payload":{"sessionId":null,"reason":"done"}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event === undefined).assertTrue()
    })

    // ── mtaReceiveProgress 事件（MTA 接收进度，自 Local Test 并入）──

    it('parse_mta_receive_progress', 0, () => {
      // payload 需含全部必选字段（receivedBytes/totalBytes/percent/networkBytes/networkDone）
      let json = '{"type":"mtaReceiveProgress","payload":{' +
        '"receivedBytes":512,"totalBytes":1024,"percent":50,' +
        '"networkBytes":2048,"networkDone":true}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event !== undefined).assertTrue()
      if (event === undefined) {
        return
      }
      let e: NativeMtaReceiveProgressEvent = event as NativeMtaReceiveProgressEvent
      expect(e.type === 'mtaReceiveProgress').assertTrue()
      expect(e.receivedBytes === 512).assertTrue()
      expect(e.totalBytes === 1024).assertTrue()
      expect(e.percent === 50).assertTrue()
      expect(e.networkBytes === 2048).assertTrue()
      expect(e.networkDone).assertTrue()
    })

    it('mta_receive_progress_missing_field_dropped', 0, () => {
      // mtaReceiveProgress 缺失 percent 等必选字段，事件应整体丢弃
      let json = '{"type":"mtaReceiveProgress","payload":{"receivedBytes":1,"totalBytes":2}}'
      let event: NativeEvent | undefined = parseNativeEvent(json)
      expect(event === undefined).assertTrue()
    })
  })
}
