// 无障碍摘要纯函数测试：任务中心会话摘要拼装、接收历史预览折叠截断。
import { describe, it, expect } from '@ohos/hypium'
import {
  composeSessionRowAccessibilityText,
  SessionRowAccessibilityParts
} from '../../../../main/ets/viewmodel/TransferCenterViewModel'
import {
  a11yCenteredTouchRegion,
  a11yExpandedTouchRegion,
  a11yVerticalTouchRegion,
  foldAccessibilityPreviewText
} from '../../../../main/ets/utils/AccessibilityUtil'

function dimensionNumber(value: Length | undefined): number {
  return typeof value === 'number' ? value : -1
}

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

    it('centeredTouchRegion_unmeasuredFallsBackToComponent', 0, () => {
      let region: Rectangle = a11yCenteredTouchRegion(0, 0, 48, 48)
      expect(dimensionNumber(region.x)).assertEqual(0)
      expect(dimensionNumber(region.y)).assertEqual(0)
      expect(region.width).assertEqual('100%')
      expect(region.height).assertEqual('100%')
    })

    it('centeredTouchRegion_targetSmallerKeepsVisualSize', 0, () => {
      let region: Rectangle = a11yCenteredTouchRegion(48, 40, 32, 32)
      expect(dimensionNumber(region.x)).assertEqual(0)
      expect(dimensionNumber(region.y)).assertEqual(0)
      expect(dimensionNumber(region.width)).assertEqual(48)
      expect(dimensionNumber(region.height)).assertEqual(40)
    })

    it('centeredTouchRegion_oddDifferenceCentersExactly', 0, () => {
      let region: Rectangle = a11yCenteredTouchRegion(29, 30, 40, 44)
      expect(dimensionNumber(region.x)).assertEqual(-5.5)
      expect(dimensionNumber(region.y)).assertEqual(-7)
      expect(dimensionNumber(region.width)).assertEqual(40)
      expect(dimensionNumber(region.height)).assertEqual(44)
    })

    it('verticalTouchRegion_expandsHeightOnly', 0, () => {
      let region: Rectangle = a11yVerticalTouchRegion(28, 44)
      expect(dimensionNumber(region.x)).assertEqual(0)
      expect(dimensionNumber(region.y)).assertEqual(-8)
      expect(region.width).assertEqual('100%')
      expect(dimensionNumber(region.height)).assertEqual(44)
    })

    it('verticalTouchRegion_largeVisualNotShrunk', 0, () => {
      let region: Rectangle = a11yVerticalTouchRegion(50, 44)
      expect(dimensionNumber(region.y)).assertEqual(0)
      expect(dimensionNumber(region.height)).assertEqual(50)
    })

    it('expandedTouchRegion_supportsAsymmetricVerticalExpansion', 0, () => {
      let region: Rectangle = a11yExpandedTouchRegion(34, 28, 3, 0, 8)
      expect(dimensionNumber(region.x)).assertEqual(-3)
      expect(dimensionNumber(region.y)).assertEqual(0)
      expect(dimensionNumber(region.width)).assertEqual(40)
      expect(dimensionNumber(region.height)).assertEqual(36)
    })

    it('expandedTouchRegion_clampsNegativeExpansionAndFallback', 0, () => {
      let region: Rectangle = a11yExpandedTouchRegion(28, 28, -5, 4, 4)
      expect(dimensionNumber(region.x)).assertEqual(0)
      expect(dimensionNumber(region.y)).assertEqual(-4)
      expect(dimensionNumber(region.width)).assertEqual(28)
      expect(dimensionNumber(region.height)).assertEqual(36)
      let fallback: Rectangle = a11yExpandedTouchRegion(0, 28, 3, 0, 8)
      expect(fallback.width).assertEqual('100%')
      expect(fallback.height).assertEqual('100%')
    })
  })
}
