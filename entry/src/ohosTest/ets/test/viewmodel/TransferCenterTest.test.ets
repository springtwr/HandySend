import { describe, it, expect, beforeAll } from '@ohos/hypium'
import {
  SessionCapabilities,
  SessionCreateInput,
  SessionDataFlow,
  SessionDisplayDescriptor,
  SessionFile,
  SessionFileStage,
  SessionHistoryOutcome,
  SessionInitiator,
  SessionStage,
  defaultCapabilities,
  displayStageOf,
  emptyPeer,
  resolveSessionActions
} from '../../../../main/ets/model/transfer/TransferSession'
import { SessionHistoryEntry, SessionHistoryFileEntry } from '../../../../main/ets/model/transfer/SessionHistory'
import {
  createSession,
  finish,
  getActiveCount,
  getHistory,
  getHistoryRevision,
  getSession,
  markPeerAccepted,
  resetRegistry,
  setPrepProgress,
  setSessionFiles,
  setStage,
  updateFileProgress
} from '../../../../main/ets/service/transfer/TransferSessionRegistry'
import { SessionAdapter, registerAdapter } from '../../../../main/ets/service/transfer/adapters/SessionAdapter'
import { MtaConstants } from '../../../../main/ets/service/mta/MtaConstants'
import { registerDefaultSources } from '../../../../main/ets/service/transfer/DefaultRegistrations'
import {
  clearSessionHistory,
  resetSessionHistoryCache
} from '../../../../main/ets/service/transfer/SessionHistoryStore'
import {
  CenterRow,
  collectActiveSessionIds,
  dedupeSessionRows,
  describeCenterRows,
  describeCenterRowsSummary,
  groupSessions,
  hasDuplicateRowKeys,
  historyEntryRow,
  liveSessionRow,
  mergeSessionRows,
  ROW_EMPTY,
  ROW_SESSION,
  rowAwaitingConfirm,
  rowActions,
  rowCurrentFileInfo,
  rowDeletable,
  rowDisplayStage,
  rowHasByteProgress,
  rowIsActive,
  rowIsAwaitingDisplay,
  rowIsExpanded,
  rowIsTerminal,
  rowIsTextMessage,
  rowIsTextSession,
  rowNeedsLargeHint,
  rowStage,
  rowStageText,
  rowTextCurrentLine,
  rowTotalBytes,
  rowTotalSizeText,
  sessionSourceKey,
  sourceLabelForSession,
  SessionRowModel,
  sortSessionRows,
  TransferCenterGroups,
  TransferCenterViewModel,
  RowValidationResult,
  validateSessionRows
} from '../../../../main/ets/viewmodel/TransferCenterViewModel'
import { initAllPreferences } from '../../../../main/ets/utils/PreferencesUtil'
import { getTestAppContext } from '../helper/TestContext'

function input(protocolKey: string, protocolSessionId: string): SessionCreateInput {
  return {
    protocolKey: protocolKey,
    protocolSessionId: protocolSessionId,
    dataFlow: SessionDataFlow.outbound,
    initiatedBy: SessionInitiator.local,
    peer: emptyPeer(),
    files: [],
    capabilities: defaultCapabilities()
  }
}

function historyEntry(sessionId: string, finishedAt: number): SessionHistoryEntry {
  return {
    sessionId: sessionId,
    protocolKey: 'localsend-send',
    protocolSessionId: 'p',
    dataFlow: SessionDataFlow.outbound,
    initiatedBy: SessionInitiator.local,
    peerName: 'peer',
    peerFingerprint: '',
    peerIp: '',
    peerDeviceType: '',
    peerDeviceModel: '',
    files: [],
    fileCount: 0,
    totalBytes: 0,
    outcome: SessionHistoryOutcome.succeeded,
    errorMessage: '',
    errorCode: '',
    startedAt: finishedAt - 10,
    finishedAt: finishedAt,
    durationMs: 10,
    averageSpeedBps: 0,
    peakSpeedBps: 0,
    timeline: [],
    localAlias: '',
    localIp: '',
    localInterfaceName: '',
    schemaVersion: 2
  }
}

function withByteProgress(hasProgress: boolean): SessionCapabilities {
  let caps = defaultCapabilities()
  caps.hasByteProgress = hasProgress
  return caps
}

/**
 * 复位会话域状态：清空注册表与持久化历史。
 * resetSessionHistoryCache 只失效内存缓存、不清除已持久化数据，故须先 clearSessionHistory 再失效缓存。
 */
function resetSessionDomain(): void {
  resetRegistry()
  clearSessionHistory()
  resetSessionHistoryCache()
}

/** 统计视图中指向指定会话的行数（用于断言同一会话渲染条数）。 */
function countRowsForSession(vm: TransferCenterViewModel, sessionId: string): number {
  let matches = 0
  for (let i = 0; i < vm.rows.length; i++) {
    let row = vm.rows[i].session
    if (row !== undefined && row.sessionId === sessionId) {
      matches++
    }
  }
  return matches
}

/** 把行模型包装为列表条目行（与组装行序列同构）。 */
function centerRowOf(row: SessionRowModel): CenterRow {
  return { key: row.key, kind: ROW_SESSION, session: row }
}

/**
 * 统计视图中来自持久化历史的行数（历史行不持有实时会话对象）。
 * 与 countRowsForSession 互补：后者只数实时行，会话在终态可见窗口内始终计入。
 */
function countHistoryRowsForSession(vm: TransferCenterViewModel, sessionId: string): number {
  let matches = 0
  for (let i = 0; i < vm.rows.length; i++) {
    let row = vm.rows[i].session
    if (row !== undefined && row.session === undefined && row.sessionId === sessionId) {
      matches++
    }
  }
  return matches
}

/** 统计行序列描述中的行标记数（每个行标记形如「[索引]」）。 */
function describedRowCount(text: string): number {
  return text.split('[').length - 1
}

/** 构造带逐文件清单的会话创建输入（文件数量与类型可控）。 */
function inputWithFiles(protocolSessionId: string, files: Array<SessionFile>): SessionCreateInput {
  let createInput = input('localsend-send', protocolSessionId)
  createInput.files = files
  return createInput
}

/** 构造会话逐文件条目。 */
function sessionFileOf(fileName: string, fileType: string): SessionFile {
  let file = new SessionFile()
  file.fileId = fileName
  file.fileName = fileName
  file.fileType = fileType
  file.totalBytes = 1
  return file
}

/** 构造带逐文件清单的历史条目（聚合字段与清单一致）。 */
function historyEntryWithFiles(sessionId: string,
  files: Array<SessionHistoryFileEntry>): SessionHistoryEntry {
  let entry = historyEntry(sessionId, Date.now())
  entry.files = files
  entry.fileCount = files.length
  return entry
}

/** 构造历史逐文件条目。 */
function historyFileOf(fileName: string, fileType: string): SessionHistoryFileEntry {
  return {
    fileId: fileName,
    fileName: fileName,
    fileType: fileType,
    size: 1,
    stage: SessionFileStage.completed,
    checksum: ''
  }
}

/** 取行模型文件数量文案的资源键（非资源形态返回 -1，使断言失败可见）。 */
function fileCountTextId(row: SessionRowModel): number {
  let value: ResourceStr = row.fileCountText
  if (typeof value === 'string') {
    return -1
  }
  return (value as Resource).id
}

/** 取资源文案的资源键（非资源形态返回 -1，使断言失败可见）。 */
function resourceIdOf(value: ResourceStr): number {
  if (typeof value === 'string') {
    return -1
  }
  return (value as Resource).id
}

/** 取行模型来源标签的资源键（非资源形态返回 -1，使断言失败可见）。 */
function sourceLabelId(row: SessionRowModel): number {
  return resourceIdOf(row.sourceLabel)
}

// 文本消息适配器：展示描述符携带文本内容，行模型据此预计算文本会话标志
const TEXT_ROW_KEY: string = 'test-text-row'

const textRowAdapter: SessionAdapter = {
  key: TEXT_ROW_KEY,
  initialize: (): void => {
  },
  getCapabilities: defaultCapabilities,
  getDisplayDescriptor: (sessionId: string): SessionDisplayDescriptor => {
    return {
      peerTitle: 'TextPeer',
      peerSubtitle: '10.0.0.3',
      badges: [],
      deviceType: 'mobile',
      directionLabel: '接收',
      supportsTextPreview: true,
      textPreview: '文本内容'
    };
  },
  confirm: (): void => {
  },
  decline: (): void => {
  },
  cancel: (): void => {
  },
  retry: (): void => {
  },
  dispose: (): void => {
  }
};

export default function TransferCenterTest() {
  describe('TransferCenterTest', () => {
    beforeAll(() => {
      // 初始化偏好存储：列表合并用例依赖会话历史持久化
      let ctx = getTestAppContext()
      if (ctx !== undefined) {
        initAllPreferences(ctx)
      }
      // 注册默认设备来源：来源标签断言依赖来源描述符已注册
      registerDefaultSources()
    })

    it('sourceKey_derivedFromProtocolKey', 0, () => {
      expect(sessionSourceKey('localsend-send')).assertEqual('localsend')
      expect(sessionSourceKey('mta-receive')).assertEqual('mta')
      expect(sessionSourceKey('web-download')).assertEqual('web')
      expect(sessionSourceKey('plain')).assertEqual('plain')
    })

    it('sourceLabelForSession_webPeerResolvesToWebLabel', 0, () => {
      // 对端设备类型为 web 时归入网页来源（与协议键无关：网页接收走局域网接收协议）
      expect(resourceIdOf(sourceLabelForSession('localsend-receive', 'web')))
        .assertEqual($r('app.string.discovery_source_web').id)
      expect(resourceIdOf(sourceLabelForSession('web-download', 'web')))
        .assertEqual($r('app.string.discovery_source_web').id)
      // 普通来源不受影响：仍按协议键解析
      expect(resourceIdOf(sourceLabelForSession('localsend-receive', 'mobile')))
        .assertEqual($r('app.string.discovery_source_localsend').id)
      expect(resourceIdOf(sourceLabelForSession('mta-receive', 'desktop')))
        .assertEqual($r('app.string.discovery_source_mta').id)
      // 对端类型缺失（空串）时同样回退按协议键解析
      expect(resourceIdOf(sourceLabelForSession('localsend-receive', '')))
        .assertEqual($r('app.string.discovery_source_localsend').id)
    })

    it('sessionRow_webPeerShowsWebLabel_liveAndHistory', 0, () => {
      resetRegistry()
      // 实时行：网页接收会话（协议键为局域网接收、对端设备类型为 web）
      let webInput = input('localsend-receive', 'web-recv')
      webInput.dataFlow = SessionDataFlow.inbound
      webInput.peer.deviceType = 'web'
      expect(sourceLabelId(liveSessionRow(createSession(webInput))))
        .assertEqual($r('app.string.discovery_source_web').id)

      // 历史行：同一会话转历史后仍按对端设备类型解析
      let webEntry = historyEntry('web-hist', Date.now())
      webEntry.protocolKey = 'localsend-receive'
      webEntry.dataFlow = SessionDataFlow.inbound
      webEntry.peerDeviceType = 'web'
      expect(sourceLabelId(historyEntryRow(webEntry)))
        .assertEqual($r('app.string.discovery_source_web').id)

      // 普通接收来源不受影响：仍显示 LocalSend
      let normalInput = input('localsend-receive', 'ls-recv')
      normalInput.dataFlow = SessionDataFlow.inbound
      normalInput.peer.deviceType = 'mobile'
      expect(sourceLabelId(liveSessionRow(createSession(normalInput))))
        .assertEqual($r('app.string.discovery_source_localsend').id)
      resetRegistry()
    })

    it('groupSessions_activePendingTerminal', 0, () => {
      resetRegistry()
      let a = createSession(input('localsend-send', 'a'))
      let pendingInput = input('localsend-receive', 'b')
      pendingInput.stage = SessionStage.awaitingConfirmation
      let b = createSession(pendingInput)
      let c = createSession(input('web-download', 'c'))
      finish(c.id, SessionStage.failed)

      let groups: TransferCenterGroups = groupSessions([a, b, c])
      expect(groups.active.length).assertEqual(1)
      expect(groups.pending.length).assertEqual(1)
      expect(groups.terminal.length).assertEqual(1)
      resetRegistry()
    })

    it('collectActiveIds_excludesTerminal', 0, () => {
      resetRegistry()
      let a = createSession(input('localsend-send', 'a'))
      let b = createSession(input('mta-send', 'b'))
      let c = createSession(input('web-download', 'c'))
      finish(c.id, SessionStage.succeeded)
      let ids = collectActiveSessionIds([a, b, c])
      expect(ids.length).assertEqual(2)
      expect(ids.indexOf(a.id) >= 0).assertTrue()
      expect(ids.indexOf(b.id) >= 0).assertTrue()
      expect(ids.indexOf(c.id) < 0).assertTrue()
      resetRegistry()
    })

    it('activeCount_tracksNonTerminal', 0, () => {
      resetRegistry()
      let a = createSession(input('localsend-send', 'a'))
      expect(getActiveCount()).assertEqual(1)
      finish(a.id, SessionStage.cancelled)
      expect(getActiveCount()).assertEqual(0)
      resetRegistry()
    })

    it('liveRow_reflectsTerminalWithoutRebuild', 0, () => {
      resetRegistry()
      let s = createSession(input('localsend-send', 'a'))
      let row = liveSessionRow(s)
      // 实时行直接绑定会话对象：未重建行模型即可反映后续状态变化（同源同规则）
      expect(rowIsTerminal(row)).assertFalse()
      expect(rowStage(row)).assertEqual(SessionStage.active)
      finish(s.id, SessionStage.succeeded)
      expect(rowIsTerminal(row)).assertTrue()
      expect(rowStage(row)).assertEqual(SessionStage.succeeded)
      resetRegistry()
    })

    it('liveRow_byteProgressFollowsSessionCapability', 0, () => {
      resetRegistry()
      let textInput = input('localsend-send', 'text')
      textInput.capabilities = withByteProgress(false)
      let textSession = createSession(textInput)
      expect(rowHasByteProgress(liveSessionRow(textSession))).assertFalse()

      let fileInput = input('localsend-send', 'file')
      fileInput.capabilities = withByteProgress(true)
      fileInput.files = [{
        fileId: 'f',
        fileName: 'a.bin',
        fileType: '',
        totalBytes: 100
      }]
      let fileSession = createSession(fileInput)
      // 具备字节进度能力但尚未产生字节时不渲染 0% 进度条
      expect(rowHasByteProgress(liveSessionRow(fileSession))).assertFalse()
      updateFileProgress(fileSession.id, 'f', 1, 100)
      expect(rowHasByteProgress(liveSessionRow(fileSession))).assertTrue()
      resetRegistry()
    })

    it('liveRow_largeHintOnlyForNonTerminalLargeSessions', 0, () => {
      resetRegistry()
      // 总量达阈值的非终态会话提示
      let bigInput = input('localsend-send', 'big')
      bigInput.files = [{
        fileId: 'f',
        fileName: 'big.bin',
        fileType: '',
        totalBytes: MtaConstants.LARGE_FILE_WARN_BYTES
      }]
      let bigSession = createSession(bigInput)
      expect(rowNeedsLargeHint(liveSessionRow(bigSession))).assertTrue()
      // 终态后不再提示
      finish(bigSession.id, SessionStage.succeeded)
      expect(rowNeedsLargeHint(liveSessionRow(bigSession))).assertFalse()
      // 小会话与历史行（无实时会话）不提示
      let smallSession = createSession(input('localsend-send', 'small'))
      expect(rowNeedsLargeHint(liveSessionRow(smallSession))).assertFalse()
      expect(rowNeedsLargeHint(historyEntryRow(historyEntry(smallSession.id, Date.now())))).assertFalse()
      resetRegistry()
    })

    it('merge_dedupesBySessionId_keepsLiveRow', 0, () => {
      resetRegistry()
      let s = createSession(input('localsend-send', 'a'))
      finish(s.id, SessionStage.failed)
      let live = [liveSessionRow(s)]
      let history = [historyEntryRow(historyEntry(s.id, Date.now()))]
      let merged = mergeSessionRows(live, history)
      expect(merged.length).assertEqual(1)
      // 去重保留实时行：状态取自实时会话而非历史台账
      expect(merged[0].session !== undefined).assertTrue()
      expect(rowStage(merged[0])).assertEqual(SessionStage.failed)
      resetRegistry()
    })

    // 已出现过的标识以集合承载，需保持与线性回扫完全一致的去重语义
    it('merge_dedupesWithinHistoryItself', 0, () => {
      resetRegistry()
      let e1 = historyEntry('dup', 100)
      let e2 = historyEntry('dup', 200)
      let firstRow = historyEntryRow(e1)
      let history = [firstRow, historyEntryRow(e2)]
      let merged = mergeSessionRows([], history)
      expect(merged.length).assertEqual(1)
      // 同标识保留首现者
      expect(merged[0].timestamp).assertEqual(firstRow.timestamp)
      resetRegistry()
    })

    it('merge_keepsDistinctLiveAndHistoryOrder', 0, () => {
      resetRegistry()
      let live: Array<SessionRowModel> = [historyEntryRow(historyEntry('l1', 1)),
        historyEntryRow(historyEntry('l2', 2))]
      let history: Array<SessionRowModel> = [historyEntryRow(historyEntry('h1', 3))]
      let merged = mergeSessionRows(live, history)
      // 实时条目在前：合并阶段的相对顺序即遍历顺序
      expect(merged.length).assertEqual(3)
      expect(merged[0].sessionId).assertEqual('l1')
      expect(merged[1].sessionId).assertEqual('l2')
      expect(merged[2].sessionId).assertEqual('h1')
      resetRegistry()
    })

    it('merge_emptyInputs', 0, () => {
      resetRegistry()
      expect(mergeSessionRows([], []).length).assertEqual(0)
      resetRegistry()
    })

    it('dedupe_removesDuplicatesKeepsFirst', 0, () => {
      resetRegistry()
      let first = historyEntryRow(historyEntry('dup', 100))
      let rows = [first, historyEntryRow(historyEntry('dup', 200)),
        historyEntryRow(historyEntry('other', 300))]
      let deduped = dedupeSessionRows(rows)
      // 同标识只保留首次出现者，其余相对顺序不变
      expect(deduped.length).assertEqual(2)
      expect(deduped[0].timestamp).assertEqual(first.timestamp)
      expect(deduped[1].sessionId).assertEqual('other')
      resetRegistry()
    })

    it('viewModel_dedupesLiveAndHistory_intoSingleEnterableRow', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      let s = createSession(input('localsend-send', 'a'))
      finish(s.id, SessionStage.declined)
      // 同一会话同时处于终态可见窗口内与已归档历史：合并后只渲染一次，且仍可进入详情
      let vm = new TransferCenterViewModel()
      vm.refresh()
      let matches = 0
      for (let i = 0; i < vm.rows.length; i++) {
        let row = vm.rows[i].session
        if (row !== undefined && row.sessionId === s.id) {
          matches++
        }
      }
      expect(matches).assertEqual(1)
      // 读取列表不改变会话状态（从详情页返回同样不取消会话）
      let current = getSession(s.id)
      expect(current !== undefined).assertTrue()
      if (current !== undefined) {
        expect(current.stage).assertEqual(SessionStage.declined)
      }
      vm.stop()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('validateSessionRows_dropsUnresolvable_keepsResolvable', 0, () => {
      resetRegistry()
      let s = createSession(input('localsend-send', 'a'))
      let liveRow = liveSessionRow(s)
      let keptHistoryRow = historyEntryRow(historyEntry('hist-1', Date.now()))
      // 不可解析行：不持有实时会话对象，且标识不命中任何实时/历史集合
      let orphanRow = historyEntryRow(historyEntry('orphan-1', Date.now()))
      let result: RowValidationResult = validateSessionRows(
        [liveRow, keptHistoryRow, orphanRow], [s.id], ['hist-1'])
      expect(result.kept.length).assertEqual(2)
      expect(result.dropped.length).assertEqual(1)
      expect(result.kept[0].sessionId).assertEqual(s.id)
      expect(result.kept[1].sessionId).assertEqual('hist-1')
      expect(result.dropped[0].sessionId).assertEqual('orphan-1')
      resetRegistry()
    })

    it('validateSessionRows_emptyAndAllDropped', 0, () => {
      // 空序列边界：无双侧结果
      let empty: RowValidationResult = validateSessionRows([], [], [])
      expect(empty.kept.length).assertEqual(0)
      expect(empty.dropped.length).assertEqual(0)
      // 全不可解析序列边界：全部归入被剔除
      let orphanRow = historyEntryRow(historyEntry('orphan-2', 1))
      let allDropped: RowValidationResult = validateSessionRows([orphanRow], [], [])
      expect(allDropped.kept.length).assertEqual(0)
      expect(allDropped.dropped.length).assertEqual(1)
      expect(allDropped.dropped[0].sessionId).assertEqual('orphan-2')
    })

    // 基准标识以集合承载：成员判定语义须与线性查找一致（含重复基准项）
    it('validateSessionRows_duplicateBenchmarkIds', 0, () => {
      resetRegistry()
      let row = historyEntryRow(historyEntry('h-dup', 1))
      let result: RowValidationResult = validateSessionRows([row], [], ['h-dup', 'h-dup'])
      expect(result.kept.length).assertEqual(1)
      expect(result.dropped.length).assertEqual(0)
      resetRegistry()
    })

    it('validateSessionRows_liveSessionObjectAlwaysResolvable', 0, () => {
      resetRegistry()
      // 持有实时会话对象的行即视为可解析，即便标识不在任一基准集合中
      let s = createSession(input('localsend-send', 'a'))
      let liveRow = liveSessionRow(s)
      let result: RowValidationResult = validateSessionRows([liveRow], [], [])
      expect(result.kept.length).assertEqual(1)
      resetRegistry()
    })

    // ── 历史内容版本号：驱动展示层跳过「历史行无需重建」的重复刷新 ──

    it('historyRevision_advancesOnPersistAndClear', 0, () => {
      resetSessionDomain()
      let baseline = getHistoryRevision()
      // 仅刷新列表不改动历史：版本号不变，历史行可直接复用
      let vm = new TransferCenterViewModel()
      vm.refresh()
      expect(getHistoryRevision()).assertEqual(baseline)
      // 归档一条终态会话后版本号推进
      let s = createSession(input('localsend-send', 'rev'))
      finish(s.id, SessionStage.succeeded)
      expect(getHistoryRevision() > baseline).assertTrue()
      // 清空后再次推进
      let afterArchive = getHistoryRevision()
      clearSessionHistory()
      expect(getHistoryRevision() > afterArchive).assertTrue()
      resetSessionDomain()
    })

    it('historyRowCache_reflectsNewHistoryAfterRevisionChange', 0, () => {
      resetSessionDomain()
      let vm = new TransferCenterViewModel()
      vm.refresh()
      let rowsBefore = vm.rows.length
      // 归档后再次刷新：缓存须失效重建，新会话出现在列表中
      let s = createSession(input('localsend-send', 'cached'))
      finish(s.id, SessionStage.succeeded)
      vm.refresh()
      expect(countRowsForSession(vm, s.id)).assertEqual(1)
      expect(vm.rows.length >= rowsBefore).assertTrue()
      resetSessionDomain()
    })

    it('historyRowCache_staleReuseDoesNotResurrectClearedHistory', 0, () => {
      resetSessionDomain()
      // 终态可见窗口内同一会话以实时行存在，与历史行缓存无关；故用
      // clearHistory 移除已终态的可见会话与持久化历史，再断言历史行不复现
      let s = createSession(input('localsend-send', 'removable'))
      finish(s.id, SessionStage.succeeded)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      // 该会话此刻以实时行存在；先移除可见会话与持久化历史，再验证历史行不复现
      vm.clearHistory()
      vm.refresh()
      expect(countRowsForSession(vm, s.id)).assertEqual(0)
      expect(countHistoryRowsForSession(vm, s.id)).assertEqual(0)
      resetSessionDomain()
    })

    it('liveRow_textSessionFlag_andActionSet', 0, () => {
      registerAdapter(textRowAdapter)
      resetRegistry()
      // 文本消息会话：行模型携带文本标志与内容，待确认行动作为「关闭 + 复制」
      let textInput = input(TEXT_ROW_KEY, 'txt')
      textInput.stage = SessionStage.awaitingConfirmation
      let textRow = liveSessionRow(createSession(textInput))
      expect(rowAwaitingConfirm(textRow)).assertTrue()
      expect(rowIsTextSession(textRow)).assertTrue()
      expect(textRow.textPreview).assertEqual('文本内容')

      // 文件会话行：无文本标志，动作为「确认 + 拒绝」
      let fileRow = liveSessionRow(createSession(input('localsend-send', 'file')))
      expect(rowIsTextSession(fileRow)).assertFalse()
      resetRegistry()
    })

    it('resolveSessionActions_unifiedRule', 0, () => {
      // 待确认且需确认（含文本会话）：可确认、可拒绝
      let pendingCaps: SessionCapabilities = {
        canCancel: true,
        canRetry: false,
        needsConfirm: true,
        hasByteProgress: true,
        canSaveToGallery: false,
        hasVerify: false
      }
      let pending = resolveSessionActions(SessionStage.awaitingConfirmation, pendingCaps)
      expect(pending.canConfirm).assertTrue()
      expect(pending.canDecline).assertTrue()
      // 进行中（含发送「等待对端接收/确认」阶段）：可取消、不可确认
      let active = resolveSessionActions(SessionStage.active, pendingCaps)
      expect(active.canConfirm).assertFalse()
      expect(active.canCancel).assertTrue()
      // 终态：全部不可用
      let done = resolveSessionActions(SessionStage.succeeded, pendingCaps)
      expect(done.canConfirm).assertFalse()
      expect(done.canCancel).assertFalse()
      // Web 下载：待确认但不可取消
      let webCaps: SessionCapabilities = {
        canCancel: false,
        canRetry: false,
        needsConfirm: true,
        hasByteProgress: true,
        canSaveToGallery: false,
        hasVerify: false
      }
      let web = resolveSessionActions(SessionStage.awaitingConfirmation, webCaps)
      expect(web.canConfirm).assertTrue()
      expect(web.canCancel).assertFalse()
      // 历史行无实时会话：rowActions 恒不可用
      let historyActions = rowActions(historyEntryRow(historyEntry('h-actions', 1)))
      expect(historyActions.canConfirm).assertFalse()
      expect(historyActions.canDecline).assertFalse()
      expect(historyActions.canCancel).assertFalse()
    })

    it('rowKey_stableAcrossLiveAndHistorySources', 0, () => {
      resetRegistry()
      let s = createSession(input('localsend-send', 'a'))
      let liveRow = liveSessionRow(s)
      // 同一会话标识在「实时条目」与「历史条目」两种来源下行键完全相同
      let historyRow = historyEntryRow(historyEntry(s.id, Date.now()))
      expect(liveRow.key).assertEqual(historyRow.key)
      // 行键即会话标识：不携带来源信息，与会话生命周期同寿命
      expect(liveRow.key).assertEqual(s.id)
      // 历史 schemaVersion 变化不改变行键（键不由历史格式参与构成）
      let otherVersion = historyEntry(s.id, Date.now())
      otherVersion.schemaVersion = 99
      expect(historyEntryRow(otherVersion).key).assertEqual(liveRow.key)
      // 不同会话的行键互不相同（条目身份全局唯一）
      let s2 = createSession(input('localsend-send', 'b'))
      expect(liveSessionRow(s2).key === liveRow.key).assertFalse()
      expect(historyEntryRow(historyEntry(s2.id, Date.now())).key === liveRow.key).assertFalse()
      resetRegistry()
    })

    it('rows_dedupedAcrossSourceTransition_keepsSingleLiveRow', 0, () => {
      resetRegistry()
      let s = createSession(input('localsend-send', 'a'))
      finish(s.id, SessionStage.succeeded)
      let liveRow = liveSessionRow(s)
      let historyRow = historyEntryRow(historyEntry(s.id, Date.now()))
      // 同一会话先以实时条目存在、再出现同标识历史条目：合并去重后仅一行
      let merged = mergeSessionRows([liveRow], [historyRow])
      expect(merged.length).assertEqual(1)
      expect(merged[0].session !== undefined).assertTrue()
      // 二次去重：同标识重复行（含实时/历史同源）只保留首现，即实时条目
      let deduped = dedupeSessionRows([liveRow, historyRow, liveRow])
      expect(deduped.length).assertEqual(1)
      expect(deduped[0].session !== undefined).assertTrue()
      expect(deduped[0].sessionId).assertEqual(s.id)
      resetRegistry()
    })

    it('rows_sortedByTimeDesc_withDeterministicTieBreak', 0, () => {
      // 主键：会话时间倒序
      let older = historyEntryRow(historyEntry('session-old', 1000))
      let newer = historyEntryRow(historyEntry('session-new', 3000))
      let mid = historyEntryRow(historyEntry('session-mid', 2000))
      let byTime = sortSessionRows([older, newer, mid])
      expect(byTime[0].sessionId).assertEqual('session-new')
      expect(byTime[1].sessionId).assertEqual('session-mid')
      expect(byTime[2].sessionId).assertEqual('session-old')
      // 次级键：同时间戳按会话标识字典序升序，且与输入顺序无关（顺序完全确定）
      let same = 2000
      let rowB = historyEntryRow(historyEntry('session-b', same))
      let rowA = historyEntryRow(historyEntry('session-a', same))
      let forward = sortSessionRows([rowB, rowA])
      expect(forward[0].sessionId).assertEqual('session-a')
      expect(forward[1].sessionId).assertEqual('session-b')
      let reversed = sortSessionRows([rowA, rowB])
      expect(reversed[0].sessionId).assertEqual('session-a')
      expect(reversed[1].sessionId).assertEqual('session-b')
    })

    it('viewModel_clearHistory_removesRowWithoutRevival', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      let s = createSession(input('localsend-send', 'a'))
      finish(s.id, SessionStage.failed)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      // 终态可见窗口内与已归档历史同源：仅一行且可进入
      expect(countRowsForSession(vm, s.id)).assertEqual(1)
      vm.clearHistory()
      vm.refresh()
      // 清除历史后对应行消失
      expect(countRowsForSession(vm, s.id)).assertEqual(0)
      // 再次刷新不因身份复用而复活
      vm.refresh()
      expect(countRowsForSession(vm, s.id)).assertEqual(0)
      vm.stop()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('rowTotalSizeText_fileSizeTextMessageExcluded', 0, () => {
      resetSessionDomain()
      let sizeInput = input('localsend-send', 'size-files')
      sizeInput.files = [{
        fileId: 'z1',
        fileName: 'a.bin',
        fileType: '',
        totalBytes: 100
      }, {
        fileId: 'z2',
        fileName: 'b.bin',
        fileType: '',
        totalBytes: 200
      }]
      let sizeSession = createSession(sizeInput)
      expect(rowTotalBytes(liveSessionRow(sizeSession))).assertEqual(300)
      expect(rowTotalSizeText(liveSessionRow(sizeSession))).assertEqual('300 B')
      // 历史条目取归档总大小
      let sizeHist = historyEntry('size-hist', Date.now())
      sizeHist.totalBytes = 1000
      expect(rowTotalBytes(historyEntryRow(sizeHist))).assertEqual(1000)
      expect(rowTotalSizeText(historyEntryRow(sizeHist))).assertEqual('1.0 KB')
      // 文本消息会话不展示大小（实时与历史同规则）
      let textInput = input('localsend-send', 'size-text')
      textInput.textMessage = true
      textInput.files = [{
        fileId: 'zt',
        fileName: 'message.txt',
        fileType: 'text/plain',
        totalBytes: 30
      }]
      expect(rowTotalSizeText(liveSessionRow(createSession(textInput)))).assertEqual('')
      let textHist = historyEntry('size-text-hist', Date.now())
      textHist.textMessage = true
      textHist.totalBytes = 30
      expect(rowTotalSizeText(historyEntryRow(textHist))).assertEqual('')
      // 大小未知（0）不展示
      let zeroInput = input('localsend-send', 'size-zero')
      expect(rowTotalSizeText(liveSessionRow(createSession(zeroInput)))).assertEqual('')
      resetSessionDomain()
    })

    it('rowIsExpandedOnlyForLiveNonTerminal', 0, () => {
      resetSessionDomain()
      // 进行中：放大卡片且为进行中
      let active = createSession(input('localsend-send', 'running'))
      expect(rowIsExpanded(liveSessionRow(active))).assertTrue()
      expect(rowIsActive(liveSessionRow(active))).assertTrue()
      // 待确认：同为放大卡片，但不属于进行中
      let pendingInput = input('localsend-receive', 'awaiting')
      pendingInput.dataFlow = SessionDataFlow.inbound
      pendingInput.stage = SessionStage.awaitingConfirmation
      let pending = createSession(pendingInput)
      expect(rowIsExpanded(liveSessionRow(pending))).assertTrue()
      expect(rowIsActive(liveSessionRow(pending))).assertFalse()
      // 终态与持久化历史：紧凑卡片
      finish(active.id, SessionStage.succeeded)
      expect(rowIsExpanded(liveSessionRow(active))).assertFalse()
      expect(rowIsActive(liveSessionRow(active))).assertFalse()
      expect(rowIsExpanded(historyEntryRow(historyEntry('hist-expanded', Date.now())))).assertFalse()
      resetSessionDomain()
    })

    it('rowCurrentFileInfo_activeAndPendingFileRows', 0, () => {
      resetSessionDomain()
      let fileInput = input('localsend-send', 'active-files')
      fileInput.files = [{
        fileId: 'f1',
        fileName: 'a.mp4',
        fileType: 'video/mp4',
        totalBytes: 100
      }, {
        fileId: 'f2',
        fileName: 'b.jpg',
        fileType: 'image/jpeg',
        totalBytes: 100
      }, {
        fileId: 'f3',
        fileName: 'c.pdf',
        fileType: 'application/pdf',
        totalBytes: 100
      }]
      let s = createSession(fileInput)
      // 尚未产生进度：取首个等待中文件，多文件时右侧给 n / m 序号
      let first = rowCurrentFileInfo(liveSessionRow(s))
      expect(first !== undefined).assertTrue()
      expect(first?.fileName).assertEqual('a.mp4')
      expect(first?.fileType).assertEqual('video/mp4')
      expect(first?.index).assertEqual(1)
      expect(first?.total).assertEqual(3)
      expect(first?.completed).assertEqual(0)
      expect(resourceIdOf(first?.countLabel ?? ''))
        .assertEqual($r('app.string.transfer_center_file_progress', 0, 3).id)
      // 第 1 个完成、第 2 个传输中：取正在传输的文件，完成计数只随已完成文件增长
      updateFileProgress(s.id, 'f1', 100, 100)
      updateFileProgress(s.id, 'f2', 50, 100)
      let second = rowCurrentFileInfo(liveSessionRow(s))
      expect(second !== undefined).assertTrue()
      expect(second?.fileName).assertEqual('b.jpg')
      expect(second?.fileType).assertEqual('image/jpeg')
      expect(second?.index).assertEqual(2)
      expect(second?.total).assertEqual(3)
      expect(second?.completed).assertEqual(1)
      expect(resourceIdOf(second?.countLabel ?? ''))
        .assertEqual($r('app.string.transfer_center_file_progress', 1, 3).id)
      // 第 2 个完成、第 3 个等待中：取首个等待中文件，完成计数为 2
      updateFileProgress(s.id, 'f2', 100, 100)
      let third = rowCurrentFileInfo(liveSessionRow(s))
      expect(third !== undefined).assertTrue()
      expect(third?.fileName).assertEqual('c.pdf')
      expect(third?.index).assertEqual(3)
      expect(third?.completed).assertEqual(2)
      expect(resourceIdOf(third?.countLabel ?? ''))
        .assertEqual($r('app.string.transfer_center_file_progress', 2, 3).id)
      // 终态不展示当前文件
      finish(s.id, SessionStage.succeeded)
      expect(rowCurrentFileInfo(liveSessionRow(s)) === undefined).assertTrue()
      // 单文件不展示计数文案
      resetSessionDomain()
      let singleInput = input('localsend-send', 'single-file')
      singleInput.files = [{
        fileId: 's1',
        fileName: 'only.bin',
        fileType: 'application/octet-stream',
        totalBytes: 10
      }]
      let single = createSession(singleInput)
      let singleInfo = rowCurrentFileInfo(liveSessionRow(single))
      expect(singleInfo !== undefined).assertTrue()
      expect(singleInfo?.countLabel === undefined).assertTrue()

      // 待确认文件会话：展示首个文件，右侧为文件总数文案（非 n / m）
      let pendingInput = input('localsend-receive', 'pending-file')
      pendingInput.dataFlow = SessionDataFlow.inbound
      pendingInput.stage = SessionStage.awaitingConfirmation
      pendingInput.files = [{
        fileId: 'p1',
        fileName: 'p.bin',
        fileType: '',
        totalBytes: 10
      }, {
        fileId: 'p2',
        fileName: 'q.bin',
        fileType: '',
        totalBytes: 20
      }]
      let pending = createSession(pendingInput)
      let pendingInfo = rowCurrentFileInfo(liveSessionRow(pending))
      expect(pendingInfo !== undefined).assertTrue()
      expect(pendingInfo?.fileName).assertEqual('p.bin')
      expect(pendingInfo?.index).assertEqual(1)
      expect(pendingInfo?.total).assertEqual(2)
      expect(resourceIdOf(pendingInfo?.countLabel ?? ''))
        .assertEqual($r('app.string.transfer_center_file_count', 2).id)

      // 文本消息会话：不走文件信息（由当前文件行的文本分支展示）
      let textInput = input('localsend-send', 'text-file')
      textInput.textMessage = true
      textInput.files = [{
        fileId: 't1',
        fileName: 'message.txt',
        fileType: 'text/plain',
        totalBytes: 10
      }]
      let textSession = createSession(textInput)
      expect(rowCurrentFileInfo(liveSessionRow(textSession)) === undefined).assertTrue()
      expect(rowIsTextMessage(liveSessionRow(textSession))).assertTrue()

      // 声明文件总数与占位清单不一致（清单未回填）：仍展示占位文件，右侧为声明总数文案
      let placeholderInput = input('mta-receive', 'placeholder')
      placeholderInput.dataFlow = SessionDataFlow.inbound
      placeholderInput.initiatedBy = SessionInitiator.remote
      placeholderInput.files = [{
        fileId: 'mta-main',
        fileName: 'a.zip…',
        fileType: 'application/zip',
        totalBytes: 100
      }]
      placeholderInput.declaredFileCount = 3
      let placeholder = createSession(placeholderInput)
      let placeholderInfo = rowCurrentFileInfo(liveSessionRow(placeholder))
      expect(placeholderInfo !== undefined).assertTrue()
      expect(placeholderInfo?.fileName).assertEqual('a.zip…')
      expect(resourceIdOf(placeholderInfo?.countLabel ?? ''))
        .assertEqual($r('app.string.transfer_center_file_count', 3).id)
      // 清单回填（声明值清零）后恢复 n / m 序号
      expect(setSessionFiles(placeholder.id, [{
        fileId: 'mta-0',
        fileName: 'a.txt',
        fileType: 'text/plain',
        totalBytes: 40
      }, {
        fileId: 'mta-1',
        fileName: 'b.txt',
        fileType: 'text/plain',
        totalBytes: 60
      }])).assertTrue()
      let backfilled = rowCurrentFileInfo(liveSessionRow(placeholder))
      expect(backfilled !== undefined).assertTrue()
      expect(backfilled?.total).assertEqual(2)
      expect(backfilled?.completed).assertEqual(0)
      expect(resourceIdOf(backfilled?.countLabel ?? ''))
        .assertEqual($r('app.string.transfer_center_file_progress', 0, 2).id)
      resetSessionDomain()
    })

    it('displayStage_outboundAwaitingPeerConfirm', 0, () => {
      resetSessionDomain()
      // 本地发起的外发文件会话：尚未收到对端确认事件时展示为待确认
      let sendInput = input('localsend-send', 'wait-send')
      sendInput.files = [{
        fileId: 'f',
        fileName: 'a.bin',
        fileType: '',
        totalBytes: 100
      }]
      let send = createSession(sendInput)
      expect(displayStageOf(send)).assertEqual(SessionStage.awaitingConfirmation)
      expect(rowDisplayStage(liveSessionRow(send))).assertEqual(SessionStage.awaitingConfirmation)
      expect(rowIsAwaitingDisplay(liveSessionRow(send))).assertTrue()
      // 对端确认事件（prepare-upload 成功）到达即切为传输中，不等待首个字节进度
      markPeerAccepted(send.id)
      expect(displayStageOf(send)).assertEqual(SessionStage.active)
      expect(rowDisplayStage(liveSessionRow(send))).assertEqual(SessionStage.active)
      expect(rowIsAwaitingDisplay(liveSessionRow(send))).assertFalse()
      // 后续字节进度仍为传输中
      updateFileProgress(send.id, 'f', 10, 100)
      expect(displayStageOf(send)).assertEqual(SessionStage.active)

      // 未收到确认事件时，首个字节进度作为回退同样切为传输中
      resetSessionDomain()
      let fallbackInput = input('localsend-send', 'fallback-send')
      fallbackInput.files = [{
        fileId: 'f2',
        fileName: 'b.bin',
        fileType: '',
        totalBytes: 100
      }]
      let fallback = createSession(fallbackInput)
      expect(displayStageOf(fallback)).assertEqual(SessionStage.awaitingConfirmation)
      updateFileProgress(fallback.id, 'f2', 10, 100)
      expect(displayStageOf(fallback)).assertEqual(SessionStage.active)

      // 校验和准备态不属于等待对端确认
      resetSessionDomain()
      let prepInput = input('localsend-send', 'prep-send')
      prepInput.files = [{
        fileId: 'pf',
        fileName: 'p.bin',
        fileType: '',
        totalBytes: 100
      }]
      let prep = createSession(prepInput)
      setPrepProgress(prep.id, 10, 100)
      expect(displayStageOf(prep)).assertEqual(SessionStage.active)
      expect(rowIsAwaitingDisplay(liveSessionRow(prep))).assertFalse()

      // 接收方向的进行中不按待确认展示
      resetSessionDomain()
      let recvInput = input('localsend-receive', 'recv-active')
      recvInput.dataFlow = SessionDataFlow.inbound
      let recv = createSession(recvInput)
      expect(displayStageOf(recv)).assertEqual(SessionStage.active)
      // 无字节进度能力的发送会话（如单条文本发送）：确认前待确认，确认后传输中
      let textInput = input('localsend-send', 'text-send-noprogress')
      textInput.capabilities = withByteProgress(false)
      let textSend = createSession(textInput)
      expect(displayStageOf(textSend)).assertEqual(SessionStage.awaitingConfirmation)
      markPeerAccepted(textSend.id)
      expect(displayStageOf(textSend)).assertEqual(SessionStage.active)
      // 网页下载（远程发起的外发会话）不按待确认展示
      let webInput = input('web-download', 'web-dl')
      webInput.dataFlow = SessionDataFlow.outbound
      webInput.initiatedBy = SessionInitiator.remote
      let web = createSession(webInput)
      expect(displayStageOf(web)).assertEqual(SessionStage.active)

      // 真实待确认与终态不受展示规则影响
      resetSessionDomain()
      let pendingInput = input('localsend-receive', 'pending-stage')
      pendingInput.dataFlow = SessionDataFlow.inbound
      pendingInput.stage = SessionStage.awaitingConfirmation
      let pending = createSession(pendingInput)
      expect(displayStageOf(pending)).assertEqual(SessionStage.awaitingConfirmation)
      finish(pending.id, SessionStage.declined)
      expect(displayStageOf(pending)).assertEqual(SessionStage.declined)
      // 历史行回退终态快照
      expect(rowDisplayStage(historyEntryRow(historyEntry('hist-display', Date.now()))))
        .assertEqual(SessionStage.succeeded)
      resetSessionDomain()
    })

    it('textMessageRow_currentLineUsesPreviewOrLabel', 0, () => {
      registerAdapter(textRowAdapter)
      resetSessionDomain()
      // 文本消息：当前文件行展示文本内容预览
      let textInput = input(TEXT_ROW_KEY, 'text-line')
      textInput.stage = SessionStage.awaitingConfirmation
      let textRow = liveSessionRow(createSession(textInput))
      expect(rowIsTextMessage(textRow)).assertTrue()
      expect(rowCurrentFileInfo(textRow) === undefined).assertTrue()
      let line: string = rowTextCurrentLine(textRow) as string
      expect(line).assertEqual('文本内容')
      // 无预览的文本标记会话：回退本地化「文本」标签
      resetSessionDomain()
      let markInput = input('localsend-send', 'text-mark')
      markInput.textMessage = true
      let markRow = liveSessionRow(createSession(markInput))
      expect(rowIsTextMessage(markRow)).assertTrue()
      expect(resourceIdOf(rowTextCurrentLine(markRow)))
        .assertEqual($r('app.string.transfer_center_text_label').id)
      // 普通文件会话不是文本消息
      let fileRow = liveSessionRow(createSession(input('localsend-send', 'normal-line')))
      expect(rowIsTextMessage(fileRow)).assertFalse()
      resetSessionDomain()
    })

    it('liveSpeedAndEta_unavailableWithoutProgress', 0, () => {
      resetSessionDomain()
      let s = createSession(input('localsend-send', 'speed-empty'))
      let vm = new TransferCenterViewModel()
      vm.refresh()
      // 未产生字节进度：不展示速度与剩余时间
      expect(vm.liveSpeedText(liveSessionRow(s))).assertEqual('')
      expect(vm.liveEtaText(liveSessionRow(s))).assertEqual('')
      // 历史行不展示
      expect(vm.liveSpeedText(historyEntryRow(historyEntry('hist-speed', Date.now())))).assertEqual('')
      expect(vm.liveEtaText(historyEntryRow(historyEntry('hist-speed', Date.now())))).assertEqual('')
      vm.stop()
      resetSessionDomain()
    })

    it('rowDeletable_terminalAndHistory_deletable_activeAndPendingNot', 0, () => {
      // 持久化历史行恒可勾选删除
      expect(rowDeletable(historyEntryRow(historyEntry('hist-1', 1000)))).assertTrue()
      // 终态可见会话行可勾选删除
      let terminal = createSession(input('localsend-send', 'done'))
      finish(terminal.id, SessionStage.succeeded)
      expect(rowDeletable(liveSessionRow(terminal))).assertTrue()
      // 进行中与待确认会话不可勾选：这两类会话对应动作是取消 / 拒绝，「删除」对其无意义
      let active = createSession(input('localsend-send', 'running'))
      expect(rowDeletable(liveSessionRow(active))).assertFalse()
      let pending = createSession(input('localsend-send', 'awaiting'))
      setStage(pending.id, SessionStage.awaitingConfirmation)
      expect(rowDeletable(liveSessionRow(pending))).assertFalse()
      resetRegistry()
    })

    it('selection_enterExitAndToggleSelect_trackBySessionId', 0, () => {
      resetSessionDomain()
      let s1 = createSession(input('localsend-send', 'a'))
      finish(s1.id, SessionStage.succeeded)
      let s2 = createSession(input('localsend-send', 'b'))
      finish(s2.id, SessionStage.failed)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      // 长按进入多选并选中该条
      vm.enterSelection(s1.id)
      expect(vm.selectionMode).assertTrue()
      expect(vm.isSelected(s1.id)).assertTrue()
      expect(vm.selectedCount).assertEqual(1)
      // 点击切换：再次点击取消勾选，点击另一条为追加
      vm.toggleSelect(s1.id)
      expect(vm.isSelected(s1.id)).assertFalse()
      vm.toggleSelect(s2.id)
      expect(vm.selectedCount).assertEqual(1)
      // 全选 / 取消全选
      vm.toggleSelectAll()
      expect(vm.allSelected).assertTrue()
      expect(vm.selectedCount).assertEqual(2)
      vm.toggleSelectAll()
      expect(vm.selectedCount).assertEqual(0)
      // 退出多选清空勾选
      vm.enterSelection(s1.id)
      vm.exitSelection()
      expect(vm.selectionMode).assertFalse()
      expect(vm.selectedCount).assertEqual(0)
      vm.stop()
      resetSessionDomain()
    })

    it('selection_nonDeletableRow_entersModeWithoutCheck', 0, () => {
      resetSessionDomain()
      let active = createSession(input('localsend-send', 'running'))
      let done = createSession(input('localsend-send', 'done'))
      finish(done.id, SessionStage.succeeded)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      // 长按不可勾选行（进行中会话）同样进入多选，但不勾选自身
      vm.enterSelection(active.id)
      expect(vm.selectionMode).assertTrue()
      expect(vm.isSelected(active.id)).assertFalse()
      expect(vm.selectedCount).assertEqual(0)
      // 进入多选后仍可勾选同列表中其他可删除的行（无需先长按一条可勾选行）
      vm.toggleSelect(done.id)
      expect(vm.selectedCount).assertEqual(1)
      expect(vm.isSelected(done.id)).assertTrue()
      // 点击不可勾选行不产生勾选（提示由表现层给出）
      vm.toggleSelect(active.id)
      expect(vm.isSelected(active.id)).assertFalse()
      expect(vm.selectedCount).assertEqual(1)
      vm.exitSelection()
      vm.stop()
      resetSessionDomain()
    })

    it('selection_refreshKeepsMode_whenOnlyNonDeletableRowsRemain', 0, () => {
      resetSessionDomain()
      let active = createSession(input('localsend-send', 'running'))
      let vm = new TransferCenterViewModel()
      vm.refresh()
      vm.enterSelection(active.id)
      expect(vm.selectionMode).assertTrue()
      // 数据刷新后仍只有进行中会话：保留多选（行仍存在，只是全部不可勾选）
      vm.refresh()
      expect(vm.selectionMode).assertTrue()
      // 全选在无可勾选行时为空操作
      vm.toggleSelectAll()
      expect(vm.selectedCount).assertEqual(0)
      vm.stop()
      resetSessionDomain()
    })

    it('selection_selectAll_skipsNonDeletableRows', 0, () => {
      resetSessionDomain()
      let done1 = createSession(input('localsend-send', 'done-1'))
      finish(done1.id, SessionStage.succeeded)
      let done2 = createSession(input('localsend-send', 'done-2'))
      finish(done2.id, SessionStage.failed)
      let running = createSession(input('localsend-send', 'running'))
      let vm = new TransferCenterViewModel()
      vm.refresh()
      vm.enterSelection(done1.id)
      // 全选前：仅长按行被勾选，尚未全选
      expect(vm.selectedCount).assertEqual(1)
      expect(vm.allSelected).assertFalse()
      vm.toggleSelectAll()
      // 全选只覆盖可勾选行：进行中会话既不被勾选也不计入全选判定
      expect(vm.selectedCount).assertEqual(2)
      expect(vm.allSelected).assertTrue()
      expect(vm.isSelected(running.id)).assertFalse()
      vm.stop()
      resetSessionDomain()
    })

    it('viewModel_deleteSelected_removesOnlySelectedRows', 0, () => {
      resetSessionDomain()
      let s1 = createSession(input('localsend-send', 'a'))
      finish(s1.id, SessionStage.succeeded)
      let s2 = createSession(input('localsend-send', 'b'))
      finish(s2.id, SessionStage.failed)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      expect(countRowsForSession(vm, s1.id)).assertEqual(1)
      expect(countRowsForSession(vm, s2.id)).assertEqual(1)
      vm.enterSelection(s1.id)
      vm.deleteSelected()
      vm.refresh()
      // 仅所选行消失，未选行保留
      expect(countRowsForSession(vm, s1.id)).assertEqual(0)
      expect(countRowsForSession(vm, s2.id)).assertEqual(1)
      // 删除后退出多选且勾选清空
      expect(vm.selectionMode).assertFalse()
      expect(vm.selectedCount).assertEqual(0)
      vm.stop()
      resetSessionDomain()
    })

    it('viewModel_deleteSelected_emptySelection_noOp', 0, () => {
      resetSessionDomain()
      let s = createSession(input('localsend-send', 'a'))
      finish(s.id, SessionStage.succeeded)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      // 无勾选时不执行删除，行保留
      vm.deleteSelected()
      vm.refresh()
      expect(countRowsForSession(vm, s.id)).assertEqual(1)
      vm.stop()
      resetSessionDomain()
    })

    it('viewModel_pruneSelection_dropsRowsRemovedByClearHistory', 0, () => {
      resetSessionDomain()
      let s = createSession(input('localsend-send', 'a'))
      finish(s.id, SessionStage.succeeded)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      vm.enterSelection(s.id)
      expect(vm.selectedCount).assertEqual(1)
      // 会话行在多选期间被清除（此处走全量清除入口）：下次 refresh 剔除失效勾选并退出多选
      vm.clearHistory()
      vm.refresh()
      expect(vm.selectedCount).assertEqual(0)
      expect(vm.selectionMode).assertFalse()
      vm.stop()
      resetSessionDomain()
    })

    it('viewModel_pruneSelection_exitsMode_whenOnlyEmptyStateRowRemains', 0, () => {
      resetSessionDomain()
      // 空态本身占一行（composeRows），故「列表为空」不等于 rows.length === 0：
      // 退出多选须以「无会话行」为判据，否则清空历史后多选态会残留
      let emptyVm = new TransferCenterViewModel()
      emptyVm.refresh()
      expect(emptyVm.rows.length).assertEqual(1)
      expect(emptyVm.rows[0].kind).assertEqual(ROW_EMPTY)

      // 有会话行时进入多选，再全量清除 → 只剩空态行 → 应退出多选
      let s = createSession(input('localsend-send', 'a'))
      finish(s.id, SessionStage.succeeded)
      let vm = new TransferCenterViewModel()
      vm.refresh()
      vm.enterSelection(s.id)
      expect(vm.selectionMode).assertTrue()
      vm.clearHistory()
      vm.refresh()
      expect(vm.rows.length).assertEqual(1)
      expect(vm.rows[0].kind).assertEqual(ROW_EMPTY)
      expect(vm.selectionMode).assertFalse()
      expect(vm.selectedCount).assertEqual(0)
      vm.stop()
      resetSessionDomain()
    })

    it('fileCountText_singleTextFile_showsFileCount_textMessageShowsLabel', 0, () => {
      resetRegistry()
      // 单文本文件但不是文本消息：按文件数量展示，不冒用「文本」标签
      let textFiles: Array<SessionFile> = [sessionFileOf('note.txt', 'text/plain')]
      let liveRow = liveSessionRow(createSession(inputWithFiles('txt-live', textFiles)))
      expect(fileCountTextId(liveRow)).assertEqual($r('app.string.transfer_center_file_count', 1).id)
      let historyRow = historyEntryRow(
        historyEntryWithFiles('txt-hist', [historyFileOf('note.txt', 'text/plain')]))
      expect(fileCountTextId(historyRow)).assertEqual($r('app.string.transfer_center_file_count', 1).id)

      // 文本消息：实时行与历史行均使用「文本」标签
      let messageInput = inputWithFiles('msg-live', textFiles)
      messageInput.textMessage = true
      let messageRow = liveSessionRow(createSession(messageInput))
      expect(fileCountTextId(messageRow)).assertEqual($r('app.string.transfer_center_text_label').id)
      let messageHistory = historyEntryWithFiles('msg-hist',
        [historyFileOf('note.txt', 'text/plain')])
      messageHistory.textMessage = true
      expect(fileCountTextId(historyEntryRow(messageHistory)))
        .assertEqual($r('app.string.transfer_center_text_label').id)
      resetRegistry()
    })

    it('fileCountText_multiFileOrNonText_keepsFileCount', 0, () => {
      resetRegistry()
      // 多文件（含文本类）：一律显示文件数量，不显示「文本」
      let multiFiles: Array<SessionFile> = [
        sessionFileOf('note.txt', 'text/plain'),
        sessionFileOf('pic.png', 'image/png')
      ]
      let multiLive = liveSessionRow(createSession(inputWithFiles('multi-live', multiFiles)))
      expect(fileCountTextId(multiLive)).assertEqual($r('app.string.transfer_center_file_count', 2).id)
      let multiHistory = historyEntryRow(historyEntryWithFiles('multi-hist', [
        historyFileOf('note.txt', 'text/plain'),
        historyFileOf('pic.png', 'image/png')
      ]))
      expect(fileCountTextId(multiHistory)).assertEqual($r('app.string.transfer_center_file_count', 2).id)

      // 单非文本文件：显示文件数量
      let binaryFiles: Array<SessionFile> = [sessionFileOf('archive.bin', 'application/octet-stream')]
      let binaryLive = liveSessionRow(createSession(inputWithFiles('binary-live', binaryFiles)))
      expect(fileCountTextId(binaryLive)).assertEqual($r('app.string.transfer_center_file_count', 1).id)
      let binaryHistory = historyEntryRow(historyEntryWithFiles('binary-hist',
        [historyFileOf('archive.bin', 'application/octet-stream')]))
      expect(fileCountTextId(binaryHistory)).assertEqual($r('app.string.transfer_center_file_count', 1).id)

      // 无文件：保持文件数量（0）
      let emptyLive = liveSessionRow(createSession(input('localsend-send', 'empty-live')))
      expect(fileCountTextId(emptyLive)).assertEqual($r('app.string.transfer_center_file_count', 0).id)
      resetRegistry()
    })

    it('mtaReceiveDeclaredFileCount_liveRowBeforeBackfill', 0, () => {
      resetSessionDomain()
      // MTA 接收下载前只有一条占位条目，但请求已声明文件总数：实时行按声明值展示
      let pendingInput = input('mta-receive', 'mta-declared')
      pendingInput.dataFlow = SessionDataFlow.inbound
      pendingInput.initiatedBy = SessionInitiator.remote
      pendingInput.files = [{
        fileId: 'mta-main',
        fileName: 'a.zip…',
        fileType: 'application/zip',
        totalBytes: 100
      }]
      pendingInput.declaredFileCount = 3
      let pending = createSession(pendingInput)
      expect(fileCountTextId(liveSessionRow(pending)))
        .assertEqual($r('app.string.transfer_center_file_count', 3).id)
      // 真实清单回填后以真实条数为准（声明值清零）
      expect(setSessionFiles(pending.id, [{
        fileId: 'mta-0',
        fileName: 'a.txt',
        fileType: 'text/plain',
        totalBytes: 40
      },
        {
          fileId: 'mta-1',
          fileName: 'b.txt',
          fileType: 'text/plain',
          totalBytes: 60
        }])).assertTrue()
      expect(fileCountTextId(liveSessionRow(pending)))
        .assertEqual($r('app.string.transfer_center_file_count', 2).id)

      // 终态未回填：回退占位清单条数，与归档历史同规则
      resetRegistry()
      let failedInput = input('mta-receive', 'mta-declared-failed')
      failedInput.dataFlow = SessionDataFlow.inbound
      failedInput.initiatedBy = SessionInitiator.remote
      failedInput.files = [{
        fileId: 'mta-main',
        fileName: 'a.zip…',
        fileType: 'application/zip',
        totalBytes: 100
      }]
      failedInput.declaredFileCount = 3
      let failed = createSession(failedInput)
      finish(failed.id, SessionStage.failed)
      expect(fileCountTextId(liveSessionRow(failed)))
        .assertEqual($r('app.string.transfer_center_file_count', 1).id)
      resetSessionDomain()
    })

    it('mtaReceiveBackfill_fileCountText_matchesRealFiles_liveAndHistory', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      // 互传接收完成：会话以真实逐文件清单回填（创建期单条占位条目被整体替换）
      let multiInput = input('mta-receive', 'mta-real-multi')
      multiInput.dataFlow = SessionDataFlow.inbound
      multiInput.initiatedBy = SessionInitiator.remote
      let multi = createSession(multiInput)
      expect(setSessionFiles(multi.id, [
        {
          fileId: 'mta-0',
          fileName: 'photo.jpg',
          fileType: 'image/jpeg',
          totalBytes: 10,
          path: '/d/photo.jpg'
        },
        {
          fileId: 'mta-1',
          fileName: 'note.txt',
          fileType: 'text/plain',
          totalBytes: 20,
          path: '/d/note.txt'
        },
        {
          fileId: 'mta-2',
          fileName: 'clip.mp4',
          fileType: 'video/mp4',
          totalBytes: 30,
          path: '/d/clip.mp4'
        }
      ])).assertTrue()
      // 任务列表实时行文件数量文案 = 真实文件数（3）
      expect(fileCountTextId(liveSessionRow(multi)))
        .assertEqual($r('app.string.transfer_center_file_count', 3).id)
      // 归档后历史行与实时行同规则
      finish(multi.id, SessionStage.succeeded)
      let entries = getHistory()
      let matched = false
      for (let i = 0; i < entries.length; i++) {
        if (entries[i].sessionId === multi.id) {
          matched = true
          expect(entries[i].fileCount).assertEqual(3)
          expect(fileCountTextId(historyEntryRow(entries[i])))
            .assertEqual($r('app.string.transfer_center_file_count', 3).id)
        }
      }
      expect(matched).assertTrue()

      // 单个文本类文件但不是文本消息：显示文件数量，不显示「文本」
      resetRegistry()
      let singleInput = input('mta-receive', 'mta-real-single')
      singleInput.dataFlow = SessionDataFlow.inbound
      singleInput.initiatedBy = SessionInitiator.remote
      let single = createSession(singleInput)
      expect(setSessionFiles(single.id, [{
        fileId: 'mta-0',
        fileName: 'note.txt',
        fileType: 'text/plain',
        totalBytes: 20,
        path: '/d/note.txt'
      }])).assertTrue()
      expect(fileCountTextId(liveSessionRow(single)))
        .assertEqual($r('app.string.transfer_center_file_count', 1).id)

      resetRegistry()
      resetSessionHistoryCache()
    })

    it('describeCenterRows_threeDistinctSessions_eachLineOwnContent', 0, () => {
      // 三条会话：标识 / 时间 / 阶段各异（成功 / 失败 / 被拒）
      let e1 = historyEntry('sess-a', 1790011787000)
      let e2 = historyEntry('sess-b', 1790011801000)
      e2.outcome = SessionHistoryOutcome.failed
      let e3 = historyEntry('sess-c', 1790011817000)
      e3.outcome = SessionHistoryOutcome.declined
      let r1 = historyEntryRow(e1)
      let r2 = historyEntryRow(e2)
      let r3 = historyEntryRow(e3)
      let rows: Array<CenterRow> = [centerRowOf(r1), centerRowOf(r2), centerRowOf(r3)]

      let text = describeCenterRows(rows)
      expect(text.indexOf('行数=3') === 0).assertTrue()
      let segments = text.split(' [')
      expect(segments.length).assertEqual(4)
      // 每行摘要互不相同（作为「数据侧正确」的对照基线）
      expect(segments[1] === segments[2]).assertFalse()
      expect(segments[2] === segments[3]).assertFalse()
      expect(segments[1] === segments[3]).assertFalse()
      // 每行的会话标识与其时间 / 阶段同属一条会话
      expect(segments[1].indexOf('会话标识=' + r1.sessionId) >= 0).assertTrue()
      expect(segments[1].indexOf('时间=' + r1.timeText) >= 0).assertTrue()
      expect(segments[1].indexOf(`阶段=${SessionStage.succeeded}`) >= 0).assertTrue()
      expect(segments[2].indexOf('会话标识=' + r2.sessionId) >= 0).assertTrue()
      expect(segments[2].indexOf('时间=' + r2.timeText) >= 0).assertTrue()
      expect(segments[2].indexOf(`阶段=${SessionStage.failed}`) >= 0).assertTrue()
      expect(segments[3].indexOf('会话标识=' + r3.sessionId) >= 0).assertTrue()
      expect(segments[3].indexOf('时间=' + r3.timeText) >= 0).assertTrue()
      expect(segments[3].indexOf(`阶段=${SessionStage.declined}`) >= 0).assertTrue()
    })

    it('describeCenterRows_boundariesAndConsistency', 0, () => {
      resetRegistry()
      // 空序列：行数 0，无行标记
      let emptyText = describeCenterRows([])
      expect(emptyText).assertEqual('行数=0')
      expect(describedRowCount(emptyText)).assertEqual(0)

      // 单行
      let s = createSession(input('localsend-send', 'a'))
      let singleRows: Array<CenterRow> = [centerRowOf(liveSessionRow(s))]
      let singleText = describeCenterRows(singleRows)
      expect(singleText.indexOf('行数=1') === 0).assertTrue()
      expect(describedRowCount(singleText)).assertEqual(1)

      // 含空态标记：空态行无会话对象，以类别标记，仍计为一行
      let emptyRow: CenterRow = { key: 'empty', kind: ROW_EMPTY }
      let emptyStateText = describeCenterRows([emptyRow])
      expect(emptyStateText.indexOf('行数=1') === 0).assertTrue()
      expect(emptyStateText.indexOf('类别=' + ROW_EMPTY) >= 0).assertTrue()
      expect(describedRowCount(emptyStateText)).assertEqual(1)

      // 多行：描述行数与输入长度严格一致
      let b = createSession(input('localsend-send', 'b'))
      let c = createSession(input('localsend-send', 'c'))
      let manyRows: Array<CenterRow> = [
        centerRowOf(liveSessionRow(s)),
        centerRowOf(liveSessionRow(b)),
        centerRowOf(liveSessionRow(c))
      ]
      let manyText = describeCenterRows(manyRows)
      expect(manyText.indexOf('行数=3') === 0).assertTrue()
      expect(describedRowCount(manyText)).assertEqual(manyRows.length)
      resetRegistry()
    })

    it('rowDump_summaryAndAnomalySignals', 0, () => {
      resetRegistry()
      // 常态摘要：仅行数 / 剔除数 / 首尾标识，不含逐行明细
      let a = createSession(input('localsend-send', 'a'))
      let b = createSession(input('localsend-send', 'b'))
      let rows: Array<CenterRow> = [centerRowOf(liveSessionRow(a)), centerRowOf(liveSessionRow(b))]
      let summary = describeCenterRowsSummary(rows, 0)
      expect(summary.indexOf('行序列摘要') === 0).assertTrue()
      expect(summary.indexOf('行数=2') >= 0).assertTrue()
      expect(summary.indexOf('剔除=0') >= 0).assertTrue()
      expect(summary.indexOf('首=' + rows[0].key) >= 0).assertTrue()
      expect(summary.indexOf('尾=' + rows[rows.length - 1].key) >= 0).assertTrue()
      // 空序列摘要：首尾以占位符呈现，剔除数照常输出
      let emptySummary = describeCenterRowsSummary([], 3)
      expect(emptySummary.indexOf('行数=0') >= 0).assertTrue()
      expect(emptySummary.indexOf('剔除=3') >= 0).assertTrue()
      expect(emptySummary.indexOf('首=-') >= 0).assertTrue()
      expect(emptySummary.indexOf('尾=-') >= 0).assertTrue()
      // 重复标识检测：键唯一时不命中，同键两行命中（异常信号）
      expect(hasDuplicateRowKeys(rows)).assertFalse()
      let dupRows: Array<CenterRow> = [centerRowOf(liveSessionRow(a)), centerRowOf(liveSessionRow(a))]
      expect(hasDuplicateRowKeys(dupRows)).assertTrue()
      // 会话行不再输出冗余「键」字段（条目身份即会话标识）
      let full = describeCenterRows(rows)
      expect(full.indexOf('键=') < 0).assertTrue()
      resetRegistry()
    })
  })
}
