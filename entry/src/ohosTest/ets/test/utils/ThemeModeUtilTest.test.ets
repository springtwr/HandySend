import { describe, it, expect } from '@ohos/hypium'
import { ConfigurationConstant } from '@kit.AbilityKit'
import { resourceManager } from '@kit.LocalizationKit'
import {
  fromResourceColorMode,
  normalizeColorMode,
  resolveEffectiveColorMode
} from '../../../../main/ets/utils/ThemeModeUtil'

export default function ThemeModeUtilTest() {
  describe('ThemeModeUtilTest', () => {
    it('normalizeColorMode_acceptsOnlyExplicitLightDark', 0, () => {
      expect(normalizeColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT).assertTrue()
      expect(normalizeColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_DARK).assertTrue()
      expect(normalizeColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET) === undefined).assertTrue()
      expect(normalizeColorMode(undefined) === undefined).assertTrue()
    })

    it('resolveEffectiveColorMode_explicitThemeIgnoresSystemMode', 0, () => {
      let systemModes: Array<ConfigurationConstant.ColorMode | undefined> = [
        ConfigurationConstant.ColorMode.COLOR_MODE_DARK,
        ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT,
        ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET,
        undefined
      ]
      for (let i = 0; i < systemModes.length; i++) {
        expect(resolveEffectiveColorMode('light', systemModes[i]) ===
          ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT).assertTrue()
        expect(resolveEffectiveColorMode('dark', systemModes[i]) ===
          ConfigurationConstant.ColorMode.COLOR_MODE_DARK).assertTrue()
      }
    })

    it('resolveEffectiveColorMode_systemModeMapsAndFallsBackLight', 0, () => {
      expect(resolveEffectiveColorMode('system', ConfigurationConstant.ColorMode.COLOR_MODE_DARK) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_DARK).assertTrue()
      expect(resolveEffectiveColorMode('system', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT).assertTrue()
      expect(resolveEffectiveColorMode('system', ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT).assertTrue()
      expect(resolveEffectiveColorMode('system', undefined) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT).assertTrue()
    })

    it('fromResourceColorMode_mapsDarkAndLightOnly', 0, () => {
      expect(fromResourceColorMode(resourceManager.ColorMode.DARK) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_DARK).assertTrue()
      expect(fromResourceColorMode(resourceManager.ColorMode.LIGHT) ===
        ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT).assertTrue()
      expect(fromResourceColorMode(undefined) === undefined).assertTrue()
    })
  })
}
