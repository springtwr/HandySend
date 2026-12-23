// 无障碍摘要纯函数测试：任务中心会话摘要拼装、接收历史预览折叠截断。
import { describe, it, expect } from '@ohos/hypium'
import {
  composeSessionRowAccessibilityText,
  SessionRowAccessibilityParts
} from '../../../../main/ets/viewmodel/TransferCenterViewModel'
import { foldAccessibilityPreviewText } from '../../../../main/ets/utils/AccessibilityUtil'

function fullParts(): SessionRowAccessibilityParts {
  return {
    direction: '发送给',
    peerName: '手机',
    stage: '传输中',
    currentFile: 'a.bin',
    progress: '50%',
    fileCount: '1 个文件',
    totalSize: '1 MB',
    time: '10:00'
  }
}

export default function AccessibilitySummaryTest() {
  describe('AccessibilitySummaryTest', () => {
    it('composeSessionRowAccessibilityText_keepsFieldOrder', 0, () => {
      expect(composeSessionRowAccessibilityText(fullParts()))
        .assertEqual('发送给, 手机, 传输中, a.bin, 50%, 1 个文件, 1 MB, 10:00')
    })

    it('composeSessionRowAccessibilityText_filtersEmptyFields', 0, () => {
      let parts: SessionRowAccessibilityParts = fullParts()
      parts.stage = ''
      parts.currentFile = ''
      parts.progress = ''
      parts.totalSize = ''
      expect(composeSessionRowAccessibilityText(parts))
        .assertEqual('发送给, 手机, 1 个文件, 10:00')
    })

    it('composeSessionRowAccessibilityText_removesDuplicateSegments', 0, () => {
      let parts: SessionRowAccessibilityParts = fullParts()
      parts.stage = '手机'
      parts.fileCount = '50%'
      parts.totalSize = ''
      expect(composeSessionRowAccessibilityText(parts))
        .assertEqual('发送给, 手机, a.bin, 50%, 10:00')
    })

    it('composeSessionRowAccessibilityText_allEmptyReturnsEmpty', 0, () => {
      let parts: SessionRowAccessibilityParts = {
        direction: '',
        peerName: '',
        stage: '',
        currentFile: '',
        progress: '',
        fileCount: '',
        totalSize: '',
        time: ''
      }
      expect(composeSessionRowAccessibilityText(parts)).assertEqual('')
    })

    it('foldAccessibilityPreviewText_foldsNewlinesAndTrims', 0, () => {
      expect(foldAccessibilityPreviewText('  第一行\n第二行  ', 80)).assertEqual('第一行 第二行')
    })

    it('foldAccessibilityPreviewText_truncatesWithEllipsis', 0, () => {
      let longText: string = 'x'.repeat(90)
      let folded: string = foldAccessibilityPreviewText(longText, 80)
      expect(folded.length).assertEqual(81)
      expect(folded.endsWith('…')).assertTrue()
      expect(folded.substring(0, 80)).assertEqual(longText.substring(0, 80))
    })

    it('foldAccessibilityPreviewText_nonPositiveMaxOnlyFolds', 0, () => {
      expect(foldAccessibilityPreviewText('a\nb', 0)).assertEqual('a b')
    })
  })
}
