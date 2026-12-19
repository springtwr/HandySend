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

function source(key: string, order: number, enabled: boolean = true,
  deviceSource: boolean = true): DeviceSourceDescriptor {
  return {
    key: key,
    label: key,
    subtitle: key,
    icon: $r('app.media.ic_tab_send'),
    order: order,
    favoritable: true,
    deviceSource: deviceSource,
    enabled: (): boolean => enabled,
    emptyState: { text: 'empty', hint: 'hint', hintVisible: () => false },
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
