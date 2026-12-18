import { deviceInfo } from '@kit.BasicServicesKit';

/**
 * 页面纵向滚动容器的滚动条显隐：
 * - PC/2in1：所有滚动容器按需显示（Auto）；实测鼠标滚轮滚动时也会出现，便于鼠标定位与拖动。
 * - 手机/平板：仅超长列表（任务列表、文件接收历史列表、诊断日志）保留按需显示
 *   （触摸时短暂出现，便于位置提示与快速跳转），其余滚动容器关闭滚动条。
 * 新增滚动容器须显式调用本函数；超长列表调用处传 longList=true。
 */
export function getPageScrollBarState(longList: boolean = false): BarState {
  if (deviceInfo.deviceType === '2in1') {
    return BarState.Auto;
  }
  return longList ? BarState.Auto : BarState.Off;
}
