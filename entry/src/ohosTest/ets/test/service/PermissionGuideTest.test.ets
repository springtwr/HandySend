// PermissionGuideTest：首次启动权限引导相关纯逻辑与持久化测试
// 覆盖半屏参数（FIT_CONTENT/交互关闭屏蔽/onAppear 与 springBack 回调）、超时复位与隐私等待规则、
// StartupPermissionResult 字段区分、引导标记读写回读、MTA 自动启动权限门全组合。
import { describe, it, expect, beforeAll } from '@ohos/hypium'
import {
  buildPermissionGuideSheetOptions
} from '../../../../main/ets/views/PermissionGuideSheet'
import {
  isPermissionGuideShown,
  setPermissionGuideShown
} from '../../../../main/ets/service/repository/SettingsRepository'
import {
  canAutoStartMtaReceive
} from '../../../../main/ets/service/repository/MtaRepository'
import {
  shouldResetUnmountedGuideAfterStartupResolved,
  shouldWaitForPrivacy
} from '../../../../main/ets/model/PermissionGuideRules'
import { StartupPermissionResult } from '../../../../main/ets/service/PermissionService'
import { SHEET_WIDTH_LG_VP } from '../../../../main/ets/common/PopupLayout'
import { initAllPreferences } from '../../../../main/ets/utils/PreferencesUtil'
import { getTestAppContext } from '../helper/TestContext'

export default function PermissionGuideTest() {
  describe('PermissionGuideTest', () => {

    beforeAll(() => {
      let ctx = getTestAppContext()
      if (ctx !== undefined) {
        initAllPreferences(ctx)
      }
    })

    it('sheet_options_fitContent_and_nonInteractive', 0, () => {
      let appearCount: number = 0
      let options = buildPermissionGuideSheetOptions(WidthBreakpoint.WIDTH_SM, 360, false, (): void => {
        appearCount++
      })
      expect(options.height).assertEqual(SheetSize.FIT_CONTENT)
      expect(options.width).assertEqual('100%')
      expect(options.preferType).assertEqual(SheetType.BOTTOM)
      expect(options.showClose === false).assertTrue()
      expect(options.dragBar === false).assertTrue()
      expect(options.onWillDismiss !== undefined).assertTrue()
      expect(options.onWillSpringBackWhenDismiss !== undefined).assertTrue()
      expect(options.onAppear !== undefined).assertTrue()
      if (options.onAppear !== undefined) {
        options.onAppear()
      }
      expect(appearCount).assertEqual(1)

      // 交互关闭被屏蔽：onWillDismiss 不调用 dismiss；下滑回弹始终 springBack
      let dismissCount: number = 0
      let dismissAction: DismissSheetAction = {
        dismiss: (): void => {
          dismissCount++
        },
        reason: DismissReason.TOUCH_OUTSIDE
      }
      if (options.onWillDismiss !== undefined) {
        options.onWillDismiss(dismissAction)
      }
      expect(dismissCount).assertEqual(0)

      let springBackCount: number = 0
      let springBackAction: SpringBackAction = {
        springBack: (): void => {
          springBackCount++
        }
      }
      if (options.onWillSpringBackWhenDismiss !== undefined) {
        options.onWillSpringBackWhenDismiss(springBackAction)
      }
      expect(springBackCount).assertEqual(1)
    })

    it('sheet_options_wideSidebar_centerWidth', 0, () => {
      let options = buildPermissionGuideSheetOptions(WidthBreakpoint.WIDTH_LG, 1280, true)
      expect(options.height).assertEqual(SheetSize.FIT_CONTENT)
      expect(options.width).assertEqual(SHEET_WIDTH_LG_VP)
      expect(options.preferType).assertEqual(SheetType.CENTER)
      expect(options.onAppear === undefined).assertTrue()
    })

    it('permission_guide_shown_marker_roundtrip', 0, () => {
      let original: boolean = isPermissionGuideShown()
      try {
        setPermissionGuideShown(true)
        expect(isPermissionGuideShown()).assertTrue()
        setPermissionGuideShown(false)
        expect(isPermissionGuideShown()).assertFalse()
      } finally {
        setPermissionGuideShown(original)
      }
    })

    it('mta_auto_start_requires_switches_and_bluetooth_permission', 0, () => {
      // 全量 8 组合真值表：仅三项均为真时允许自动启动
      expect(canAutoStartMtaReceive(true, true, true)).assertTrue()
      expect(canAutoStartMtaReceive(false, true, true)).assertFalse()
      expect(canAutoStartMtaReceive(true, false, true)).assertFalse()
      expect(canAutoStartMtaReceive(true, true, false)).assertFalse()
      expect(canAutoStartMtaReceive(false, false, true)).assertFalse()
      expect(canAutoStartMtaReceive(false, true, false)).assertFalse()
      expect(canAutoStartMtaReceive(true, false, false)).assertFalse()
      expect(canAutoStartMtaReceive(false, false, false)).assertFalse()
    })

    it('startup_timeout_reset_and_privacy_wait_rules', 0, () => {
      // 超时兜底展示后真实 resolve：仅「半屏可见且尚未 onAppear」需要复位重调度
      expect(shouldResetUnmountedGuideAfterStartupResolved(true, false)).assertTrue()
      expect(shouldResetUnmountedGuideAfterStartupResolved(true, true)).assertFalse()
      expect(shouldResetUnmountedGuideAfterStartupResolved(false, false)).assertFalse()
      expect(shouldResetUnmountedGuideAfterStartupResolved(false, true)).assertFalse()
      // 隐私未签署时需要等待签署事件
      expect(shouldWaitForPrivacy(false)).assertTrue()
      expect(shouldWaitForPrivacy(true)).assertFalse()
      // 启动申请结果可区分隐私未签署与权限被拒
      let privacyBlocked = new StartupPermissionResult(false, false, false)
      expect(privacyBlocked.privacyAgreed).assertFalse()
      expect(privacyBlocked.bluetoothGranted).assertFalse()
      let done = new StartupPermissionResult(true, true, false)
      expect(done.privacyAgreed).assertTrue()
      expect(done.notificationGranted).assertTrue()
      expect(done.bluetoothGranted).assertFalse()
    })

  })
}
