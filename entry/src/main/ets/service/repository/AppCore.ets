import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { connection } from '@kit.NetworkKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { LogEntry, NetworkInterface, NetworkType } from '../../model/Types';
import { getLogger } from '../../utils/Logger';
import { appendDiagnosticLog, clearDiagnosticLogs } from '../log/DiagnosticLogService';
import { LogDomains } from '../../common/LogDomains';
import { nativeGetNetworkInterfaces } from '../NativeBridge';
import { NetworkInterfaceInfo } from 'handysend_core';
import { EventBus } from '../../utils/EventBus';
import { networkTypeFromName } from '../../utils/NetworkInterfaceRules';

const logger = getLogger(LogDomains.NETWORK, 'HandySend:AppCore', '网络');

// ── 共享运行时上下文 ──

let appContext: common.UIAbilityContext | undefined = undefined;

export function getAppContext(): common.UIAbilityContext | undefined {
  return appContext;
}

export function setAppContext(context: common.UIAbilityContext): void {
  appContext = context;
}

// ── 应用前台/后台状态（EntryAbility 生命周期驱动） ──

// 应用是否处于前台（默认 true，冷启动至首次 onForeground 之间视为前台）。
let appForeground: boolean = true;

export function setAppForeground(foreground: boolean): void {
  appForeground = foreground;
}

export function isAppForeground(): boolean {
  return appForeground;
}

// ── 领域变更总线（面向 UI 视图模型的变化通知） ──

const changeBus: EventBus = new EventBus();

export function subscribe(callback: () => void): void {
  changeBus.subscribe(callback);
}

export function unsubscribe(callback: () => void): void {
  changeBus.unsubscribe(callback);
}

export function notifyChange(): void {
  changeBus.notifyChange();
}

export function triggerRefresh(): void {
  notifyChange();
}

// ── 服务器指纹（由 ServerRepository 拥有的共享运行时状态） ──

let serverFingerprint = '';

export function getServerFingerprint(): string {
  return serverFingerprint;
}

export function setServerFingerprint(fp: string): void {
  serverFingerprint = fp;
}

// ── 日志 ──

let logs: Array<LogEntry> = [];

// 日志刷新通道：仅面向日志展示层，与全局 changeBus 隔离。
// 每条日志都通知 changeBus 会触发全应用界面刷新，故日志写入只经本通道通知日志订阅者。
const logBus: EventBus = new EventBus();

export function subscribeLogs(callback: () => void): void {
  logBus.subscribe(callback);
}

export function unsubscribeLogs(callback: () => void): void {
  logBus.unsubscribe(callback);
}

export function getLogs(): Array<LogEntry> {
  return logs;
}

/**
 * 清空内存与文件日志。诊断日志页的“清除日志”必须调用本函数，
 * 否则仅清空 UI 副本会被后台持续写入的日志立即覆盖（表现为清除无效）。
 */
export function clearLogs(): void {
  logs = [];
  clearDiagnosticLogs();
}

/**
 * 日志入口：内存只保留最近一小段作为文件不可用时的回退视图；
 * 完整历史由 DiagnosticLogService 写入双通道文件。
 */
export function addLog(level: string, message: string, tag: string = ''): void {
  logs.push({ timestamp: Date.now(), level: level, tag: tag, message: message });
  if (logs.length > 500) {
    logs = logs.slice(-400);
  }
  appendDiagnosticLog(level, tag, message);
  // 保留原有日志通道通知：日志页文件不可用时仍可回退到内存视图。
  logBus.notifyChange();
}

/**
 * 将日志文本保存到文件（DOWNLOAD 模式，持久化到用户可见的 Downloads/应用目录）。
 * 纯逻辑：picker + fileUri + fs 写入均在此完成，不弹 Toast（UI 反馈由调用方负责）。
 * @param context UIAbilityContext（picker 构造需要），由 View 传入以保持本模块不自行获取 UI 上下文
 * @param text 待保存的日志文本
 * @returns 实际写入的文件名；用户取消选择器时返回空串
 * @throws 保存失败时抛出 BusinessError（含用户取消选择器的错误码，调用方据此区分取消/失败）
 */
export async function saveLogsToFile(context: common.UIAbilityContext, text: string): Promise<string> {
  let date: Date = new Date();
  let pad = (n: number): string => (n < 10 ? '0' + n : '' + n);
  let fileName: string = 'handysend_logs_' + date.getFullYear() + pad(date.getMonth() + 1) + pad(date.getDate()) +
    '_' + pad(date.getHours()) + pad(date.getMinutes()) + pad(date.getSeconds()) + '.txt';
  let saveOptions: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  saveOptions.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
  let documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
  let uris: Array<string> = await documentPicker.save(saveOptions);
  if (uris.length === 0) {
    return '';
  }
  let dirPath: string = new fileUri.FileUri(uris[0]).path;
  let filePath: string = dirPath + '/' + fileName;
  let file: fs.File = fs.openSync(filePath,
    fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, text);
    fs.fsyncSync(file.fd);
  } finally {
    fs.closeSync(file.fd);
  }
  return fileName;
}

// ── 本地网络接口 ──

let localInterfaces: Array<NetworkInterface> = []; // 所有本地网卡

// ── 多网卡网络检测 ──

/** 将 IpInfo 的十进制整数 IPv4 转为点分十进制文本（0 → "0.0.0.0"）。 */
function ipv4Text(value: number): string {
  let v: number = value >>> 0;
  return ((v >> 24) & 0xff) + '.' + ((v >> 16) & 0xff) + '.' + ((v >> 8) & 0xff) + '.' + (v & 0xff);
}

function getAllLocalIps(): Array<NetworkInterface> {
  let result: Array<NetworkInterface> = [];

  try {
    // 热点（SoftAP）与 STA Wi-Fi 在接口列表中都表现为 wifi 类型：
    // 热点接口不会出现在 connection API 的已连接网络里，据此与普通 Wi-Fi 区分；
    // STA 地址用于在 Wi-Fi 未连接等场景下回退排除。
    let hotspotActive: boolean = false;
    let staIp: string = '';
    try {
      hotspotActive = wifiManager.isHotspotActive();
      if (hotspotActive) {
        staIp = ipv4Text(wifiManager.getIpInfo().ipAddress);
      }
    } catch (e) {
      logger.warn('查询热点状态失败：' + JSON.stringify(e));
    }
    // 主数据源：Rust 侧 if_addrs 枚举所有有 IP 的网络接口
    let rustInterfaces: Array<NetworkInterfaceInfo> = nativeGetNetworkInterfaces();

    // 辅助数据源：connection API 获取激活网络的类型和默认路由状态
    let defaultNetId = -1;
    let connProps: Array<connection.ConnectionProperties> = [];
    let connBearerTypes: Array<Array<connection.NetBearType>> = [];
    let connNetIds: Array<number> = [];

    try {
      let defaultNetHandle = connection.getDefaultNetSync();
      defaultNetId = defaultNetHandle.netId;

      let allNets: Array<connection.NetHandle> = connection.getAllNetsSync();
      for (let i = 0; i < allNets.length; i++) {
        try {
          let netCap = connection.getNetCapabilitiesSync(allNets[i]);
          let props = connection.getConnectionPropertiesSync(allNets[i]);
          connProps.push(props);
          connBearerTypes.push(netCap.bearerTypes !== undefined ? netCap.bearerTypes : []);
          connNetIds.push(allNets[i].netId);
        } catch (e) {
          logger.warn('获取网络 netId=' + allNets[i].netId + ' 属性失败');
        }
      }
    } catch (e) {
      logger.warn('获取 connection API 网络列表失败：' + JSON.stringify(e));
    }

    // 热点接口候选（result 下标）：仅在候选唯一时标注，避免把次要 STA 误标为热点
    let hotspotCandidates: Array<number> = [];

    // 交叉匹配：Rust 接口名 ↔ ConnectionProperties.interfaceName
    for (let i = 0; i < rustInterfaces.length; i++) {
      let rustIf = rustInterfaces[i];
      let type = NetworkType.unknown;
      let isDefault = false;
      // 该地址是否属于 connection API 的已连接网络（热点地址不在其中）
      let connectedAddress: boolean = false;

      // 在 connection API 返回的激活网络中查找匹配
      for (let j = 0; j < connProps.length; j++) {
        let props = connProps[j];
        if (props.interfaceName !== undefined && props.interfaceName === rustIf.name) {
          // 同一接口可能同时承载 STA 与热点地址：按 linkAddresses 判断本地址
          // 是否属于已连接网络；linkAddresses 为空时退回按接口名认定。
          let linkAddresses = props.linkAddresses;
          let hasLinkAddresses: boolean = linkAddresses !== undefined && linkAddresses.length > 0;
          let ipInLinkAddresses: boolean = false;
          if (hasLinkAddresses) {
            for (let k = 0; k < linkAddresses.length; k++) {
              let linkAddr = linkAddresses[k].address;
              if (linkAddr !== undefined && linkAddr.address === rustIf.ip) {
                ipInLinkAddresses = true;
                break;
              }
            }
          }
          connectedAddress = !hasLinkAddresses || ipInLinkAddresses;
          // 匹配成功：从 bearerTypes 推导 type
          let bearerTypes = connBearerTypes[j];
          if (bearerTypes.includes(connection.NetBearType.BEARER_WIFI)) {
            type = NetworkType.wifi;
          } else if (bearerTypes.includes(connection.NetBearType.BEARER_CELLULAR)) {
            type = NetworkType.cellular;
          } else if (bearerTypes.includes(connection.NetBearType.BEARER_ETHERNET)) {
            type = NetworkType.ethernet;
          } else if (bearerTypes.includes(connection.NetBearType.BEARER_VPN)) {
            // VPN 应用创建的隧道接口（EasyTier、WireGuard 等经 VPN ExtensionAbility 建网卡时命中此类）
            type = NetworkType.vpn;
          }
          // 判断 isDefault
          isDefault = (connNetIds[j] === defaultNetId);
          break;
        }
      }

      // connection API 覆盖不到 SoftAP（热点）、次要 STA 与系统内部网桥：按接口名补判类型
      if (type === NetworkType.unknown) {
        type = networkTypeFromName(rustIf.name);
      }

      result.push({
        ip: rustIf.ip,
        prefixLength: rustIf.prefixLength,
        type: type,
        isDefault: isDefault,
        isHotspot: false,
        name: rustIf.name
      });
      // 热点开启时，不属于已连接网络、也不是 STA 地址的 Wi-Fi 接口作为热点候选
      if (hotspotActive && type === NetworkType.wifi && !connectedAddress && rustIf.ip !== staIp) {
        hotspotCandidates.push(result.length - 1);
      }
    }

    // 次要 STA 也可能不在 connection 列表中；候选不唯一时无法可靠区分热点，宁可不标注
    if (hotspotCandidates.length === 1) {
      result[hotspotCandidates[0]].isHotspot = true;
    }
  } catch (e) {
    logger.warn('获取本地 IP 失败：' + JSON.stringify(e));
  }

  // 如果没有找到任何网卡，返回默认值
  if (result.length === 0) {
    result.push({
      ip: '0.0.0.0',
      prefixLength: 24,
      type: NetworkType.unknown,
      isDefault: true,
      isHotspot: false,
      name: ''
    });
  }

  return result;
}

export function updateLocalInterfaces(): void {
  localInterfaces = getAllLocalIps();
  logger.debug('已更新本地网卡，发现 ' + localInterfaces.length + ' 个');
}

export function getLocalInterfaces(): Array<NetworkInterface> {
  return localInterfaces;
}
