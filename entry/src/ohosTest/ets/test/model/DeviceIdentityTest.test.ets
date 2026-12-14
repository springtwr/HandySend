// DeviceIdentityTest：设备身份纯函数测试
// 覆盖设备指纹相等判定（大小写、空值、首尾空白）。
import { describe, it, expect } from '@ohos/hypium'
import { isSameDeviceFingerprint } from '../../../../main/ets/model/DeviceIdentity'

export default function DeviceIdentityTest() {
  describe('DeviceIdentityTest', () => {
    it('fingerprint_same_uppercase', 0, () => {
      expect(isSameDeviceFingerprint('97E3C62F4C90A4B4', '97E3C62F4C90A4B4')).assertTrue()
    })

    it('fingerprint_case_insensitive', 0, () => {
      expect(isSameDeviceFingerprint('97e3c62f4c90a4b4', '97E3C62F4C90A4B4')).assertTrue()
      expect(isSameDeviceFingerprint('97E3C62F4C90A4B4', '97e3c62f4c90a4b4')).assertTrue()
    })

    it('fingerprint_different', 0, () => {
      expect(isSameDeviceFingerprint('97E3C62F4C90A4B4', '8367F048DDA6A763')).assertFalse()
    })

    it('fingerprint_empty_or_whitespace', 0, () => {
      expect(isSameDeviceFingerprint('', '97E3C62F4C90A4B4')).assertFalse()
      expect(isSameDeviceFingerprint('97E3C62F4C90A4B4', '')).assertFalse()
      expect(isSameDeviceFingerprint('', '')).assertFalse()
      expect(isSameDeviceFingerprint('   ', '   ')).assertFalse()
    })

    it('fingerprint_trims_whitespace', 0, () => {
      expect(isSameDeviceFingerprint(' 97e3c62f4c90a4b4 ', '97E3C62F4C90A4B4')).assertTrue()
    })
  })
}
