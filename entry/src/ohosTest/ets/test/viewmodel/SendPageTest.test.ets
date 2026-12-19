import { describe, it, expect } from '@ohos/hypium'
import {
  DeviceSourceDescriptor,
  TransferMethodDescriptor,
  TransferMethodGroup
} from '../../../../main/ets/model/transfer/Registries'
import {
  filterEnabledDeviceSources,
  listSources,
  registerSource,
  clearSources
} from '../../../../main/ets/service/transfer/DeviceSourceRegistry'
import {
  listMethodsByGroup,
  registerMethod,
  clearMethods
} from '../../../../main/ets/service/transfer/TransferMethodRegistry'
import {
  DiscoveredDevice,
  FavoriteDevice,
  SendFileItem,
  SendSessionStatus,
  StagedFile
} from '../../../../main/ets/model/Types'
import { SessionFileDescriptor, SessionStage } from '../../../../main/ets/model/transfer/TransferSession'
import { DeviceTypePartition } from '../../../../main/ets/model/SendDeviceGrouping'
import {
  beginLocalSendSession,
  finishLocalSend
} from '../../../../main/ets/service/transfer/adapters/LocalSendSendAdapter'
import {
  MtaSendTerminal,
  beginMtaSendSession,
  finishMtaSendSession
} from '../../../../main/ets/service/transfer/adapters/MtaSendAdapter'
import {
  getAllSessions,
  getSession,
  resetRegistry
} from '../../../../main/ets/service/transfer/TransferSessionRegistry'
import {
  SendInitiateResult,
  SendViewModel,
  decideSendInitiateResult,
  pickNewSendFailure,
  pruneMissingManualTextFiles,
  filterDevicesByProtocolToggles,
  filterFavoritesByProtocolToggles,
  shouldShowPartialProtocolDisabledHint,
  shouldShowProtocolDisabledHint
} from '../../../../main/ets/viewmodel/SendViewModel'

function source(key: string, order: number, enabled: boolean = true,
  deviceSource: boolean = true): DeviceSourceDescriptor {
  return {
    key: key,
    label: key,
    subtitle: key,
    icon: $r('app.media.ic_tab_send'),
    order: order,
    favoritable: key === 'localsend',
    deviceSource: deviceSource,
    enabled: (): boolean => enabled,
    emptyState: { text: 'empty', hint: 'hint', hintVisible: () => true },
    discoveryProvider: (): Array<DiscoveredDevice> => []
  }
}

function method(key: string, group: TransferMethodGroup, order: number): TransferMethodDescriptor {
  return {
    key: key,
    label: key,
    icon: $r('app.media.ic_tab_send'),
    group: group,
    order: order,
    available: () => true,
    action: () => {
    }
  }
}

function device(alias: string, ip: string): DiscoveredDevice {
  return {
    alias: alias,
    ip: ip,
    port: 53317,
    fingerprint: 'fp-' + alias,
    version: '2.2',
    deviceModel: 'M',
    deviceType: 'mobile',
    protocol: 'http',
    lastSeen: 0,
    channels: []
  }
}

export default function SendPageTest() {
  describe('SendPageTest', () => {
    it('sourceLabel_shownForEnabledDeviceSources', 0, () => {
      clearSources()
      registerSource(source('localsend', 10))
      registerSource(source('mta', 20))
      // 两个协议均开启：来源标签常显，不依赖本次会话是否发现过设备
      let enabled = filterEnabledDeviceSources(listSources())
      expect(enabled.length).assertEqual(2)
      expect(enabled[0].key).assertEqual('localsend')
      expect(enabled[1].key).assertEqual('mta')
      // 协议关闭：对应来源隐藏
      let onlyMta = filterEnabledDeviceSources([source('localsend', 10, false), source('mta', 20)])
      expect(onlyMta.length).assertEqual(1)
      expect(onlyMta[0].key).assertEqual('mta')
      // 网页来源仅用于会话来源标签，不参与设备来源
      let noWeb = filterEnabledDeviceSources([source('web', 30, true, false)])
      expect(noWeb.length).assertEqual(0)
      clearSources()
    })

    it('methods_grouped_webBeforeOther', 0, () => {
      clearMethods()
      registerMethod(method('web-send', TransferMethodGroup.web, 10))
      registerMethod(method('web-receive', TransferMethodGroup.web, 20))
      registerMethod(method('by-ip', TransferMethodGroup.other, 30))
      let web = listMethodsByGroup(TransferMethodGroup.web)
      expect(web.length).assertEqual(2)
      expect(web[0].key).assertEqual('web-send')
      let other = listMethodsByGroup(TransferMethodGroup.other)
      expect(other.length).assertEqual(1)
      expect(other[0].key).assertEqual('by-ip')
      clearMethods()
    })

    it('clickDevice_createsOneSessionPerClick', 0, () => {
      resetRegistry()
      let a = beginLocalSendSession('single_a', device('A', '10.0.0.1'),
        [{
          fileId: 'fa',
          filePath: '/a',
          fileName: 'a',
          fileType: '',
          size: 10
        }])
      let b = beginLocalSendSession('single_b', device('B', '10.0.0.2'),
        [{
          fileId: 'fb',
          filePath: '/b',
          fileName: 'b',
          fileType: '',
          size: 10
        }])
      let c = beginLocalSendSession('single_c', device('C', '10.0.0.3'),
        [{
          fileId: 'fc',
          filePath: '/c',
          fileName: 'c',
          fileType: '',
          size: 10
        }])
      // 连续点击 3 台设备 → 3 个彼此独立的会话
      expect(getAllSessions().length).assertEqual(3)
      expect(a === b || b === c || a === c).assertFalse()
      // 各自独立终结互不影响：终态只落在被终结的那个会话
      finishLocalSend(b, true)
      expect(getAllSessions().length).assertEqual(3)
      let sessionB = getSession(b)
      expect(sessionB !== undefined ? sessionB.stage : SessionStage.active).assertEqual(SessionStage.succeeded)
      let sessionA = getSession(a)
      expect(sessionA !== undefined ? sessionA.stage : SessionStage.active).assertEqual(SessionStage.active)
      resetRegistry()
    })

    it('sendFailure_picksOnlySessionCreatedByThisClick', 0, () => {
      resetRegistry()
      let target = device('A', '10.0.0.7')
      let files: Array<SendFileItem> = [{
        fileId: 'f1',
        filePath: '/a',
        fileName: 'a',
        fileType: '',
        size: 10
      }]
      // 历史失败：不属于本次点击，不得被当成本次结果
      let oldId = beginLocalSendSession('old_fail', target, files)
      finishLocalSend(oldId, false, '历史失败', 'finishedWithErrors')
      let beforeIds: Array<string> = [oldId]
      // 本次点击新建并成功：不提示
      let okId = beginLocalSendSession('new_ok', target, files)
      finishLocalSend(okId, true)
      expect(pickNewSendFailure(beforeIds, getAllSessions(), '10.0.0.7') === undefined).assertTrue()
      // 本次点击新建并失败：提示内容指向新会话，原因取会话记录的本地化错误信息
      let failId = beginLocalSendSession('new_fail', target, files)
      finishLocalSend(failId, false, '接收端不支持加密传输', 'finishedWithErrors')
      let notice = pickNewSendFailure(beforeIds, getAllSessions(), '10.0.0.7')
      expect(notice !== undefined ? notice.sessionId : '').assertEqual(failId)
      expect(notice !== undefined ? notice.message : '').assertEqual('接收端不支持加密传输')
      expect(notice !== undefined ? notice.alias : '').assertEqual('A')
      expect(notice !== undefined ? notice.suggestRefresh : true).assertFalse()
      // 仅统计目标设备：其它地址的失败不参与
      expect(pickNewSendFailure(beforeIds, getAllSessions(), '10.0.0.8') === undefined).assertTrue()
      // 原因缺失时消息为空：由浮卡只展示标题，不编造文案
      let silentId = beginLocalSendSession('new_silent', target, files)
      finishLocalSend(silentId, false)
      let silent = pickNewSendFailure(beforeIds, getAllSessions(), '10.0.0.7')
      expect(silent !== undefined ? silent.message : 'x').assertEqual('')
      // 超时/连接失败：建议刷新设备列表（对端可能已更换网络或 IP）
      let timeoutId = beginLocalSendSession('new_timeout', target, files)
      finishLocalSend(timeoutId, false, '接收方未响应', SendSessionStatus.timeout)
      let timeoutNotice = pickNewSendFailure(beforeIds, getAllSessions(), '10.0.0.7')
      expect(timeoutNotice !== undefined ? timeoutNotice.sessionId : '').assertEqual(timeoutId)
      expect(timeoutNotice !== undefined ? timeoutNotice.errorCode : '').assertEqual(SendSessionStatus.timeout)
      expect(timeoutNotice !== undefined ? timeoutNotice.suggestRefresh : false).assertTrue()
      // MTA 会话不携带对端 IP：空 IP 表示按协议整体取最新一条失败
      let mtaBefore: Array<string> = []
      let existing = getAllSessions()
      for (let i = 0; i < existing.length; i++) {
        mtaBefore.push(existing[i].id)
      }
      let descriptors: Array<SessionFileDescriptor> = [{
        fileId: 'm1',
        fileName: 'm',
        fileType: '',
        totalBytes: 1
      }]
      let mtaId = beginMtaSendSession('mta_task', 'MTA 设备', 'mobile', 'M', '', descriptors)
      finishMtaSendSession(mtaId, MtaSendTerminal.failed, '组网失败', 'failed')
      let mtaNotice = pickNewSendFailure(mtaBefore, getAllSessions(), '')
      expect(mtaNotice !== undefined ? mtaNotice.sessionId : '').assertEqual(mtaId)
      expect(mtaNotice !== undefined ? mtaNotice.errorCode : '').assertEqual('failed')
      expect(mtaNotice !== undefined ? mtaNotice.message : '').assertEqual('组网失败')
      expect(mtaNotice !== undefined ? mtaNotice.suggestRefresh : true).assertFalse()
      resetRegistry()
    })

    it('mtaSendOutcome_settlesOnTerminalState', 0, () => {
      resetRegistry()
      let viewModel = new SendViewModel()
      let descriptors: Array<SessionFileDescriptor> = [{
        fileId: 'm1',
        fileName: 'm',
        fileType: '',
        totalBytes: 1
      }]
      let before: Array<string> = viewModel.mtaSendSessionIds()
      let failId = beginMtaSendSession('mta_fail', 'MTA 设备', 'mobile', 'M', '', descriptors)
      // 会话仍在进行：未结算，不能提前下结论；新会话标识已可识别（自动进入详情用）
      let pending = viewModel.mtaSendOutcome(before)
      expect(pending.settled).assertFalse()
      expect(pending.sessionId).assertEqual(failId)
      // 对方拒收：拒收属于需要提示的终态
      finishMtaSendSession(failId, MtaSendTerminal.rejected, '对方拒绝接收')
      let rejected = viewModel.mtaSendOutcome(before)
      expect(rejected.settled).assertTrue()
      expect(rejected.sessionId).assertEqual(failId)
      expect(rejected.failure !== undefined ? rejected.failure.message : '')
        .assertEqual('对方拒绝接收')
      // 成功：结算但不产生失败摘要
      let beforeOk: Array<string> = viewModel.mtaSendSessionIds()
      let okId = beginMtaSendSession('mta_ok', 'MTA 设备', 'mobile', 'M', '', descriptors)
      finishMtaSendSession(okId, MtaSendTerminal.success)
      let succeeded = viewModel.mtaSendOutcome(beforeOk)
      expect(succeeded.settled).assertTrue()
      expect(succeeded.sessionId).assertEqual(okId)
      expect(succeeded.failure === undefined).assertTrue()
      // 没有新建会话且发送已不活跃：视为结算，不提示。
      // 基线必须包含本用例已创建的两个终态会话，否则它们会被当成“新会话”
      let idle = viewModel.mtaSendOutcome(viewModel.mtaSendSessionIds())
      expect(idle.settled).assertTrue()
      expect(idle.sessionId).assertEqual('')
      expect(idle.failure === undefined).assertTrue()
      resetRegistry()
    })

    it('sourceOptions_sortedByOrder', 0, () => {
      clearSources()
      registerSource(source('mta', 20))
      registerSource(source('localsend', 10))
      let all = listSources()
      expect(all[0].key).assertEqual('localsend')
      expect(all[1].key).assertEqual('mta')
      clearSources()
    })

    it('clickDevice_sendInitiateThreeStates', 0, async (done: Function) => {
      // 三态判定：在途/已有活跃会话优先判为被拦截，其次无内容，最后视为已发起
      expect(decideSendInitiateResult(false, false, true)).assertEqual(SendInitiateResult.initiated)
      expect(decideSendInitiateResult(true, false, true)).assertEqual(SendInitiateResult.blocked)
      expect(decideSendInitiateResult(false, true, true)).assertEqual(SendInitiateResult.blocked)
      expect(decideSendInitiateResult(false, false, false)).assertEqual(SendInitiateResult.noContent)

      resetRegistry()
      // 目标设备已有进行中发送会话：真实入口判定为被拦截，且不产生新会话
      let target = device('Busy', '10.9.9.9')
      let activeId = beginLocalSendSession('busy_1', target,
        [{
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: '',
          size: 10
        }])
      let before = getAllSessions().length
      let viewModel = new SendViewModel()
      let result = await viewModel.sendToMultipleDeviceInline(target)
      expect(result).assertEqual(SendInitiateResult.blocked)
      expect(getAllSessions().length).assertEqual(before)
      // 前提消失（会话终态）后重试：无冲突，判定为已发起
      finishLocalSend(activeId, true)
      let finished = getSession(activeId)
      let hasActive = finished !== undefined && finished.stage === SessionStage.active
      expect(decideSendInitiateResult(false, hasActive, true)).assertEqual(SendInitiateResult.initiated)
      resetRegistry()
      done()
    })

    it('sendInitiate_blockedWhileActive_thenFreshEntryAfterFinish', 0, async (done: Function) => {
      resetRegistry()
      // 无进行中传输时：拦截不误伤正常发送（判定为已发起）
      expect(decideSendInitiateResult(false, false, true)).assertEqual(SendInitiateResult.initiated)

      let target = device('Repeat', '10.8.8.8')
      let firstId = beginLocalSendSession('repeat_1', target,
        [{
          fileId: 'f1',
          filePath: '/a',
          fileName: 'a',
          fileType: '',
          size: 10
        }])
      let countBefore = getAllSessions().length

      // 未完成拦截：真实入口明确返回被拦截（视图层据此给出可见提示），且新增条目数为 0
      let viewModel = new SendViewModel()
      let blocked = await viewModel.sendToMultipleDeviceInline(target)
      expect(blocked).assertEqual(SendInitiateResult.blocked)
      expect(blocked === SendInitiateResult.initiated).assertFalse()
      expect(blocked === SendInitiateResult.noContent).assertFalse()
      expect(getAllSessions().length).assertEqual(countBefore)

      // 上一条完成后：判定不再被拦截，可产生全新条目
      finishLocalSend(firstId, true)
      let finished = getSession(firstId)
      let hasActive = finished !== undefined && finished.stage === SessionStage.active
      expect(decideSendInitiateResult(false, hasActive, true)).assertEqual(SendInitiateResult.initiated)

      // 再次发送产生全新条目（会话标识唯一），上一条传输记录仍保留
      let secondId = beginLocalSendSession('repeat_2', target,
        [{
          fileId: 'f2',
          filePath: '/b',
          fileName: 'b',
          fileType: '',
          size: 20
        }])
      expect(secondId === firstId).assertFalse()
      expect(getAllSessions().length).assertEqual(countBefore + 1)
      expect(getSession(firstId) !== undefined).assertTrue()
      resetRegistry()
      done()
    })

    it('pruneMissingManualTextFiles_removesOnlyMissingManualText', 0, () => {
      // 文件存在性注入：仅 /keep.txt 存在
      let fileExists = (uri: string): boolean => uri === '/keep.txt'
      let files: Array<StagedFile> = [
        {
          uri: '/keep.txt',
          fileName: 'keep.txt',
          fileType: 'text/plain',
          isImage: false,
          isManualText: true
        },
        {
          uri: '/gone.txt',
          fileName: 'gone.txt',
          fileType: 'text/plain',
          isImage: false,
          isManualText: true
        },
        // 非手动文本条目（picker 等外部来源）：底层文件不存在也应保留，不被误删
        {
          uri: '/picker.doc',
          fileName: 'picker.doc',
          fileType: 'application/msword',
          isImage: false
        }
      ]
      let kept = pruneMissingManualTextFiles(files, fileExists)
      expect(kept.length).assertEqual(2)
      expect(kept[0].uri).assertEqual('/keep.txt')
      expect(kept[1].uri).assertEqual('/picker.doc')
    })

    it('protocolToggles_filterDevicesFavoritesAndSeenKeys', 0, () => {
      // 设备分组：局域网 2 台 + 互传 1 台
      let localA: DiscoveredDevice = device('LA', '10.1.1.1')
      let localB: DiscoveredDevice = device('LB', '10.1.1.2')
      let mtaOne: DiscoveredDevice = device('MT', '10.2.2.2')
      let partition: DeviceTypePartition = { local: [localA, localB], mta: [mtaOne] }

      // 两开关均开：两组设备全部保留
      let all = filterDevicesByProtocolToggles(partition, true, true)
      expect(all.local.length).assertEqual(2)
      expect(all.mta.length).assertEqual(1)

      // LocalSend 关闭：局域网组清空，互传组不受影响
      let noLocal = filterDevicesByProtocolToggles(partition, false, true)
      expect(noLocal.local.length).assertEqual(0)
      expect(noLocal.mta.length).assertEqual(1)

      // MTA 关闭：互传组清空，局域网组不受影响
      let noMta = filterDevicesByProtocolToggles(partition, true, false)
      expect(noMta.local.length).assertEqual(2)
      expect(noMta.mta.length).assertEqual(0)

      // 收藏：按来源与协议开关过滤；LocalSend 关闭时仅隐藏局域网收藏
      let favorites: Array<FavoriteDevice> = [{
        id: 'fav1',
        fingerprint: 'fp-1',
        ip: '10.1.1.1',
        port: 53317,
        alias: 'F1',
        customAlias: false
      }, {
        id: 'fav2',
        fingerprint: 'fp-2',
        ip: '10.1.1.2',
        port: 53317,
        alias: 'F2',
        customAlias: true
      }]
      expect(filterFavoritesByProtocolToggles(favorites, true, true).length).assertEqual(2)
      expect(filterFavoritesByProtocolToggles(favorites, false, true).length).assertEqual(0)
      // 互传收藏：仅随 MTA 开关过滤
      let mtaFavorites: Array<FavoriteDevice> = [{
        id: 'mta-1',
        fingerprint: 'mta:aabbccdd',
        ip: '',
        port: 0,
        alias: 'M1',
        customAlias: false,
        protocol: 'mta',
        mtaSenderIdHex: 'aabbccdd'
      }]
      expect(filterFavoritesByProtocolToggles(mtaFavorites, true, true).length).assertEqual(1)
      expect(filterFavoritesByProtocolToggles(mtaFavorites, true, false).length).assertEqual(0)
      expect(filterFavoritesByProtocolToggles(mtaFavorites, false, true).length).assertEqual(1)
    })

    it('partialProtocolDisabledHint_shownOnlyWhenSomeOff', 0, () => {
      // 只有网页关闭（默认状态）：不提示
      expect(shouldShowPartialProtocolDisabledHint(true, true, false, false)).assertFalse()
      // LocalSend 关闭：提示
      expect(shouldShowPartialProtocolDisabledHint(false, true, false, false)).assertTrue()
      // 互传关闭：提示
      expect(shouldShowPartialProtocolDisabledHint(true, false, false, false)).assertTrue()
      // LocalSend 与互传均关闭、网页仍开：提示
      expect(shouldShowPartialProtocolDisabledHint(false, false, true, false)).assertTrue()
      // 全部关闭：由「所有传输方式均已关闭」提示负责
      expect(shouldShowPartialProtocolDisabledHint(false, false, false, false)).assertFalse()
      // 本次会话已关闭提示
      expect(shouldShowPartialProtocolDisabledHint(false, true, true, true)).assertFalse()
    })

    it('protocolDisabledHint_shownOnlyWhenAllOffAndNotDismissed', 0, () => {
      // 任一传输方式开启（含独立的网页传输）：不显示任何常驻提示
      expect(shouldShowProtocolDisabledHint(false, true, false, false)).assertFalse()
      expect(shouldShowProtocolDisabledHint(true, false, false, false)).assertFalse()
      expect(shouldShowProtocolDisabledHint(false, false, true, false)).assertFalse()
      // 三者均开启：不显示
      expect(shouldShowProtocolDisabledHint(true, true, true, false)).assertFalse()
      // 三种传输方式均关闭且未关闭提示：显示
      expect(shouldShowProtocolDisabledHint(false, false, false, false)).assertTrue()
      // 已在本次会话内关闭提示：不再显示
      expect(shouldShowProtocolDisabledHint(false, false, false, true)).assertFalse()
    })
  })
}
