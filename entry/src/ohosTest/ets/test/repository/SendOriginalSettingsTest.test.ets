// SendOriginalSettingsTest：图库「发送原图」设置存储链测试
// 覆盖默认值常量、读写与 loadFromPreferences 回读。
// 用例采用「记录-恢复」模式：结束后还原宿主应用的持久化设置，避免污染。
import { describe, it, expect, beforeAll } from '@ohos/hypium'
import {
  isSendOriginal,
  setSendOriginal,
  loadFromPreferences
} from '../../../../main/ets/service/repository/SettingsRepository'
import { initAllPreferences } from '../../../../main/ets/utils/PreferencesUtil'
import { DEFAULT_SEND_ORIGINAL } from '../../../../main/ets/model/SettingsDefaults'
import { getTestAppContext } from '../helper/TestContext'

export default function SendOriginalSettingsTest() {
  describe('SendOriginalSettingsTest', () => {

    beforeAll(() => {
      // 初始化偏好存储（测试环境未走 App 主流程，preferences 未初始化）
      let ctx = getTestAppContext()
      if (ctx !== undefined) {
        initAllPreferences(ctx)
      }
    })

    it('send_original_defaults_to_enabled', 0, () => {
      expect(DEFAULT_SEND_ORIGINAL).assertTrue()
    })

    it('send_original_write_read_and_reload', 0, () => {
      let orig: boolean = isSendOriginal()
      try {
        setSendOriginal(false)
        expect(isSendOriginal()).assertFalse()
        // 持久化后经 loadFromPreferences 回读仍为关闭
        loadFromPreferences()
        expect(isSendOriginal()).assertFalse()

        setSendOriginal(true)
        expect(isSendOriginal()).assertTrue()
        loadFromPreferences()
        expect(isSendOriginal()).assertTrue()
      } finally {
        // 恢复原开关状态，避免污染宿主应用设置
        setSendOriginal(orig)
        loadFromPreferences()
      }
    })
  })
}
