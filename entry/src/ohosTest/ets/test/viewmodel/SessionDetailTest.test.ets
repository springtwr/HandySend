import { describe, it, expect, beforeAll } from '@ohos/hypium'
import {
  SessionContentKind,
  SessionCreateInput,
  SessionCapabilities,
  SessionDataFlow,
  SessionFolderInfo,
  SessionDisplayDescriptor,
  SessionEventKind,
  SessionFile,
  SessionFileDescriptor,
  SessionFileStage,
  SessionHistoryOutcome,
  SessionInitiator,
  SessionStage,
  emptyPeer
} from '../../../../main/ets/model/transfer/TransferSession'
import {
  SESSION_HISTORY_SCHEMA_VERSION,
  SessionHistoryEntry,
  SessionHistoryFailure,
  SessionHistoryFileEntry
} from '../../../../main/ets/model/transfer/SessionHistory'
import {
  createSession,
  confirmSession,
  finish,
  getSession,
  resetRegistry,
  setSessionFiles,
  updateFileProgress,
  updateProtocolSessionId,
  updateSessionFilePath,
  updateSessionFileTargets
} from '../../../../main/ets/service/transfer/TransferSessionRegistry'
import {
  SessionAdapter, registerAdapter
} from '../../../../main/ets/service/transfer/adapters/SessionAdapter'
import {
  removeSessionHistoryByIds,
  resetSessionHistoryCache,
  sessionHistoryStore
} from '../../../../main/ets/service/transfer/SessionHistoryStore'
import {
  SessionDetailViewModel,
  SessionPreviewMode,
  decidePreviewMode
} from '../../../../main/ets/viewmodel/SessionDetailViewModel'
import { copyText } from '../../../../main/ets/utils/ClipboardUtil'
import { initAllPreferences } from '../../../../main/ets/utils/PreferencesUtil'
import { getTestAppContext } from '../helper/TestContext'
import { waitUntil, writeTestFileToSandbox } from '../helper/TestHelper'
import { TEXT_READ_MAX_BYTES } from '../../../../main/ets/utils/FileTextUtil'
import { SUMMARY_DETAIL_THRESHOLD } from '../../../../main/ets/model/TransferLimits'

const DETAIL_KEY: string = 'test-detail'
const TEXT_DETAIL_KEY: string = 'test-text-detail'
const TEXT_PREVIEW: string = '你好，这是一条文本消息'

let lastCancelled: string = ''

function testCapabilities(): SessionCapabilities {
  return {
    canCancel: true,
    canRetry: true,
    needsConfirm: true,
    hasByteProgress: true,
    canSaveToGallery: true,
    hasVerify: false
  };
}

const testAdapter: SessionAdapter = {
  key: DETAIL_KEY,
  initialize: (): void => {
  },
  getCapabilities: testCapabilities,
  getDisplayDescriptor: (sessionId: string): SessionDisplayDescriptor => {
    return {
      peerTitle: 'TestPeer',
      peerSubtitle: '10.0.0.1',
      badges: ['Model'],
      deviceType: 'mobile',
      directionLabel: '发送',
      supportsTextPreview: false
    };
  },
  confirm: (): void => {
  },
  decline: (): void => {
  },
  cancel: (sessionId: string): void => {
    lastCancelled = sessionId;
  },
  retry: (): void => {
  },
  dispose: (): void => {
  }
};

function input(): SessionCreateInput {
  return {
    protocolKey: DETAIL_KEY,
    protocolSessionId: 'p1',
    dataFlow: SessionDataFlow.outbound,
    initiatedBy: SessionInitiator.local,
    peer: emptyPeer(),
    files: [{
      fileId: 'f1',
      fileName: 'a',
      fileType: 'text/plain',
      totalBytes: 100
    }],
    capabilities: testCapabilities()
  }
}

// 文本消息适配器：正向动作（确认）即「接受文本」收尾，按成功终态并回接受语义
function textCapabilities(): SessionCapabilities {
  return {
    canCancel: true,
    canRetry: false,
    needsConfirm: true,
    hasByteProgress: false,
    canSaveToGallery: false,
    hasVerify: false
  };
}

const textAdapter: SessionAdapter = {
  key: TEXT_DETAIL_KEY,
  initialize: (): void => {
  },
  getCapabilities: textCapabilities,
  getDisplayDescriptor: (sessionId: string): SessionDisplayDescriptor => {
    return {
      peerTitle: 'TextPeer',
      peerSubtitle: '10.0.0.2',
      badges: [],
      deviceType: 'mobile',
      directionLabel: '接收',
      supportsTextPreview: true,
      textPreview: TEXT_PREVIEW
    };
  },
  confirm: (sessionId: string): void => {
    // 文本接受无下载流程、协议侧不产生终态信号，接受收尾即成功
    finish(sessionId, SessionStage.succeeded);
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

function textInput(): SessionCreateInput {
  return {
    protocolKey: TEXT_DETAIL_KEY,
    protocolSessionId: 'ptxt',
    dataFlow: SessionDataFlow.inbound,
    initiatedBy: SessionInitiator.remote,
    peer: emptyPeer(),
    files: [{
      fileId: 'f1',
      fileName: 'message.txt',
      fileType: 'text/plain',
      totalBytes: 5
    }],
    capabilities: textCapabilities(),
    stage: SessionStage.awaitingConfirmation,
    // 文本消息会话（区别于文件选择器选中的 .txt 文件）
    textMessage: true
  }
}

// 构造一条模拟 v6 前的旧历史条目并写入分段存储，随后失效内存缓存：
// 后续加载经真实读路径（偏好分段读取 → sanitizeHistory）重新加载
function seedLegacyHistoryEntry(entry: SessionHistoryEntry): void {
  let existing: Array<SessionHistoryEntry> = sessionHistoryStore.load()
  let next: Array<SessionHistoryEntry> = existing.slice()
  next.push(entry)
  sessionHistoryStore.persist(next)
  resetSessionHistoryCache()
}

export default function SessionDetailTest() {
  describe('SessionDetailTest', () => {
    beforeAll(() => {
      // 初始化偏好存储：历史条目取数用例依赖会话历史持久化
      let ctx = getTestAppContext()
      if (ctx !== undefined) {
        initAllPreferences(ctx)
      }
    })

    it('capabilities_driveActionAvailability', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      // 进行中：可取消；needsConfirm 但状态非待确认 → 不可确认
      expect(vm.canCancel()).assertTrue()
      expect(vm.canConfirm()).assertFalse()
      expect(vm.canDecline()).assertFalse()
      expect(vm.capabilities.canSaveToGallery).assertTrue()
      // 终态：不可取消
      finish(s.id, SessionStage.failed)
      vm.refresh()
      expect(vm.canCancel()).assertFalse()
      vm.unload()
      resetRegistry()
    })

    it('fileCount_usesDeclaredCountUntilRealListBackfilled', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let createInput = input()
      createInput.declaredFileCount = 3
      let s = createSession(createInput)
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      // 占位清单只有 1 条，但协议声明 3 个文件：详情按声明值展示
      expect(vm.detailFiles().length).assertEqual(1)
      expect(vm.fileCount()).assertEqual(3)
      // 真实清单回填后以真实条数为准
      expect(setSessionFiles(s.id, [{
        fileId: 'f1',
        fileName: 'a',
        fileType: 'text/plain',
        totalBytes: 40
      },
        {
          fileId: 'f2',
          fileName: 'b',
          fileType: 'text/plain',
          totalBytes: 60
        }])).assertTrue()
      vm.refresh()
      expect(vm.fileCount()).assertEqual(2)
      vm.unload()
      resetRegistry()
    })

    it('folderSession_exposesSummaryAndHidesPerFileMode', 0, () => {
      resetRegistry()
      let folder: SessionFolderInfo = {
        name: 'Photos',
        path: '/storage/Users/currentUser/Download/Photos',
        rootCount: 1,
        fileCount: 2,
        totalBytes: 30
      }
      let input: SessionCreateInput = {
        protocolKey: 'test-folder-detail',
        protocolSessionId: 'folder-detail',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peer: emptyPeer(),
        files: [{
          fileId: 'f1', fileName: 'Photos/a.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f2', fileName: 'Photos/b.txt', fileType: 'text/plain', totalBytes: 20
        }],
        capabilities: { canCancel: true, canRetry: false, needsConfirm: false, hasByteProgress: true,
          canSaveToGallery: false, hasVerify: false },
        contentKind: SessionContentKind.folder,
        folder: folder
      }
      let s = createSession(input)
      let vm: SessionDetailViewModel = new SessionDetailViewModel();
      vm.load(s.id);
      expect(vm.isFolderSession()).assertTrue();
      expect(vm.fileCount()).assertEqual(2);
      expect(vm.folderInfo() !== undefined).assertTrue();
      if (vm.folderInfo() !== undefined) {
        expect(vm.folderInfo()?.name).assertEqual('Photos');
      }
      // 文件夹在清单中是一条普通样式行，带聚合大小与进度
      let rows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(rows.length).assertEqual(1);
      if (rows.length === 1) {
        expect(rows[0].fileType).assertEqual('folder');
        expect(rows[0].fileName).assertEqual('Photos');
        expect(rows[0].folderFileCount).assertEqual(2);
        expect(rows[0].totalBytes).assertEqual(30);
        expect(rows[0].bytesSent).assertEqual(0);
      }
      updateFileProgress(s.id, 'f1', 10, 10);
      updateFileProgress(s.id, 'f2', 20, 20);
      vm.refresh();
      let progressed: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(progressed.length).assertEqual(1);
      if (progressed.length === 1) {
        expect(progressed[0].bytesSent).assertEqual(30);
        expect(progressed[0].stage).assertEqual(SessionFileStage.completed);
      }
      vm.unload();
      resetRegistry()
    })

    it('folderSession_partialFailed_rowShowsPartial', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      // 历史摘要中的文件夹聚合行借用会话整体结果：部分失败不得降级为整批失败
      let folder: SessionFolderInfo = {
        name: 'Photos',
        path: '/storage/Users/currentUser/Download/Photos',
        rootCount: 1,
        fileCount: 2,
        totalBytes: 30
      }
      let input: SessionCreateInput = {
        protocolKey: 'test-folder-partial',
        protocolSessionId: 'folder-partial',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peer: emptyPeer(),
        files: [{
          fileId: 'f1', fileName: 'Photos/a.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f2', fileName: 'Photos/b.txt', fileType: 'text/plain', totalBytes: 20
        }],
        capabilities: { canCancel: false, canRetry: false, needsConfirm: false, hasByteProgress: true,
          canSaveToGallery: false, hasVerify: false },
        contentKind: SessionContentKind.folder,
        folder: folder
      }
      let s = createSession(input)
      updateFileProgress(s.id, 'f1', 10, 10)
      finish(s.id, SessionStage.partiallyFailed, '部分文件失败')
      // 模拟会话回收：注册表清空后仅历史台账可读
      resetRegistry()
      let vm: SessionDetailViewModel = new SessionDetailViewModel();
      vm.load(s.id);
      expect(vm.isReadOnly()).assertTrue();
      let rows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(rows.length).assertEqual(1);
      if (rows.length === 1) {
        expect(rows[0].fileType).assertEqual('folder');
        expect(rows[0].stage).assertEqual(SessionFileStage.partiallyFailed);
      }
      vm.unload();
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('folderSession_multiRoot_partialRowsPerRoot', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      let folder: SessionFolderInfo = {
        name: '',
        path: '',
        rootCount: 2,
        fileCount: 3,
        totalBytes: 60,
        roots: [
          { name: 'A', path: '/storage/Users/currentUser/Download/A', fileCount: 2, totalBytes: 20 },
          { name: 'B', path: '/storage/Users/currentUser/Download/B', fileCount: 1, totalBytes: 40 }
        ]
      }
      let input: SessionCreateInput = {
        protocolKey: 'test-folder-multi',
        protocolSessionId: 'folder-multi',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peer: emptyPeer(),
        files: [{
          fileId: 'f1', fileName: 'A/a.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f2', fileName: 'A/b.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f3', fileName: 'B/c.txt', fileType: 'text/plain', totalBytes: 40
        }],
        capabilities: { canCancel: false, canRetry: false, needsConfirm: false, hasByteProgress: true,
          canSaveToGallery: false, hasVerify: false },
        contentKind: SessionContentKind.folder,
        folder: folder
      }
      let s = createSession(input)
      updateFileProgress(s.id, 'f1', 10, 10)
      updateFileProgress(s.id, 'f2', 10, 10)
      finish(s.id, SessionStage.partiallyFailed, 'B 根失败')
      // 模拟会话回收：注册表清空后仅历史台账可读
      resetRegistry()
      let vm: SessionDetailViewModel = new SessionDetailViewModel();
      vm.load(s.id);
      let rows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(rows.length).assertEqual(2);
      if (rows.length === 2) {
        expect(rows[0].fileName).assertEqual('A');
        expect(rows[0].path).assertEqual('/storage/Users/currentUser/Download/A');
        expect(rows[0].folderFileCount).assertEqual(2);
        expect(rows[0].stage).assertEqual(SessionFileStage.completed);
        expect(rows[1].fileName).assertEqual('B');
        expect(rows[1].path).assertEqual('/storage/Users/currentUser/Download/B');
        expect(rows[1].stage).assertEqual(SessionFileStage.failed);
        expect(vm.failedCountForFolder(rows[0])).assertEqual(0);
        expect(vm.failedCountForFolder(rows[1])).assertEqual(1);
        expect(vm.failedFilesForFolder(rows[1]).length).assertEqual(1);
      }
      vm.unload();
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('folderSession_multiRoot_mixedLooseFiles', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      let folder: SessionFolderInfo = {
        name: '',
        path: '',
        rootCount: 2,
        fileCount: 3,
        totalBytes: 60,
        looseFileCount: 1,
        looseBytes: 6,
        roots: [
          { name: 'A', path: '/storage/Users/currentUser/Download/A', fileCount: 2, totalBytes: 20 },
          { name: 'B', path: '/storage/Users/currentUser/Download/B', fileCount: 1, totalBytes: 40 }
        ]
      }
      let input: SessionCreateInput = {
        protocolKey: 'test-folder-mixed-multi',
        protocolSessionId: 'folder-mixed-multi',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peer: emptyPeer(),
        files: [{
          fileId: 'f1', fileName: 'A/a.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f2', fileName: 'A/b.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f3', fileName: 'B/c.txt', fileType: 'text/plain', totalBytes: 40
        }, {
          fileId: 'f4', fileName: 'loose.txt', fileType: 'text/plain', totalBytes: 6
        }],
        capabilities: { canCancel: false, canRetry: false, needsConfirm: false, hasByteProgress: true,
          canSaveToGallery: false, hasVerify: false },
        contentKind: SessionContentKind.folder,
        folder: folder
      }
      let s = createSession(input)
      finish(s.id, SessionStage.succeeded)
      resetRegistry()
      let vm: SessionDetailViewModel = new SessionDetailViewModel();
      vm.load(s.id);
      let rows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(rows.length).assertEqual(3);
      if (rows.length === 3) {
        expect(rows[0].fileName).assertEqual('A');
        expect(rows[1].fileName).assertEqual('B');
        expect(rows[2].fileName).assertEqual('loose.txt');
      }
      vm.unload();
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('folderSession_multiRoot_realtimeRows', 0, () => {
      resetRegistry()
      let folder: SessionFolderInfo = {
        name: '',
        path: '',
        rootCount: 2,
        fileCount: 3,
        totalBytes: 60,
        roots: [
          { name: 'A', path: '/storage/Users/currentUser/Download/A', fileCount: 2, totalBytes: 20 },
          { name: 'B', path: '/storage/Users/currentUser/Download/B', fileCount: 1, totalBytes: 40 }
        ]
      }
      let input: SessionCreateInput = {
        protocolKey: 'test-folder-live',
        protocolSessionId: 'folder-live',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peer: emptyPeer(),
        files: [{
          fileId: 'f1', fileName: 'A/a.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f2', fileName: 'A/b.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f3', fileName: 'B/c.txt', fileType: 'text/plain', totalBytes: 40
        }],
        capabilities: { canCancel: true, canRetry: false, needsConfirm: false, hasByteProgress: true,
          canSaveToGallery: false, hasVerify: false },
        contentKind: SessionContentKind.folder,
        folder: folder
      }
      let s = createSession(input)
      updateFileProgress(s.id, 'f1', 10, 10)
      updateFileProgress(s.id, 'f2', 10, 10)
      let vm: SessionDetailViewModel = new SessionDetailViewModel();
      vm.load(s.id);
      let rows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(rows.length).assertEqual(2);
      if (rows.length === 2) {
        expect(rows[0].stage).assertEqual(SessionFileStage.completed);
        expect(rows[0].bytesSent).assertEqual(20);
        expect(rows[1].stage).assertEqual(SessionFileStage.waiting);
        expect(rows[1].bytesSent).assertEqual(0);
      }
      // 进度推进后复用同一行对象，@Trace 字段更新驱动状态刷新
      let firstRow: SessionFile = rows[0];
      updateFileProgress(s.id, 'f3', 40, 40);
      vm.refresh();
      let updatedRows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(updatedRows[0] === firstRow).assertTrue();
      if (updatedRows.length === 2) {
        expect(updatedRows[1].stage).assertEqual(SessionFileStage.completed);
        expect(updatedRows[1].bytesSent).assertEqual(40);
      }
      vm.unload();
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('folderSession_receiveTargetsRename_refreshesRootsAndProgress', 0, () => {
      resetRegistry()
      let folder: SessionFolderInfo = {
        name: '',
        path: '',
        rootCount: 2,
        fileCount: 2,
        totalBytes: 30,
        roots: [
          { name: 'A', path: '/storage/Users/currentUser/Download/A', fileCount: 1, totalBytes: 10 },
          { name: 'B', path: '/storage/Users/currentUser/Download/B', fileCount: 1, totalBytes: 20 }
        ]
      }
      let input: SessionCreateInput = {
        protocolKey: 'test-folder-receive',
        protocolSessionId: 'folder-receive',
        dataFlow: SessionDataFlow.inbound,
        initiatedBy: SessionInitiator.remote,
        peer: emptyPeer(),
        files: [{
          fileId: 'f1', fileName: 'A/a.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f2', fileName: 'B/b.txt', fileType: 'text/plain', totalBytes: 20
        }],
        capabilities: { canCancel: true, canRetry: false, needsConfirm: false, hasByteProgress: true,
          canSaveToGallery: false, hasVerify: false },
        contentKind: SessionContentKind.folder,
        folder: folder
      }
      let s = createSession(input)
      let targetPaths: Record<string, string> = {};
      targetPaths['f1'] = '/storage/Users/currentUser/Download/A (1)/a.txt';
      targetPaths['f2'] = '/storage/Users/currentUser/Download/B (1)/b.txt';
      let targetNames: Record<string, string> = {};
      targetNames['f1'] = 'A (1)/a.txt';
      targetNames['f2'] = 'B (1)/b.txt';
      updateSessionFileTargets(s.id, targetPaths, targetNames)
      updateFileProgress(s.id, 'f1', 10, 10)
      updateFileProgress(s.id, 'f2', 20, 20)
      let vm: SessionDetailViewModel = new SessionDetailViewModel();
      vm.load(s.id);
      let rows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(rows.length).assertEqual(2);
      if (rows.length === 2) {
        expect(rows[0].fileName).assertEqual('A (1)');
        expect(rows[0].path).assertEqual('/storage/Users/currentUser/Download/A (1)');
        expect(rows[0].stage).assertEqual(SessionFileStage.completed);
        expect(rows[1].fileName).assertEqual('B (1)');
        expect(rows[1].stage).assertEqual(SessionFileStage.completed);
      }
      vm.unload();
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('mixedFolder_displaysFolderRowAndLooseFiles', 0, () => {
      resetRegistry()
      let folder: SessionFolderInfo = {
        name: 'Photos',
        path: '/storage/Users/currentUser/Download/Photos',
        rootCount: 1,
        fileCount: 2,
        totalBytes: 30,
        looseFileCount: 2,
        looseBytes: 12
      }
      let input: SessionCreateInput = {
        protocolKey: 'test-folder-detail',
        protocolSessionId: 'mixed-detail',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peer: emptyPeer(),
        files: [{
          fileId: 'f1', fileName: 'Photos/a.txt', fileType: 'text/plain', totalBytes: 10
        }, {
          fileId: 'f2', fileName: 'Photos/b.txt', fileType: 'text/plain', totalBytes: 20
        }, {
          fileId: 'f3', fileName: 'loose1.txt', fileType: 'text/plain', totalBytes: 6
        }, {
          fileId: 'f4', fileName: 'loose2.txt', fileType: 'text/plain', totalBytes: 6
        }],
        capabilities: { canCancel: true, canRetry: false, needsConfirm: false, hasByteProgress: true,
          canSaveToGallery: false, hasVerify: false },
        contentKind: SessionContentKind.folder,
        folder: folder
      }
      let s = createSession(input)
      let vm: SessionDetailViewModel = new SessionDetailViewModel();
      vm.load(s.id);
      expect(vm.folderHasLooseFiles()).assertTrue();
      let rows: Array<SessionFile> = vm.detailFilesForDisplay();
      // 一行文件夹聚合 + 两个独立文件
      expect(rows.length).assertEqual(3);
      if (rows.length === 3) {
        expect(rows[0].fileType).assertEqual('folder');
        expect(rows[0].fileName).assertEqual('Photos');
        expect(rows[0].folderFileCount).assertEqual(2);
        expect(rows[1].fileName).assertEqual('loose1.txt');
        expect(rows[2].fileName).assertEqual('loose2.txt');
      }
      updateFileProgress(s.id, 'f1', 10, 10);
      updateFileProgress(s.id, 'f2', 20, 20);
      updateFileProgress(s.id, 'f3', 6, 6);
      updateFileProgress(s.id, 'f4', 6, 6);
      vm.refresh();
      let doneRows: Array<SessionFile> = vm.detailFilesForDisplay();
      expect(doneRows.length).assertEqual(3);
      if (doneRows.length === 3) {
        expect(doneRows[0].bytesSent).assertEqual(30);
        expect(doneRows[0].stage).assertEqual(SessionFileStage.completed);
      }
      vm.unload();
      resetRegistry()
    })

    it('confirm_movesToActive_andTimelineGrows', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let createInput = input()
      createInput.stage = SessionStage.awaitingConfirmation
      createInput.capabilities = testCapabilities()
      let s = createSession(createInput)
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.canConfirm()).assertTrue()
      let before: number = vm.timeline.length
      confirmSession(s.id)
      vm.refresh()
      let current = getSession(s.id)
      expect(current !== undefined).assertTrue()
      if (current !== undefined) {
        expect(current.stage).assertEqual(SessionStage.active)
      }
      expect(vm.timeline.length > before).assertTrue()
      let hasConfirmed: boolean = false
      for (let i = 0; i < vm.timeline.length; i++) {
        if (vm.timeline[i].kind === SessionEventKind.confirmed) {
          hasConfirmed = true;
        }
      }
      expect(hasConfirmed).assertTrue()
      vm.unload()
      resetRegistry()
    })

    it('back_doesNotCancelSession', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      lastCancelled = ''
      let s = createSession(input())
      let vm = new SessionDetailViewModel()
      // 进入详情页仅订阅与刷新，不触发取消
      vm.load(s.id)
      vm.refresh()
      vm.unload()
      expect(lastCancelled.length).assertEqual(0)
      let current = getSession(s.id)
      expect(current !== undefined).assertTrue()
      if (current !== undefined) {
        expect(current.stage).assertEqual(SessionStage.active)
      }
      resetRegistry()
    })

    it('cancel_isExplicit_andDispatchesToAdapter', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      lastCancelled = ''
      let s = createSession(input())
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      vm.cancelTransfer()
      expect(lastCancelled).assertEqual(s.id)
      let current = getSession(s.id)
      if (current !== undefined) {
        expect(current.stage).assertEqual(SessionStage.cancelled)
      }
      vm.unload()
      resetRegistry()
    })

    it('displayDescriptor_fromAdapter', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.display.peerTitle).assertEqual('TestPeer')
      expect(vm.display.badges.length).assertEqual(1)
      vm.unload()
      resetRegistry()
    })

    it('meta_exposesLiveCompleteInfo', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let createInput = input()
      createInput.peer = {
        displayName: 'Peer',
        ip: '10.0.0.9',
        fingerprint: 'fp-1',
        deviceType: 'mobile',
        badges: ['Model X']
      }
      let s = createSession(createInput)
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      // 对端设备信息和标识统一取数
      expect(vm.meta.peerFingerprint).assertEqual('fp-1')
      expect(vm.meta.peerIp).assertEqual('10.0.0.9')
      expect(vm.meta.peerDeviceModel).assertEqual('Model X')
      expect(vm.meta.protocolSessionId).assertEqual('p1')
      expect(vm.meta.sessionId).assertEqual(s.id)
      // 逐文件清单与时间线
      expect(vm.detailFiles().length).assertEqual(1)
      expect(vm.detailTimeline().length > 0).assertTrue()
      // 终结后错误信息与错误码写入完整信息
      finish(s.id, SessionStage.failed, 'boom', 'E42')
      vm.refresh()
      expect(vm.meta.errorMessage).assertEqual('boom')
      expect(vm.meta.errorCode).assertEqual('E42')
      expect(vm.currentStage()).assertEqual(SessionStage.failed)
      vm.unload()
      resetRegistry()
    })

    it('meta_transferDurationMs_matchesTimelineScope_whenMsOverflow', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      // 复现偏差场景：start=..00.900, end=..02.100（实际 1200ms）。
      // 时间线显示 10:00:00 → 10:00:02（差 2 秒），传输耗时须按时间线口径为 2000ms
      s.transferStartedAt = 1000000000900
      finish(s.id, SessionStage.succeeded)
      let current = getSession(s.id)
      expect(current !== undefined).assertTrue()
      if (current !== undefined) {
        current.finishedAt = 1000000002100
      }
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.meta.transferDurationMs).assertEqual(2000)
      vm.unload()
      resetRegistry()
    })

    it('meta_transferDurationMs_matchesTimelineScope_withinSameSecond', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      // start=..00.900, end=..01.100（实际 200ms）：时间线显示差 1 秒，传输耗时须为 1000ms
      s.transferStartedAt = 1000000000900
      finish(s.id, SessionStage.succeeded)
      let current = getSession(s.id)
      expect(current !== undefined).assertTrue()
      if (current !== undefined) {
        current.finishedAt = 1000000001100
      }
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.meta.transferDurationMs).assertEqual(1000)
      vm.unload()
      resetRegistry()
    })

    it('meta_taskAndTransferDuration_splitAtFirstByte', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      // 创建于 ..00.900，首个字节进度在 ..01.900（等待 1 秒），终结于 ..03.900：
      // 任务耗时 = 创建 → 终结（3 秒），传输耗时 = 首个字节 → 终结（2 秒）
      s.startedAt = 1000000000900
      s.transferStartedAt = 1000000001900
      finish(s.id, SessionStage.succeeded)
      let current = getSession(s.id)
      expect(current !== undefined).assertTrue()
      if (current !== undefined) {
        current.finishedAt = 1000000003900
      }
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.meta.taskDurationMs).assertEqual(3000)
      expect(vm.meta.transferDurationMs).assertEqual(2000)
      vm.unload()
      resetRegistry()
    })

    it('meta_emptyProtocolSessionId_placeholderSemantics', 0, () => {
      resetRegistry()
      let createInput = input()
      createInput.protocolSessionId = ''
      let s = createSession(createInput)
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      // 该栏来源即会话上的协议会话 ID：为空时展示层统一降级为占位，不得回退为内部业务编号
      expect(vm.meta.protocolSessionId).assertEqual('')
      expect(vm.meta.protocolSessionId.indexOf('multi_') < 0).assertTrue()
      expect(vm.meta.sessionId).assertEqual(s.id)
      // 协议标识回填后发布变更通知，详情刷新为新值
      expect(updateProtocolSessionId(s.id, 'recv-uuid-9')).assertTrue()
      vm.refresh()
      expect(vm.meta.protocolSessionId).assertEqual('recv-uuid-9')
      vm.unload()
      resetRegistry()
    })

    it('meta_fromHistoryEntry_whenSessionReclaimed', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      let createInput = input()
      createInput.peer = {
        displayName: 'Peer',
        ip: '10.0.0.9',
        fingerprint: 'fp-2',
        deviceType: 'mobile',
        badges: ['Model X']
      }
      let s = createSession(createInput)
      finish(s.id, SessionStage.succeeded)
      // 模拟会话回收：注册表清空后仅历史台账可读
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertTrue()
      // 对端设备信息、逐文件清单仍可读
      expect(vm.meta.peerFingerprint).assertEqual('fp-2')
      expect(vm.meta.peerIp).assertEqual('10.0.0.9')
      expect(vm.detailFiles().length).assertEqual(1)
      expect(vm.currentStage()).assertEqual(SessionStage.succeeded)
      vm.unload()
      resetRegistry()
    })

    it('historyState_deviceModelBadge_survivesReclaim', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      let createInput = input()
      createInput.peer = {
        displayName: 'Peer',
        ip: '10.0.0.9',
        fingerprint: 'fp-model',
        deviceType: 'mobile',
        badges: ['Model X']
      }
      let s = createSession(createInput)
      finish(s.id, SessionStage.succeeded)
      // 模拟会话回收：注册表清空后仅历史台账可读
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertTrue()
      // 设备型号徽标与实时态同源回填（源自归档 peerDeviceModel）：结束后不丢失
      expect(vm.display.badges.length).assertEqual(1)
      expect(vm.display.badges[0]).assertEqual('Model X')
      vm.unload()
      resetRegistry()
    })

    it('historyState_emptyDeviceModel_noEmptyBadge', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      // 无型号的会话（badges 为空）：历史态不得凭空补一个空徽标
      let s = createSession(input())
      finish(s.id, SessionStage.succeeded)
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertTrue()
      expect(vm.display.badges.length).assertEqual(0)
      vm.unload()
      resetRegistry()
    })

    it('textSession_closeAndCopy_bothSucceed', 0, () => {
      registerAdapter(textAdapter)
      resetRegistry()
      // 文本会话：正向动作可用（关闭＝接受），并携带可复制的文本内容
      let closeSession = createSession(textInput())
      let closeVm = new SessionDetailViewModel()
      closeVm.load(closeSession.id)
      expect(closeVm.hasTextPreview()).assertTrue()
      expect(closeVm.canConfirm()).assertTrue()
      expect(closeVm.textPreview()).assertEqual(TEXT_PREVIEW)
      // 关闭＝直接触发接受，不写入剪贴板，收尾为成功终态
      closeVm.confirm()
      let closed = getSession(closeSession.id)
      expect(closed !== undefined).assertTrue()
      if (closed !== undefined) {
        expect(closed.stage).assertEqual(SessionStage.succeeded)
      }
      closeVm.unload()

      // 复制＝先写剪贴板（设备端粘贴板可用），写入成功后再按接受收尾
      let copySession = createSession(textInput())
      let copyVm = new SessionDetailViewModel()
      copyVm.load(copySession.id)
      expect(copyText(copyVm.textPreview())).assertTrue()
      copyVm.confirm()
      let copied = getSession(copySession.id)
      expect(copied !== undefined).assertTrue()
      if (copied !== undefined) {
        expect(copied.stage).assertEqual(SessionStage.succeeded)
      }
      copyVm.unload()
      resetRegistry()
    })

    it('releasedSession_fallsBackToHistoryReadOnly', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      let s = createSession(input())
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertFalse()
      // 页面保持打开期间会话被终结，随后在可见窗口结束后被回收
      finish(s.id, SessionStage.failed)
      vm.refresh()
      resetRegistry()
      vm.refresh()
      // 已归档：优先回退历史只读摘要，动作全部不可用
      expect(vm.isReadOnly()).assertTrue()
      expect(vm.canConfirm()).assertFalse()
      expect(vm.canDecline()).assertFalse()
      expect(vm.canCancel()).assertFalse()
      expect(vm.currentStage()).assertEqual(SessionStage.failed)
      vm.unload()
      resetRegistry()
    })

    it('releasedSession_withoutHistory_disablesAllActions', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.canCancel()).assertTrue()
      // 未终结即离开注册表（无可回退历史）：保留最后快照但全部动作不可用
      resetRegistry()
      vm.refresh()
      expect(vm.isReadOnly()).assertFalse()
      expect(vm.liveReleased).assertTrue()
      expect(vm.canConfirm()).assertFalse()
      expect(vm.canDecline()).assertFalse()
      expect(vm.canCancel()).assertFalse()
      vm.unload()
      resetRegistry()
    })

    it('decidePreviewMode_singleTextShapeInline_multiOrBinaryList', 0, () => {
      let text = new SessionFile()
      text.fileType = 'text/plain'
      text.fileName = 'a.txt'
      let binary = new SessionFile()
      binary.fileType = 'application/octet-stream'
      binary.fileName = 'a.bin'
      // 形状判定：单文本类文件 → 内联候选（是否为文本消息由详情 VM 的标记再判定）
      expect(decidePreviewMode([text])).assertEqual(SessionPreviewMode.inline)
      let picked = new SessionFile()
      picked.fileType = ''
      picked.fileName = 'note.txt'
      expect(decidePreviewMode([picked])).assertEqual(SessionPreviewMode.inline)
      // 多文件（含文本）→ 清单 + 点击预览
      expect(decidePreviewMode([text, binary])).assertEqual(SessionPreviewMode.list)
      // 单非文本文件与空文件集合 → 仅清单
      expect(decidePreviewMode([binary])).assertEqual(SessionPreviewMode.list)
      expect(decidePreviewMode([])).assertEqual(SessionPreviewMode.list)
    })

    it('previewMode_historyTextFile_listsInsteadOfTextCard', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      // 历史态：单文本文件但不是文本消息 → 按文件清单展示，不显示「来自某设备的文本」
      let createInput = input()
      createInput.protocolSessionId = ''
      let s = createSession(createInput)
      finish(s.id, SessionStage.succeeded)
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertTrue()
      expect(vm.previewMode()).assertEqual(SessionPreviewMode.list)
      expect(vm.isInlinePreview()).assertFalse()
      expect(vm.isTextMessageContent()).assertFalse()
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('previewMode_textFileLists_textMessageInline', 0, () => {
      // 待确认阶段：单条文本类文件但无路径（协议未提供内容）→ 文件清单模式，且不误报「内容不可用」
      registerAdapter(testAdapter)
      resetRegistry()
      let pendingInput = input()
      pendingInput.stage = SessionStage.awaitingConfirmation
      let pending = createSession(pendingInput)
      let pendingVm = new SessionDetailViewModel()
      pendingVm.load(pending.id)
      expect(pendingVm.previewMode()).assertEqual(SessionPreviewMode.list)
      expect(pendingVm.isInlinePreview()).assertFalse()
      expect(pendingVm.previewUnavailable).assertFalse()
      pendingVm.unload()

      // 终态单文本文件（非文本消息）：按文件清单展示，不再进入文本消息卡片
      resetRegistry()
      let terminal = createSession(input())
      finish(terminal.id, SessionStage.succeeded)
      let terminalVm = new SessionDetailViewModel()
      terminalVm.load(terminal.id)
      expect(terminalVm.previewMode()).assertEqual(SessionPreviewMode.list)
      expect(terminalVm.isInlinePreview()).assertFalse()
      expect(terminalVm.isTextMessageContent()).assertFalse()
      terminalVm.unload()

      // 文本消息会话：即便处于待确认，也保持内联文本预览
      registerAdapter(textAdapter)
      let textSession = createSession(textInput())
      let textVm = new SessionDetailViewModel()
      textVm.load(textSession.id)
      expect(textVm.isInlinePreview()).assertTrue()
      expect(textVm.isTextMessageContent()).assertTrue()
      expect(textVm.textPreview()).assertEqual(TEXT_PREVIEW)
      textVm.unload()

      resetRegistry()
      resetSessionHistoryCache()
    })

    it('copyableText_prefersFileOverDescriptor_withTruncationFlag', 0, () => {
      registerAdapter(textAdapter)
      resetRegistry()
      // 无路径：回退描述符全文（待确认预预览阶段唯一来源，不截断）
      let s = createSession(textInput())
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      let noPath = vm.copyableTextMessage()
      expect(noPath.text).assertEqual(TEXT_PREVIEW)
      expect(noPath.truncated).assertFalse()
      vm.unload()
      // 有路径：读文件本身（与描述符不同内容时以文件为准）
      let path = writeTestFileToSandbox('session_detail_copy.txt', '落盘文本内容')
      expect(updateSessionFilePath(s.id, 'f1', path)).assertTrue()
      let vm2 = new SessionDetailViewModel()
      vm2.load(s.id)
      let landed = vm2.copyableTextMessage()
      expect(landed.text).assertEqual('落盘文本内容')
      expect(landed.truncated).assertFalse()
      vm2.unload()
      // 声明超限：截断标记置位（复制上限 200KB，与多文件清单/接收历史同口径）
      setSessionFiles(s.id, [{
        fileId: 'f1',
        fileName: 'message.txt',
        fileType: 'text/plain',
        totalBytes: TEXT_READ_MAX_BYTES + 1,
        path: path
      }])
      let vm3 = new SessionDetailViewModel()
      vm3.load(s.id)
      let overLimit = vm3.copyableTextMessage()
      expect(overLimit.text).assertEqual('落盘文本内容')
      expect(overLimit.truncated).assertTrue()
      vm3.unload()

      resetRegistry()
      resetSessionHistoryCache()
    })

    it('historyState_filePath_propagatesToDetailEntry_andPreviewReadable', 0, () => {
      registerAdapter(textAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      let path = writeTestFileToSandbox('session_detail_text.txt', '历史态文本内容')
      let createInput = textInput()
      createInput.stage = SessionStage.active
      let s = createSession(createInput)
      // 接收侧在会话终结前回填文本文件的落盘路径
      expect(updateSessionFilePath(s.id, 'f1', path)).assertTrue()
      finish(s.id, SessionStage.succeeded)
      // 模拟会话回收：注册表清空后仅历史台账可读
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertTrue()
      // 历史逐文件条目携带的路径透传到详情文件条目（会话离开运行时映射后路径不丢失）
      expect(vm.detailFiles().length).assertEqual(1)
      expect(vm.detailFiles()[0].path).assertEqual(path)
      // 历史态内联预览按该路径读取到内容，不误报「内容不可用」
      expect(vm.isInlinePreview()).assertTrue()
      expect(vm.previewUnavailable).assertFalse()
      expect(vm.textPreview()).assertEqual('历史态文本内容')
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('meta_liveDurationAndAverageSpeed_realtime', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      // 构造已传输中的会话：开始传输于 4 秒前、已传 500/1000 字节
      s.transferStartedAt = Date.now() - 4000
      s.totalBytes = 1000
      s.bytesSent = 500
      s.peakSpeedBps = 12345
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      let metaRef = vm.meta
      // 进行中：传输耗时 = 当前时刻 − 开始传输时刻，平均速度 = 已传字节 ÷ 传输耗时，峰值取会话实时维护的窗口峰值
      expect(vm.meta.transferDurationMs >= 3000).assertTrue()
      expect(vm.meta.transferDurationMs <= 6000).assertTrue()
      expect(vm.meta.averageSpeedBps > 0).assertTrue()
      expect(vm.meta.peakSpeedBps).assertEqual(12345)
      let firstAverage: number = vm.meta.averageSpeedBps
      // 进度推进后立即刷新：平均速度受 1 秒显示节流约束，数值保持不变（避免随进度事件持续跳动），
      // 详情信息仍为同一实例（原地更新，不替换对象）
      s.bytesSent = 1000
      vm.refresh()
      expect(vm.meta.averageSpeedBps).assertEqual(firstAverage)
      expect(vm.meta === metaRef).assertTrue()
      vm.unload()
      resetRegistry()
    })

    it('meta_liveAverageSpeed_updatesAfterDisplayInterval', 0, async (done: Function) => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      s.transferStartedAt = Date.now() - 4000
      s.totalBytes = 1000
      s.bytesSent = 500
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      let firstAverage: number = vm.meta.averageSpeedBps
      expect(firstAverage > 0).assertTrue()
      s.bytesSent = 1000
      // 1 秒内的刷新不更新平均速度显示
      vm.refresh()
      expect(vm.meta.averageSpeedBps).assertEqual(firstAverage)
      // 走时刷新（1 秒节奏）后平均速度随之更新
      let updated: boolean = await waitUntil((): boolean => vm.meta.averageSpeedBps > firstAverage, 4000)
      expect(updated).assertTrue()
      vm.unload()
      resetRegistry()
      done()
    })

    it('meta_liveTaskAndTransferDuration_splitAtFirstByte', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let s = createSession(input())
      // 任务创建后长时间等待（确认 / 校验和 / 建链）才产生首个字节进度：
      // 任务耗时含等待，传输耗时只从首个字节进度起算
      s.startedAt = Date.now() - 60000
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      // 尚未开始传输：任务耗时已计时，传输耗时保持占位
      expect(vm.meta.taskDurationMs >= 59000).assertTrue()
      expect(vm.meta.transferDurationMs).assertEqual(0)
      updateFileProgress(s.id, 'f1', 100, 100)
      expect(s.transferStartedAt > s.startedAt).assertTrue()
      vm.refresh()
      expect(vm.meta.taskDurationMs >= 59000).assertTrue()
      expect(vm.meta.transferDurationMs < 10000).assertTrue()
      vm.unload()
      resetRegistry()
    })

    it('meta_transferDurationMs_subSecondTransfer_showsAtLeastOneSecond', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      let s = createSession(input())
      // 传输窗口不足 1 秒：首个字节进度后立即终结，耗时不得截断为 0（占位符），应记 1 秒
      s.transferStartedAt = Date.now()
      finish(s.id, SessionStage.succeeded)
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.meta.transferDurationMs).assertEqual(1000)
      // 任务耗时同样适用「不足 1 秒记 1 秒」
      expect(vm.meta.taskDurationMs).assertEqual(1000)
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('meta_taskDuration_ticksWhileWaitingForConfirmation', 0, async (done: Function) => {
      registerAdapter(testAdapter)
      resetRegistry()
      let createInput = input()
      createInput.stage = SessionStage.awaitingConfirmation
      let s = createSession(createInput)
      // 等待确认期间没有进度事件：详情页须靠走时刷新让任务耗时自行增长
      s.startedAt = Date.now() - 3000
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      let before: number = vm.meta.taskDurationMs
      let ticked: boolean = await waitUntil((): boolean => vm.meta.taskDurationMs > before, 4000)
      expect(ticked).assertTrue()
      vm.unload()
      resetRegistry()
      done()
    })

    it('meta_placeholderBeforeTimerStarts', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      let createInput = input()
      createInput.stage = SessionStage.awaitingConfirmation
      let s = createSession(createInput)
      s.totalBytes = 1000
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      // 待确认阶段：任务已计时（任务耗时可得），但传输耗时 / 平均速度 / 峰值速度一律占位
      expect(vm.meta.transferDurationMs).assertEqual(0)
      expect(vm.meta.averageSpeedBps).assertEqual(0)
      expect(vm.meta.peakSpeedBps).assertEqual(0)
      vm.unload()
      resetRegistry()
    })

    it('meta_terminal_fallsBackToArchivedValues', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      let s = createSession(input())
      s.startedAt = Date.now() - 6000
      s.transferStartedAt = Date.now() - 2000
      s.totalBytes = 1000
      s.bytesSent = 1000
      finish(s.id, SessionStage.succeeded)
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      let current = getSession(s.id)
      expect(current !== undefined).assertTrue()
      if (current !== undefined) {
        // 终态：任务耗时按创建 → 终结推导，传输耗时与平均速度取归档值，此后不再随进度变化
        let expectedTask: number =
          (Math.floor(current.finishedAt / 1000) - Math.floor(current.startedAt / 1000)) * 1000
        let expectedTransfer: number =
          (Math.floor(current.finishedAt / 1000) - Math.floor(current.transferStartedAt / 1000)) * 1000
        expect(vm.meta.taskDurationMs).assertEqual(expectedTask)
        expect(vm.meta.transferDurationMs).assertEqual(expectedTransfer)
        expect(vm.meta.averageSpeedBps).assertEqual(current.averageSpeedBps)
        expect(vm.meta.averageSpeedBps > 0).assertTrue()
        current.bytesSent = 999999
        vm.refresh()
        expect(vm.meta.taskDurationMs).assertEqual(expectedTask)
        expect(vm.meta.transferDurationMs).assertEqual(expectedTransfer)
        expect(vm.meta.averageSpeedBps).assertEqual(current.averageSpeedBps)
      }
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('meta_terminal_noTransfer_keepsTransferDurationPlaceholder', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      let s = createSession(input())
      // 传输前即终结（如文本消息）：任务耗时可得，传输耗时与平均速度保持占位
      s.startedAt = Date.now() - 3000
      finish(s.id, SessionStage.succeeded)
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.meta.taskDurationMs >= 2000).assertTrue()
      expect(vm.meta.transferDurationMs).assertEqual(0)
      expect(vm.meta.averageSpeedBps).assertEqual(0)
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('historySummary_omittedFiles_marksFileDetailOmitted', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      // 超过摘要阈值的普通批次：历史只保留文件计数，不保留逐文件明细
      let createInput = input()
      let files: Array<SessionFileDescriptor> = []
      for (let i = 0; i < SUMMARY_DETAIL_THRESHOLD + 1; i++) {
        files.push({
          fileId: 'f' + i,
          fileName: 'f' + i + '.bin',
          fileType: 'application/octet-stream',
          totalBytes: 1
        })
      }
      createInput.files = files
      let s = createSession(createInput)
      finish(s.id, SessionStage.succeeded)
      // 模拟会话回收：注册表清空后仅历史台账可读
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertTrue()
      expect(vm.fileCount()).assertEqual(SUMMARY_DETAIL_THRESHOLD + 1)
      // 明细被省略：清单无行可展示，文件区块据此给出说明
      expect(vm.detailFilesForDisplay().length).assertEqual(0)
      expect(vm.isFileDetailOmitted()).assertTrue()
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('historyDetail_keptFiles_notMarkedOmitted', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      // 未超过摘要阈值的普通批次：保留逐文件明细，不出现省略说明
      let s = createSession(input())
      finish(s.id, SessionStage.succeeded)
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.detailFilesForDisplay().length).assertEqual(1)
      expect(vm.isFileDetailOmitted()).assertFalse()
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('historySummary_failedFiles_keepCountAndCappedNames', 0, () => {
      registerAdapter(testAdapter)
      resetRegistry()
      resetSessionHistoryCache()
      // 超过摘要阈值且全部失败的普通批次：归档保留失败总数，名单按上限截断
      let createInput = input()
      let files: Array<SessionFileDescriptor> = []
      for (let i = 0; i < SUMMARY_DETAIL_THRESHOLD + 1; i++) {
        files.push({
          fileId: 'f' + i,
          fileName: 'f' + i + '.bin',
          fileType: 'application/octet-stream',
          totalBytes: 1
        })
      }
      createInput.files = files
      let s = createSession(createInput)
      finish(s.id, SessionStage.failed)
      resetRegistry()
      let vm = new SessionDetailViewModel()
      vm.load(s.id)
      expect(vm.isReadOnly()).assertTrue()
      expect(vm.isFileDetailOmitted()).assertTrue()
      // 摘要说明行的「查看失败文件」入口依赖失败总数 > 0
      expect(vm.failedCount()).assertEqual(SUMMARY_DETAIL_THRESHOLD + 1)
      // 名单非空但少于失败总数：弹窗可提示名单截断后的剩余数量
      expect(vm.failedFiles().length > 0).assertTrue()
      expect(vm.failedFiles().length < vm.failedCount()).assertTrue()
      vm.unload()
      resetRegistry()
      resetSessionHistoryCache()
    })

    it('legacyHistory_missingSummaryFields_fallsBackToDetailFiles', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      let sessionId: string = 'legacy-history-batch-' + Date.now()
      let files: Array<SessionHistoryFileEntry> = [
        {
          fileId: 'f1',
          fileName: 'a.txt',
          fileType: 'text/plain',
          size: 10,
          stage: SessionFileStage.completed,
          checksum: ''
        },
        {
          fileId: 'f2',
          fileName: 'b.txt',
          fileType: 'text/plain',
          size: 20,
          stage: SessionFileStage.failed,
          checksum: ''
        }
      ]
      // 旧条目缺少 v6 摘要计数与失败名单，仅保留全量逐文件清单
      let entry: SessionHistoryEntry = {
        sessionId: sessionId,
        protocolKey: 'legacy-test',
        protocolSessionId: 'p-legacy',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peerName: 'LegacyPeer',
        peerFingerprint: '',
        peerIp: '',
        peerDeviceType: 'mobile',
        peerDeviceModel: '',
        files: files,
        fileCount: files.length,
        totalBytes: 30,
        outcome: SessionHistoryOutcome.partiallyFailed,
        errorMessage: '部分文件失败',
        errorCode: '',
        startedAt: 1000,
        finishedAt: 2000,
        durationMs: 1000,
        averageSpeedBps: 0,
        peakSpeedBps: 0,
        timeline: [],
        localAlias: '',
        localIp: '',
        localInterfaceName: '',
        schemaVersion: SESSION_HISTORY_SCHEMA_VERSION - 1
      }
      seedLegacyHistoryEntry(entry)
      let vm = new SessionDetailViewModel()
      vm.load(sessionId)
      expect(vm.isReadOnly()).assertTrue()
      expect(vm.completedCount()).assertEqual(1)
      expect(vm.failedCount()).assertEqual(1)
      let failed: Array<SessionHistoryFailure> = vm.failedFiles()
      expect(failed.length).assertEqual(1)
      if (failed.length === 1) {
        expect(failed[0].fileName).assertEqual('b.txt')
        expect(failed[0].reason).assertEqual('部分文件失败')
      }
      vm.unload()
      resetRegistry()
      removeSessionHistoryByIds([sessionId])
      resetSessionHistoryCache()
    })

    it('legacyHistory_folderMissingRootCounts_fallsBackToDetailFiles', 0, () => {
      resetRegistry()
      resetSessionHistoryCache()
      let sessionId: string = 'legacy-history-folder-' + Date.now()
      let files: Array<SessionHistoryFileEntry> = [
        {
          fileId: 'f1',
          fileName: 'Photos/a.txt',
          fileType: 'text/plain',
          size: 10,
          stage: SessionFileStage.completed,
          checksum: ''
        },
        {
          fileId: 'f2',
          fileName: 'Photos/b.txt',
          fileType: 'text/plain',
          size: 20,
          stage: SessionFileStage.failed,
          checksum: ''
        }
      ]
      // 旧文件夹条目：根摘要缺 completedCount/failedCount，顶层缺计数与失败名单
      let folder: SessionFolderInfo = {
        name: '',
        path: '',
        rootCount: 1,
        fileCount: 2,
        totalBytes: 30,
        roots: [
          {
            name: 'Photos',
            path: '/storage/Users/currentUser/Download/Photos',
            fileCount: 2,
            totalBytes: 30
          }
        ]
      }
      let entry: SessionHistoryEntry = {
        sessionId: sessionId,
        protocolKey: 'legacy-folder-test',
        protocolSessionId: 'p-legacy-folder',
        dataFlow: SessionDataFlow.outbound,
        initiatedBy: SessionInitiator.local,
        peerName: 'LegacyFolderPeer',
        peerFingerprint: '',
        peerIp: '',
        peerDeviceType: 'mobile',
        peerDeviceModel: '',
        files: files,
        fileCount: files.length,
        totalBytes: 30,
        contentKind: SessionContentKind.folder,
        folder: folder,
        outcome: SessionHistoryOutcome.partiallyFailed,
        errorMessage: '部分文件失败',
        errorCode: '',
        startedAt: 1000,
        finishedAt: 2000,
        durationMs: 1000,
        averageSpeedBps: 0,
        peakSpeedBps: 0,
        timeline: [],
        localAlias: '',
        localIp: '',
        localInterfaceName: '',
        schemaVersion: SESSION_HISTORY_SCHEMA_VERSION - 1
      }
      seedLegacyHistoryEntry(entry)
      let vm = new SessionDetailViewModel()
      vm.load(sessionId)
      let rows: Array<SessionFile> = vm.detailFilesForDisplay()
      expect(rows.length).assertEqual(1)
      if (rows.length === 1) {
        expect(rows[0].fileName).assertEqual('Photos')
        expect(rows[0].stage).assertEqual(SessionFileStage.partiallyFailed)
        expect(vm.failedCountForFolder(rows[0])).assertEqual(1)
        let failedForFolder: Array<SessionHistoryFailure> = vm.failedFilesForFolder(rows[0])
        expect(failedForFolder.length).assertEqual(1)
        if (failedForFolder.length === 1) {
          expect(failedForFolder[0].fileName).assertEqual('Photos/b.txt')
          expect(failedForFolder[0].reason).assertEqual('部分文件失败')
        }
      }
      vm.unload()
      resetRegistry()
      removeSessionHistoryByIds([sessionId])
      resetSessionHistoryCache()
    })
  })
}
