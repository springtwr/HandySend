import { describe, it, expect } from '@ohos/hypium'
import {
  buttonLabelStyle,
  emptyStateLinkFontSize,
  FontTokenValues,
  fontTokensFor,
  resolveTypographyTier,
  ResponsiveFontTokens,
  TypographyDensity,
  TypographyTier
} from '../../../../main/ets/common/Typography'
import {
  currentTypographyTier,
  syncTypographyForWindow
} from '../../../../main/ets/common/TypographyStore'
import { DesignTokens } from '../../../../main/ets/common/DesignTokens'

function expectTokenValues(actual: FontTokenValues, expected: FontTokenValues): void {
  expect(actual.displayS).assertEqual(expected.displayS)
  expect(actual.iconInline).assertEqual(expected.iconInline)
  expect(actual.iconXs).assertEqual(expected.iconXs)
  expect(actual.titleM).assertEqual(expected.titleM)
  expect(actual.titleS).assertEqual(expected.titleS)
  expect(actual.subtitleL).assertEqual(expected.subtitleL)
  expect(actual.subtitleM).assertEqual(expected.subtitleM)
  expect(actual.subtitleS).assertEqual(expected.subtitleS)
  expect(actual.bodyL).assertEqual(expected.bodyL)
  expect(actual.bodyM).assertEqual(expected.bodyM)
  expect(actual.bodyS).assertEqual(expected.bodyS)
  expect(actual.captionM).assertEqual(expected.captionM)
}

const PHONE_DENSE_TOKENS: FontTokenValues = {
  displayS: 36, iconInline: 20, iconXs: 12, titleM: 24, titleS: 20,
  subtitleL: 19, subtitleM: 17, subtitleS: 15, bodyL: 17, bodyM: 15, bodyS: 13, captionM: 11
}
const PHONE_REGULAR_TOKENS: FontTokenValues = {
  displayS: 36, iconInline: 20, iconXs: 12, titleM: 24, titleS: 20,
  subtitleL: 19, subtitleM: 17, subtitleS: 15, bodyL: 17, bodyM: 15, bodyS: 13, captionM: 11
}
const TABLET_DENSE_TOKENS: FontTokenValues = {
  displayS: 36, iconInline: 20, iconXs: 12, titleM: 25, titleS: 21,
  subtitleL: 20, subtitleM: 18, subtitleS: 16, bodyL: 18, bodyM: 16, bodyS: 14, captionM: 12
}
const TABLET_REGULAR_TOKENS: FontTokenValues = {
  displayS: 36, iconInline: 20, iconXs: 12, titleM: 25, titleS: 21,
  subtitleL: 21, subtitleM: 19, subtitleS: 17, bodyL: 19, bodyM: 17, bodyS: 15, captionM: 13
}
const LARGE_DENSE_TOKENS: FontTokenValues = {
  displayS: 36, iconInline: 20, iconXs: 12, titleM: 26, titleS: 22,
  subtitleL: 21, subtitleM: 19, subtitleS: 17, bodyL: 19, bodyM: 17, bodyS: 15, captionM: 13
}
const LARGE_REGULAR_TOKENS: FontTokenValues = {
  displayS: 36, iconInline: 20, iconXs: 12, titleM: 26, titleS: 22,
  subtitleL: 22, subtitleM: 20, subtitleS: 18, bodyL: 20, bodyM: 18, bodyS: 16, captionM: 14
}

// 响应式字号分档、完整矩阵与运营期 token 同步测试（纯逻辑；设备端不依赖 UIContext）。
export default function TypographyTest() {
  describe('TypographyTest', () => {
    it('tier_phoneAlwaysPhone', 0, () => {
      expect(resolveTypographyTier('phone', 360, 780)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('phone', 800, 1280)).assertEqual(TypographyTier.PHONE)
    })

    it('tier_tabletTenInchPortraitAndLandscape', 0, () => {
      expect(resolveTypographyTier('tablet', 800, 1280)).assertEqual(TypographyTier.TABLET)
      expect(resolveTypographyTier('tablet', 1280, 800)).assertEqual(TypographyTier.TABLET)
    })

    it('tier_tabletLargePortraitAndLandscape', 0, () => {
      expect(resolveTypographyTier('tablet', 960, 1280)).assertEqual(TypographyTier.LARGE)
      expect(resolveTypographyTier('tablet', 1280, 960)).assertEqual(TypographyTier.LARGE)
    })

    it('tier_tabletShortSideBoundaries', 0, () => {
      expect(resolveTypographyTier('tablet', 500, 900)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('tablet', 599, 900)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('tablet', 600, 900)).assertEqual(TypographyTier.TABLET)
      expect(resolveTypographyTier('tablet', 839, 1200)).assertEqual(TypographyTier.TABLET)
      expect(resolveTypographyTier('tablet', 840, 1200)).assertEqual(TypographyTier.LARGE)
    })

    it('tier_2in1UsesWindowWidth', 0, () => {
      expect(resolveTypographyTier('2in1', 1459, 865)).assertEqual(TypographyTier.LARGE)
      expect(resolveTypographyTier('2in1', 840, 700)).assertEqual(TypographyTier.LARGE)
      expect(resolveTypographyTier('2in1', 839, 700)).assertEqual(TypographyTier.TABLET)
      expect(resolveTypographyTier('2in1', 700, 800)).assertEqual(TypographyTier.TABLET)
      expect(resolveTypographyTier('2in1', 600, 800)).assertEqual(TypographyTier.TABLET)
      expect(resolveTypographyTier('2in1', 599, 800)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('2in1', 480, 640)).assertEqual(TypographyTier.PHONE)
    })

    it('tier_unknownOrInvalidFallsBackPhone', 0, () => {
      expect(resolveTypographyTier('unknown', 1280, 800)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('tablet', 0, 1280)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('2in1', NaN, 800)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('tablet', Infinity, 800)).assertEqual(TypographyTier.PHONE)
      expect(resolveTypographyTier('2in1', 1200, -1)).assertEqual(TypographyTier.PHONE)
    })

    it('matrix_phoneDenseFull', 0, () => {
      expectTokenValues(fontTokensFor(TypographyTier.PHONE, TypographyDensity.DENSE),
        PHONE_DENSE_TOKENS)
    })

    it('matrix_phoneRegularFull', 0, () => {
      expectTokenValues(fontTokensFor(TypographyTier.PHONE, TypographyDensity.REGULAR),
        PHONE_REGULAR_TOKENS)
    })

    it('matrix_tabletDenseFull', 0, () => {
      expectTokenValues(fontTokensFor(TypographyTier.TABLET, TypographyDensity.DENSE),
        TABLET_DENSE_TOKENS)
    })

    it('matrix_tabletRegularFull', 0, () => {
      expectTokenValues(fontTokensFor(TypographyTier.TABLET, TypographyDensity.REGULAR),
        TABLET_REGULAR_TOKENS)
    })

    it('matrix_largeDenseFull', 0, () => {
      expectTokenValues(fontTokensFor(TypographyTier.LARGE, TypographyDensity.DENSE),
        LARGE_DENSE_TOKENS)
    })

    it('matrix_largeRegularFull', 0, () => {
      expectTokenValues(fontTokensFor(TypographyTier.LARGE, TypographyDensity.REGULAR),
        LARGE_REGULAR_TOKENS)
    })

    it('matrix_phoneRegularMatchesDenseOthersAddOne', 0, () => {
      let tiers: Array<TypographyTier> = [
        TypographyTier.PHONE, TypographyTier.TABLET, TypographyTier.LARGE
      ]
      for (let i = 0; i < tiers.length; i++) {
        let dense: FontTokenValues = fontTokensFor(tiers[i], TypographyDensity.DENSE)
        let regular: FontTokenValues = fontTokensFor(tiers[i], TypographyDensity.REGULAR)
        let delta: number = tiers[i] === TypographyTier.PHONE ? 0 : 1
        expect(regular.bodyL - dense.bodyL).assertEqual(delta)
        expect(regular.bodyM - dense.bodyM).assertEqual(delta)
        expect(regular.bodyS - dense.bodyS).assertEqual(delta)
        expect(regular.captionM - dense.captionM).assertEqual(delta)
        expect(regular.subtitleL - dense.subtitleL).assertEqual(delta)
        expect(regular.subtitleM - dense.subtitleM).assertEqual(delta)
        expect(regular.subtitleS - dense.subtitleS).assertEqual(delta)
        expect(regular.titleM).assertEqual(dense.titleM)
        expect(regular.titleS).assertEqual(dense.titleS)
        expect(regular.displayS).assertEqual(dense.displayS)
      }
    })

    it('responsiveFontTokens_constructorAndApply', 0, () => {
      let tokens: ResponsiveFontTokens = new ResponsiveFontTokens(TypographyDensity.REGULAR)
      expect(tokens.subtitleL).assertEqual(19)
      expect(tokens.bodyM).assertEqual(15)
      expect(tokens.captionM).assertEqual(11)
      tokens.apply(fontTokensFor(TypographyTier.LARGE, TypographyDensity.DENSE))
      expect(tokens.titleM).assertEqual(26)
      expect(tokens.subtitleL).assertEqual(21)
      expect(tokens.bodyM).assertEqual(17)
      expect(tokens.captionM).assertEqual(13)
    })

    it('buttonLabelStyle_setsFontAndMaxLines', 0, () => {
      let style: LabelStyle = buttonLabelStyle(13)
      expect(style.maxLines).assertEqual(2)
      expect(style.font !== undefined).assertTrue()
      if (style.font !== undefined) {
        expect(typeof style.font.size === 'number' && style.font.size === 13).assertTrue()
        expect(style.font.weight).assertEqual(FontWeight.Medium)
      }
    })

    it('emptyStateLinkFontSize_phoneMinusOneOthersBase', 0, () => {
      expect(emptyStateLinkFontSize(13, TypographyTier.PHONE)).assertEqual(12)
      expect(emptyStateLinkFontSize(15, TypographyTier.TABLET)).assertEqual(15)
      expect(emptyStateLinkFontSize(17, TypographyTier.LARGE)).assertEqual(17)
    })

    it('typographyStore_firstSameTierAndCrossTierSync', 0, () => {
      expect(syncTypographyForWindow('phone', 360, 780)).assertEqual(TypographyTier.PHONE)
      expect(currentTypographyTier()).assertEqual(TypographyTier.PHONE)
      expect(DesignTokens.font.subtitleL).assertEqual(19)
      expect(DesignTokens.font.bodyM).assertEqual(15)
      expect(DesignTokens.regularFont.subtitleL).assertEqual(19)
      expect(DesignTokens.regularFont.bodyM).assertEqual(15)
      // 同档窗口变化不跨档，保持手机档字号
      expect(syncTypographyForWindow('phone', 400, 800)).assertEqual(TypographyTier.PHONE)
      expect(DesignTokens.font.bodyM).assertEqual(15)
      expect(DesignTokens.regularFont.bodyM).assertEqual(15)
      // 跨到平板档：两套 token 同步更新
      expect(syncTypographyForWindow('tablet', 800, 1280)).assertEqual(TypographyTier.TABLET)
      expect(currentTypographyTier()).assertEqual(TypographyTier.TABLET)
      expect(DesignTokens.font.subtitleL).assertEqual(20)
      expect(DesignTokens.font.bodyM).assertEqual(16)
      expect(DesignTokens.regularFont.subtitleL).assertEqual(21)
      expect(DesignTokens.regularFont.bodyM).assertEqual(17)
      expect(DesignTokens.font.titleM).assertEqual(25)
      // 跨到大屏档
      expect(syncTypographyForWindow('2in1', 1459, 865)).assertEqual(TypographyTier.LARGE)
      expect(DesignTokens.font.subtitleL).assertEqual(21)
      expect(DesignTokens.font.bodyM).assertEqual(17)
      expect(DesignTokens.regularFont.subtitleL).assertEqual(22)
      expect(DesignTokens.regularFont.bodyM).assertEqual(18)
      expect(DesignTokens.font.titleM).assertEqual(26)
      // 窄屏回落手机档并复位全局 token
      expect(syncTypographyForWindow('tablet', 500, 900)).assertEqual(TypographyTier.PHONE)
      expect(DesignTokens.font.bodyM).assertEqual(15)
      expect(DesignTokens.regularFont.bodyM).assertEqual(15)
    })
  })
}
