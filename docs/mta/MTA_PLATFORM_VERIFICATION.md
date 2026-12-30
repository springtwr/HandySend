# MTA 平台能力与端到端互传验证

> 记录 HarmonyOS 平台上 MTA（互传联盟）相关能力（BLE、WiFi Direct、权限）的验证方法与结论，以及端到端互传的验证状态。每条结论只记「验证方法 + 结论 + 适用范围」，不含设备标识与机器专有数据（MAC / 私网 IP / 设备名 / 机型名 / 原始日志 / 日期）。
> 协议规格与工程实现落点见 [MTA_PROTOCOL.md](MTA_PROTOCOL.md)。

## 1. 范围与判定规则

- 平台能力结论（§3～§5）适用于本应用目标的 HarmonyOS 版本（目标 SDK 26.0.0 / API 26，最低兼容 6.1.0(23)），随系统版本与设备能力可能变化；端到端互传结论（§6）针对已验证的厂商对端集合（荣耀、小米/Redmi、中兴），不构成对全部品牌通用的保证。
- 只记「验证方法 + 结论」：给出验证所用方法（能力路径、事件、确认信号）与得到的结论，不粘贴原始日志或设备标识。
- 去标识：不含 MAC 地址、私网 IP、设备名/机型名、原始日志片段、具体日期。**例外**：`192.168.49.1` 为 WiFi Direct 群主的默认网关，属协议常量，予以保留；不含本机路径、日志文件名/行号与 URL。
- 对曾多次反转的结论（写模式、接收端入组），只保留当前成立的判定规则；结论随系统/对端版本演进。

## 2. 总判断

- 平台能力（§3～§5）：BLE 广播/扫描/GATT、P2P 建组/入组、多网络并行与所需权限均已验证可用；GO IP 与本机 P2P 地址须分别经 `p2pConnectionChange` 事件与 Native 接口获取。
- 端到端互传（§6）：与荣耀、小米/Redmi、中兴完成双向联调；跨厂商兼容依赖写模式、地址大小写、任务 ID 字段等逐项适配。
- 平台限制（§8）：HarmonyOS 广播栈的 AD 编码顺序使厂商端品牌识别不可达，但不影响互传收发。

## 3. BLE 平台能力

### 3.1 广播与发现

- 验证方法：以 MTA 格式广播——主广播 serviceUuid `00003331-…` + serviceData `000001ff`（6 字节：设备 ID 前 6 字节），扫描响应 serviceData `0000ffff`（27 字节：设备 ID 尾段 10 字节 + 16 字节名称 + 末字节 `0x01`，与厂商扫描端按合并记录固定偏移 `25..31` + `35..45` 的拼接还原规则一致）；用真实第三方参考实现（CatShare 等）扫描发现本应用。
- 结论：可被发现，广播字节布局与协议逐字节一致。当前 16 字节设备 ID 布局沿用相同结构与 serviceData 值长度、仅值内容变化 [推断]（依据：2 字节发送者 ID 布局的实测结论，跨布局未做真机复验）。主广播 service UUID 必须使用非标准基址 `00003331-…-008123456789`（扫描端按该 serviceUuid 过滤），改用标准基址会匹配不上。
- 名称区：名称 ≤16 字节时原样放入、其余补 `0x00`；超长时截到 15 字节并在末位写 `\t` 截断标记。
- 扫描端匹配：按 serviceData 的字节长度分类（27 字节 = 扫描响应、6 字节 = 主广播），不依赖 serviceData UUID 为固定值（不同厂商取值不同）。

### 3.2 GATT Server 凭据交换

- 验证方法：对端连接本机 GATT 服务，读 CHAR_STATUS（DeviceInfo），写 CHAR_P2P（P2pInfo），观察读写是否完整还原。
- 结论：对端可读取 DeviceInfo 并解析出合法的 P-256 X.509 SPKI Base64 公钥，并用该公钥派生密钥加密回写 P2pInfo，证明本机公钥格式被真实实现接受。
- prepared write：按写入 offset 累积分片，提交时提取 JSON；同时容忍写入前可能存在的非 JSON 前导字节。
- 写模式：本机发送端写回 P2pInfo 时按对端特征能力选择——对端声明支持无响应写则用无响应写，否则用带响应写；写回执不作为成功判据，端到端信号才是。

### 3.3 扫描与 GATT Client

- 验证方法：发送端以 MTA 主广播 serviceUuid 过滤扫描，解析扫描响应中的发送者 ID、设备名与品牌字节；作为 GATT Client 连接对端 GATT Server 并读 DeviceInfo。
- 结论：serviceUuid 过滤生效，列表中仅出现 MTA 设备；解析出的发送者 ID 与后续 P2pInfo 的 `id` 交叉一致；可读回对端 DeviceInfo，其公钥与凭据交换所用一致。

### 3.4 权限与边界

- 验证方法：运行时申请 `ohos.permission.ACCESS_BLUETOOTH` 后，逐项验证广播、扫描、GATT Server、GATT Client。
- 结论：授权后四项均可用；广播与 GATT Server 可同时在线；BLE 扫描不依赖定位权限。
- 边界：设备名超长截断、蓝牙关闭/权限拒绝的用户提示、资源清理等属容错路径。发送期间本应用还会保持一个最小 BLE 外设（广播 + GATT Server）供部分对端反连，该外设仅记录对端行为、不接入接收会话。

## 4. WiFi Direct 平台能力

### 4.1 建组（发送端 GO）

- 验证方法：以 `createGroup` 建组，指定自定义 SSID（保留 `DIRECT-` 前缀）与口令；按候选频段逐个尝试「有界清理旧组 → 建组 → 等待群组就绪」，以「就绪组名等于本次请求创建的组名」为成功信号（群组身份校验）。
- 结论：可建组，SSID 前缀与自定义口令生效。
- 频段策略：非 Samsung 且对端声明支持 5GHz 时，显式优先请求 5GHz（频段 + 限定非 DFS 频点）并施加有界就绪探测；超时或请求报错即快速回退 2.4GHz；Samsung 或对端不支持 5GHz 时仅有 2.4GHz 候选；全部失败才判定建组失败。
- 例外：请求 5GHz 而平台实际落在 2.4GHz 时按实际接受、不重复建组。
- 易错点：`createGroup` 返回后立即查询可能尚无群组；应以群组信息就绪或 `p2pConnectionChange` 事件作为就绪的触发，并对就绪组名做**身份校验**——上一会话残留群组（组名不同）不得当作本次就绪采用。

### 4.2 GO IP 获取

- 验证方法：对比 `getP2pLinkedInfo().groupOwnerAddr` 与 `p2pConnectionChange` 事件回调的 `groupOwnerAddr`。
- 结论：`getP2pLinkedInfo()` 在普通应用下返回全零（对应能力需系统级权限）；`p2pConnectionChange` 事件回调返回真实 GO 地址，为可靠来源。接收端 GO IP 取事件值，缺失时回退到协议默认网关 `192.168.49.1`。

### 4.3 本机 P2P 设备地址（发送端）

- 验证方法：对比 `getP2pLocalDevice()`、`p2pDeviceChange` 事件与 Native 读取网卡硬件地址三条路径。
- 结论：`getP2pLocalDevice()` 返回全零、`p2pDeviceChange` 在整个建组/连接周期未触发；`getCurrentGroup().ownerInfo.deviceAddress` 对三方应用屏蔽（无相应权限时为随机地址，仅作回退）。**本机 P2P 设备地址改由 Native 读取 P2P 接口硬件地址**（`nativeGetInterfaceMac`，经 `getifaddrs` 取 `AF_PACKET` 地址；依次尝试基接口 `p2p0` 与当前群组接口，均不可得返回空串）。详见 [../architecture/native-bridge.md](../architecture/native-bridge.md)。
- 该值即对端可见的群主设备地址，`P2pInfo.mac` 必须与之一致（部分对端会校验，否则判为未识别的网络群主）。对外发送的 P2P 地址统一小写（读取值归一覆盖回退值），可同时满足大小写敏感与不敏感的接收端。

### 4.4 接收端入组（`p2pConnect`）

- 验证方法：以 `p2pConnect` 提交配置——全 0 设备地址 + 随机地址类型 + 临时组（netId=-1）+ 注入解密出的 SSID/口令，频段自动；以 `p2pConnectionChange` 的 `connectState=1` 确认连接。
- 结论：可静默加入发送方（Android）创建的匿名 autonomous GO。连接成功以事件确认；GO IP 取事件 `groupOwnerAddr`，缺失时回退到协议默认网关 `192.168.49.1`；断开以取消连接 + 删组收尾。
- 机制：设备地址为全 0 时不再驱动 GO Negotiation，转而消费注入的 SSID/口令按「按 SSID + PSK 静默加入」路径接入。早期以非全 0 地址（发现列表采集的对端地址、对端 mac）配合不同 netId/地址类型/凭据注入组合连接 autonomous GO 均失败，失败根因是地址驱动协商而非凭据注入无效。

### 4.5 主动发现与定位权限

- 验证方法：检索本应用 MTA 发现路径所依赖的能力。
- 结论：MTA 设备发现走 BLE 扫描，不使用 P2P 主动发现；本应用未申请定位权限，接收端 `p2pConnect` 与 BLE 扫描均不依赖定位。

### 4.6 多网络并行

- 验证方法：入组期间检查已连 WiFi（STA）是否保持、P2P 网段数据面是否可达。
- 结论：`p2pConnect` 不改变 STA 关联，已连 WiFi 保持连接，可同时保持蜂窝/宽带网络在线；P2P 网段随连接建立并承载接收数据面。应用层网络列表可能不列出 P2P 网络，不影响数据面可达。

## 5. 权限结论

| 权限 | 级别 | 对应能力 | 结论 |
|---|---|---|---|
| `ohos.permission.INTERNET` | normal | WS 协商与 HTTPS 下载 | 必需 |
| `ohos.permission.GET_NETWORK_INFO` | normal | 默认网络与网络列表查询 | 必需 |
| `ohos.permission.GET_WIFI_INFO` | normal / system_grant | 建组 / 查组 / 本机 IP / `p2pConnect` / 删组 / P2P 事件 | 必需 |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | normal | 长时任务（dataTransfer）后台续传 | 必需 |
| `ohos.permission.ACCESS_BLUETOOTH` | user_grant | BLE 广播 / 扫描 / GATT Server / GATT Client | 运行时授权后可用 |

未申请与不需要的权限：

- 定位（`APPROXIMATELY_LOCATION`）：仅 P2P 主动发现需要；本应用 MTA 路径走 BLE，不申请。
- `GET_WIFI_LOCAL_MAC`（系统应用）：普通应用不可申请；对应 GO IP 与本地地址需求已由事件回调与 Native 读取替代。
- `GET_WIFI_PEERS_MAC`（system_basic）：未申请；本应用不依赖对端 MAC 清单。

## 6. 端到端互传验证

在下列厂商对端完成端到端互传联调；方向以实际覆盖为准。

| 对端 | 本应用发送 → 对端接收 | 对端发送 → 本应用接收 |
|---|---|---|
| 荣耀（系统「荣耀分享」） | 已验证 | 已验证 |
| 小米 / Redmi（小米互传） | 已验证 | 已验证 |
| 中兴（中兴互传） | 已验证 | 已验证 |

验证方法（双向共用的完整链路）：BLE 发现 → GATT 凭据交换 → P2P 建组/入组 → WS 协商 → HTTPS ZIP 下载 → status 回执。发送方向由本应用建组为 GO；接收方向由本应用以 `p2pConnect` 加入对端建立的 GO，两种角色数据面均可达。

兼容性要点：

- **任务 ID 字段**：部分对端按 `id` 字段读写任务 ID。本应用在 `sendRequest` 同时写入 `taskId`/`id`，解析时 `taskId` 缺失回退 `id`，`status` 回执携带 `taskId`。
- **凭据加密**：对端接受本应用的 P-256 公钥与 AES-256-CTR（固定 16 字节 IV）加密凭据。
- **写模式**：按对端写特征能力选择写模式（对端声明支持无响应写则无响应写，否则带响应写）。
- **对端忙**：读到的 DeviceInfo 状态非就绪时提前终止发送，避免无效等待。
- **地址大小写**：对外发送的 P2P 地址统一小写，兼容大小写敏感的接收端。
- **广播 serviceData 分类**：按 serviceData 值长度（27 字节/6 字节）分类，兼容把设备名放在非约定 UUID 的对端。
- **文件时间保真**：文件时间经 ZIP 条目时间（MS-DOS，2 秒粒度）承载；本项目发送端在条目时间缺失、非法或超出 1980–2107 时写入 ZIP 缺省 1980-01-01，本项目接收端还原为该时间；仅 DOS 时间位不可解码（如月/日为 0 或日期非法）时保持写入时刻。2 秒粒度取整会丢失更细精度，范围外时间回退为 1980-01-01。

### 6.1 设备 ID 跨重启稳定性

设备 ID（发送者 ID）是收藏与自动确认配对的唯一稳定身份依据；BLE 地址会随机轮换，不作为身份。已记录的验证结果：

| 对端 | 验证记录 | 结论 |
|---|---|---|
| 本应用 | 首次生成 16 字节随机后持久化，接收广播与发送侧共用 | 跨重启稳定 |
| 小米 / Redmi | 早期真机验证跨会话稳定；仓库内无后续复验记录 | 稳定（基于早期实测） |
| 第三方 EasyShare | 基于 CatShare；重启后更换设备 ID | 不稳定 |
| 第三方 CatShare | 重启后更换设备 ID（同源实现 EasyShare 继承该行为） | 不稳定 |
| 荣耀 / 中兴 | 已完成端到端互传联调；未记录 ID 跨重启实验 | 未知 |

## 7. 待验证项

| 项 | 说明 |
|---|---|
| 更多厂商对端互通（OPPO / vivo / 三星 / 魅族 / 一加 / 真我 / 努比亚等） | 荣耀、小米/Redmi、中兴已联调；其余联盟品牌需厂商对端验证 |
| 超 MTU 的 prepared write 分片覆盖 | 分片累积已实现，需构造大分片写入以验证边界 |
| `p2pConnect` 参数稳健性 | 全 0 地址 + 随机地址类型 + netId=-1 组合已可行；其余取值边界（netId 其他值、定频段等）未系统覆盖 |
| 边缘场景（蓝牙关闭 / 权限拒绝 / 设备名超长 / 资源清理） | 属容错路径，未专项测试 |

## 8. HarmonyOS 广播栈平台限制（厂商端品牌识别不可达）

HarmonyOS BLE 广播（`ble.AdvertiseData`）的 AD 结构编码顺序固定为 `0x01(flags) → 0xFF(厂商数据) → 0x16(serviceData) → 0x07(serviceUuids)`，`0x07` 恒排最后 [观测]（可复现观测：nRF Connect 抓包——主广播含 serviceData 时为 `0x01→0x16→0x07`，含 manufactureData 时为 `0x01→0xFF→0x07`）。
厂商扫描端（小米/中兴，见 [MTA_PROTOCOL.md](MTA_PROTOCOL.md) §2.3）读合并扫描记录固定偏移，要求主广播为 `flags(3) + 0x07(18) + 数据段(10)` 布局；`0x07` 恒排最后使数据段恒落在偏移 21 之前，`bytes[23]`（品牌码）恒落在 `0x07` 的 UUID 字节内，厂商端 UI 无法识别本应用广播的品牌。

应用层已穷尽的路径与排除依据：

| 路径 | 排除依据 | 强度 |
|---|---|---|
| serviceData（0x16）承载品牌字节 | 编码在 0x07 之前，偏移错位 | [观测] 抓包 |
| manufactureData（0xFF）承载品牌字节 | 编码在 0x07 之前，偏移错位 | [观测] 抓包 |
| advertiseName（0x09）承载品牌字节 | `MANAGE_BLUETOOTH_ADVERTISER_NAME` 为 system 级权限，三方应用声明后无法安装 | [观测] 安装失败 |
| includeDeviceName（0x09）承载品牌字节 | 携带系统蓝牙名，`bytes[24]` 需 `0x01` 控制字节，不可编程 | [已取证] API 定义 |
| includeTxPower（0x0A）承载品牌码 | 值域 [-127, 1]，装不下品牌码区间（10–179） | [已取证] API 定义 |
| 扩展广播（`isExtended`） | connectable=true 时禁止携带扫描响应，与 MTA 收发链路冲突 | [已取证] API 定义 |
| 多路广播（`ble.startAdvertising11+`） | 每一路内 0x07 仍排最后，目标布局单路即不可构造 | [观测] 由栈顺序推论 |
| 改 0x07 内 UUID 字节凑偏移 | 协议 UUID 为厂商扫描过滤精确匹配的常量，不可改 | [已取证] 小米 a/c.java；中兴 BleScannerService |
| NDK 蓝牙 C API | 无广播 NDK 接口，`napi_load_module` 绕回同一套 ArkTS API | [已取证] NDK 文档 |

结论：「模拟品牌」仅对按 serviceData UUID 结构化解析的扫描端生效（本应用自身、CatShare/EasyShare 等第三方实现）；厂商真机（小米/中兴等固定偏移解析端）UI 不识别。互传收发功能不受影响——发现走 serviceUuid 过滤、连接走 GATT、传输走 WS，均不依赖该偏移。

## 9. MTA 品牌兼容诊断点

MTA 收发链路的诊断级（debug）观测点，用于跨品牌兼容排障；需在诊断日志页开启「详细日志（DEBUG）」开关后经页内保存导出。

| 环节 | 模块 | 观测内容 |
|---|---|---|
| 发送端广播解析 | MtaBleClient | 每条广播的 serviceData（UUID+hex）、厂商数据（公司 id+hex）、服务 UUID 列表、原始报文 hex 与解析结果（设备名/品牌/5GHz/senderId/RSSI）、5GHz 标记原始字节与判定依据（bit0）；异常与去重规则见注 1 |
| 接收端广播构造 | MtaBleReceiver | 广播启动/重启时主广播与扫描响应完整字节 hex、品牌字节、serviceUuid 与广播参数（interval/txPower/connectable） |
| 凭据加解密 | MtaCrypto | 共享密钥派生方式与密钥长度、字段加解密 IV hex 与密文长度；失败阶段（Base64 解码/密钥协商/AES 加解密）与长度线索 |
| Rust WS 协议 | bridge/mta/ws.rs | 每个 WS 报文的 `type:id:name` 与关键载荷（版本、taskId、文件数/总大小、对端 status 类型与原因）；收尾「会话终止」（终止路径/终止方式=连接终止(未发送关闭帧)/结束类指示是否已送出/对端是否先行关闭/宽限内对端是否结束/终止前等待与相对耗时） |
| Rust ZIP 流式写出 | bridge/mta/zip_stream.rs | 逐条目流式写出（条目名/源字节/累计源字节）与产物汇总（源总字节/条目数）；告警项：条目声明大小与实际读取不一致（按实际字节继续产出完整载荷） |
| Rust 接收下载 | bridge/mta/receive.rs、unzip_stream.rs | 接收开始（taskId/目标目录/声明总量）与完成（条目数/解压字节）、三速率与 HTTP 块大小统计、接收汇总（成功/失败）；告警项见注 2 |
| Rust 服务器/下载 | bridge/mta/server.rs、mod.rs | WS 升级、`/download` 开始/25% 里程碑/完成（禁止逐块）、taskId 不匹配告警、对端中止下载告警、服务器启停 |
| 发送端 GATT 建链 | MtaBleClient、MtaSendService | 连接前按 senderId 重扫与第 N 次重连、对端 CHAR_P2P 属性、写回 P2pInfo 写方式（按对端能力选择：无响应写/带响应写，无响应写以端到端信号判成功）与写诊断（目标特征/MTU/长度/耗时/写结果/失败原因）、对端 DeviceInfo 原文 |
| 发送端入组与链路 | MtaSendService | 会话终止（失败/取消）时汇总对端入组观测（是否曾入组/最大客户端数/群组信息不可得次数）；写回 P2pInfo 后对端蓝牙链路变化（保持/断开/断开后重连，含相对写回耗时）；写回后复读对端公开信息（成败、内容与 state 是否变化、判定结论）；写回 P2pInfo 写方式与成功判据（带响应写以写回调判定、无响应写以端到端信号判定） |
| 发送端建组身份 | MtaSendService、MtaP2pGroup | 建组就绪以群组身份（就绪组名==本次请求创建的组名）判定：本次请求组名、观测到的就绪组名、是否匹配、候选/尝试次数；建组前残留群组的有界处置结果（已消失 / 超时未消失）；身份不匹配时不采用其凭据 |
| 发送端 P2P 地址 | MtaP2pGroup、MtaSendService | 逐接口 Native 读本机硬件地址（`p2p0` 等），即 `P2pInfo.mac` 的取值来源；对外发送前统一归一为小写（中兴用大小写敏感比对、小米不敏感，小写同时满足）；读取失败回退 `ownerInfo.deviceAddress` 时以 warn 记录回退值 |
| 发送伴随外设 | MtaSendService、MtaBleReceiver | 发送期间保持的最小 BLE 外设（广播 + GATT Server，隔离于发送会话）：启动/停止与广播预览；对端连接/断开、读请求（客户端/offset）、写请求摘要（目标特征/offset/累计长度/prepared）、写入 P2pInfo（仅记录不接入接收会话）；停止时汇总对端行为（连接/断开/读/写/是否收到 P2pInfo） |
| 接收端 WS 回执 | MtaTransferClient、MtaReceiveService | 回送 status 完整报文（帧号/字段）、提前回送与失败时重送、确认超时自动拒绝、取消回送 user refuse；未处理报文原文 |
| 接收自动确认 | MtaReceiveService、MtaAutoAcceptModels | 每次请求的判定（发送者 ID/结果/任务）；命中时跳过缩略图预取并直接接受，接受日志区分自动与手动；兼容部分对端短设备 ID 前缀匹配；文本自动接收持久化写入与剪贴板提示 |
| 接收端缩略图 | MtaReceiveService、bridge/mta/receive.rs | 拉取开始 / 未取到 / 已就绪（含写入路径）；Rust 侧保存结果（识别格式、字节数、路径） |
| 发送端缩略图 | MtaSendService、bridge/mta、server.rs | 生成结论（已生成尺寸与耗时 / 非媒体不提供 / 失败不提供）；Rust 侧提供结论与 `/thumbnail` 命中、未提供、taskId 不匹配 |
| 建链阶段耗时（发送侧） | MtaSendService、MtaSendAdapter | 以用户点击为起点，逐阶段记录相对耗时（伴随外设就绪/GATT 连接/对端信息读取/组网就绪/本地服务就绪/写回凭据/对端接入/版本协商/对端开始下载）与「点击→写回凭据」「点击→对端接入」总耗时 |
| 建链阶段耗时（接收侧） | MtaReceiveService | 以收到对端凭据为起点，逐阶段记录相对耗时（凭据解密/入组完成/WS 建连/版本协商/请求就绪或本机弹窗）与总耗时；自动接收时终点为「请求就绪」 |
| 接收对外服务复用 | MtaReceiveService、MtaRepository | 会话收尾复用判定（可复用即复用既有广播/GATT 与密钥，失败回退完整重建）；应用退至后台/开关关闭时抑制复用 |

> **注 1**：serviceDataMap 缺失、扫描响应字节长度不足、UUID 不匹配、品牌或设备名字段解析失败等异常；同一设备仅在解析签名变化时记录（签名含原始 serviceData 与厂商数据）。
>
> **注 2**：三速率指网络读入/解压产出/写入磁盘；还原文件时间失败时告警。
>
> **注 3**：MTA 接收会话的群组凭据行（`凭据解密成功 …`）按「口令脱敏 + debug 级」输出，明文口令不进入常规日志。
