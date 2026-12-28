import { describe, it, expect } from '@ohos/hypium'
import {
  registerSource,
  getSource,
  listSources,
  filterEnabledDeviceSources,
  clearSources
} from '../../../../main/ets/service/transfer/DeviceSourceRegistry'
import {
  registerMethod,
  getMethod,
  listMethods,
  listMethodsByGroup,
  clearMethods
} from '../../../../main/ets/service/transfer/TransferMethodRegistry'
import {
  registerSettingsGroup,
  listSettingsGroups,
  filterVisibleSettingsGroups,
  clearSettingsGroups
} from '../../../../main/ets/service/transfer/SettingsGroupRegistry'
import {
  DeviceSourceDescriptor,
  TransferMethodDescriptor,
  TransferMethodGroup,
  SettingGroupDescriptor,
  SettingsGroupVisibilityState
} from '../../../../main/ets/model/transfer/Registries'
import { DiscoveredDevice } from '../../../../main/ets/model/Types'
import { registerDefaultSources } from '../../../../main/ets/service/transfer/DefaultRegistrations'
import { MtaBluetoothStatus } from '../../../../main/ets/model/mta/MtaDiscoveryModels'
import { MtaEmptyStateHint, resolveMtaEmptyState } from '../../../../main/ets/model/mta/MtaEmptyStateModels'
import {
  resolveSourceEmptyStateActionText,
  resolveSourceEmptyStateHint,
  selectCombinedEmptyStatePrioritySource
} from '../../../../main/ets/model/transfer/SourceEmptyStateModels'

function resourceIdOf(value: ResourceStr): number {
  if (typeof value === 'object') {
    let resource: Resource = value
    return resource.id
  }
  return -1
}

function source(key: string, order: number, enabled: boolean = true,
  deviceSource: boolean = true): DeviceSourceDescriptor {
  return {
    key: key,
    label: key,
    icon: $r('app.media.ic_tab_send'),
    order: order,
    favoritable: true,
    deviceSource: deviceSource,
    enabled: (): boolean => enabled,
    emptyState: { text: 'empty', hint: 'hint', hintVisible: () => false },
    discoveryProvider: (): Array<DiscoveredDevice> => []
  }
}

function sourceWithAction(key: string, order: number, actionText: ResourceStr): DeviceSourceDescriptor {
  return {
    key: key,
    label: key,
    icon: $r('app.media.ic_tab_send'),
    order: order,
    favoritable: false,
    deviceSource: true,
    enabled: (): boolean => true,
    emptyState: {
      text: 'empty',
      hint: 'hint',
      hintVisible: (): boolean => true,
      actionText: (_granted: boolean): ResourceStr | undefined => actionText,
      action: (): void => {
      }
    },
    discoveryProvider: (): Array<DiscoveredDevice> => []
  }
}

function method(key: string, group: TransferMethodGroup, order: number): TransferMethodDescriptor {
  return {
    key: key,
    label: key,
    icon: $r('app.media.ic_tab_send'),
    group: group,
    order: order,
    available: () => true,
    action: () => {
    }
  }
}

function group(key: string, order: number, protocol: boolean): SettingGroupDescriptor {
  return {
    key: key,
    title: key,
    order: order,
    protocol: protocol,
    sectionKey: key
  }
}

export default function RegistriesTest() {
  describe('RegistriesTest', () => {
    it('sources_sortedByOrder', 0, () => {
      clearSources()
      registerSource(source('mta', 20))
      registerSource(source('localsend', 10))
      let list = listSources()
      expect(list.length).assertEqual(2)
      expect(list[0].key).assertEqual('localsend')
      expect(getSource('mta') !== undefined).assertTrue()
      clearSources()
    })

    it('sources_filterEnabledDeviceSources', 0, () => {
      clearSources()
      registerSource(source('localsend', 10))
      registerSource(source('mta', 20, false))
      registerSource(source('web', 30, true, false))
      // 关闭的协议与非设备来源均不出现
      let visible = filterEnabledDeviceSources(listSources())
      expect(visible.length).assertEqual(1)
      expect(visible[0].key).assertEqual('localsend')
      // 两个设备来源均开启时全部展示（不依赖是否曾发现设备）
      let both = filterEnabledDeviceSources([source('localsend', 10), source('mta', 20)])
      expect(both.length).assertEqual(2)
      expect(both[0].key).assertEqual('localsend')
      expect(both[1].key).assertEqual('mta')
      clearSources()
    })

    it('mta_empty_state_switches_on_bluetooth_permission', 0, () => {
      clearSources()
      registerDefaultSources()
      let mta = getSource('mta')
      expect(mta !== undefined).assertTrue()
      if (mta !== undefined) {
        // 权限未授予：提示权限缺失并提供「开启权限」操作
        expect(mta.emptyState.dynamicHint !== undefined).assertTrue()
        if (mta.emptyState.dynamicHint !== undefined) {
          expect(resourceIdOf(mta.emptyState.dynamicHint(false)))
            .assertEqual($r('app.string.mta_permission_missing_hint').id)
        }
        expect(mta.emptyState.actionText !== undefined).assertTrue()
        if (mta.emptyState.actionText !== undefined) {
          let action = mta.emptyState.actionText(false)
          expect(action === undefined).assertFalse()
          if (action !== undefined) {
            expect(resourceIdOf(action)).assertEqual($r('app.string.mta_permission_open_action').id)
          }
          // 权限已授予：不再展示权限缺失操作
          expect(mta.emptyState.actionText(true) === undefined).assertTrue()
        }
      }
      clearSources()
    })

    it('mta_empty_state_decision_prioritizes_permission', 0, () => {
      // 权限缺失优先于硬件蓝牙状态：均返回权限缺失并展示操作
      let missingDisabled = resolveMtaEmptyState(false, MtaBluetoothStatus.DISABLED)
      expect(missingDisabled.hint).assertEqual(MtaEmptyStateHint.PERMISSION_MISSING)
      expect(missingDisabled.showPermissionAction).assertTrue()
      let missingUnknown = resolveMtaEmptyState(false, MtaBluetoothStatus.UNKNOWN)
      expect(missingUnknown.hint).assertEqual(MtaEmptyStateHint.PERMISSION_MISSING)
      expect(missingUnknown.showPermissionAction).assertTrue()
      // 权限已授予：仅蓝牙确认关闭时提示开启蓝牙，不展示权限操作
      let off = resolveMtaEmptyState(true, MtaBluetoothStatus.DISABLED)
      expect(off.hint).assertEqual(MtaEmptyStateHint.BLUETOOTH_OFF)
      expect(off.showPermissionAction).assertFalse()
      let on = resolveMtaEmptyState(true, MtaBluetoothStatus.ENABLED)
      expect(on.hint).assertEqual(MtaEmptyStateHint.DEFAULT)
      expect(on.showPermissionAction).assertFalse()
      let unknown = resolveMtaEmptyState(true, MtaBluetoothStatus.UNKNOWN)
      expect(unknown.hint).assertEqual(MtaEmptyStateHint.DEFAULT)
      expect(unknown.showPermissionAction).assertFalse()
    })

    it('combined_empty_state_prioritizes_source_with_action', 0, () => {
      clearSources()
      registerDefaultSources()
      let localSend = getSource('localsend')
      let mta = getSource('mta')
      expect(localSend !== undefined).assertTrue()
      expect(mta !== undefined).assertTrue()
      if (localSend !== undefined && mta !== undefined) {
        // 静态来源空态：无 dynamicHint 时回退静态 hint，无 actionText 时无操作
        expect(resourceIdOf(resolveSourceEmptyStateHint(localSend, false)))
          .assertEqual($r('app.string.discovery_empty_hint_localsend').id)
        expect(resolveSourceEmptyStateActionText(localSend, false) === undefined).assertTrue()
        // 权限缺失：合并空态选首个声明操作的互传来源，动态提示与操作同源
        let sources: Array<DeviceSourceDescriptor> = [localSend, mta]
        let priority = selectCombinedEmptyStatePrioritySource(sources, false)
        expect(priority !== undefined).assertTrue()
        if (priority !== undefined) {
          expect(priority.key).assertEqual('mta')
          expect(resourceIdOf(resolveSourceEmptyStateHint(priority, false)))
            .assertEqual($r('app.string.mta_permission_missing_hint').id)
          let action = resolveSourceEmptyStateActionText(priority, false)
          expect(action === undefined).assertFalse()
          if (action !== undefined) {
            expect(resourceIdOf(action)).assertEqual($r('app.string.mta_permission_open_action').id)
          }
        }
        // 权限已授予：无来源声明操作，合并不选优先来源（保持通用合并空态）
        expect(selectCombinedEmptyStatePrioritySource(sources, true) === undefined).assertTrue()
      }
      clearSources()
    })

    it('combined_empty_state_selection_order_and_empty_boundary', 0, () => {
      let first = sourceWithAction('first', 10, 'action-first')
      let second = sourceWithAction('second', 20, 'action-second')
      // 多来源均声明主操作时按传入顺序取首个
      let ordered = selectCombinedEmptyStatePrioritySource([second, first], false)
      expect(ordered !== undefined).assertTrue()
      if (ordered !== undefined) {
        expect(ordered.key).assertEqual('second')
      }
      let reversed = selectCombinedEmptyStatePrioritySource([first, second], false)
      expect(reversed !== undefined).assertTrue()
      if (reversed !== undefined) {
        expect(reversed.key).assertEqual('first')
      }
      // 空数组边界返回 undefined，调用点保持通用合并空态
      expect(selectCombinedEmptyStatePrioritySource([], false) === undefined).assertTrue()
    })

    it('methods_groupedAndSorted', 0, () => {
      clearMethods()
      registerMethod(method('web-send', TransferMethodGroup.web, 20))
      registerMethod(method('web-receive', TransferMethodGroup.web, 10))
      registerMethod(method('ip', TransferMethodGroup.other, 30))
      let all = listMethods()
      expect(all.length).assertEqual(3)
      expect(all[0].key).assertEqual('web-receive')
      let web = listMethodsByGroup(TransferMethodGroup.web)
      expect(web.length).assertEqual(2)
      let other = listMethodsByGroup(TransferMethodGroup.other)
      expect(other.length).assertEqual(1)
      expect(getMethod('ip') !== undefined).assertTrue()
      clearMethods()
    })

    it('settings_sortedByOrder', 0, () => {
      clearSettingsGroups()
      registerSettingsGroup(group('localsend', 30, true))
      registerSettingsGroup(group('network', 20, false))
      registerSettingsGroup(group('mta', 40, true))
      registerSettingsGroup(group('appearance', 10, false))
      let list = listSettingsGroups()
      expect(list.length).assertEqual(4)
      // 通用组与协议组共用同一 order 序列混排（按使用频率顺序）
      expect(list[0].key).assertEqual('appearance')
      expect(list[1].key).assertEqual('network')
      expect(list[2].key).assertEqual('localsend')
      expect(list[3].key).assertEqual('mta')
      clearSettingsGroups()
    })

    it('settings_filterVisibleGroupsByProtocolToggles', 0, () => {
      clearSettingsGroups()
      let localSend: SettingGroupDescriptor = group('localsend', 10, true)
      localSend.visible = (state: SettingsGroupVisibilityState): boolean => state.localSendEnabled
      let mta: SettingGroupDescriptor = group('mta', 20, true)
      mta.visible = (state: SettingsGroupVisibilityState): boolean => state.mtaEnabled
      let web: SettingGroupDescriptor = group('web', 30, true)
      web.visible = (state: SettingsGroupVisibilityState): boolean => state.webSendAllowed
      let appearance: SettingGroupDescriptor = group('appearance', 40, false)
      registerSettingsGroup(localSend)
      registerSettingsGroup(mta)
      registerSettingsGroup(web)
      registerSettingsGroup(appearance)

      let hiddenState: SettingsGroupVisibilityState = {
        localSendEnabled: false,
        mtaEnabled: true,
        webSendAllowed: false
      }
      let visible: Array<SettingGroupDescriptor> = filterVisibleSettingsGroups(listSettingsGroups(), hiddenState)
      expect(visible.length).assertEqual(2)
      expect(visible[0].key).assertEqual('mta')
      expect(visible[1].key).assertEqual('appearance')

      let allState: SettingsGroupVisibilityState = {
        localSendEnabled: true,
        mtaEnabled: true,
        webSendAllowed: true
      }
      expect(filterVisibleSettingsGroups(listSettingsGroups(), allState).length).assertEqual(4)
      clearSettingsGroups()
    })
  })
}
