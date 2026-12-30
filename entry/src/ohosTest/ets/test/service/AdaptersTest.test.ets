import { describe, it, expect } from '@ohos/hypium'
import { fileIo as fs } from '@kit.CoreFileKit'
import { DiscoveredDevice, MediaFileInfo, SendFileItem } from '../../../../main/ets/model/Types'
import {
  SessionContentKind,
  SessionDataFlow,
  SessionFileStage,
  SessionInitiator,
  SessionStage,
  displayFileCount
} from '../../../../main/ets/model/transfer/TransferSession'
import {
  LOCAL_SEND_KEY,
  beginLocalSendSession,
  getLocalSendNativeKey,
  updateLocalSendProgress,
  finishLocalSend
} from '../../../../main/ets/service/transfer/adapters/LocalSendSendAdapter'
import {
  LOCAL_RECEIVE_KEY,
  ensureReceiveSession,
  finishLocalReceiveSession,
  markReceiveActive,
  updateReceiveProgress,
  updateReceiveSessionFilePath
} from '../../../../main/ets/service/transfer/adapters/LocalSendReceiveAdapter'
import { getAdapter } from '../../../../main/ets/service/transfer/adapters/SessionAdapter'
import {
  MtaSendEventDecision,
  MtaSendTerminal,
  beginMtaSendSession,
  buildMtaSendDescriptors,
  decideMtaSendEvent,
  finishMtaSendSession,
  updateMtaSendProgress
} from '../../../../main/ets/service/transfer/adapters/MtaSendAdapter'
import { MtaSendRequest } from '../../../../main/ets/model/mta/MtaMainModels'
import { MtaSenderStage } from '../../../../main/ets/model/mta/MtaSendModels'
import { decidePeerGroupAbandon } from '../../../../main/ets/service/mta/MtaSendService'
import { MtaConstants } from '../../../../main/ets/service/mta/MtaConstants'
import {
  MTA_PEER_ACCEPT_WINDOW_MS,
  MTA_PENDING_TIMEOUT_MS,
  MTA_RECEIVE_KEY,
  expirePendingConfirm,
  handleMtaReceiveState,
  notifyMtaTextSaved,
  setMtaReceiveInvokers
} from '../../../../main/ets/service/transfer/adapters/MtaReceiveAdapter'
import {
  WEB_UPLOAD_KEY,
  beginWebUploadBurst,
  handleWebUploadDone,
  handleWebUploadIdleTimeout,
  handleWebUploadProgress,
  isWebUploadTextMessage,
  setWebUploadInvokers
} from '../../../../main/ets/service/transfer/adapters/WebUploadAdapter'
import { handleWebUploadFinished } from '../../../../main/ets/service/repository/WebShareRepository'
import {
  WEB_DOWNLOAD_KEY,
  beginWebDownloadBatch,
  handleWebDownloadEnded,
  handleWebDownloadFileDone,
  handleWebDownloadProgress
} from '../../../../main/ets/service/transfer/adapters/WebDownloadAdapter'
import {
  ReceivedFileEntry,
  ReceiverStage,
  ReceiverState,
  ReceiveRequest
} from '../../../../main/ets/model/mta/MtaProtocolModels'
import {
  getHistory,
  getSession,
  findByProtocol,
  finish,
  confirmSession,
  declineSession,
  querySessions,
  resetRegistry,
  updateSessionFilePath,
  updateFileProgress
} from '../../../../main/ets/service/transfer/TransferSessionRegistry'
import { uniquePath } from '../../../../main/ets/service/repository/ReceiveTargets'
import { isTextFile } from '../../../../main/ets/utils/MimeUtils'
import { getTestAppContext } from '../helper/TestContext'
import {
  clearSessionHistory,
  resetSessionHistoryCache
} from '../../../../main/ets/service/transfer/SessionHistoryStore'
import { createSendSession } from '../../../../main/ets/service/repository/SendRepository'
import { liveSessionRow, rowHasByteProgress } from '../../../../main/ets/viewmodel/TransferCenterViewModel'
import { SessionHistoryEntry } from '../../../../main/ets/model/transfer/SessionHistory'

function device(): DiscoveredDevice {
  return {
    alias: 'Peer',
    ip: '192.168.1.9',
    port: 53317,
    fingerprint: 'fp',
    version: '2.2',
    deviceModel: 'Model',
    deviceType: 'mobile',
    protocol: 'http',
    lastSeen: 0,
    channels: []
  }
}

/** 构造一条"文本消息接收请求已到达"的接收状态（供文本接受路径用例复用）。 */
function textReceiveState(senderName: string, text: string): ReceiverState {
  let state = new ReceiverState()
  state.stage = ReceiverStage.REQUEST_RECEIVED
  let request = new ReceiveRequest()
  request.senderName = senderName
  request.fileName = 'message.txt'
  request.totalSize = 5
  request.textContent = text
  state.receiveRequest = request
  return state
}

/** 取任务历史中某会话首个文件的归档路径（无条目、无文件或无路径时返回空串）。 */
function historyPathOf(sessionId: string): string {
  let entries: Array<SessionHistoryEntry> = getHistory();
  for (let i = 0; i < entries.length; i++) {
    if (entries[i].sessionId === sessionId && entries[i].files.length > 0) {
      return entries[i].files[0].path ?? '';
    }
  }
  return '';
}

export default function AdaptersTest() {
  describe('AdaptersTest', () => {
    it('localsendSend_eventTranslation', 0, () => {
      resetRegistry()
      let id = beginLocalSendSession('single_1', device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 100
        }
      ])
      let s = getSession(id)
      expect(s !== undefined).assertTrue()
      if (s !== undefined) {
        expect(s.dataFlow).assertEqual(SessionDataFlow.outbound)
        expect(s.initiatedBy).assertEqual(SessionInitiator.local)
        expect(s.stage).assertEqual(SessionStage.active)
        expect(s.totalBytes).assertEqual(100)
      }
      updateLocalSendProgress(id, 'f1', 40, 100)
      let mid = getSession(id)
      if (mid !== undefined) {
        expect(mid.bytesSent).assertEqual(40)
      }
      finishLocalSend(id, true)
      let done = getSession(id)
      if (done !== undefined) {
        expect(done.stage).assertEqual(SessionStage.succeeded)
      }
      resetRegistry()
    })

    it('localsendSend_declinedAndCancelledTerminal', 0, () => {
      resetRegistry()
      // 拒收终态经 errorCode 透传发送状态：展示为拒收而非失败
      let declinedId = beginLocalSendSession('single_declined', device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 100
        }
      ])
      finishLocalSend(declinedId, false, '对方拒绝接收', 'declined')
      let declined = getSession(declinedId)
      if (declined !== undefined) {
        expect(declined.stage).assertEqual(SessionStage.declined)
      }
      // 本地取消终态同理：展示为已取消而非失败
      let cancelledId = beginLocalSendSession('single_cancelled', device(), [
        {
          fileId: 'f1',
          filePath: '/b',
          fileName: 'b',
          fileType: 'text/plain',
          size: 100
        }
      ])
      finishLocalSend(cancelledId, false, '对方已取消接收', 'cancelled')
      let cancelled = getSession(cancelledId)
      if (cancelled !== undefined) {
        expect(cancelled.stage).assertEqual(SessionStage.cancelled)
      }
      // 其他失败仍为失败终态
      let failedId = beginLocalSendSession('single_failed', device(), [
        {
          fileId: 'f1',
          filePath: '/c',
          fileName: 'c',
          fileType: 'text/plain',
          size: 100
        }
      ])
      finishLocalSend(failedId, false, '连接失败', 'finishedWithErrors')
      let failed = getSession(failedId)
      if (failed !== undefined) {
        expect(failed.stage).assertEqual(SessionStage.failed)
      }
      resetRegistry()
    })

    it('localsendSend_partialCompletion_finishedWithErrors_isPartiallyFailed', 0, () => {
      resetRegistry()
      // 部分文件已完成、仍有文件未完成（如源文件被删除后打开失败）：按部分失败收尾
      let partialId = beginLocalSendSession('partial_1', device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 100
        },
        {
          fileId: 'f2',
          filePath: '/b',
          fileName: 'b',
          fileType: 'text/plain',
          size: 100
        },
        {
          fileId: 'f3',
          filePath: '/c',
          fileName: 'c',
          fileType: 'text/plain',
          size: 100
        }
      ])
      updateLocalSendProgress(partialId, 'f1', 100, 100)
      updateLocalSendProgress(partialId, 'f2', 100, 100)
      finishLocalSend(partialId, false, '源文件句柄打开失败', 'finishedWithErrors')
      let partial = getSession(partialId)
      if (partial !== undefined) {
        expect(partial.stage).assertEqual(SessionStage.partiallyFailed)
        // 终态补齐：已完成保持完成，未完成置失败
        expect(partial.files[0].stage).assertEqual(SessionFileStage.completed)
        expect(partial.files[1].stage).assertEqual(SessionFileStage.completed)
        expect(partial.files[2].stage).assertEqual(SessionFileStage.failed)
      }
      // 全部未完成：仍为整批失败
      resetRegistry()
      let failedId = beginLocalSendSession('partial_2', device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 100
        },
        {
          fileId: 'f2',
          filePath: '/b',
          fileName: 'b',
          fileType: 'text/plain',
          size: 100
        }
      ])
      finishLocalSend(failedId, false, '打开失败', 'finishedWithErrors')
      let failed = getSession(failedId)
      if (failed !== undefined) {
        expect(failed.stage).assertEqual(SessionStage.failed)
      }
      // 全部完成但会话级错误：不把成功批次改判为部分失败
      resetRegistry()
      let allDoneId = beginLocalSendSession('partial_3', device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 100
        },
        {
          fileId: 'f2',
          filePath: '/b',
          fileName: 'b',
          fileType: 'text/plain',
          size: 100
        }
      ])
      updateLocalSendProgress(allDoneId, 'f1', 100, 100)
      updateLocalSendProgress(allDoneId, 'f2', 100, 100)
      finishLocalSend(allDoneId, false, '响应异常', 'finishedWithErrors')
      let allDone = getSession(allDoneId)
      if (allDone !== undefined) {
        expect(allDone.stage).assertEqual(SessionStage.failed)
      }
      resetRegistry()
    })

    it('localsendSend_nativeCancelKey_uniquePerSession', 0, () => {
      resetRegistry()
      // 多设备并发发送：每个会话持有独立的原生发送键（取消只作用于本会话）
      let firstId = beginLocalSendSession('multi_1', device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 100
        }
      ])
      let secondId = beginLocalSendSession('multi_2', device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 100
        }
      ])
      let firstKey = getLocalSendNativeKey(firstId)
      let secondKey = getLocalSendNativeKey(secondId)
      expect(firstKey.length > 0).assertTrue()
      expect(secondKey.length > 0).assertTrue()
      expect(firstKey === secondKey).assertFalse()
      // 会话不存在时不下发取消目标
      expect(getLocalSendNativeKey('missing').length).assertEqual(0)
      resetRegistry()
    })

    it('localsendSend_textMessage_noByteProgress', 0, () => {
      resetRegistry()
      // 单条文本消息走「仅预览送达」路径：接收端不上传文件、无字节进度事件，
      // 故该会话不声明字节进度，行模型据此不产生百分比进度渲染
      let textId = beginLocalSendSession('text_1', device(), [
        {
          fileId: 'f1',
          filePath: '/a.txt',
          fileName: 'a.txt',
          fileType: 'text/plain',
          size: 5,
          preview: '你好'
        }
      ])
      let textSession = getSession(textId)
      expect(textSession !== undefined).assertTrue()
      if (textSession !== undefined) {
        expect(textSession.capabilities.hasByteProgress).assertFalse()
        expect(textSession.textMessage).assertTrue()
        expect(rowHasByteProgress(liveSessionRow(textSession))).assertFalse()
      }
      // 发送期即按文本消息展示（内容来自发送条目 preview），不再是普通文件
      let sendAdapter = getAdapter(LOCAL_SEND_KEY)
      expect(sendAdapter !== undefined).assertTrue()
      if (sendAdapter !== undefined) {
        let display = sendAdapter.getDisplayDescriptor(textId)
        expect(display.supportsTextPreview).assertTrue()
        expect(display.textPreview).assertEqual('你好')
      }
      // 普通文件发送（不承载文本内容）保持字节进度
      let fileId = beginLocalSendSession('file_1', device(), [
        {
          fileId: 'f2',
          filePath: '/b.bin',
          fileName: 'b.bin',
          fileType: 'application/octet-stream',
          size: 100
        }
      ])
      let fileSession = getSession(fileId)
      expect(fileSession !== undefined).assertTrue()
      if (fileSession !== undefined) {
        expect(fileSession.capabilities.hasByteProgress).assertTrue()
        expect(fileSession.textMessage).assertFalse()
        // 尚未产生字节时不显示 0% 进度条（改由阶段文案表达），产生字节后进入字节进度规则
        expect(rowHasByteProgress(liveSessionRow(fileSession))).assertFalse()
        updateFileProgress(fileId, 'f2', 40, 100)
        expect(rowHasByteProgress(liveSessionRow(fileSession))).assertTrue()
      }
      if (sendAdapter !== undefined) {
        let fileDisplay = sendAdapter.getDisplayDescriptor(fileId)
        expect(fileDisplay.supportsTextPreview).assertFalse()
      }
      resetRegistry()
    })

    it('localsendReceive_pendingThenActive', 0, () => {
      resetRegistry()
      let id = ensureReceiveSession('sess-1', 'Sender', '10.0.0.2', 'fp', 'mobile', 'Model',
        [{
          fileId: 'f1',
          fileName: 'a',
          fileType: 'text/plain',
          totalBytes: 50
        }], true, '')
      let s = getSession(id)
      expect(s !== undefined).assertTrue()
      if (s !== undefined) {
        expect(s.stage).assertEqual(SessionStage.awaitingConfirmation)
        expect(s.dataFlow).assertEqual(SessionDataFlow.inbound)
        expect(s.initiatedBy).assertEqual(SessionInitiator.remote)
      }
      // 幂等：同协议标识复用同一会话
      let again = ensureReceiveSession('sess-1', 'Sender', '10.0.0.2', 'fp', 'mobile', 'Model', [], true, '')
      expect(again).assertEqual(id)
      markReceiveActive('sess-1')
      updateReceiveProgress('sess-1', 'f1', 25, 50)
      let active = getSession(id)
      if (active !== undefined) {
        expect(active.stage).assertEqual(SessionStage.active)
        expect(active.bytesSent).assertEqual(25)
      }
      finishLocalReceiveSession('sess-1', SessionStage.succeeded)
      let done = getSession(id)
      if (done !== undefined) {
        expect(done.stage).assertEqual(SessionStage.succeeded)
      }
      resetRegistry()
    })

    it('localsendReceive_folderSummary', 0, () => {
      resetRegistry()
      let id = ensureReceiveSession('sess-folder', 'Sender', '10.0.0.2', 'fp', 'mobile', 'Model',
        [{
          fileId: 'f1',
          fileName: 'Photos/a.jpg',
          fileType: 'image/jpeg',
          totalBytes: 10
        }, {
          fileId: 'f2',
          fileName: 'Photos/sub/b.jpg',
          fileType: 'image/jpeg',
          totalBytes: 20
        }], true, '')
      let s = getSession(id)
      expect(s !== undefined).assertTrue()
      if (s !== undefined) {
        expect(s.contentKind).assertEqual(SessionContentKind.folder)
        expect(s.folder !== undefined).assertTrue()
        if (s.folder !== undefined) {
          expect(s.folder.name).assertEqual('Photos')
          expect(s.folder.rootCount).assertEqual(1)
          expect(s.folder.fileCount).assertEqual(2)
          expect(s.folder.totalBytes).assertEqual(30)
        }
      }
      resetRegistry()
    })

    it('localsendReceive_plainFilesKeepDefaultKind', 0, () => {
      resetRegistry()
      let id = ensureReceiveSession('sess-plain', 'Sender', '10.0.0.2', 'fp', 'mobile', 'Model',
        [{
          fileId: 'f1',
          fileName: 'a.txt',
          fileType: 'text/plain',
          totalBytes: 1
        }], true, '')
      let s = getSession(id)
      if (s !== undefined) {
        expect(s.contentKind).assertEqual(SessionContentKind.files)
        expect(s.folder === undefined).assertTrue()
      }
      resetRegistry()
    })

    it('localsendReceive_textPreview', 0, () => {
      resetRegistry()
      // 文本消息：摄入时携带的文本内容进入展示描述符（详情页文本预览插槽）
      let id = ensureReceiveSession('sess-txt', 'Sender', '10.0.0.2', 'fp', 'mobile', 'Model',
        [{
          fileId: 'f1',
          fileName: 'message.txt',
          fileType: 'text/plain',
          totalBytes: 5
        }], true, '你好')
      let adapter = getAdapter(LOCAL_RECEIVE_KEY)
      expect(adapter !== undefined).assertTrue()
      if (adapter !== undefined) {
        let display = adapter.getDisplayDescriptor(id)
        expect(display.supportsTextPreview).assertTrue()
        expect(display.textPreview).assertEqual('你好')
      }
      // 接受时预写最终路径、全部完成后才终结：归档条目携带路径，详情页可读取正文
      let textSavedPath = '/storage/text_recv/message.txt'
      updateReceiveSessionFilePath('sess-txt', 'f1', textSavedPath)
      finishLocalReceiveSession('sess-txt', SessionStage.succeeded)
      expect(historyPathOf(id)).assertEqual(textSavedPath)
      // 无文本内容的普通文件：不产生文本预览
      let plainId = ensureReceiveSession('sess-bin', 'Sender', '10.0.0.3', 'fp', 'mobile', 'Model',
        [{
          fileId: 'f1',
          fileName: 'a.bin',
          fileType: '',
          totalBytes: 8
        }], true, '')
      if (adapter !== undefined) {
        let plain = adapter.getDisplayDescriptor(plainId)
        expect(plain.supportsTextPreview).assertFalse()
      }
      resetRegistry()
    })

    it('localsendReceive_webOriginShowsIpOnly', 0, () => {
      resetRegistry()
      // 网页来源（浏览器上传）：对端名称取客户端 IP、清空型号徽标，副标题不重复 IP
      let webId = ensureReceiveSession('sess-web', 'Web Browser', '10.0.0.7', 'fp', 'web', 'Chrome',
        [{
          fileId: 'f1',
          fileName: 'a.bin',
          fileType: '',
          totalBytes: 10
        }], true, '')
      let adapter = getAdapter(LOCAL_RECEIVE_KEY)
      expect(adapter !== undefined).assertTrue()
      if (adapter !== undefined) {
        let display = adapter.getDisplayDescriptor(webId)
        expect(display.peerTitle).assertEqual('10.0.0.7')
        expect(display.peerSubtitle).assertEqual('')
        expect(display.badges.length).assertEqual(0)
      }
      let webSession = getSession(webId)
      expect(webSession !== undefined).assertTrue()
      if (webSession !== undefined) {
        expect(webSession.peer.displayName).assertEqual('10.0.0.7')
        expect(webSession.peer.deviceType).assertEqual('web')
      }
      // 普通设备来源：保留真实别名与型号徽标，副标题保留 IP
      let normalId = ensureReceiveSession('sess-normal', 'Alice Phone', '10.0.0.8', 'fp', 'mobile',
        'Mate 60', [{
          fileId: 'f1',
          fileName: 'a.bin',
          fileType: '',
          totalBytes: 10
        }], true, '')
      if (adapter !== undefined) {
        let normal = adapter.getDisplayDescriptor(normalId)
        expect(normal.peerTitle).assertEqual('Alice Phone')
        expect(normal.peerSubtitle).assertEqual('10.0.0.8')
        expect(normal.badges.length).assertEqual(1)
      }
      resetRegistry()
    })

    it('localsendReceive_webOriginAcceptDecline', 0, () => {
      resetRegistry()
      // 待确认入站会话经接受后进入进行中（与任务中心同一事实源）
      let acceptId = ensureReceiveSession('sess-web-acc', 'Web Browser', '10.0.0.11', 'fp', 'web',
        'Chrome', [{
          fileId: 'f1',
          fileName: 'a.bin',
          fileType: '',
          totalBytes: 10
        }], true, '')
      confirmSession(acceptId)
      let active = getSession(acceptId)
      expect(active !== undefined).assertTrue()
      if (active !== undefined) {
        expect(active.stage).assertEqual(SessionStage.active)
      }
      // 待确认入站会话经拒绝后按拒绝终结
      let declineId = ensureReceiveSession('sess-web-dec', 'Web Browser', '10.0.0.12', 'fp', 'web',
        'Chrome', [{
          fileId: 'f1',
          fileName: 'a.bin',
          fileType: '',
          totalBytes: 10
        }], true, '')
      declineSession(declineId)
      let declined = getSession(declineId)
      expect(declined !== undefined).assertTrue()
      if (declined !== undefined) {
        expect(declined.stage).assertEqual(SessionStage.declined)
      }
      resetRegistry()
    })

    it('mtaSend_stageAndTerminal', 0, () => {
      resetRegistry()
      let id = beginMtaSendSession('task-1', 'MtaPeer', 'mobile', 'Model', 'Brand',
        [{
          fileId: 'f1',
          fileName: 'a',
          fileType: '',
          totalBytes: 200
        }])
      let s = getSession(id)
      expect(s !== undefined).assertTrue()
      if (s !== undefined) {
        expect(s.protocolKey).assertEqual('mta-send')
      }
      updateMtaSendProgress(id, 120, 200, '接收中')
      let mid = getSession(id)
      if (mid !== undefined) {
        expect(mid.bytesSent).assertEqual(120)
        expect(mid.stageText).assertEqual('接收中')
      }
      finishMtaSendSession(id, MtaSendTerminal.partial, '')
      let done = getSession(id)
      if (done !== undefined) {
        expect(done.stage).assertEqual(SessionStage.partiallyFailed)
      }
      resetRegistry()
    })

    it('mtaSend_rejectedTerminalShowsDeclined', 0, () => {
      resetRegistry()
      // 对端拒绝终态：展示为拒收而非失败
      let id = beginMtaSendSession('task-reject', 'MtaPeer', 'mobile', 'Model', 'Brand',
        [{
          fileId: 'f1',
          fileName: 'a',
          fileType: '',
          totalBytes: 200
        }])
      finishMtaSendSession(id, MtaSendTerminal.rejected, '对方拒绝接收', 'rejected')
      let done = getSession(id)
      if (done !== undefined) {
        expect(done.stage).assertEqual(SessionStage.declined)
      }
      resetRegistry()
    })

    it('mtaSend_multiFileProgressCursorSplit', 0, () => {
      resetRegistry()
      // 多文件顺序流：累计字节按各文件 totalBytes 游标拆分，不再全记到 files[0]
      let id = beginMtaSendSession('task-m', 'MtaPeer', 'mobile', 'Model', 'Brand',
        [{
          fileId: 'f1',
          fileName: 'a',
          fileType: '',
          totalBytes: 100
        },
          {
            fileId: 'f2',
            fileName: 'b',
            fileType: '',
            totalBytes: 150
          }])
      updateMtaSendProgress(id, 120, 250, '发送中')
      let s = getSession(id)
      expect(s !== undefined).assertTrue()
      if (s !== undefined) {
        expect(s.bytesSent).assertEqual(120)
        expect(s.files.length).assertEqual(2)
        expect(s.files[0].bytesSent).assertEqual(100)
        expect(s.files[1].bytesSent).assertEqual(20)
      }
      // 累计越过全部文件：各文件均封顶，不产生超额
      updateMtaSendProgress(id, 260, 250, '发送中')
      let s2 = getSession(id)
      if (s2 !== undefined) {
        expect(s2.files[0].bytesSent).assertEqual(100)
        expect(s2.files[1].bytesSent).assertEqual(150)
      }
      resetRegistry()
    })

    it('mtaSend_emptyFileIdsKeepPerFileSizes', 0, () => {
      resetRegistry()
      // 发送页构造的 MTA 请求不携带文件标识：适配器须按序号补全唯一标识，
      // 否则逐文件进度会全部命中首个文件，并把其大小改写成后续文件的大小
      let request: MtaSendRequest = {
        targetAlias: 'MtaPeer',
        deviceType: 'mobile',
        deviceModel: 'Model',
        badgeText: 'Brand',
        bleAddress: 'AA:BB:CC:DD:EE:FF',
        senderIdHex: '1a2b',
        brandId: -1,
        is5Ghz: false,
        rssi: 0,
        fileUris: ['u0', 'u1'],
        fileDescriptors: [{
          fileId: '',
          fileName: 'zero.bin',
          size: 60000000,
          fileType: 'application/octet-stream'
        },
          {
            fileId: '',
            fileName: 'a.mp3',
            size: 365200,
            fileType: 'audio/mpeg'
          }],
        isTextSend: false,
        textContent: ''
      }
      let descriptors = buildMtaSendDescriptors(request)
      expect(descriptors.length).assertEqual(2)
      expect(descriptors[0].fileId.length > 0).assertTrue()
      expect(descriptors[0].fileId === descriptors[1].fileId).assertFalse()
      let id = beginMtaSendSession('task-size', 'MtaPeer', 'mobile', 'Model', 'Brand', descriptors)
      updateMtaSendProgress(id, 1234, 60365200, '发送中')
      let session = getSession(id)
      expect(session !== undefined).assertTrue()
      if (session !== undefined) {
        expect(session.files[0].totalBytes).assertEqual(60000000)
        expect(session.files[1].totalBytes).assertEqual(365200)
        expect(session.totalBytes).assertEqual(60365200)
      }
      resetRegistry()
    })

    it('mtaSend_originalPathBindsSessionDetailToGalleryUri', 0, () => {
      resetRegistry()
      // 动态照片预处理把 fileUris 换成缓存生成文件；会话详情须绑定 originalPath，
      // 图库来源才会置灰「打开所在位置」，缓存清理后路径也不失效
      let request: MtaSendRequest = {
        targetAlias: 'MtaPeer',
        deviceType: 'mobile',
        deviceModel: 'Model',
        badgeText: 'Brand',
        bleAddress: 'AA:BB:CC:DD:EE:FF',
        senderIdHex: '1a2b',
        brandId: -1,
        is5Ghz: false,
        rssi: 0,
        fileUris: ['file:///data/storage/el2/base/cache/live_photo_send/live_1/out.jpg'],
        fileDescriptors: [{
          fileId: 'live-1',
          fileName: 'out.jpg',
          size: 100,
          fileType: 'image/jpeg',
          originalPath: 'file://media/Photo/111/IMG_0001/IMG_0001.jpg'
        }],
        isTextSend: false,
        textContent: ''
      }
      let descriptors = buildMtaSendDescriptors(request)
      expect(descriptors[0].path).assertEqual('file://media/Photo/111/IMG_0001/IMG_0001.jpg')
      let id = beginMtaSendSession('task-original', 'MtaPeer', 'mobile', 'Model', 'Brand', descriptors)
      let session = getSession(id)
      expect(session !== undefined).assertTrue()
      if (session !== undefined) {
        expect(session.files[0].path).assertEqual('file://media/Photo/111/IMG_0001/IMG_0001.jpg')
      }
      resetRegistry()
    })

    it('mtaSend_sessionPerRequest_sameDeviceIndependent', 0, () => {
      resetRegistry()
      // 同一设备先后两次发送：各自使用本次请求信息创建独立会话，互不合并
      let first = beginMtaSendSession('task-a', '同一设备', 'mobile', 'Model', 'Brand',
        [{
          fileId: 'f1',
          fileName: 'a.txt',
          fileType: 'text/plain',
          totalBytes: 10
        }])
      let second = beginMtaSendSession('task-b', '同一设备', 'mobile', 'Model', 'Brand',
        [{
          fileId: 'f2',
          fileName: 'b.txt',
          fileType: 'text/plain',
          totalBytes: 20
        }])
      expect(first === second).assertFalse()
      let s1 = getSession(first)
      let s2 = getSession(second)
      expect(s1 !== undefined).assertTrue()
      expect(s2 !== undefined).assertTrue()
      if (s1 !== undefined && s2 !== undefined) {
        expect(s1.protocolSessionId).assertEqual('task-a')
        expect(s2.protocolSessionId).assertEqual('task-b')
        expect(s1.totalBytes).assertEqual(10)
        expect(s2.totalBytes).assertEqual(20)
        expect(s1.files[0].fileName).assertEqual('a.txt')
        expect(s2.files[0].fileName).assertEqual('b.txt')
        // 两条会话各自独立成行、互不覆盖
        expect(liveSessionRow(s1).key === liveSessionRow(s2).key).assertFalse()
      }
      // 文本发送（无文件条目）仍产生可展示会话，且结果归属本次请求
      let textId = beginMtaSendSession('task-text', '同一设备', 'mobile', 'Model', 'Brand', [])
      let textSession = getSession(textId)
      expect(textSession !== undefined).assertTrue()
      if (textSession !== undefined) {
        expect(textSession.files.length).assertEqual(0)
        expect(liveSessionRow(textSession).sessionId).assertEqual(textId)
      }
      // 独立终结：终态只落在被终结的那条会话，另一条不受影响
      finishMtaSendSession(first, MtaSendTerminal.failed, '模拟失败', 'failed')
      let doneFirst = getSession(first)
      let stillSecond = getSession(second)
      if (doneFirst !== undefined && stillSecond !== undefined) {
        expect(doneFirst.stage).assertEqual(SessionStage.failed)
        expect(stillSecond.stage).assertEqual(SessionStage.active)
      }
      resetRegistry()
    })

    it('mtaPeerFingerprint_andBrand_passthrough', 0, () => {
      // MTA 发送：对端 BLE 地址复用 fingerprint 字段、品牌标识透传至会话与展示描述符
      resetRegistry()
      let sendId = beginMtaSendSession('task-id', 'MtaPeer', 'mobile', 'Model', 'Brand',
        [{
          fileId: 'f1',
          fileName: 'a',
          fileType: '',
          totalBytes: 10
        }], 30, 'AA:BB:CC:DD:EE:FF')
      let sendSession = getSession(sendId)
      expect(sendSession !== undefined).assertTrue()
      if (sendSession !== undefined) {
        expect(sendSession.peer.fingerprint).assertEqual('AA:BB:CC:DD:EE:FF')
        expect(sendSession.peer.mtaBrandId).assertEqual(30)
      }
      let sendAdapter = getAdapter('mta-send')
      expect(sendAdapter !== undefined).assertTrue()
      if (sendAdapter !== undefined) {
        expect(sendAdapter.getDisplayDescriptor(sendId).mtaBrandId).assertEqual(30)
      }
      resetRegistry()

      // MTA 接收：对端身份优先接收请求携带的发送端 ID（跨会话稳定，与发送侧同一规则）；
      // 未注入品牌补齐时品牌保持未知（-1）
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      state.connectedPeerId = '11:22:33:44:55:66'
      let request = new ReceiveRequest()
      request.senderName = 'MtaSender'
      request.senderId = 'sender-hex'
      request.fileName = 'a.bin'
      request.totalSize = 100
      state.receiveRequest = request
      handleMtaReceiveState(state)
      let recv = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(recv !== undefined).assertTrue()
      if (recv !== undefined) {
        expect(recv.peer.fingerprint).assertEqual('sender-hex')
        expect(recv.peer.mtaBrandId).assertEqual(-1)
      }
      let recvAdapter = getAdapter(MTA_RECEIVE_KEY)
      if (recvAdapter !== undefined && recv !== undefined) {
        expect(recvAdapter.getDisplayDescriptor(recv.id).mtaBrandId).assertEqual(-1)
      }
      resetRegistry()

      // MTA 接收：仓储补齐品牌后驱动设备卡品牌图标与徽标，并随会话保存
      let brandState = new ReceiverState()
      brandState.stage = ReceiverStage.REQUEST_RECEIVED
      brandState.peerBrandId = 30
      brandState.peerBrandName = 'Xiaomi'
      let brandRequest = new ReceiveRequest()
      brandRequest.senderName = 'MtaBranded'
      brandRequest.senderId = 'sender-brand'
      brandRequest.fileName = 'd.bin'
      brandRequest.totalSize = 10
      brandState.receiveRequest = brandRequest
      handleMtaReceiveState(brandState)
      let brandSession = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(brandSession !== undefined).assertTrue()
      if (brandSession !== undefined) {
        expect(brandSession.peer.mtaBrandId).assertEqual(30)
        expect(brandSession.peer.badges.length).assertEqual(1)
      }
      let brandAdapter = getAdapter(MTA_RECEIVE_KEY)
      if (brandAdapter !== undefined && brandSession !== undefined) {
        expect(brandAdapter.getDisplayDescriptor(brandSession.id).mtaBrandId).assertEqual(30)
      }
      resetRegistry()

      // MTA 接收：已连接标识为空时回退接收请求携带的发送方 ID
      let fallbackState = new ReceiverState()
      fallbackState.stage = ReceiverStage.REQUEST_RECEIVED
      let fallbackRequest = new ReceiveRequest()
      fallbackRequest.senderName = 'MtaSender2'
      fallbackRequest.senderId = 'sender-fallback'
      fallbackRequest.fileName = 'b.bin'
      fallbackRequest.totalSize = 50
      fallbackState.receiveRequest = fallbackRequest
      handleMtaReceiveState(fallbackState)
      let fallback = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(fallback !== undefined).assertTrue()
      if (fallback !== undefined) {
        expect(fallback.peer.fingerprint).assertEqual('sender-fallback')
      }
      resetRegistry()

      // MTA 接收：发送端 ID 缺失时回退已连接 GATT 的对端标识（会轮换的 BLE 地址）
      let addrState = new ReceiverState()
      addrState.stage = ReceiverStage.REQUEST_RECEIVED
      addrState.connectedPeerId = 'AA:BB:CC:DD:EE:01'
      let addrRequest = new ReceiveRequest()
      addrRequest.senderName = 'MtaSender3'
      addrRequest.fileName = 'c.bin'
      addrRequest.totalSize = 10
      addrState.receiveRequest = addrRequest
      handleMtaReceiveState(addrState)
      let addrSession = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(addrSession !== undefined).assertTrue()
      if (addrSession !== undefined) {
        expect(addrSession.peer.fingerprint).assertEqual('AA:BB:CC:DD:EE:01')
      }
      resetRegistry()
    })

    it('resend_sameDevice_localSend_replacesTerminal_andKeepsHistory', 0, () => {
      resetRegistry()
      // 显式清空历史，排除其它套件残留，使「被取代的历史仍可查」断言可确定
      clearSessionHistory()
      let files: Array<SendFileItem> = [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: 'text/plain',
          size: 10
        }
      ]
      // 第一次发送并成功（暂存列表保持不变）
      createSendSession('s1', '10.0.0.1', 'Peer', files)
      // 局域网发送创建时协议会话 ID 尚不可知：该字段为空，不承载内部业务编号，故按协议键定位会话
      let firstList = querySessions({ protocolKey: 'localsend-send' })
      expect(firstList.length).assertEqual(1)
      if (firstList.length > 0) {
        expect(firstList[0].protocolSessionId).assertEqual('')
      }
      let firstId: string = firstList.length > 0 ? firstList[0].id : ''
      finishLocalSend(firstId, true)
      expect(getHistory().length > 0).assertTrue()
      // 再次向同一设备发送：新会话创建之前取代该对端上一条已终态可见条目
      createSendSession('s2', '10.0.0.1', 'Peer', files)
      let secondList = querySessions({ protocolKey: 'localsend-send' })
      expect(secondList.length).assertEqual(1)
      let secondId: string = secondList.length > 0 ? secondList[0].id : ''
      // 每次发送各成一条会话：标识唯一、互不覆盖
      expect(secondId === firstId).assertFalse()
      // 上一条已终态条目被移除，本次会话仍在
      expect(getSession(firstId) === undefined).assertTrue()
      expect(getSession(secondId) !== undefined).assertTrue()
      // 被取代的历史记录仍可查（移除的是可见条目，不是传输记录）
      let entries = getHistory()
      let kept: boolean = false
      for (let i = 0; i < entries.length; i++) {
        if (entries[i].sessionId === firstId) {
          kept = true
        }
      }
      expect(kept).assertTrue()
      resetRegistry()
      clearSessionHistory()
    })

    it('mtaReceive_partialFailureKeepsCommittedFiles', 0, () => {
      resetRegistry()
      clearSessionHistory()
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.senderName = 'MtaPartial'
      request.fileName = 'a.txt'
      request.fileCount = 2
      request.totalSize = 300
      state.receiveRequest = request
      handleMtaReceiveState(state)
      state.stage = ReceiverStage.DOWNLOADING
      handleMtaReceiveState(state)

      // Rust 逐条目提交了首个文件后失败：保留已提交文件，任务按部分完成收尾
      let first = new ReceivedFileEntry()
      first.name = 'a.txt'
      first.size = 100
      first.fileType = 'text/plain'
      state.receivedFiles = [first]
      state.savedFiles = ['/storage/Download/com.example/a.txt']
      state.endedWithPartialFiles = true
      state.lastError = '下载中断'
      state.stage = ReceiverStage.FAILED
      handleMtaReceiveState(state)

      let found = findByProtocol('mta-receive', 'mta-receive-session')
      expect(found !== undefined).assertTrue()
      if (found !== undefined) {
        expect(found.stage).assertEqual(SessionStage.partiallyFailed)
        expect(found.errorCode).assertEqual('partial')
        expect(found.files.length).assertEqual(1)
        expect(found.files[0].fileName).assertEqual('a.txt')
        expect(found.files[0].path).assertEqual('/storage/Download/com.example/a.txt')
      }
      resetRegistry()
      clearSessionHistory()
    })

    it('resend_sameMtaPeer_replacesTerminalEntry', 0, () => {
      resetRegistry()
      // 互传发送：同一设备先后两次，第二次创建前按昵称取代上一条已终态条目
      let first = beginMtaSendSession('task-a', '同一设备', 'mobile', 'Model', 'Brand', [])
      finishMtaSendSession(first, MtaSendTerminal.success)
      let second = beginMtaSendSession('task-b', '同一设备', 'mobile', 'Model', 'Brand', [])
      expect(second === first).assertFalse()
      expect(getSession(first) === undefined).assertTrue()
      expect(getSession(second) !== undefined).assertTrue()
      resetRegistry()
    })

    it('mtaReceive_requestThenCompleted', 0, () => {
      resetRegistry()
      // 文本文件排在首位：协议主文件名取自该文本文件，整包声明总量大于文本文件自身大小
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.senderName = 'MtaSender'
      request.fileName = 'note.txt'
      request.fileCount = 2
      request.totalSize = 300
      state.receiveRequest = request
      handleMtaReceiveState(state)
      let found = findByProtocol('mta-receive', 'mta-receive-session')
      expect(found !== undefined).assertTrue()
      if (found !== undefined) {
        expect(found.stage).assertEqual(SessionStage.awaitingConfirmation)
        expect(found.peer.displayName).assertEqual('MtaSender')
        // 下载前仅占位：单条「主文件名…」，大小暂为整包声明总量；
        // 展示文件数取请求声明值，不按占位条目数
        expect(found.files.length).assertEqual(1)
        expect(found.files[0].fileName).assertEqual('note.txt…')
        expect(found.files[0].totalBytes).assertEqual(300)
        expect(displayFileCount(found)).assertEqual(2)
      }
      state.stage = ReceiverStage.DOWNLOADING
      state.progress.receivedBytes = 150
      handleMtaReceiveState(state)
      let downloading = findByProtocol('mta-receive', 'mta-receive-session')
      if (downloading !== undefined) {
        expect(downloading.stage).assertEqual(SessionStage.active)
        expect(downloading.bytesSent).assertEqual(150)
      }
      // 完成时携带真实写入逐文件元数据（名称/大小/真实类型）与逐文件路径，按下标一一对应：
      // 首位为文本文件（note.txt），其后为更大的图片文件（photo.jpg）
      let note = new ReceivedFileEntry()
      note.name = 'note.txt'
      note.size = 100
      note.fileType = 'text/plain'
      let photo = new ReceivedFileEntry()
      photo.name = 'photo.jpg'
      photo.size = 200
      photo.fileType = 'image/jpeg'
      state.receivedFiles = [note, photo]
      state.savedFiles = ['/storage/Download/com.example/note.txt',
        '/storage/Download/com.example/photo.jpg']
      state.stage = ReceiverStage.COMPLETED
      handleMtaReceiveState(state)
      let completed = findByProtocol('mta-receive', 'mta-receive-session')
      expect(completed !== undefined).assertTrue()
      if (completed !== undefined) {
        expect(completed.stage).assertEqual(SessionStage.succeeded)
        // 占位条目被真实逐文件清单整体替换：数量/名称/大小/路径与真实写入一致
        expect(completed.files.length).assertEqual(2)
        expect(completed.declaredFileCount).assertEqual(0)
        expect(displayFileCount(completed)).assertEqual(2)
        // 文本条目显示自身真实大小，不再是整包声明总量（否则会因超预览阈值而无法预览）
        expect(completed.files[0].fileName).assertEqual('note.txt')
        expect(completed.files[0].totalBytes).assertEqual(100)
        expect(completed.files[0].totalBytes === request.totalSize).assertFalse()
        expect(completed.files[0].path).assertEqual('/storage/Download/com.example/note.txt')
        // 大文件条目显示其自身大小
        expect(completed.files[1].fileName).assertEqual('photo.jpg')
        expect(completed.files[1].totalBytes).assertEqual(200)
        expect(completed.files[1].path).assertEqual('/storage/Download/com.example/photo.jpg')
        // 原占位条目（主文件名 note.txt…、无路径）不再残留
        let placeholderKept = false
        for (let i = 0; i < completed.files.length; i++) {
          if (completed.files[i].fileName === 'note.txt…') {
            placeholderKept = true
          }
        }
        expect(placeholderKept).assertFalse()
      }
      resetRegistry()
    })

    it('mtaReceive_disposeOldSession_keepsNewActiveSession', 0, () => {
      resetRegistry()
      // 会话 A：待确认
      let stateA = new ReceiverState()
      stateA.stage = ReceiverStage.REQUEST_RECEIVED
      let reqA = new ReceiveRequest()
      reqA.senderName = 'A'
      reqA.fileName = 'a.txt'
      reqA.fileCount = 1
      reqA.totalSize = 100
      stateA.receiveRequest = reqA
      handleMtaReceiveState(stateA)
      let a = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(a !== undefined).assertTrue()
      let aId: string = a !== undefined ? a.id : ''
      // A 完成，进入终态可见窗口
      stateA.stage = ReceiverStage.COMPLETED
      handleMtaReceiveState(stateA)
      // 会话 B：新请求到达并成为当前活跃
      let stateB = new ReceiverState()
      stateB.stage = ReceiverStage.REQUEST_RECEIVED
      let reqB = new ReceiveRequest()
      reqB.taskId = 'task-b'
      reqB.senderName = 'B'
      reqB.fileName = 'b.txt'
      reqB.fileCount = 1
      reqB.totalSize = 50
      stateB.receiveRequest = reqB
      handleMtaReceiveState(stateB)
      let b = findByProtocol(MTA_RECEIVE_KEY, 'task-b')
      expect(b !== undefined).assertTrue()
      // A 到期回收：不得误清 B 的活跃引用，否则 B 的状态信号被丢弃而永久停滞
      let adapter = getAdapter(MTA_RECEIVE_KEY)
      expect(adapter !== undefined).assertTrue()
      if (adapter !== undefined) {
        adapter.dispose(aId)
      }
      // B 的状态信号仍能推进（若引用被误清，此调用会直接 return）
      stateB.stage = ReceiverStage.DOWNLOADING
      stateB.progress.receivedBytes = 25
      handleMtaReceiveState(stateB)
      let bAfter = getSession(b !== undefined ? b.id : '')
      expect(bAfter !== undefined).assertTrue()
      if (bAfter !== undefined) {
        expect(bAfter.stage).assertEqual(SessionStage.active)
      }
      resetRegistry()
    })

    it('mtaReceive_completedBackfill_largeFileFirst_textAfter', 0, () => {
      resetRegistry()
      // 大文件排在首位：协议主文件名取自该大文件；文本文件在其后，仍须显示自身真实大小
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.senderName = 'MtaSender'
      request.fileName = 'photo.jpg'
      request.fileCount = 2
      request.totalSize = 300
      state.receiveRequest = request
      handleMtaReceiveState(state)
      let found = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(found !== undefined).assertTrue()
      if (found === undefined) {
        resetRegistry()
        return
      }
      state.stage = ReceiverStage.DOWNLOADING
      state.progress.receivedBytes = 150
      handleMtaReceiveState(state)

      let photo = new ReceivedFileEntry()
      photo.name = 'photo.jpg'
      photo.size = 200
      photo.fileType = 'image/jpeg'
      let note = new ReceivedFileEntry()
      note.name = 'note.txt'
      note.size = 100
      note.fileType = 'text/plain'
      state.receivedFiles = [photo, note]
      state.savedFiles = ['/storage/Download/com.example/photo.jpg',
        '/storage/Download/com.example/note.txt']
      state.stage = ReceiverStage.COMPLETED
      handleMtaReceiveState(state)

      let completed = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(completed !== undefined).assertTrue()
      if (completed !== undefined) {
        expect(completed.stage).assertEqual(SessionStage.succeeded)
        expect(completed.files.length).assertEqual(2)
        // 两条目的名称与大小均与真实写入一致（不回归）
        expect(completed.files[0].fileName).assertEqual('photo.jpg')
        expect(completed.files[0].totalBytes).assertEqual(200)
        expect(completed.files[0].path).assertEqual('/storage/Download/com.example/photo.jpg')
        expect(completed.files[1].fileName).assertEqual('note.txt')
        expect(completed.files[1].totalBytes).assertEqual(100)
        expect(completed.files[1].path).assertEqual('/storage/Download/com.example/note.txt')
      }
      resetRegistry()
    })

    it('mtaReceive_completedBackfill_keysDisjointAndUnique', 0, () => {
      // 循环键 = fileId + '#' + occurrence；完成回填后占位键与任何真实条目键不得相等，同会话内键唯一
      resetRegistry()
      // 多文件：占位阶段为单条占位条目，回填后为多条真实条目
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.senderName = 'MtaSender'
      request.fileName = 'a.bin'
      request.fileCount = 2
      request.totalSize = 300
      state.receiveRequest = request
      handleMtaReceiveState(state)
      let found = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(found !== undefined).assertTrue()
      if (found === undefined) {
        resetRegistry()
        return
      }
      expect(found.files.length).assertEqual(1)
      let placeholderKey: string = found.files[0].fileId + '#' + found.files[0].occurrence

      let a = new ReceivedFileEntry()
      a.name = 'a.bin'
      a.size = 120
      a.fileType = 'application/octet-stream'
      let b = new ReceivedFileEntry()
      b.name = 'b.bin'
      b.size = 180
      b.fileType = 'application/octet-stream'
      state.receivedFiles = [a, b]
      state.savedFiles = ['/d/a.bin', '/d/b.bin']
      state.stage = ReceiverStage.COMPLETED
      handleMtaReceiveState(state)

      let completed = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(completed !== undefined).assertTrue()
      if (completed !== undefined) {
        let keys: Array<string> = []
        for (let i = 0; i < completed.files.length; i++) {
          let key: string = completed.files[i].fileId + '#' + completed.files[i].occurrence
          // 与占位键不相交：被替换的行必然重建
          expect(key === placeholderKey).assertFalse()
          keys.push(key)
        }
        // 同一会话内键唯一（两两不等）
        for (let i = 0; i < keys.length; i++) {
          for (let j = i + 1; j < keys.length; j++) {
            expect(keys[i] === keys[j]).assertFalse()
          }
        }
      }
      resetRegistry()

      // 单文件：占位条目与唯一真实条目的键同样必须不同
      let singleState = new ReceiverState()
      singleState.stage = ReceiverStage.REQUEST_RECEIVED
      let singleRequest = new ReceiveRequest()
      singleRequest.senderName = 'MtaSender'
      singleRequest.fileName = 'only.bin'
      singleRequest.totalSize = 50
      singleState.receiveRequest = singleRequest
      handleMtaReceiveState(singleState)
      let singleFound = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(singleFound !== undefined).assertTrue()
      if (singleFound !== undefined) {
        let singlePlaceholderKey: string =
          singleFound.files[0].fileId + '#' + singleFound.files[0].occurrence
        let only = new ReceivedFileEntry()
        only.name = 'only.bin'
        only.size = 50
        only.fileType = ''
        singleState.receivedFiles = [only]
        singleState.savedFiles = ['/d/only.bin']
        singleState.stage = ReceiverStage.COMPLETED
        handleMtaReceiveState(singleState)
        let singleCompleted = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
        expect(singleCompleted !== undefined).assertTrue()
        if (singleCompleted !== undefined) {
          expect(singleCompleted.files.length).assertEqual(1)
          let key: string =
            singleCompleted.files[0].fileId + '#' + singleCompleted.files[0].occurrence
          expect(key === singlePlaceholderKey).assertFalse()
        }
      }
      resetRegistry()
    })

    it('mtaReceive_completedBackfill_archivesRealFileListWithPaths', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.taskId = 'mta-task-archive'
      request.senderName = 'MtaSender'
      request.fileName = 'main.bin'
      request.fileCount = 2
      request.totalSize = 300
      state.receiveRequest = request
      handleMtaReceiveState(state)
      let found = findByProtocol(MTA_RECEIVE_KEY, 'mta-task-archive')
      expect(found !== undefined).assertTrue()
      if (found === undefined) {
        resetRegistry()
        resetSessionHistoryCache()
        return
      }
      // 完成时填充真实写入逐文件元数据与路径（一个条目类型留空以覆盖按扩展名回退）
      let a = new ReceivedFileEntry()
      a.name = 'a.bin'
      a.size = 120
      a.fileType = 'application/octet-stream'
      let b = new ReceivedFileEntry()
      b.name = 'b.bin'
      b.size = 180
      b.fileType = ''
      state.receivedFiles = [a, b]
      state.savedFiles = ['/d/a.bin', '/d/b.bin']
      state.stage = ReceiverStage.COMPLETED
      handleMtaReceiveState(state)

      // 归档透传：历史条目 fileCount 等于真实文件数，逐文件条目名称/类型/路径与完成时一致
      let entries = getHistory()
      let matched = false
      for (let i = 0; i < entries.length; i++) {
        if (entries[i].sessionId === found.id) {
          matched = true
          expect(entries[i].fileCount).assertEqual(2)
          expect(entries[i].files.length).assertEqual(2)
          // 逐文件名称与大小与完成时逐条一致（终态可见期与历史态同规则）
          expect(entries[i].files[0].fileName).assertEqual('a.bin')
          expect(entries[i].files[0].size).assertEqual(120)
          expect(entries[i].files[0].fileType).assertEqual('application/octet-stream')
          expect(entries[i].files[0].path).assertEqual('/d/a.bin')
          expect(entries[i].files[1].fileName).assertEqual('b.bin')
          expect(entries[i].files[1].size).assertEqual(180)
          // 类型留空时按文件名扩展名回退解析
          expect(entries[i].files[1].fileType).assertEqual('application/octet-stream')
          expect(entries[i].files[1].path).assertEqual('/d/b.bin')
        }
      }
      expect(matched).assertTrue()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('webDownload_batchCreatesOneTask', 0, () => {
      resetRegistry()
      let id = beginWebDownloadBatch('batch-1', '192.168.1.50', [{
        fileId: 'f1',
        fileName: 'report.pdf',
        fileType: 'application/pdf',
        totalBytes: 100
      }, {
        fileId: 'f2',
        fileName: 'photo.jpg',
        fileType: 'image/jpeg',
        totalBytes: 200
      }])
      let s = getSession(id)
      expect(s !== undefined).assertTrue()
      if (s !== undefined) {
        expect(s.stage).assertEqual(SessionStage.active)
        expect(s.dataFlow).assertEqual(SessionDataFlow.outbound)
        expect(s.initiatedBy).assertEqual(SessionInitiator.remote)
        expect(s.files.length).assertEqual(2)
      }
      // 同 batchId 幂等复用，不重复建任务
      let again = beginWebDownloadBatch('batch-1', '192.168.1.50', [])
      expect(again).assertEqual(id)
      handleWebDownloadProgress('batch-1', 'f1', 100, 100)
      handleWebDownloadFileDone('batch-1', 'f1', 100)
      handleWebDownloadEnded('batch-1', 'succeeded')
      let done = getSession(id)
      if (done !== undefined) {
        expect(done.stage).assertEqual(SessionStage.succeeded)
      }
      resetRegistry()
    })

    it('webDownload_probeSuccessThenRetryMergesRecords', 0, () => {
      resetRegistry()
      clearSessionHistory()
      resetSessionHistoryCache()
      let first = beginWebDownloadBatch('batch-merge', '192.168.1.60', [{
        fileId: 'f1',
        fileName: 'tiny.txt',
        fileType: 'text/plain',
        totalBytes: 10
      }])
      // 小 ZIP 的探测请求会读完整个响应，先按成功收尾
      handleWebDownloadEnded('batch-merge', 'succeeded')
      expect(getHistory().some((entry) => entry.sessionId === first)).assertTrue()
      // 真正的下载再次请求同一批次：旧的探测任务/历史应被合并掉
      let second = beginWebDownloadBatch('batch-merge', '192.168.1.60', [{
        fileId: 'f1',
        fileName: 'tiny.txt',
        fileType: 'text/plain',
        totalBytes: 10
      }])
      expect(second === first).assertFalse()
      expect(getSession(first) === undefined).assertTrue()
      expect(getHistory().some((entry) => entry.sessionId === first)).assertFalse()
      handleWebDownloadEnded('batch-merge', 'succeeded')
      resetRegistry()
      clearSessionHistory()
      resetSessionHistoryCache()
    })

    it('webDownload_textPreviewOnlyForDeclaredTextMessage', 0, () => {
      resetRegistry()
      // 普通 .txt 分享：文件表不带 preview → 不按文本消息展示
      let fileId = beginWebDownloadBatch('batch-txt', '192.168.1.52', [{
        fileId: 'f1',
        fileName: 'note.txt',
        fileType: 'text/plain',
        totalBytes: 10
      }])
      let fileSession = getSession(fileId)
      expect(fileSession !== undefined).assertTrue()
      if (fileSession !== undefined) {
        expect(fileSession.textMessage).assertFalse()
      }
      let adapter = getAdapter(WEB_DOWNLOAD_KEY)
      expect(adapter !== undefined).assertTrue()
      if (adapter !== undefined) {
        let display = adapter.getDisplayDescriptor(fileId)
        expect(display.supportsTextPreview).assertFalse()
      }
      resetRegistry()

      // 手输文本消息：文件表携带 preview → 保留文本消息语义
      let textId = beginWebDownloadBatch('batch-text', '192.168.1.53', [{
        fileId: 'f1',
        fileName: 'text_1.txt',
        fileType: 'text/plain',
        totalBytes: 5,
        path: '/storage/text_send/text_1.txt'
      }], '你好')
      let textSession = getSession(textId)
      expect(textSession !== undefined).assertTrue()
      if (textSession !== undefined) {
        expect(textSession.textMessage).assertTrue()
      }
      if (adapter !== undefined) {
        let display = adapter.getDisplayDescriptor(textId)
        expect(display.supportsTextPreview).assertTrue()
        expect(display.textPreview).assertEqual('你好')
      }
      // 批次结束归档：分享源路径随描述符写入历史（详情页可读取正文）
      handleWebDownloadEnded('batch-text', 'succeeded')
      expect(historyPathOf(textId)).assertEqual('/storage/text_send/text_1.txt')
      resetRegistry()
    })

    it('webDownload_partialFailureMapsPartiallyFailed', 0, () => {
      resetRegistry()
      let id = beginWebDownloadBatch('batch-2', '192.168.1.51', [{
        fileId: 'f1',
        fileName: 'a.bin',
        fileType: 'application/octet-stream',
        totalBytes: 10
      }, {
        fileId: 'f2',
        fileName: 'b.bin',
        fileType: 'application/octet-stream',
        totalBytes: 10
      }])
      handleWebDownloadProgress('batch-2', 'f1', 10, 10)
      handleWebDownloadFileDone('batch-2', 'f1', 10)
      handleWebDownloadEnded('batch-2', 'failed', '网络中断')
      let failed = getSession(id)
      if (failed !== undefined) {
        expect(failed.stage).assertEqual(SessionStage.partiallyFailed)
        expect(failed.errorCode).assertEqual('partial')
      }
      resetRegistry()
    })

    it('mtaReceive_pendingTimeoutThresholdAndTerminal', 0, () => {
      resetRegistry()
      // 待确认超时必须严格大于对端接受窗口（35 秒），避免抢在对端仍等待时误终结
      expect(MTA_PEER_ACCEPT_WINDOW_MS).assertEqual(35000)
      expect(MTA_PENDING_TIMEOUT_MS > MTA_PEER_ACCEPT_WINDOW_MS).assertTrue()

      let rejected = false
      setMtaReceiveInvokers(
        (): void => {
        },
        (): void => {
          rejected = true;
        },
        (): void => {
        },
        (): void => {
        },
        (): Array<MediaFileInfo> => []
      )

      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.senderName = 'MtaSender'
      request.fileName = 'a.bin'
      request.totalSize = 100
      state.receiveRequest = request
      handleMtaReceiveState(state)

      let pending = findByProtocol('mta-receive', 'mta-receive-session')
      expect(pending !== undefined).assertTrue()
      if (pending !== undefined) {
        expect(pending.stage).assertEqual(SessionStage.awaitingConfirmation)
        // 超时终结：按已取消终结统一会话，并复用拒绝入口释放接收侧资源
        expirePendingConfirm(pending.id)
        let expired = getSession(pending.id)
        expect(expired !== undefined).assertTrue()
        if (expired !== undefined) {
          expect(expired.stage).assertEqual(SessionStage.cancelled)
        }
        expect(rejected).assertTrue()
      }
      resetRegistry()
    })

    it('mtaSend_waitingPeerConfirmWindowAndNonTerminal', 0, () => {
      // 等待对端开始接收窗口契约不变：仍为 35000ms，且接收侧待确认超时严格大于该窗口
      expect(MTA_PEER_ACCEPT_WINDOW_MS).assertEqual(35000)
      expect(MTA_PENDING_TIMEOUT_MS > MTA_PEER_ACCEPT_WINDOW_MS).assertTrue()

      // 等待确认阶段属非终态：有活跃会话时推进（不终结）
      let advance = decideMtaSendEvent(1, 1, true, false, MtaSenderStage.WAITING_PEER_CONFIRM)
      expect(advance.terminal).assertFalse()
      expect(advance.decision).assertEqual(MtaSendEventDecision.advance)

      // 无活跃会话时创建会话并推进；终态事件才不会诞生会话
      let create = decideMtaSendEvent(1, 1, false, false, MtaSenderStage.WAITING_PEER_CONFIRM)
      expect(create.decision).assertEqual(MtaSendEventDecision.createAndAdvance)
      expect(create.decision !== MtaSendEventDecision.finish).assertTrue()
    })

    it('mtaSend_peerGroupAbandonDebounceDecision', 0, () => {
      // 防抖阈值：连续 2 次观测归零（约 1~2s）才判放弃
      let limit = MtaConstants.GROUP_CLIENT_ZERO_STREAK_LIMIT
      expect(limit).assertEqual(2)
      // 等待确认阶段：客户端数由 1 降为 0 → 累计 1 次，未达阈值不判放弃
      let first = decidePeerGroupAbandon(MtaSenderStage.WAITING_PEER_CONFIRM, 1, 0, 0)
      expect(first.zeroStreak).assertEqual(1)
      expect(first.abandoned).assertFalse()
      // 连续第二次观测归零 → 达到阈值判定放弃
      let second = decidePeerGroupAbandon(MtaSenderStage.WAITING_PEER_CONFIRM, 0, 0, first.zeroStreak)
      expect(second.zeroStreak).assertEqual(limit)
      expect(second.abandoned).assertTrue()
      // 群组信息不可得（-1）同样计入归零
      let unavailable = decidePeerGroupAbandon(MtaSenderStage.WAITING_PEER_CONFIRM, 1, -1, 0)
      expect(unavailable.zeroStreak).assertEqual(1)
      expect(unavailable.abandoned).assertFalse()
      // 非等待确认阶段不触发，且计数清零
      let other = decidePeerGroupAbandon(MtaSenderStage.TRANSFERRING, 1, 0, 1)
      expect(other.zeroStreak).assertEqual(0)
      expect(other.abandoned).assertFalse()
      // 客户端数回升 → 计数清零
      let back = decidePeerGroupAbandon(MtaSenderStage.WAITING_PEER_CONFIRM, 0, 1, 2)
      expect(back.zeroStreak).assertEqual(0)
      expect(back.abandoned).assertFalse()
    })

    it('mtaReceive_textAccept_noBehaviorChange', 0, () => {
      let acceptedDownload = 0
      let acceptedText = 0
      let rejected = 0
      setMtaReceiveInvokers(
        (): void => {
          acceptedDownload++
        },
        (): void => {
          rejected++
        },
        (): void => {
        },
        (): void => {
          acceptedText++
        },
        (): Array<MediaFileInfo> => []
      )

      // 「复制」路径：界面写剪贴板后触发接受；适配器只做接受收尾（不进入下载流程）
      resetRegistry()
      handleMtaReceiveState(textReceiveState('MtaSender', '你好'))
      let copyId = findByProtocol('mta-receive', 'mta-receive-session')
      expect(copyId !== undefined).assertTrue()
      let adapter = getAdapter(MTA_RECEIVE_KEY)
      expect(adapter !== undefined).assertTrue()
      if (copyId !== undefined && adapter !== undefined) {
        // 展示描述符携带文本内容：接受但不复制，剪贴板由界面独立写入
        let display = adapter.getDisplayDescriptor(copyId.id)
        expect(display.supportsTextPreview).assertTrue()
        expect(display.textPreview).assertEqual('你好')
        confirmSession(copyId.id)
        expect(acceptedText).assertEqual(1)
        expect(acceptedDownload).assertEqual(0)
        // 写入完成通知到达前保持进行中：路径尚未归档，不提前终结（否则历史条目缺路径）
        let copying = getSession(copyId.id)
        if (copying !== undefined) {
          expect(copying.stage).assertEqual(SessionStage.active)
        }
        // 写入完成通知回填真实路径后，按成功收尾
        notifyMtaTextSaved('/storage/recv/text_recv/sharedText.txt')
        let copied = getSession(copyId.id)
        if (copied !== undefined) {
          expect(copied.stage).assertEqual(SessionStage.succeeded)
        }
      }

      // 「关闭」路径：不写剪贴板、直接触发接受；终态与「复制」路径一致
      resetRegistry()
      handleMtaReceiveState(textReceiveState('MtaSender', '再见'))
      let closeId = findByProtocol('mta-receive', 'mta-receive-session')
      expect(closeId !== undefined).assertTrue()
      if (closeId !== undefined && adapter !== undefined) {
        confirmSession(closeId.id)
        expect(acceptedText).assertEqual(2)
        notifyMtaTextSaved('/storage/recv/text_recv/sharedText (1).txt')
        let closed = getSession(closeId.id)
        if (closed !== undefined) {
          expect(closed.stage).assertEqual(SessionStage.succeeded)
        }
      }

      // 拒绝路径不受命名统一影响：不触发接受入口
      resetRegistry()
      handleMtaReceiveState(textReceiveState('MtaSender', '拒绝'))
      let rejectId = findByProtocol('mta-receive', 'mta-receive-session')
      expect(rejectId !== undefined).assertTrue()
      if (rejectId !== undefined && adapter !== undefined) {
        adapter.decline(rejectId.id)
        expect(rejected).assertEqual(1)
        expect(acceptedText).assertEqual(2)
        let pending = getSession(rejectId.id)
        if (pending !== undefined) {
          expect(pending.stage).assertEqual(SessionStage.awaitingConfirmation)
        }
      }
      resetRegistry()
    })

    it('protocolSessionId_semanticsAcrossProtocols', 0, () => {
      resetRegistry()

      // 局域网发送：创建时协议标识尚不可知 → 为空；应用内部业务编号不得出现在该字段
      let businessId = 'multi_1790000000000_1'
      let sendId = beginLocalSendSession(businessId, device(), [
        {
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: '',
          size: 10
        }
      ])
      let sendSession = getSession(sendId)
      expect(sendSession !== undefined ? sendSession.protocolSessionId : 'x').assertEqual('')
      expect(sendSession !== undefined && sendSession.protocolSessionId !== businessId).assertTrue()

      // 互传接收：使用请求携带的协议任务标识
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.taskId = 'mta-task-7'
      request.senderName = 'MtaSender'
      request.fileName = 'a.bin'
      request.totalSize = 10
      state.receiveRequest = request
      handleMtaReceiveState(state)
      expect(findByProtocol('mta-receive', 'mta-task-7') !== undefined).assertTrue()
      resetRegistry()

      // 互传接收：请求未携带任务标识 → 回退既有常量
      let noTaskState = new ReceiverState()
      noTaskState.stage = ReceiverStage.REQUEST_RECEIVED
      let noTaskRequest = new ReceiveRequest()
      noTaskRequest.senderName = 'MtaSender'
      noTaskRequest.fileName = 'a.bin'
      noTaskRequest.totalSize = 10
      noTaskState.receiveRequest = noTaskRequest
      handleMtaReceiveState(noTaskState)
      expect(findByProtocol('mta-receive', 'mta-receive-session') !== undefined).assertTrue()
      resetRegistry()

      // 网页下载：batchId 即协议会话标识
      let webId = beginWebDownloadBatch('batch-7', '192.168.1.60', [{
        fileId: 'f1',
        fileName: 'a.bin',
        fileType: 'application/octet-stream',
        totalBytes: 10
      }])
      let web = getSession(webId)
      expect(web !== undefined ? web.protocolSessionId : 'x').assertEqual('batch-7')

      resetRegistry()
    })

    it('textAsFile_renameRule_pathPassthrough_andTextPredicate', 0, () => {
      // 文本类判定的单一事实源（SSOT，Single Source of Truth）：MIME 或扩展名
      expect(isTextFile('text/plain', 'a.bin')).assertTrue()
      expect(isTextFile('', 'note.txt')).assertTrue()
      expect(isTextFile('application/octet-stream', 'a.bin')).assertFalse()

      let ctx = getTestAppContext()
      if (ctx === undefined) {
        expect(true).assertTrue()
        return
      }
      // 重名规则（文本与普通文件同一规则）：同名自动加序号、不覆盖
      let dir = ctx.cacheDir + '/adapters_text_test'
      try {
        fs.mkdirSync(dir, true)
      } catch (_e) {
      }
      let p = dir + '/sharedText.txt'
      let file = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY)
      fs.closeSync(file)
      expect(uniquePath(dir, 'sharedText.txt')).assertEqual('sharedText (1).txt')
      expect(uniquePath(dir, 'other.txt')).assertEqual('other.txt')

      // 局域网发送会话描述符携带发送条目路径（含文本条目）
      resetRegistry()
      let id = beginLocalSendSession('single_path', device(), [
        {
          fileId: 'f1',
          filePath: p,
          fileName: 'sharedText.txt',
          fileType: 'text/plain',
          size: 0
        }
      ])
      let s = getSession(id)
      expect(s !== undefined).assertTrue()
      if (s !== undefined) {
        expect(s.files[0].path).assertEqual(p)
      }
      // 运行期写入/更新会话文件路径
      expect(updateSessionFilePath(id, 'f1', dir + '/sharedText (1).txt')).assertTrue()
      let updated = getSession(id)
      if (updated !== undefined) {
        expect(updated.files[0].path).assertEqual(dir + '/sharedText (1).txt')
      }
      // 会话不存在/文件标识未命中：空操作
      expect(updateSessionFilePath('no-such', 'f1', p)).assertFalse()
      expect(updateSessionFilePath(id, 'no-file', p)).assertFalse()
      try {
        fs.unlinkSync(p)
      } catch (_e) {
      }
      resetRegistry()
    })

    it('localSend_originalPathBindsSessionDetailToGalleryUri', 0, () => {
      resetRegistry()
      // 动态照片的 filePath 为缓存生成文件：会话详情优先绑定预处理前的原始定位
      let id = beginLocalSendSession('single_original', device(), [{
        fileId: 'live-1',
        filePath: '/data/storage/el2/base/cache/live_photo_send/live_1/out.jpg',
        fileName: 'out.jpg',
        fileType: 'image/jpeg',
        size: 100,
        originalPath: 'file://media/Photo/111/IMG_0001/IMG_0001.jpg'
      }])
      let session = getSession(id)
      expect(session !== undefined).assertTrue()
      if (session !== undefined) {
        expect(session.files[0].path).assertEqual('file://media/Photo/111/IMG_0001/IMG_0001.jpg')
      }
      resetRegistry()
    })

    it('mtaReceiveText_pathBackfill_liveThenHistory_andTerminalNoOp', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      // 互传接收文本请求到达：创建待确认会话，文本占位条目的文件标识为 mta-main
      handleMtaReceiveState(textReceiveState('MtaSender', '你好世界'))
      let found = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(found !== undefined).assertTrue()
      if (found === undefined) {
        resetRegistry()
        return
      }
      // 初始无路径（协议标识与持久化均未就绪）
      expect(found.files[0].path).assertEqual('')

      // 写入路径由接收服务上抛 → 适配器回填：会话文件条目带有该路径（实时态可预览）
      let savedPath = '/storage/Download/com.example/sharedText.txt'
      notifyMtaTextSaved(savedPath)
      let live = getSession(found.id)
      expect(live !== undefined ? live.files[0].path : 'x').assertEqual(savedPath)

      // 终结归档：历史逐文件条目透传同一路径（历史态同样可按路径预览）
      finish(found.id, SessionStage.succeeded)
      let entries = getHistory()
      let matched = false
      for (let i = 0; i < entries.length; i++) {
        if (entries[i].sessionId === found.id) {
          matched = true
          expect(entries[i].files[0].path).assertEqual(savedPath)
        }
      }
      expect(matched).assertTrue()

      // 会话已终态：回填为 no-op（不覆盖、不抛异常）
      expect(updateSessionFilePath(found.id, 'mta-main', '/other/path.txt')).assertFalse()
      notifyMtaTextSaved('/other/path.txt')
      let after = getSession(found.id)
      expect(after !== undefined ? after.files[0].path : 'x').assertEqual(savedPath)

      resetRegistry()
      resetSessionHistoryCache()
    })

    it('mtaReceiveText_acceptThenSaved_pathArchived', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      setMtaReceiveInvokers(
        (): void => {
        },
        (): void => {
        },
        (): void => {
        },
        (): void => {
        },
        (): Array<MediaFileInfo> => []
      )
      handleMtaReceiveState(textReceiveState('MtaSender', '落盘后归档'))
      let session = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(session !== undefined).assertTrue()
      if (session === undefined) {
        resetRegistry()
        resetSessionHistoryCache()
        return
      }
      // 走统一确认入口（与界面一致）：注册表先把阶段推进到进行中，再触发适配器接受文本
      confirmSession(session.id)
      // 接受后先持久化：通知到达前会话保持进行中，避免在真实路径可得前先行归档
      let activeSession = getSession(session.id)
      expect(activeSession !== undefined ? activeSession.stage : SessionStage.failed)
        .assertEqual(SessionStage.active)

      // 写入完成通知：回填真实路径后按成功收尾，历史条目同样携带该路径（详情页可读取内容）
      let savedPath = '/storage/recv/text_recv/sharedText.txt'
      notifyMtaTextSaved(savedPath)
      let done = getSession(session.id)
      expect(done !== undefined ? done.stage : SessionStage.failed).assertEqual(SessionStage.succeeded)
      expect(done !== undefined ? done.files[0].path : '').assertEqual(savedPath)
      let entries = getHistory()
      let matched = false
      for (let i = 0; i < entries.length; i++) {
        if (entries[i].sessionId === session.id) {
          matched = true
          expect(entries[i].files[0].path).assertEqual(savedPath)
        }
      }
      expect(matched).assertTrue()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('mtaReceive_resetSnapshot_noGhostConfirm', 0, () => {
      resetRegistry()
      setMtaReceiveInvokers(
        (): void => {
        },
        (): void => {
        },
        (): void => {
        },
        (): void => {
        },
        (): Array<MediaFileInfo> => []
      )
      handleMtaReceiveState(textReceiveState('MtaSender', '复位快照'))
      let found = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(found !== undefined).assertTrue()
      if (found === undefined) {
        resetRegistry()
        return
      }
      confirmSession(found.id)
      notifyMtaTextSaved('/storage/text_recv/sharedText.txt')
      let beforeReset: number = querySessions({ protocolKey: MTA_RECEIVE_KEY }).length
      // 文本收尾复位：receiveRequest 已清空、阶段仍停留在 REQUEST_RECEIVED（服务真实通知顺序）
      let resetState = new ReceiverState()
      resetState.stage = ReceiverStage.REQUEST_RECEIVED
      handleMtaReceiveState(resetState)
      let afterReset: number = querySessions({ protocolKey: MTA_RECEIVE_KEY }).length
      expect(afterReset).assertEqual(beforeReset)
      resetRegistry()
    })

    it('mtaReceive_serviceReset_finishesPending', 0, () => {
      resetRegistry()
      handleMtaReceiveState(textReceiveState('MtaSender', '等待确认'))
      let found = findByProtocol(MTA_RECEIVE_KEY, 'mta-receive-session')
      expect(found !== undefined).assertTrue()
      if (found === undefined) {
        resetRegistry()
        return
      }
      // 服务决策超时/停止后回到 SERVICE_RUNNING：待确认会话已不可能被接受，应立即按已取消收尾
      let resetState = new ReceiverState()
      resetState.stage = ReceiverStage.SERVICE_RUNNING
      handleMtaReceiveState(resetState)
      let done = getSession(found.id)
      expect(done !== undefined ? done.stage : SessionStage.active).assertEqual(SessionStage.cancelled)
      resetRegistry()
    })

    it('mtaReceive_thumbnailFastPath_createdWithPreview', 0, () => {
      resetRegistry()
      // 快路径：预取在预算内完成，待确认状态创建时即携带非空缩略图路径，
      // 会话对端预览图应在创建时即为该路径（不依赖后续回填）
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.taskId = 'task-thumb-fast'
      request.senderName = 'MtaSender'
      request.fileName = 'photo.jpg'
      request.fileCount = 1
      request.totalSize = 200
      state.receiveRequest = request
      state.requestThumbnailPath = '/cache/thumb-fast.jpg'
      handleMtaReceiveState(state)
      let created = findByProtocol(MTA_RECEIVE_KEY, 'task-thumb-fast')
      expect(created !== undefined).assertTrue()
      if (created !== undefined) {
        expect(created.stage).assertEqual(SessionStage.awaitingConfirmation)
        expect(created.peer.previewImagePath).assertEqual('/cache/thumb-fast.jpg')
      }
      resetRegistry()
    })

    it('mtaReceive_thumbnailSlowPath_backfilled', 0, () => {
      resetRegistry()
      // 慢路径：预取超出预算，创建时无预览；后台取回后以带非空缩略图路径的状态快照回填
      let state = new ReceiverState()
      state.stage = ReceiverStage.REQUEST_RECEIVED
      let request = new ReceiveRequest()
      request.taskId = 'task-thumb-slow'
      request.senderName = 'MtaSender'
      request.fileName = 'photo.jpg'
      request.fileCount = 1
      request.totalSize = 200
      state.receiveRequest = request
      handleMtaReceiveState(state)
      let created = findByProtocol(MTA_RECEIVE_KEY, 'task-thumb-slow')
      expect(created !== undefined).assertTrue()
      if (created === undefined) {
        resetRegistry()
        return
      }
      // 创建时无预览（对端未提供或预取尚未完成）
      expect(created.peer.previewImagePath === undefined ||
        created.peer.previewImagePath === '').assertTrue()
      // 后台拉取完成：后续状态快照携带非空缩略图路径 → 回填会话对端预览图
      let backfill = state.snapshot()
      backfill.requestThumbnailPath = '/cache/thumb-slow.jpg'
      handleMtaReceiveState(backfill)
      let after = getSession(created.id)
      expect(after !== undefined).assertTrue()
      if (after !== undefined) {
        expect(after.peer.previewImagePath).assertEqual('/cache/thumb-slow.jpg')
      }
      resetRegistry()
    })

    it('web_upload_textPreview_availableBeforeDone', 0, () => {
      resetRegistry()
      let id = beginWebUploadBurst('web-text-1', false, [{
        fileId: 'f0',
        fileName: 'message.txt',
        fileType: 'text/plain',
        totalBytes: 5
      }], '10.0.0.12', 'hello')
      let adapter = getAdapter(WEB_UPLOAD_KEY)
      expect(adapter !== undefined).assertTrue()
      if (adapter !== undefined) {
        let display = adapter.getDisplayDescriptor(id)
        expect(display.supportsTextPreview).assertTrue()
        expect(display.textPreview).assertEqual('hello')
      }
      // 写入完成不能丢弃文本消息标记：接收历史归档仍据此区分文本消息与 .txt 文件
      handleWebUploadProgress('web-text-1', 'f0', 5, 5)
      handleWebUploadDone('web-text-1', 'f0', '/storage/text_recv/message.txt')
      expect(isWebUploadTextMessage(id)).assertTrue()
      if (adapter !== undefined) {
        let after = adapter.getDisplayDescriptor(id)
        expect(after.supportsTextPreview).assertTrue()
        expect(after.textPreview).assertEqual('hello')
      }
      // 写入完成先回填路径再终结：归档条目携带路径，历史态详情页可读取正文
      expect(historyPathOf(id)).assertEqual('/storage/text_recv/message.txt')
      resetRegistry()
    })

    it('web_upload_txtFile_isNotTextMessage', 0, () => {
      resetRegistry()
      // 用户从文件选择器上传的单个 .txt：没有浏览器声明的 preview，
      // 即使文件名恰好为 message.txt 也不能按文本消息展示。
      let id = beginWebUploadBurst('web-txt-1', false, [{
        fileId: 'f0',
        fileName: 'note.txt',
        fileType: 'text/plain',
        totalBytes: 6
      }], '10.0.0.12')
      handleWebUploadProgress('web-txt-1', 'f0', 6, 6)
      handleWebUploadDone('web-txt-1', 'f0', '/storage/Download/note.txt')
      let adapter = getAdapter(WEB_UPLOAD_KEY)
      expect(adapter !== undefined).assertTrue()
      if (adapter !== undefined) {
        let display = adapter.getDisplayDescriptor(id)
        expect(display.supportsTextPreview).assertFalse()
        expect(display.textPreview === undefined || display.textPreview === '').assertTrue()
      }
      let session = getSession(id)
      expect(session !== undefined).assertTrue()
      if (session !== undefined) {
        expect(session.textMessage).assertFalse()
      }
      expect(isWebUploadTextMessage(id)).assertFalse()
      resetRegistry()
    })

    it('web_upload_galleryMedia_afterDone', 0, () => {
      resetRegistry()
      let id = beginWebUploadBurst('web-photo-1', false, [{
        fileId: 'f0',
        fileName: 'photo.jpg',
        fileType: 'image/jpeg',
        totalBytes: 10
      }], '10.0.0.12')
      handleWebUploadProgress('web-photo-1', 'f0', 10, 10)
      handleWebUploadDone('web-photo-1', 'f0', '/storage/Download/photo.jpg')
      let adapter = getAdapter(WEB_UPLOAD_KEY)
      expect(adapter !== undefined).assertTrue()
      if (adapter !== undefined) {
        let gallery = adapter.getGalleryMediaFiles
        expect(gallery !== undefined).assertTrue()
        if (gallery !== undefined) {
          let media: Array<MediaFileInfo> = gallery(id)
          expect(media.length).assertEqual(1)
          expect(media[0].filePath).assertEqual('/storage/Download/photo.jpg')
          expect(media[0].isImage).assertTrue()
        }
      }
      // 声明清单全部写入完成即成功，不再等待静默窗口
      let session = getSession(id)
      expect(session !== undefined).assertTrue()
      if (session !== undefined) {
        expect(session.stage).assertEqual(SessionStage.succeeded)
      }
      resetRegistry()
    })

    it('web_upload_finishesWhenAllDeclaredFilesDone', 0, () => {
      resetRegistry()
      let id = beginWebUploadBurst('web-batch-1', false, [
        {
          fileId: 'f0',
          fileName: 'a.jpg',
          fileType: 'image/jpeg',
          totalBytes: 4
        },
        {
          fileId: 'f1',
          fileName: 'b.txt',
          fileType: 'text/plain',
          totalBytes: 2
        }
      ], '10.0.0.12')
      handleWebUploadProgress('web-batch-1', 'f0', 4, 4)
      handleWebUploadDone('web-batch-1', 'f0', '/storage/Download/a.jpg')
      let mid = getSession(id)
      expect(mid !== undefined).assertTrue()
      if (mid !== undefined) {
        expect(mid.stage).assertEqual(SessionStage.active)
        // 单文件完成事件应同步推进统一会话文件阶段（不依赖最终 100% 进度事件）
        expect(mid.files[0].stage).assertEqual(SessionFileStage.completed)
        expect(mid.files[0].bytesSent).assertEqual(4)
      }
      handleWebUploadProgress('web-batch-1', 'f1', 2, 2)
      handleWebUploadDone('web-batch-1', 'f1', '/storage/Download/b.txt')
      let done = getSession(id)
      expect(done !== undefined).assertTrue()
      if (done !== undefined) {
        expect(done.stage).assertEqual(SessionStage.succeeded)
      }
      resetRegistry()
    })

    it('web_upload_noPrematureSuccessWhenDeclaredFilesIncomplete', 0, async (done: Function) => {
      resetRegistry()
      // 单文件：100% 进度先到但 UploadDone 尚未到达，不得提前成功（旧静默窗口 3s 会误成功）。
      let singleId = beginWebUploadBurst('web-late-done-1', false, [{
        fileId: 'f0',
        fileName: 'single.bin',
        fileType: 'application/octet-stream',
        totalBytes: 5
      }], '10.0.0.12')
      handleWebUploadProgress('web-late-done-1', 'f0', 5, 5)
      // 多文件：f0 已完成但 f1 尚未开始/上报，不得按已知文件子集提前成功。
      let multiId = beginWebUploadBurst('web-multi-wait-1', false, [{
        fileId: 'f0',
        fileName: 'a.bin',
        fileType: 'application/octet-stream',
        totalBytes: 4
      }, {
        fileId: 'f1',
        fileName: 'b.bin',
        fileType: 'application/octet-stream',
        totalBytes: 6
      }], '10.0.0.12')
      handleWebUploadProgress('web-multi-wait-1', 'f0', 4, 4)
      handleWebUploadDone('web-multi-wait-1', 'f0', '/storage/Download/a.bin')
      let before = getSession(multiId)
      expect(before !== undefined).assertTrue()
      if (before !== undefined) {
        expect(before.files[0].stage).assertEqual(SessionFileStage.completed)
      }
      await new Promise<void>((resolve: (value: void) => void) => {
        setTimeout(() => {
          resolve()
        }, 3200)
      })
      let single = getSession(singleId)
      expect(single !== undefined).assertTrue()
      if (single !== undefined) {
        expect(single.stage).assertEqual(SessionStage.active)
      }
      let multi = getSession(multiId)
      expect(multi !== undefined).assertTrue()
      if (multi !== undefined) {
        expect(multi.stage).assertEqual(SessionStage.active)
        expect(multi.files[0].path).assertEqual('/storage/Download/a.bin')
      }
      // 迟到的 UploadDone 到达后，声明清单全部完成才成功收尾。
      handleWebUploadDone('web-late-done-1', 'f0', '/storage/Download/single.bin')
      let singleDone = getSession(singleId)
      expect(singleDone !== undefined).assertTrue()
      if (singleDone !== undefined) {
        expect(singleDone.stage).assertEqual(SessionStage.succeeded)
        expect(singleDone.files[0].path).assertEqual('/storage/Download/single.bin')
      }
      handleWebUploadDone('web-multi-wait-1', 'f1', '/storage/Download/b.bin')
      let multiDone = getSession(multiId)
      expect(multiDone !== undefined).assertTrue()
      if (multiDone !== undefined) {
        expect(multiDone.stage).assertEqual(SessionStage.succeeded)
      }
      resetRegistry()
      done()
    })

    it('web_upload_partialDoneWithoutFinalProgressMapsPartiallyFailed', 0, () => {
      resetRegistry()
      let id = beginWebUploadBurst('web-partial-no-progress-1', false, [{
        fileId: 'f0',
        fileName: 'a.bin',
        fileType: 'application/octet-stream',
        totalBytes: 10
      }, {
        fileId: 'f1',
        fileName: 'b.bin',
        fileType: 'application/octet-stream',
        totalBytes: 5
      }], '10.0.0.12')
      // 模拟大文件末尾进度事件被节流/丢弃：只有 UploadDone，没有 100% 进度事件。
      handleWebUploadDone('web-partial-no-progress-1', 'f0', '/storage/Download/a.bin')
      let mid = getSession(id)
      expect(mid !== undefined).assertTrue()
      if (mid !== undefined) {
        expect(mid.files[0].stage).assertEqual(SessionFileStage.completed)
        expect(mid.files[0].bytesSent).assertEqual(10)
      }
      // 服务端会话提前结束：应按已写入文件数判定为部分失败，而不是整单取消。
      handleWebUploadFinished('web-partial-no-progress-1')
      let done = getSession(id)
      expect(done !== undefined).assertTrue()
      if (done !== undefined) {
        expect(done.stage).assertEqual(SessionStage.partiallyFailed)
        expect(done.files[0].stage).assertEqual(SessionFileStage.completed)
        expect(done.files[0].path).assertEqual('/storage/Download/a.bin')
        expect(done.files[1].stage).assertEqual(SessionFileStage.failed)
      }
      resetRegistry()
    })

    it('web_upload_zeroByteFileDoneMarksCompletedAndSucceeds', 0, () => {
      resetRegistry()
      let id = beginWebUploadBurst('web-zero-file-1', false, [{
        fileId: 'f0',
        fileName: 'empty.bin',
        fileType: 'application/octet-stream',
        totalBytes: 0
      }], '10.0.0.12')
      handleWebUploadDone('web-zero-file-1', 'f0', '/storage/Download/empty.bin')
      let session = getSession(id)
      expect(session !== undefined).assertTrue()
      if (session !== undefined) {
        expect(session.stage).assertEqual(SessionStage.succeeded)
        expect(session.files[0].stage).assertEqual(SessionFileStage.completed)
        expect(session.files[0].path).assertEqual('/storage/Download/empty.bin')
      }
      resetRegistry()
    })

    it('web_upload_idleTimeoutNotifiesNativeAndTerminatesSession', 0, () => {
      resetRegistry()
      let expiredTokens: Array<string> = []
      let expiredReasons: Array<string> = []
      setWebUploadInvokers(
        (_token: string): void => {
        },
        (_token: string): void => {
        },
        (token: string, reason: string): void => {
          expiredTokens.push(token)
          expiredReasons.push(reason)
        }
      )
      // 待确认超时：取消并通知原生 expire。
      let pendingId = beginWebUploadBurst('web-timeout-pending-1', true, [{
        fileId: 'f0',
        fileName: 'a.bin',
        fileType: 'application/octet-stream',
        totalBytes: 3
      }], '10.0.0.12')
      handleWebUploadIdleTimeout('web-timeout-pending-1')
      let pending = getSession(pendingId)
      expect(pending !== undefined).assertTrue()
      if (pending !== undefined) {
        expect(pending.stage).assertEqual(SessionStage.cancelled)
        expect(pending.errorCode).assertEqual('pending_timeout')
      }
      // 已接受但对方未开始上传：取消并通知原生 expire。
      let notStartedId = beginWebUploadBurst('web-timeout-not-started-1', false, [{
        fileId: 'f0',
        fileName: 'a.bin',
        fileType: 'application/octet-stream',
        totalBytes: 3
      }], '10.0.0.12')
      handleWebUploadIdleTimeout('web-timeout-not-started-1')
      let notStarted = getSession(notStartedId)
      expect(notStarted !== undefined).assertTrue()
      if (notStarted !== undefined) {
        expect(notStarted.stage).assertEqual(SessionStage.cancelled)
        expect(notStarted.errorCode).assertEqual('peer_no_upload')
      }
      // 传输中长时无数据：失败并通知原生 expire 释放停滞会话/临时文件。
      let idleId = beginWebUploadBurst('web-timeout-idle-1', false, [{
        fileId: 'f0',
        fileName: 'a.bin',
        fileType: 'application/octet-stream',
        totalBytes: 10
      }], '10.0.0.12')
      handleWebUploadProgress('web-timeout-idle-1', 'f0', 4, 10)
      handleWebUploadIdleTimeout('web-timeout-idle-1')
      let idle = getSession(idleId)
      expect(idle !== undefined).assertTrue()
      if (idle !== undefined) {
        expect(idle.stage).assertEqual(SessionStage.failed)
        expect(idle.errorCode).assertEqual('peer_idle')
      }
      expect(expiredTokens.length).assertEqual(3)
      expect(expiredReasons.length).assertEqual(3)
      expect(expiredReasons[0]).assertEqual('pending_timeout')
      expect(expiredReasons[1]).assertEqual('peer_no_upload')
      expect(expiredReasons[2]).assertEqual('peer_idle')
      // 已超时终态的 token 再触发收尾不应重复通知原生。
      handleWebUploadIdleTimeout('web-timeout-idle-1')
      expect(expiredTokens.length).assertEqual(3)
      // 还原为无副作用的默认回调，避免影响同进程其他用例。
      setWebUploadInvokers(
        (_token: string): void => {
        },
        (_token: string): void => {
        },
        (_token: string, _reason: string): void => {
        }
      )
      resetRegistry()
    })
  })
}
