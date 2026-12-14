// FolderSummaryTest：文件夹摘要按根记录（任务详情与接收历史共用）。
import { describe, it, expect } from '@ohos/hypium'
import {
  buildFolderReceiveHistoryEntries,
  summarizeInboundFolder,
  summarizeOutboundFolder
} from '../../../../main/ets/model/transfer/FolderSummary'
import { ReceiveHistoryEntry, SendFileItem } from '../../../../main/ets/model/Types'
import { SessionFileDescriptor, SessionFolderInfo } from '../../../../main/ets/model/transfer/TransferSession'

function file(name: string, size: number): SessionFileDescriptor {
  return { fileId: name, fileName: name, fileType: 'text/plain', totalBytes: size }
}

function sendFile(name: string, size: number, path: string): SendFileItem {
  return {
    fileId: name,
    filePath: path,
    fileName: name,
    fileType: 'text/plain',
    size: size,
    pathSource: true
  }
}

export default function FolderSummaryTest() {
  describe('FolderSummaryTest', () => {
    it('plain_files_return_undefined', 0, () => {
      let result: SessionFolderInfo | undefined =
        summarizeInboundFolder([file('a.txt', 1), file('b.txt', 2)]);
      expect(result === undefined).assertTrue();
    })

    it('single_root_summary', 0, () => {
      let result: SessionFolderInfo | undefined =
        summarizeInboundFolder([file('Photos/a.jpg', 10), file('Photos/sub/b.jpg', 20)]);
      expect(result !== undefined).assertTrue();
      if (result !== undefined) {
        expect(result.name).assertEqual('Photos');
        expect(result.rootCount).assertEqual(1);
        expect(result.fileCount).assertEqual(2);
        expect(result.totalBytes).assertEqual(30);
        expect(result.roots !== undefined).assertTrue();
        if (result.roots !== undefined) {
          expect(result.roots.length).assertEqual(1);
          expect(result.roots[0].name).assertEqual('Photos');
          expect(result.roots[0].fileCount).assertEqual(2);
          expect(result.roots[0].totalBytes).assertEqual(30);
          expect(result.roots[0].path).assertEqual('');
        }
      }
    })

    it('outbound_folder_summary_and_root_path', 0, () => {
      let files: Array<SendFileItem> = [
        sendFile('Photos/a.txt', 10, '/storage/Users/currentUser/Download/Photos/a.txt'),
        sendFile('Photos/sub/b.txt', 20, '/storage/Users/currentUser/Download/Photos/sub/b.txt')
      ];
      let info = summarizeOutboundFolder(files);
      expect(info !== undefined).assertTrue();
      if (info !== undefined) {
        expect(info.name).assertEqual('Photos');
        expect(info.fileCount).assertEqual(2);
        expect(info.totalBytes).assertEqual(30);
        expect(info.path).assertEqual('/storage/Users/currentUser/Download/Photos');
        expect(info.roots !== undefined).assertTrue();
        if (info.roots !== undefined) {
          expect(info.roots.length).assertEqual(1);
          expect(info.roots[0].path).assertEqual('/storage/Users/currentUser/Download/Photos');
        }
      }
    })

    it('outbound_multi_root_roots_have_paths', 0, () => {
      let files: Array<SendFileItem> = [
        sendFile('A/a.txt', 10, '/storage/Users/currentUser/Download/A/a.txt'),
        sendFile('B/b.txt', 20, '/storage/Users/currentUser/Download/B/b.txt')
      ];
      let info = summarizeOutboundFolder(files);
      expect(info !== undefined).assertTrue();
      if (info !== undefined) {
        expect(info.rootCount).assertEqual(2);
        expect(info.name).assertEqual('');
        expect(info.roots !== undefined).assertTrue();
        if (info.roots !== undefined) {
          expect(info.roots.length).assertEqual(2);
          expect(info.roots[0].name).assertEqual('A');
          expect(info.roots[0].path).assertEqual('/storage/Users/currentUser/Download/A');
          expect(info.roots[1].name).assertEqual('B');
          expect(info.roots[1].path).assertEqual('/storage/Users/currentUser/Download/B');
        }
      }
    })

    it('folder_receive_history_one_entry_per_root', 0, () => {
      let entries: Array<ReceiveHistoryEntry> = buildFolderReceiveHistoryEntries('sess',
        ['Photos/a.txt', 'Photos/sub/b.txt'], [10, 20],
        ['/storage/Users/currentUser/Download/Photos/a.txt',
          '/storage/Users/currentUser/Download/Photos/sub/b.txt'], 'peer', 100);
      expect(entries.length).assertEqual(1);
      if (entries.length === 1) {
        expect(entries[0].isFolder).assertTrue();
        expect(entries[0].fileCount).assertEqual(2);
        expect(entries[0].fileSize).assertEqual(30);
        expect(entries[0].fileName).assertEqual('Photos');
        expect(entries[0].path).assertEqual('/storage/Users/currentUser/Download/Photos');
      }
    })

    it('multi_root_receive_history_entries', 0, () => {
      let entries: Array<ReceiveHistoryEntry> = buildFolderReceiveHistoryEntries('sess',
        ['A/a.txt', 'B/b.txt'], [10, 20],
        ['/storage/Users/currentUser/Download/A/a.txt',
          '/storage/Users/currentUser/Download/B/b.txt'], 'peer', 100);
      expect(entries.length).assertEqual(2);
      if (entries.length === 2) {
        expect(entries[0].fileName).assertEqual('A');
        expect(entries[0].path).assertEqual('/storage/Users/currentUser/Download/A');
        expect(entries[0].fileCount).assertEqual(1);
        expect(entries[1].fileName).assertEqual('B');
        expect(entries[1].path).assertEqual('/storage/Users/currentUser/Download/B');
        expect(entries[1].fileCount).assertEqual(1);
        expect(entries[0].id === entries[1].id).assertFalse();
      }
    })

    it('mixed_folder_and_loose_files_counted_separately', 0, () => {
      let result: SessionFolderInfo | undefined =
        summarizeInboundFolder([file('Photos/a.jpg', 10), file('Photos/b.jpg', 20),
          file('loose1.txt', 6), file('loose2.txt', 6)]);
      expect(result !== undefined).assertTrue();
      if (result !== undefined) {
        expect(result.name).assertEqual('Photos');
        expect(result.fileCount).assertEqual(2);
        expect(result.totalBytes).assertEqual(30);
        expect(result.looseFileCount).assertEqual(2);
        expect(result.looseBytes).assertEqual(12);
        expect(result.roots !== undefined).assertTrue();
        if (result.roots !== undefined) {
          expect(result.roots.length).assertEqual(1);
        }
      }
    })

    it('multi_root_summary_has_no_name', 0, () => {
      let result: SessionFolderInfo | undefined =
        summarizeInboundFolder([file('A/a.txt', 1), file('B/b.txt', 2)]);
      expect(result !== undefined).assertTrue();
      if (result !== undefined) {
        expect(result.name).assertEqual('');
        expect(result.rootCount).assertEqual(2);
        expect(result.fileCount).assertEqual(2);
        expect(result.roots !== undefined).assertTrue();
        if (result.roots !== undefined) {
          expect(result.roots.length).assertEqual(2);
          expect(result.roots[0].name).assertEqual('A');
          expect(result.roots[1].name).assertEqual('B');
        }
      }
    })
  })
}
