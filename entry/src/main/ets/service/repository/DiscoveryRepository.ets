import { getLogger } from '../../utils/Logger';
import { LogDomains } from '../../common/LogDomains';
import { DiscoveredDevice, DeviceChannel } from '../../model/Types';
import {
  NativeDiscoveredDevice,
  NativeDeviceFoundEvent,
  NativeRegisterEvent,
  NativeRegisterInfo,
  NativeDeviceChannel
} from '../../model/NativeTypes';
import {
  nativeDiscoveryDiscoverStaged,
  nativeDiscoveryMulticastError,
  nativeDiscoveryAddDevice,
  nativeClientInfo,
  nativeFlushRustLogs
} from '../NativeBridge';
import { getFavorites, syncFavoriteFromDiscovery } from './FavoritesService';
import { isMtaFavorite, isSameDeviceFingerprint } from '../../model/DeviceIdentity';
import { notifyChange, getServerFingerprint, getLocalInterfaces } from './AppCore';
import { getHttpsEnabled, getPort, getDiscoveryTimeout } from './SettingsRepository';
import { getLocalDeviceInfo } from './DeviceRepository';
import { isLocalInterfaceAddress } from '../../utils/NetworkInterfaceRules';

const logger = getLogger(LogDomains.DISCOVERY, 'HandySend:DiscoveryRepository', '发现');

// 事件中的指纹是否指向本机自身：发现/注册事件进入列表前统一按指纹过滤。
// 本机指纹来自服务器运行时状态；服务未运行时为空串，此时不判定为自身。
function isSelfFingerprint(fingerprint: string): boolean {
  return isSameDeviceFingerprint(fingerprint, getServerFingerprint());
}

// ── 已发现设备状态 ──

let discoveredDevices: Array<DiscoveredDevice> = [];
let scanStartTime: number = 0; // 本次扫描的起始时间戳（离线判定基准 + debug 日志）
let isScanning: boolean = false; // 是否正在扫描（防并发）
let pendingRescan: boolean = false; // 扫描中收到新刷新请求的待补扫标志（合并排队，最多补扫一次）
let pendingForceScan: boolean = false; // 排队补扫是否要求完整扫描（用户刷新触发）
let lastMulticastError: string = ''; // 上次已写入诊断日志的组播错误文本（去重基准）
// 扫描代数：发现服务重启/停止后递增。原生 discover_staged 在发现服务被停止后仍会跑完
// （桥接层持有旧句柄），其回调若继续收尾，会误清新一轮扫描的 isScanning 并消费补扫请求。
let scanGeneration: number = 0;

export function clearDiscoveryState(): void {
  discoveredDevices = [];
}

// 重置扫描状态：discovery 被 stop 后旧的 discover_staged 调用仍会返回，
// 由扫描代数使旧回调失效，并清理 isScanning/pendingRescan 等状态，
// 避免干扰后续 triggerStagedDiscover()。
export function resetScanState(): void {
  isScanning = false;
  pendingRescan = false;
  pendingForceScan = false;
  scanStartTime = 0;
  // 使在途扫描的回调过期（见 scanGeneration 注释）
  scanGeneration++;
}

export function getDiscoveredDevices(): Array<DiscoveredDevice> {
  // 离线设备的移除由每轮扫描结束后的离线判定负责（removeUnconfirmedDevices），此处不做 TTL 过期过滤
  return discoveredDevices;
}

export function getMulticastError(): string {
  return nativeDiscoveryMulticastError();
}

// 将发现流程之外确认的设备加入原生发现存储；失败统一告警（发现未运行时为常见态）
function addDeviceToNativeDiscovery(device: NativeDiscoveredDevice, source: string): void {
  nativeDiscoveryAddDevice(device).catch((e: Error) => {
    logger.debug(`添加${source}设备到发现失败（发现未运行时属常见态）：` + e.message);
  });
}

// 组播错误兜底日志：错误非空且与上次记录值不同时写入统一诊断日志（已导出「诊断日志」页）。
// 错误清空时复位记录值，使同一错误再次出现时可再次记录；避免重复刷新刷屏。
function logMulticastErrorIfChanged(): void {
  let current = getMulticastError();
  if (current.length === 0) {
    lastMulticastError = '';
    return;
  }
  if (current === lastMulticastError) {
    return;
  }
  lastMulticastError = current;
  logger.warn('组播错误：' + current);
}

// ── 事件处理器（由 handleNativeEvent 路由） ──

// 统一设备合并函数：将设备信息合并到 discoveredDevices 列表中。
// 以最新广播无条件更新既有条目（含协议 http/https 切换），或追加新条目；同步别名。
function mergeDeviceIntoList(device: DiscoveredDevice): void {
  let fingerprint: string = device.fingerprint;
  let existingDevice: DiscoveredDevice | undefined = undefined;
  for (let k = 0; k < discoveredDevices.length; k++) {
    if (discoveredDevices[k].fingerprint === fingerprint) {
      existingDevice = discoveredDevices[k];
      break;
    }
  }

  // 协议跟随最新确认：对端切换协议（如 https→http 并重启服务）后，
  // 设备列表应更新为对端当前实际协议，避免发送时使用陈旧的 https 协议而失败。
  // 若沿用"已有 https 则保留"的单向策略，将阻止协议降级刷新。
  let devProtocol: string = device.protocol;

  let updatedDevice: DiscoveredDevice = {
    alias: device.alias,
    ip: device.ip,
    port: device.port,
    fingerprint: fingerprint,
    version: device.version,
    deviceModel: device.deviceModel,
    deviceType: device.deviceType,
    protocol: devProtocol,
    lastSeen: device.lastSeen,
    channels: device.channels
  };

  // 替换已有条目或追加新条目
  if (existingDevice !== undefined) {
    for (let k = 0; k < discoveredDevices.length; k++) {
      if (discoveredDevices[k].fingerprint === fingerprint) {
        discoveredDevices[k] = updatedDevice;
        break;
      }
    }
  } else {
    discoveredDevices.push(updatedDevice);
  }

  if (fingerprint.length > 0) {
    syncFavoriteFromDiscovery(fingerprint, device.alias, device.protocol);
  }
}

// 按指纹查找既有设备条目（未命中返回 undefined）
function findDeviceByFingerprint(fingerprint: string): DiscoveredDevice | undefined {
  for (let k = 0; k < discoveredDevices.length; k++) {
    if (discoveredDevices[k].fingerprint === fingerprint) {
      return discoveredDevices[k];
    }
  }
  return undefined;
}

// 判定既有设备的身份字段是否发生变化（仅比较用户可感知的设备身份：别名/地址/端口/协议；
// 不含每次广播都会更新的 lastSeen，亦不含 version/deviceModel/deviceType/channels——
// 这些探测细节在设备事件的不同产生路径下取值不一致，随广播抖动，比较它们会把无实质变化
// 的重复广播误判为「信息变化」而刷屏）
function deviceInfoChanged(existing: DiscoveredDevice, incoming: DiscoveredDevice): boolean {
  return existing.alias !== incoming.alias || existing.ip !== incoming.ip ||
    existing.port !== incoming.port || existing.protocol !== incoming.protocol;
}

// 处理单个设备发现事件（类似 LocalSend 的 RegisterDeviceAction）。
// Rust 只发送新发现/更新的设备，而非完整列表。
export function handleDeviceFound(event: NativeDeviceFoundEvent): void {
  let d: NativeDiscoveredDevice = event.device;
  let now = Date.now();

  // 解析设备字段
  let alias: string = d.alias;
  let fingerprint: string = d.fingerprint;
  let version: string = d.version;
  let deviceModel: string = d.deviceModel !== undefined ? d.deviceModel : '';
  let deviceType: string = d.deviceType !== undefined ? d.deviceType : '';
  let host: string = d.host;
  let devPort: number = d.port > 0 ? d.port : 53317;
  let devProtocol: string = d.protocol.length > 0 ? d.protocol : 'http';

  // 自身过滤：即使底层发现路径漏判，也不允许本机进入附近设备列表
  if (isSelfFingerprint(fingerprint)) {
    logger.debug('忽略本机自身的发现事件: alias=' + alias + ' fp=' + fingerprint +
      ' host=' + host + ':' + devPort);
    return;
  }

  // 解析通道
  let channels: Array<DeviceChannel> = [];
  if (d.channels !== undefined) {
    for (let j = 0; j < d.channels.length; j++) {
      let ch: NativeDeviceChannel = d.channels[j];
      channels.push({
        host: ch.host,
        port: ch.port,
        protocol: ch.protocol
      });
    }
  }

  let device: DiscoveredDevice = {
    alias: alias,
    ip: host,
    port: devPort,
    fingerprint: fingerprint,
    version: version,
    deviceModel: deviceModel,
    deviceType: deviceType,
    protocol: devProtocol,
    lastSeen: now,
    channels: channels
  };

  // 降噪判定：仅在该设备为本轮新出现、或关键字段相较既有条目发生变化时输出一条 DEBUG 日志；
  // 无变化的重复广播不打印，避免高频广播挤占缓冲、淹没有价值的日志
  let existing: DiscoveredDevice | undefined = findDeviceByFingerprint(fingerprint);
  let isChanged: boolean = true;
  if (existing !== undefined) {
    isChanged = deviceInfoChanged(existing, device);
  }

  mergeDeviceIntoList(device);

  if (isChanged) {
    let sinceScan = isScanning ? (now - scanStartTime) : -1;
    let reason: string = existing === undefined ? '新设备' : '信息变化';
    logger.debug('设备发现[' + reason + ']: alias=' + alias + ' fp=' + fingerprint +
      ' host=' + host + ':' + devPort + ' protocol=' + devProtocol +
      ' lastSeen=' + now + ' 距扫描开始=' + sinceScan + 'ms' +
      ' isScanning=' + isScanning + ' listSize=' + discoveredDevices.length);
  }
  notifyChange();
}

export function handleRegisterEventTyped(event: NativeRegisterEvent): void {
  let ip: string = event.ip;
  let info: NativeRegisterInfo = event.info;
  let deviceType: string = info.deviceType !== undefined ? info.deviceType : 'mobile';
  let fingerprint: string = info.fingerprint;
  let port: number = info.port;

  // 自身过滤：探测本机地址时，register 请求体携带的是本机信息。必须在合并列表与
  // 写回 Rust store 之前拦截，否则自身会被当作已确认设备，干扰扫描兜底判定。
  if (isSelfFingerprint(fingerprint)) {
    logger.debug('忽略本机自身的注册事件: alias=' + info.alias + ' fp=' + fingerprint +
      ' host=' + ip + ':' + port);
    return;
  }

  let nativeDevice: NativeDiscoveredDevice = {
    alias: info.alias,
    fingerprint: fingerprint,
    version: info.version,
    deviceModel: info.deviceModel !== undefined ? info.deviceModel : '',
    deviceType: deviceType,
    download: info.download,
    host: ip,
    port: port,
    // 使用远程设备的实际协议（来自其注册负载），
    // 而非本地服务器的设置。
    protocol: (info.protocol !== undefined && info.protocol !== null && info.protocol.length > 0) ?
      info.protocol : (getHttpsEnabled() ? 'https' : 'http'),
    channels: []
  };
  // 本地合并：register 路径感知到的设备必须同步合入 ArkTS discoveredDevices 列表
  // （UI 数据源）并通知刷新，否则仅写入 Rust store 时该设备在界面上不可见。
  // protocol 直接复用 nativeDevice 已算好的值
  // （info.protocol 有效则用之，否则 getHttpsEnabled() ? 'https' : 'http'）。
  let device: DiscoveredDevice = {
    alias: info.alias,
    ip: ip,
    port: port,
    fingerprint: fingerprint,
    version: info.version,
    deviceModel: info.deviceModel !== undefined ? info.deviceModel : '',
    deviceType: deviceType,
    protocol: nativeDevice.protocol,
    lastSeen: Date.now(),
    channels: []
  };
  // register 路径的发现日志：deviceFound 日志只覆盖 discovery 事件，
  // 缺少这里无法区分设备是组播回写还是 register 回写发现的
  let existing: DiscoveredDevice | undefined = findDeviceByFingerprint(fingerprint);
  let isChanged: boolean = existing === undefined || deviceInfoChanged(existing, device);
  mergeDeviceIntoList(device);
  if (isChanged) {
    let reason: string = existing === undefined ? '新设备' : '信息变化';
    logger.debug('设备发现[register/' + reason + ']: alias=' + info.alias +
      ' fp=' + fingerprint + ' host=' + ip + ':' + port +
      ' protocol=' + nativeDevice.protocol +
      ' isScanning=' + isScanning + ' listSize=' + discoveredDevices.length);
  }
  notifyChange();

  addDeviceToNativeDiscovery(nativeDevice, 'register');
}

// ── 扫描 / 重新扫描 ──

// 防并发/排队外壳：扫描进行中时合并排队（最多补扫一次），不静默丢弃刷新请求。
// force=true 时始终执行子网扫描（用户刷新 / 启动首扫 / 网络变化后），用于发现
// 完全不响应组播、只能通过 HTTP 探测发现的设备。
export function triggerStagedDiscover(force: boolean = false): void {
  // 发现入口先做组播错误兜底记录（错误信号统一进诊断日志）
  logMulticastErrorIfChanged();
  if (isScanning) {
    logger.debug('扫描进行中（scanStartTime=' + scanStartTime + '），合并排队等待补扫' +
      (force ? '（完整扫描）' : ''));
    pendingRescan = true;
    pendingForceScan = pendingForceScan || force;
    return;
  }
  runStagedDiscover(force);
}

// 扫描主体：向已知设备发送确认请求 + 组播广播 + 子网探测发现设备，
// 扫描结束后移除本轮未确认（离线）设备。force=true 时跳过确认收集，
// 直接进行完整的双协议子网扫描。
function runStagedDiscover(force: boolean): void {
  isScanning = true;
  let generation: number = scanGeneration;
  // 记录本次扫描发起时刻，作为离线判定基准（handleDeviceFound 必然更新 lastSeen ≥ scanStartTime）
  let startedAt: number = Date.now();
  scanStartTime = startedAt;
  let favDevices = getFavorites();
  // 本机全部接口地址（含被白/黑名单排除的接口）：LocalSend 服务监听通配地址，
  // 收藏或已知设备地址一旦指向本机，探测只会注册到自己。
  let localInterfaces = getLocalInterfaces();
  // 互传收藏没有局域网 IP/端口，不参与 LocalSend 探测；仅统计局域网收藏
  let localFavoriteCount: number = 0;
  for (let i = 0; i < favDevices.length; i++) {
    if (!isMtaFavorite(favDevices[i])) {
      localFavoriteCount++;
    }
  }
  logger.debug('开始 scanStartTime=' + startedAt + ' generation=' + generation +
    ' force=' + force + ' 已知设备=' + discoveredDevices.length + ' 收藏=' + localFavoriteCount);

  let channels: Array<NativeDeviceChannel> = [];
  let protocol = getHttpsEnabled() ? 'https' : 'http';
  let altProtocol = getHttpsEnabled() ? 'http' : 'https';
  // 按 host:port:protocol 去重（收藏设备与已知设备快照可能重叠）
  let seenKeys: Set<string> = new Set<string>();
  for (let i = 0; i < favDevices.length; i++) {
    // 互传收藏没有 IP/端口，跳过（不生成空 host 探测通道）
    if (isMtaFavorite(favDevices[i])) {
      continue;
    }
    // 收藏按最近 IP 保存，DHCP 复用后可能已指向本机：跳过，避免向自己发 register
    if (isLocalInterfaceAddress(favDevices[i].ip, localInterfaces)) {
      logger.debug('跳过指向本机接口地址的收藏探测：alias=' + favDevices[i].alias +
        ' ip=' + favDevices[i].ip);
      continue;
    }
    // 收藏设备探测：若 lastProtocol 存在则仅推送该协议 channel，否则双协议
    if (favDevices[i].lastProtocol !== undefined && favDevices[i].lastProtocol !== null &&
      favDevices[i].lastProtocol!.length > 0) {
      let key = favDevices[i].ip + ':' + favDevices[i].port + ':' + favDevices[i].lastProtocol!;
      if (!seenKeys.has(key)) {
        seenKeys.add(key);
        channels.push({
          host: favDevices[i].ip,
          port: favDevices[i].port,
          protocol: favDevices[i].lastProtocol!
        });
      }
    } else {
      let keyPrimary = favDevices[i].ip + ':' + favDevices[i].port + ':' + protocol;
      if (!seenKeys.has(keyPrimary)) {
        seenKeys.add(keyPrimary);
        channels.push({
          host: favDevices[i].ip,
          port: favDevices[i].port,
          protocol: protocol
        });
      }
      let keyAlt = favDevices[i].ip + ':' + favDevices[i].port + ':' + altProtocol;
      if (!seenKeys.has(keyAlt)) {
        seenKeys.add(keyAlt);
        channels.push({
          host: favDevices[i].ip,
          port: favDevices[i].port,
          protocol: altProtocol
        });
      }
    }
  }
  // 追加当前已知设备快照：按记录协议 + 备用协议双通道探测（提高确认成功率）。
  // 记录协议可能不准（如 announce 回应记录为 http 而设备实际仅支持 https），
  // 双协议探测避免"probe 失败 → 确认窗口误判离线移除"。
  for (let i = 0; i < discoveredDevices.length; i++) {
    let dev = discoveredDevices[i];
    // 防御存量条目：本机地址不参与探测（正常路径下自身已在事件入口被过滤）
    if (isLocalInterfaceAddress(dev.ip, localInterfaces)) {
      logger.debug('跳过指向本机接口地址的已知设备探测：alias=' + dev.alias +
        ' ip=' + dev.ip);
      continue;
    }
    let key = dev.ip + ':' + dev.port + ':' + dev.protocol;
    if (!seenKeys.has(key)) {
      seenKeys.add(key);
      channels.push({
        host: dev.ip,
        port: dev.port,
        protocol: dev.protocol
      });
    }
    // 备用协议通道（与记录协议不同才追加）
    if (dev.protocol !== altProtocol) {
      let altKey = dev.ip + ':' + dev.port + ':' + altProtocol;
      if (!seenKeys.has(altKey)) {
        seenKeys.add(altKey);
        channels.push({
          host: dev.ip,
          port: dev.port,
          protocol: altProtocol
        });
      }
    }
  }
  // 子网扫描兜底：组播不可靠时（AP 禁组播/WiFi 隔离）通过 HTTP 探测 /24 子网发现设备。
  // force=true 或本次扫描没有任何探测外确认（组播应答 / server register 回写）时触发：
  // 已知设备探测成功只说明 HTTP 可达，不能证明组播可用，不能作为跳过依据。
  // 扫描由原生层同时覆盖主协议与备用协议（局域网内可能只有一种协议的设备）。
  // 白名单/黑名单存储接口名（如 wlan0,eth0），按接口名过滤后取允许的接口 IP 做子网扫描
  let interfaceIps: Array<string> = [];
  let localInfo = getLocalDeviceInfo();
  for (let i = 0; i < localInfo.interfaces.length; i++) {
    let iface = localInfo.interfaces[i];
    if (iface.ip !== '0.0.0.0') {
      interfaceIps.push(iface.ip);
    }
  }
  let port = getPort();
  // 非强制扫描的确认收集期（force 时跳过，直接进入子网扫描）
  let graceMs = 3000;

  logger.debug('探测通道数 channels=' + channels.length + ': [' +
    channels.map((c) => c.host + ':' + c.port + ':' + c.protocol).join(', ') + ']' +
    ' interfaceIps=' + JSON.stringify(interfaceIps) + ' protocol=' + protocol +
    ' graceMs=' + graceMs + ' altProtocol=' + altProtocol + ' force=' + force +
    ' timeoutMs=' + getDiscoveryTimeout());

  let t0 = Date.now();
  flushRustLogs();
  nativeDiscoveryDiscoverStaged(channels, interfaceIps, port, protocol, altProtocol, graceMs, force)
    .then((confirmedCount: number): void => {
      if (generation !== scanGeneration) {
        logger.debug('本轮扫描已被新一轮取代（generation=' + generation + '），丢弃收尾');
        return;
      }
      let elapsed = Date.now() - t0;
      flushRustLogs();
      logger.debug('分阶段设备发现完成，耗时=' + elapsed + 'ms（含 announce+probe+' +
        (force ? '双协议子网扫描' : 'grace+双协议子网扫描') + '）' +
        ' 确认设备数=' + confirmedCount + ' 此时列表=' + discoveredDevices.length + ' 台');
      // 扫描结束：移除本轮未确认的离线设备
      removeUnconfirmedDevices(startedAt);
      finishScan(generation);
    }).catch((e: Error) => {
      if (generation !== scanGeneration) {
        logger.debug('过期扫描失败回调（generation=' + generation + '），忽略');
        return;
      }
      let elapsed = Date.now() - t0;
      flushRustLogs();
      // 扫描失败/网络异常：保持设备列表不变（不清空），仅记录日志
      logger.warn('分阶段设备发现失败（耗时=' + elapsed + 'ms）：' + e.message);
      finishScan(generation);
    });
}

// 扫描收尾（then/catch 共用）：复位扫描状态；若期间收到排队请求则补扫一次。
// 仅当代数与当前一致时收尾，过期扫描不得影响新一轮扫描的状态机。
function finishScan(generation: number): void {
  if (generation !== scanGeneration) {
    logger.debug('过期扫描不得收尾（generation=' + generation + '）');
    return;
  }
  isScanning = false;
  if (pendingRescan) {
    pendingRescan = false;
    let force: boolean = pendingForceScan;
    pendingForceScan = false;
    logger.debug('消费排队请求，立即补扫一次（force=' + force + '，列表=' + discoveredDevices.length + ' 台）');
    runStagedDiscover(force);
  } else {
    logger.debug('收尾完成（无排队），列表=' + discoveredDevices.length + ' 台');
  }
  notifyChange();
}

// 扫描结束：移除 lastSeen 早于本轮扫描开始时刻的未确认设备并记录日志
function removeUnconfirmedDevices(startedAt: number): void {
  let confirmed: Array<DiscoveredDevice> = [];
  let removed: Array<string> = [];
  for (let i = 0; i < discoveredDevices.length; i++) {
    let dev = discoveredDevices[i];
    if (dev.lastSeen >= startedAt) {
      confirmed.push(dev);
    } else {
      let age = Date.now() - dev.lastSeen;
      removed.push(dev.alias + '(fp=' + dev.fingerprint + ' age=' + age + 'ms)');
    }
  }
  if (removed.length > 0) {
    logger.debug('移除 ' + removed.length + ' 台未确认（离线）设备：[' + removed.join(', ') + ']');
  }
  discoveredDevices = confirmed;
}

// 当前是否正在扫描（供 UI 显示扫描中状态）
export function isScanningStatus(): boolean {
  return isScanning;
}

// 轮询 Rust 侧日志缓冲并按原始级别输出到 hilog（统一实现在 NativeBridge）
function flushRustLogs(): void {
  try {
    nativeFlushRustLogs();
  } catch (_e) {
  }
}

// 用户主动刷新：始终完整扫描（含子网），确保不响应组播的设备也能被找到
export function rescanDevices(): void {
  let serverFingerprint: string = getServerFingerprint();
  if (serverFingerprint.length > 0) {
    logger.debug('重新扫描设备（isScanning=' + isScanning + '）');
    triggerStagedDiscover(true);
    notifyChange();
  }
}

// ── 手动 IP 连接 ──

// 从 /info 响应构建 DiscoveredDevice（供 connectByIp 的多次协议尝试复用）
function buildDeviceFromInfo(data: Record<string, Object>, targetIp: string, targetPort: number,
  actualProtocol: string): DiscoveredDevice {
  let deviceTypeRaw: Object | undefined = data['deviceType'];
  let deviceType: string = 'mobile';
  if (deviceTypeRaw !== undefined && deviceTypeRaw !== null) {
    deviceType = deviceTypeRaw as string;
  }
  let fingerprint: string = data['fingerprint'] !== undefined ? data['fingerprint'] as string : '';
  return {
    alias: data['alias'] !== undefined ? data['alias'] as string : '',
    ip: targetIp,
    port: targetPort,
    fingerprint: fingerprint,
    version: data['version'] !== undefined ? data['version'] as string : '',
    deviceModel: data['deviceModel'] !== undefined ? data['deviceModel'] as string : '',
    deviceType: deviceType,
    protocol: actualProtocol,
    lastSeen: Date.now(),
    channels: [{ host: targetIp, port: targetPort, protocol: actualProtocol }]
  };
}

export async function connectByIp(targetIp: string, targetPort: number): Promise<DiscoveredDevice | undefined> {
  let localProtocol = getHttpsEnabled() ? 'https' : 'http';
  // 协议尝试顺序与 sendToDevice 的协商策略一致：
  // - 己方 HTTPS：优先 HTTPS，回退 HTTP（连接成功后 sendToDevice 会做加密不可降级拦截）
  // - 己方 HTTP：优先 HTTP，回退 HTTPS（己方 HTTP + 对方 HTTPS 时需升级才能连接）
  let protocols: Array<string> = [localProtocol];
  let fallback: string = localProtocol === 'https' ? 'http' : 'https';
  protocols.push(fallback);

  let lastError: string = '';
  for (let i = 0; i < protocols.length; i++) {
    let protocol: string = protocols[i];
    try {
      let resultStr = await nativeClientInfo(protocol, targetIp, targetPort);
      let data: Record<string, Object> = JSON.parse(resultStr) as Record<string, Object>;
      let dev: DiscoveredDevice = buildDeviceFromInfo(data, targetIp, targetPort, protocol);
      // 手动 IP / 收藏离线探测都可能指向本机（DHCP 复用或误输入）：拒绝且不写入
      // 发现列表，避免出现自身条目或把内容发给自己。
      if (isSelfFingerprint(dev.fingerprint)) {
        logger.warn('拒绝连接到本机：' + targetIp + ':' + targetPort + '（指纹与本机一致）');
        return undefined;
      }
      let nativeDev: NativeDiscoveredDevice = {
        alias: dev.alias,
        fingerprint: dev.fingerprint,
        version: dev.version,
        deviceModel: dev.deviceModel,
        deviceType: dev.deviceType,
        download: data['download'] !== undefined ? data['download'] as boolean : false,
        host: targetIp,
        port: targetPort,
        protocol: dev.protocol,
        channels: [{ host: targetIp, port: targetPort, protocol: protocol }]
      };
      addDeviceToNativeDiscovery(nativeDev, 'connect-by-ip');
      if (i > 0) {
        logger.debug('手动 IP 连接已用备用协议成功：' + protocol);
      }
      return dev;
    } catch (e) {
      lastError = String(e);
      logger.debug('手动 IP 连接（' + protocol + '）失败：' + e);
    }
  }
  logger.warn('手动 IP 连接全部协议均失败：' + lastError);
  return undefined;
}
