# HandySend（便捷快传）架构文档

> 当项目结构、核心模块、API 接口等发生变更时，必须同步更新本文件及相关子文档。

## 1. 项目概述

HandySend 是基于 [LocalSend](https://github.com/localsend/localsend) v2 协议的 HarmonyOS NEXT 局域网文件共享客户端，通过 NAPI 桥接 Rust 原生传输核心库。

| 属性 | 值 |
|------|------|
| Bundle Name | `com.springtwr.handysend` |
| Target SDK | 26.0.0(API 26) |
| Compatible SDK | 6.1.0(23) |
| 许可证 | Apache License 2.0 |

## 2. 技术栈

| 层级 | 技术 |
|------|------|
| UI | ArkUI (ArkTS) |
| 协议 | LocalSend v2 (HTTP/HTTPS + UDP 组播/子网扫描发现) |
| 原生桥接 | HarmonyOS NAPI (napi-ohos 1.2) |
| 原生传输核心 | Rust → `libhandysend_core.so` (HAR: `handysend_core`) |
| 构建 | Hvigor / DevEco Studio / ohrs |
| 持久化 | Preferences (key-value) |
| 高端组件 | @kit.UIDesignKit (HdsNavigation / HdsNavDestination / HdsTabs, SDK>=23) |

## 3. 目录结构

```
HandySend/
├── AppScope/                        # 应用级资源（图标、字符串）
├── entry/                           # 主模块
│   ├── src/main/
│   │   ├── module.json5             # 模块配置（权限、Ability、skill）
│   │   └── ets/
│   │       ├── entryability/        # EntryAbility 应用入口
│   │       ├── entrybackupability/  # EntryBackupAbility 备份扩展
│   │       ├── pages/               # 页面与页面级内容组件（见 §8）
│   │       ├── components/          # 页面级内容组件 + 设置类型定义
│   │       ├── views/               # 可复用视图组件（传输/设备/弹窗）+ settings/ 设置分组
│   │       ├── service/             # 业务服务层
│   │       │   ├── AppService.ets   # 门面（初始化编排、事件分发、服务器生命周期）
│   │       │   ├── NativeBridge.ets # NAPI 桥接封装
│   │       │   ├── BackgroundTransferService.ets  # 后台传输服务（dataTransfer 长时任务 + 实况进度通知）
│   │       │   ├── BackgroundAttentionNotifier.ets  # 后台关注通知层（待确认请求）
│   │       │   ├── PermissionService.ets          # 运行时权限查询、申请与设置页引导（通知/蓝牙）
│   │       │   ├── DialogService.ets
│   │       │   ├── GallerySaveService.ets
│   │       │   ├── CacheCleanupService.ets        # 清除缓存（cacheDir 临时产物 + 旧版本残留）
│   │       │   ├── transfer/        # ★ 统一会话引擎（注册表 + 任务历史 + 三类注册表 + 协议适配器）
│   │       │   └── repository/      # 按业务域拆分的 Repository（协议 I/O + 原生调用；详见 architecture/repositories.md）
│   │       ├── viewmodel/           # @ObservedV2 视图模型（含 TransferCenterViewModel / SessionDetailViewModel）
│   │       ├── model/               # 数据类型（详见 architecture/types.md）+ 设置默认值常量（SettingsDefaults，唯一事实来源）
│   │       │   └── transfer/        # 统一会话领域模型（TransferSession / SessionHistory / Registries）
│   │       ├── common/              # DesignTokens + Breakpoints + ImmersiveTitleBar + LanguageConstants + LogDomains + LogLevels + LogFormat
│   │       └── utils/               # 工具函数（Logger、格式化、校验、偏好读写等）
│   └── build-profile.json5          # 模块构建配置（不含签名，纳入版本控制）
├── handysend_core/                   # Rust 原生 HAR 模块
│   ├── Cargo.toml                    # ★ 版本号唯一来源（crate-type=cdylib+lib，napi feature flag）
│   ├── rust/                         # Rust 源码（详见 architecture/native-bridge.md）
│   ├── tests/                        # OHRS 集成测试（独立 crate，详见 §7.2）
│   ├── package/                      # DevEco HAR 包结构
│   │   ├── hvigorfile.ts             # BuildRustNapi + RustTest 任务（版本同步 + 增量构建 + index.d.ts 一致性守卫 + Rust 测试）
│   │   ├── Index.ets                  # HAR 入口
│   │   └── libs/                     # .so 产物（arm64-v8a / x86_64，gitignore，增量判断依据）
│   └── third_party/localsend/        # Git submodule（fork 定制分支 main，core 已合入 v1.18.2 及之后的上游修补；定制提交不推上游）
├── build-profile.json5               # 全局构建配置（含签名，gitignore）
└── oh-package.json5                  # 全局依赖
```

> 应用沙箱目录的唯一来源、尾斜杠约定与冷启动清理入口见
> [architecture/app-paths.md](architecture/app-paths.md)。

## 4. 核心模块

### 4.1 EntryAbility

`entry/src/main/ets/entryability/EntryAbility.ets`

- 处理系统分享 Intent（`ohos.want.action.sendData/sendMultipleData`）：未消费 pending 与本次新增合并去重后截断
  （文件/文件夹各 500 条，对齐 Share Kit 条目上限；文本 20 条、20 万字符上限。Share Kit 同时限制
  单次分享的数据描述总量不超过 200KB，实际设备可能在少于 500 条时因体积隐藏应用图标；系统分享面板
  的可选数量还受设备/选择器限制，模拟器上为 100。代码侧只在合并超过 500 时防御性截断并提示）
- 分享内容有效时置位一次性导航信号（`NAV_TARGET_SEND`）：主页面消费后收起弹层、清空子页面路由栈、
  切到发送页并回到顶部，与拖入落点一致；冷启动本就落在发送页，只有 Ability 仍存活的热启动需要该跳转
- 始终加载 `MainTabFloating` 页面
- 启动页使用简易启动页：`startWindowIcon` 取 `$media:start_window_icon`（512×512，透明背景），`startWindowBackground` 取 `$color:start_window_background`
  （与页面背景 `page_background` 同值：base `#F2F3F5` / dark `#121212`）；不配置增强启动页 `startWindow` profile
- `loadContent` 回调内最先设置窗口背景色（与 `page_background` 对齐），覆盖内容未绘制与页面转场期间状态栏/导航条避让区露出的底色
- 窗口内容加载完成后申请通知与蓝牙权限（经 `PermissionService` 串行排队；两个接口仅首次弹窗，已授权或用户已拒绝后静默返回，见 §4.11）；
  申请经隐私声明守卫：隐私托管场景下系统隐私弹窗优先级高于权限弹窗，未签署时订阅隐私弹框签署结果公共事件
  （`usual.event.PRIVACY_STATE_CHANGED`），待用户同意后再申请（见 §4.11）
- 临时目录清扫与 MaterialIcons 字体注册延后到内容加载完成后执行（让出主线程，不参与首屏渲染）
- 2in1 设备上约束窗口最小尺寸（480×640vp）
- 后台传输生命周期编排（详见 [architecture/background-transfer.md](architecture/background-transfer.md)）：
  - `onCreate` 初始化 `BackgroundTransferService`
  - `onBackground`：MTA 接收活跃（`isMtaReceivingActive()`）则跳过停止 MTA 接收，并启动后台传输任务（同步 `AppCore.setAppForeground(false)`）
  - `onForeground`：延迟 3 秒停止后台传输任务（期间重新退后台则取消停止并复用），
    停止保活任务，按主窗口焦点状态重算后台关注通知并恢复前台状态（`setAppForeground(true)`）
  - `onBackground`：启动后台传输任务后同步一次后台关注通知，补发前台期间已存在的待确认请求
  - `onDestroy` 兜底停止并撤回后台关注通知/角标
- 2in1 设备注册 `windowStageClose` 拦截（API 14+）：标题栏点 X 时同步判断聚合传输快照——无活跃传输返回 false 正常退出；有活跃传输同步返回
  true 阻止关闭，并异步弹出应用内二次确认（继续/退出），选"退出"主动终止应用（平台无主窗口隐藏能力，不接入状态栏托盘、也不最小化窗口）
- 2in1 设备注册主窗口 `windowStatusChange` 与 `windowEvent` 监听（API 11+）：把窗口最小化与焦点状态
  同步给后台关注层，用于主窗口最小化或被其他窗口遮挡、但 UIAbility 未必进入 `onBackground` 的场景下
  补发/撤回通知与角标；窗口恢复且获得焦点时撤回

### 4.2 AppService ★ 核心业务门面

`entry/src/main/ets/service/AppService.ets`

AppService 是业务层的门面（facade）：初始化编排、Rust 事件分发、服务器生命周期组合。VM/View 统一从门面导入，门面通过 re-export 暴露 Repository 函数。
业务逻辑按领域拆分到 `service/repository/`，各 Repository 职责、依赖关系、事件机制详见 [architecture/repositories.md](architecture/repositories.md)。

其中 `service/repository/MtaRepository.ets` 为应用级 MTA 运行时：持有仅用于发现的 `MtaBleClient` 实例与 MTA 接收服务单例，提供发现扫描、
接收服务启停、收发互斥、接收命令门面、对外身份刷新与接收自动确认判定注入，接收/扫描各入口受 MTA 总开关守卫（关闭时空操作）；
发现设备上线时同步已收藏互传设备的实时名称/品牌。发现/收发编排、自动确认与收藏、模拟品牌与文件保真等细节详见 [architecture/mta.md](architecture/mta.md)。

### 4.3 NativeBridge — NAPI 桥接

`entry/src/main/ets/service/NativeBridge.ets`

从 `handysend_core` HAR 导入 Rust NAPI 函数，封装为 `native*` 函数并做类型转换。HAR 接口参数为 JSON 字符串，NativeBridge 负责
`JSON.stringify` + 类型映射。完整函数清单及 Rust NAPI 层结构详见 [architecture/native-bridge.md](architecture/native-bridge.md)。

**事件订阅模型**：NativeBridge 提供类型化事件订阅 `onBridgeEvent(eventType, handler)` / `offBridgeEvent(eventType, handler)`，内部维护事件表；NAPI 回调收到
Rust 事件 JSON（`{"type":"...","payload":{...}}`，camelCase type）后解析并按 type 分发给订阅者。Repository 按类型订阅事件。一次性操作统一为 Promise 接口。

### 4.4 DialogService — 弹窗服务

`entry/src/main/ets/service/DialogService.ets`

统一管理自定义弹窗，使用 `@Builder` + `openCustomDialog`（ComponentContent + wrapBuilder）模式。

- **A/B 类弹窗**（标准确认/提示/输入）使用 DialogV2 系统预置组件，在各调用点组件内打开
- **C 类弹窗**由 DialogService 承载：`showPinDialog`（autoCancel:false 禁止点击外部关闭，DialogV2 无等价能力）；操作列表、通用重命名等弹窗由各调用点组件自行实现
- **轻提示**：`showCenterToast`（`showToast` + `Alignment.Center`）供非 UI 层告知一次即时结果，与弹窗复用同一份 UIContext

### 4.5 Logger — 统一日志模块

`entry/src/main/ets/utils/Logger.ets` + `entry/src/main/ets/common/LogDomains.ets` +
`entry/src/main/ets/common/LogLevels.ets` + `entry/src/main/ets/common/LogFormat.ets` +
`entry/src/main/ets/service/log/DiagnosticLogService.ets`

封装 hilog，提供双层输出（hilog 系统日志 + addLog 应用内日志），按业务域细分 domain，支持模块标签（label）与结构化上下文（LogContext）
。仅依赖 `@kit.PerformanceAnalysisKit`（hilog）和 `entry/BuildProfile`（编译时常量），addLog 回调通过运行时注入。

日志消息统一为 `[模块标签] [上下文] 内容`：模块标签由 `LoggerInstance` 集中前置，上下文由 `LogFormat` 的 `composeLogMessage` 拼接，调用点只保留正文；未传标签时退化为 `[上下文] 内容`。

| 导出函数 | 说明 |
|----------|------|
| `getLogger(domain, tag, label?)` | 创建 LoggerInstance（每个模块顶层调用一次，返回实例复用）；`label` 为模块级稳定短标签（如 `发送`），缺省时省略标签前缀 |
| `registerAddLog(fn)` | 注入 addLog 回调（运行时注入，避免编译期循环依赖） |
| `initLogger(persistedDebug?)` | 初始化日志级别：优先使用用户持久化选择；未保存过时 Debug 构建默认 DEBUG，Release 默认 INFO |
| `setDebugEnabled(on)` | 运行时切换 Debug 开关（内存 + hilog 级别）；持久化由诊断日志页负责 |
| `logger.log(level, msg, ctx?)` | 通用分级出口：按 `LogLevels` token 分发到对应 hilog 级别，未知 token 兜底 info |

**初始化链路**：`EntryAbility.onCreate()` → `startDiagnosticLogging(context)`（返回持久化详细日志选择）→
`registerAddLog(addLog)` → `initLogger(persistedDebug)`，在首帧前建立文件日志与 Logger；`initLogger()` 只生效一次，
Ability 重建不会重置 DEBUG 状态。

**业务域常量**（`LogDomains`）：

| 域 | 值 | 适用模块 |
|----|----|----------|
| GENERAL | 0x0000 | AppService、EntryAbility、EntryBackupAbility、DialogService、ReceiveHistoryService、NativeBridge、NativeTypes、EventBus、HttpLogsViewModel、PermissionService 等 |
| DISCOVERY | 0x0001 | DiscoveryRepository, DeviceRepository, MainTabViewModel |
| TRANSFER | 0x0002 | SendRepository, ReceiveRepository, ReceiveTargets,<br>ReceiveDirectory, SendViewModel, SendContent, WebShareRepository 等（完整清单见注 1） |
| NETWORK | 0x0003 | AppCore, NetworkSettingsSection |
| SERVER | 0x0004 | ServerRepository |
| SETTINGS | 0x0005 | SettingsRepository, PreferencesUtil, service/repository/FavoritesService, SettingsViewModel |
| MTA | 0x0006 | service/mta/*、MtaRepository |

> GENERAL 域另含 ImmersiveTitleBar、MainTabFloating、FileLocationUtil、FileTextUtil、UriPermission、CacheCleanupService。
>
> **注 1**：TRANSFER 域适用模块完整清单：SendRepository, ReceiveRepository,
> ReceiveTargets, ReceiveDirectory, SendViewModel, SendContent, WebShareRepository,
> ShareLinkViewModel, RustWeb（网页传输 Rust 日志归并）, ChecksumRepository, GallerySaveService,
> VideoThumbnailUtil, ImageThumbnailUtil, FileEntryThumb,
> service/transfer/*（会话引擎与协议适配器）, TransferCenterViewModel,
> SessionDetailViewModel, SessionDetailPage, BackgroundTransferService, BackgroundAttentionNotifier。

**消息格式**：`[模块] 内容`；带上下文为 `[模块] [sid=.. dir=..] 内容`；Rust 来源为 `[模块] Rust: 内容`。
模块标签集中前置，保证 `grep '\[模块\]'` 无歧义过滤；正文数据方括号（如 `[wlan0]`）保留不影响过滤。日志消息不得含换行符。

**规范约束**：全项目仅 Logger.ets 可直接 import hilog，其他文件必须通过 `getLogger()` 使用日志功能；禁止 `console.*` 输出。模块标签、TAG、域与级别规则的完整清单见 `docs/DEBUG_LOG_INVENTORY.md`。

**文件日志与诊断页**：日志以 `service/log/DiagnosticLogService.ets` 写入沙箱双通道文件——`events`（始终只写
info 及以上，绝不写 debug）与 `detail`（始终写 info 及以上，详细日志开启时额外写 debug），各保留 current/previous
两段并限制容量（events 512KB/detail 2MB）。`events` 作为关键日志兜底，debug 洪水不会挤掉它；页面固定读 `detail`，
因此关闭详细日志时仍有 info，打开后继续追加 debug，不会切换数据源或变空。
写入采用内存队列 + 批量 append，退后台、窗口销毁和正常退出时主动 flush；`EntryAbility.onCreate` 第一行初始化，
覆盖首帧前的启动链路。启动时 current 轮转为 previous；previous 不提供页面查看入口，只随 ZIP 导出。
`AppCore` 仅保留最近 500 条内存回退，文件不可用时仍能显示临时日志。
debug 写入受全局令牌桶限制（100 条/秒，突发 300 条），超限丢弃并在 detail 写入压制汇总，防止热点日志刷爆文件。

诊断日志页只读文件尾部，按偏移增量刷新并滚动跟随（上滑暂停时浮出「回到底部」主色胶囊控件）。
标题栏保留导出图标与溢出菜单；溢出菜单提供「日志设置」和「清空日志」。「日志设置」弹层内只有一个持久化
Toggle「记录详细日志」及说明，选择在重启后继续生效，可覆盖下次启动阶段的详细日志采集。
导出把 events/detail 的 current/previous 四份文件 + `metadata.json`/`README.txt` 用 zlib 打包为 ZIP，
Page 层仅调命令 + 按结果弹 Toast（严格 MVVM：VM 不碰 UIContext/fs/picker）。
同一打包流程也供反馈邮件使用：联系开发者弹窗勾选「附带诊断日志」后，ZIP 保留在 cacheDir，
随邮件扩展面板以只读 URI 授权附带；下一次打包时清理上一份。

### 4.6 GallerySaveService — 相册保存服务

`entry/src/main/ets/service/GallerySaveService.ets`

使用 `photoAccessHelper.MediaAssetChangeRequest`（API 12+）将媒体文件保存到系统相册。通过 SaveButton 安全控件获取临时授权，无需申请 `ohos.permission.WRITE_IMAGEVIDEO` 受限权限。

**相册保存流程**：

1. 接收会话成功终结 → 壳层 `MainTabFloating` 在「保存到相册」开启且会话声明 `canSaveToGallery` 时自动弹出保存弹窗
   （同一会话只提示一次；文本消息会话不提示）
2. 媒体来源优先取协议适配器的 `getGalleryMediaFiles`（MTA 接收与网页上传），适配器未提供该能力时回退到接收侧一次性媒体信号
   （`ReceiveRepository.finishReceiveSession` 写入的 `pendingRecvMediaFiles`）
3. 用户点击 SaveButton 授权后经 `GallerySaveService.saveMediaToGallery` 从 Download 最终位置读取媒体文件保存到相册
4. 保存结果回写接收历史（fd-direct 下无沙箱副本，文件即交付物、保留于 Download）：整会话自动保存按会话前缀标记
   （`updateGallerySavedStatus`）；任务详情文件清单与接收历史条目的单文件菜单保存按条目 id（`updateGallerySavedStatusById`）
   或文件路径（`updateGallerySavedStatusByPath`）精确标记，避免同会话中未保存的文件被误标
5. 单文件保存入口仅在**接收方向**、文件已成功落盘的图片 / 视频且非图库来源时提供；已保存过的条目保留该项但置灰为
   「已保存到相册」。点击保存项时与「打开所在位置」同口径探测源文件，文件缺失则提示「文件已被移动或删除」并中止。
   标记只表示曾经保存成功：应用未申请相册读取权限，无法检测用户随后是否从图库删除副本，源文件与相册副本相互独立

媒体库旧版标题校验拒绝标题中的点号等字符，而网页发送的 Android 截图文件名常带 `com.xxx.yyy`。此类文件改走
「按扩展名创建资产 + 引用原文件」：标题中的非法字符替换为下划线，文件本身不复制、不改名。

设置页微信赞赏码的 SaveButton 同样复用 `saveMediaToGallery`：点击授权后先把内置图片写入 cacheDir
再写库，结束后清理缓存副本。

### 4.7 BackgroundTransferService — 后台传输服务

`entry/src/main/ets/service/BackgroundTransferService.ets`

后台传输保护（手机/平板/PC 通用）：应用处于后台且存在活跃传输（LocalSend 发送/接收、MTA 发送/接收、Web 分享下载/上传）时申请独立的 `dataTransfer` 传输长时任务；
「允许后台接收」开启、通知权限已开启且网页服务或 LocalSend 服务器运行时，另申请独立的 5 分钟空闲保活长时任务，
两条任务各有通知、互不重置；通知权限未开启时设置项置灰，后台长时任务不申请。
数据源唯一为统一会话注册表的协议无关聚合快照（待确认不计入活跃），服务为模块级单例、由 EntryAbility 生命周期驱动。

启停驱动、终态处理、前台引导、删除通知取消等实现细节详见 [architecture/background-transfer.md](architecture/background-transfer.md)。

### 4.8 BackgroundAttentionNotifier — 后台关注通知层

`entry/src/main/ets/service/BackgroundAttentionNotifier.ets`

应用退到后台、PC 主窗口最小化或失去焦点（可能被其他窗口遮挡）时，把需要用户关注的事件收敛为**一条**可点击回到前台的系统通知
（独立通知 id，与实况进度通知区分）：只展示待确认请求（LocalSend / MTA 接收、Web 上传）。
网页访问/网页下载不进入该通知，只写诊断日志并续期网页服务的有界后台保活。
通知按统一注册表的待确认计数驱动发布/撤回，回到前台且窗口获得焦点、窗口恢复或相关会话结束即撤回；
单条待确认点击直达该请求详情，多条合并回到任务中心。
PC/2in1 上同时设置应用角标（`setBadgeNumber`，数量与通知同源），撤回时清空；
手机/平板只保留后台通知，不设置系统角标。

详见 [architecture/background-transfer.md](architecture/background-transfer.md) §2。

### 4.9 统一会话引擎 — TransferSessionRegistry / 协议适配器 / 三类注册表

`entry/src/main/ets/service/transfer/`

把六条传输路径（LocalSend 发送/接收、MTA 发送/接收、Web 分享下载/上传）的会话与待确认请求统一到**唯一的会话注册表（SSOT）**，协议差异下沉到**协议适配器**；
Web 下载以“下载批次”建模：单文件一批、多文件一个 zip 批，一个批次一个任务；网页访问不建任务。核心不变式：UI（任务、通用详情页）、后台长时任务与通知聚合、批量操作一律从注册表读取；
取消/确认/拒绝/重试动作按适配器能力声明分发；终态判定权归适配器，注册表负责终态之后的可见窗口、归档与回收；
接收类协议的文件清单在落盘完成后由适配器整体替换；LocalSend 发送的校验和准备阶段以专用准备进度字段与传输进度严格分离；
任务历史（`SessionHistoryStore`）独立持久化，与文件级接收历史相互独立。
强杀恢复：传输会话（接收/发送）在创建/文件完成时写应用沙箱草稿（`filesDir/session_drafts/`），
启动时按最终文件大小补写任务历史与接收历史；发送方向只补任务历史并标记中断；MTA 逐条目
提交后失败按已提交文件记录部分完成；接收临时区按协议分子目录。恢复只读，不自动续传
（详见 `architecture/session-engine.md` §5.1）。

详见 [architecture/session-engine.md](architecture/session-engine.md)。

### 4.10 动态照片传输

动态照片的字节格式、发送目标与相册保存见 [architecture/live-photo.md](architecture/live-photo.md)。
核心约束：MTA 发送按对端品牌自动生成单文件，双文件来源只发送静态主图；
LocalSend 与网页发送统一使用 Google 单文件；接收保存时重建为鸿蒙 `MOVING_PHOTO`；
两鸿蒙设备之间不使用 HandySend。

### 4.11 PermissionService — 运行时权限服务

`entry/src/main/ets/service/PermissionService.ets`

集中通知授权与蓝牙权限（`ohos.permission.ACCESS_BLUETOOTH`，user_grant，系统设置中归入「设备发现和连接」权限组）的查询、首次申请与权限引导，供启动流程与设置页共用：

- **查询**：`isNotificationPermissionGranted`（`isNotificationEnabledSync`）与
  `isBluetoothPermissionGranted`（`checkAccessTokenSync`）；设置页「通用」分组据此展示授权状态，便于定位「缺权限导致功能异常」
- **申请**：`requestNotificationPermission`（`requestEnableNotification`）与 `requestBluetoothPermission`（`requestPermissionsFromUser`）；两个接口仅首次调用弹窗，已授权或用户已拒绝后再次调用静默返回
- **引导**：`guideToNotificationSettings`（`openNotificationSettingsWithResult`，用户设置完成后才返回，便于调用方刷新状态；低版本回退
  `openNotificationSettings`）、`guideToBluetoothPermissionSetting`（`requestPermissionOnSetting`，仅受理用户已撤销的权限，用于被拒后重新开启）
  与 `guideToAppPermissionSettings`（`startAbility` 跳转系统设置的本应用详情页，已授予权限的撤销入口）
- **串行排队**：所有申请经模块内串行链排队，同一时刻只发起一个系统弹窗，避免启动阶段多个权限申请同时弹出互相冲突。
  MTA 启动时的蓝牙权限申请（`MtaBleCommon.ensureBluetoothPermission`）委托本服务，与启动流程共用同一串行链
- **隐私声明守卫** `isPrivacyAgreed`（`privacyManager.getAppPrivacyMgmtInfo` + `getAppPrivacyResult`）：上架时启用了应用市场隐私托管服务，
  首次启动由系统弹出标准化隐私弹窗，其优先级高于权限申请弹窗，未签署时系统直接丢弃权限申请（不弹窗也不补弹）。启动流程据此把权限申请
  推迟到用户同意之后（`EntryAbility` 订阅隐私弹框签署结果公共事件触发，`onDestroy` 退订，状态判断与事件两条路径以 `startupPermissionRequested`
  去重）。未接入托管服务时接口报错或 `type` 非 `FULL_MODE`，视为已签署，本地调试与未上架场景行为不变
- **接收服务补偿**：`onForeground` 的 `startMtaReceiveIfEnabled` 早于上述权限链路，隐私弹窗期间其蓝牙申请同样被丢弃，接收服务在
  「蓝牙权限被拒绝」分支停止；权限链路拿到蓝牙授权后补调一次 `startMtaReceiveIfEnabled`，保证首次启动即可拉起接收

### 4.11 演示模块（仅 `demo/virtual-devices` 分支）

`entry/src/main/ets/service/demo/` + `entry/src/main/ets/components/demo/`

仅存在于演示分支的虚拟设备与模拟传输模块：发送页注入九台虚拟设备，点击弹出场景菜单触发四类模拟场景
（收文件 / 收文本 / 发文件 / 发文本），会话经统一会话引擎登记，既有任务页、详情页、接收历史、
后台通知对模拟会话透明生效；任务中心与接收历史在冷启动即注入固定演示记录。
场景菜单内嵌语言切换组用于多语言截图切换，应用页面不引入任何演示可见元素。
注入点、适配器命令装饰、进度推进器与续期机制详见 [architecture/demo-module.md](architecture/demo-module.md)。

## 5. Rust NAPI 层

`handysend_core/rust/` 按业务域组织：桥接层（`bridge/`，纯逻辑，不依赖 runtime/NAPI，可脱离 napi feature 编译测试）、上游类型隔离（`bridge/adapter/`）、
NAPI 适配层（`napi/`，`napi` feature 门控）。核心设计：runtime 归 NAPI 层管理、事件走 mpsc channel（关键事件保证送达、高频进度事件可丢弃）、
adapter 以纯函数隔离上游类型、幂等且错误语义明确。

模块结构、架构关键决策、zip_stream 约束、事件系统、进度追踪、Web Share 架构、fd-direct 收发、设备发现详见 [architecture/native-bridge.md](architecture/native-bridge.md)。

## 6. 类型定义

应用层与 NAPI 层类型定义详见 [architecture/types.md](architecture/types.md)。

## 7. 测试体系

采用分层测试体系：

### 7.1 ArkTS 层

- **Instrument Test**：设备端测试，运行于真机/模拟器，统一承载 ArkTS 侧全部单元测试（纯逻辑函数、.so 调用、Repository 逻辑和事件解析）

运行命令与编写规范见 `docs/testing/instrument-test-guide.md`。

### 7.2 Rust 核心层

Rust 核心层采用三层测试架构，由 `napi` feature flag 控制编译范围：

| 层级 | 位置 | 运行命令 | 说明 |
|------|------|----------|------|
| 上游核心测试 | `third_party/localsend/` | `cargo test --target x86_64-unknown-linux-gnu -p localsend --features crypto,discovery,http,multicast` | 验证协议实现正确性 |
| OHRS 集成测试 | `handysend_core/tests/` | `cargo test --target x86_64-unknown-linux-gnu`（从 `tests/` 目录运行） | 验证桥接层事件管道与配置矩阵（见注 2） |
| 桥接层单元测试 | `handysend_core/rust/bridge/` | `cargo test --target x86_64-unknown-linux-gnu --no-default-features --lib` | 验证纯函数（清单见注 3） |

> **注 2**：事件管道（server_flow/client_flow/discovery_flow/mta_flow，event_tx/event_rx 直接消费）；
> 配置矩阵（config_matrix：HTTPS/PIN/校验和开关、多接收者、多文件、进度序列、协议安全边界）；
> 浏览器面（web：四态 caps、单页、待确认/拒绝/过期、能力令牌换取与 IP/UA 绑定、访问码门禁、token 并发、revision 刷新、Range 分片、上传落盘与大小 enforcement）；无 mock。
>
> **注 3**：纯函数覆盖：adapter 适配、engine 状态变更、identity 身份/安全/哈希、
> server/client/discovery 编排逻辑。

**Feature flag 机制**：

- `napi`（默认启用）：编译 NAPI 适配层（`napi/` 目录），依赖 `napi-ohos`，仅能在 OHOS 交叉编译目标上编译
- 关闭 `napi`（`--no-default-features`）时仅编译 `bridge/` 模块（纯逻辑，无 NAPI 依赖），可在 Linux native target 上运行 `cargo test`

**关键点**：`--target x86_64-unknown-linux-gnu` 覆盖父目录 `.cargo/config.toml` 中的 OHOS 交叉编译目标；单元测试需额外加 `--no-default-features --lib` 避免链接
OHOS NDK。测试体系以纯函数单元测试为主力（零网络零 runtime），集成测试覆盖事件管道与配置矩阵，含 NAPI 封装完整性 guard 与跨层事件契约校验。

可通过 hvigor 任务在 DevEco Studio 侧边工具面板执行，详见 `docs/BUILD.md`。

### 7.3 CI/CD

Rust 桥接层测试（单元 + 集成）与 ArkTS 静态检查（codelinter）已接入 GitCode AtomGit Action 与 GitHub Actions 自动化流水线（ci.yml），push/PR 时自动执行 NAPI 封装完整性校验、
格式检查、Clippy、单元测试、集成测试（上游测试由上游仓库自行维护，不在 CI 中运行）。设备端 Instrument Test 暂未接入（需自托管 Runner）。详见 `docs/CI_CD.md`。

### 7.4 NAPI 封装完整性守卫 + 跨层事件契约

实现为 Rust 集成测试（`handysend_core/tests/src/integration/napi_guard.rs`，跨平台，`cargo test` 直接执行），含两个校验：

1. **NAPI 封装完整性**：从 `index.d.ts`（NAPI 构建产物，由 Rust `#[napi]` 生成）提取所有导出函数名，与 `NativeBridge.ets` 的 `import { ... } from 'handysend_core'` 块做差集。差集非空则报错。
2. **跨层事件契约**：解析 `model/NativeTypes.ets::parseNativeEvent` 各 case 分支读取的 payload 字段，与 Rust `BridgeEvent` 序列化契约表（见
   `bridge/event.rs::test_all_event_variants_payload_contract`，同表双端校验）比对。任一端改动事件 tag/字段名（未同步对端）即报错。

**原则**：NAPI 层只导出 ArkTS 实际使用的函数，不存在"导出了但故意不封装"的情形。若某个 NAPI 函数 ArkTS 不需要，应删除该 `#[napi]` 导出（而非豁免）。

触发时机：CI `cargo test` + lefthook pre-commit 钩子（`handysend_core/rust/napi/**` / `NativeBridge.ets` / `model/NativeTypes.ets` / guard 测试本身变更时）。

新增 NAPI 函数时：在 `NativeBridge.ets` 添加封装；若 ArkTS 不需要，则不添加 `#[napi]` 导出。改动 `BridgeEvent` 或 `parseNativeEvent` 事件字段时：两端同步修改（契约测试会拦截单向改动）。

## 8. UI 架构

### 8.1 页面路由

应用内导航采用组件导航（官方 UI 设计套件组件 HdsNavigation + NavPathStack + HdsNavDestination，官方推荐）：

- `MainTabFloating` 为唯一 `@Entry` 页面，同时作为导航根容器（`HdsNavigation`）承载 NavPathStack（现有 Tabs/侧边栏内容作为首页栏），并装配主页面标题栏
- 子页面为 `@ComponentV2` + `HdsNavDestination` 内容页，注册于系统路由表 `entry/src/main/resources/base/profile/router_map.json`（`buildFunction` 注册方式不变）
- 跳转：`pathStack.pushPathByName(路由名, params)`；返回：子页经 `HdsNavDestination().onReady` 获取 `pathStack` 后 `pop()`

| 页面 | 用途 |
|------|------|
| `MainTabFloating` | 主页（三个稳定一级区域：发送 / 任务 / 设置）+ 导航根容器 + 主页面标题栏 |
| `SessionDetailPage` | 唯一通用会话详情页：协议差异仅经适配器描述符、能力声明与可选插槽表达（详见下方说明） |
| `ShareLinkPage` | 网页传输：总开关启停、二维码/访问码/手动地址、允许上传与上传免确认 |
| `PortalPage` | 远程传输站点导航：内置与自定义站点的增删改、恢复默认与首次风险声明（详见 [architecture/portal-sites.md](architecture/portal-sites.md)） |
| `DeviceDetailsPage` | 设备详情 |
| `ReceiveHistoryPage` | 文件级接收历史（入口移入任务标题栏「更多」菜单） |
| `VerifyPage` / `TroubleshootPage` | 验证/常见问题 |
| `HttpLogsPage` | 诊断日志页（实时浏览与导出） |

**沉浸式标题栏与安全区扩展**（全应用统一顶部表现）：

- 标题栏配置统一由 `common/ImmersiveTitleBar.ets` 的 `buildImmersiveTitleBar()` 产出（标题文案 + 可选结束端菜单 + 可选形态覆盖项），页面不得内联模糊/层叠/滚动参数；主页面与全部路由子页面共用同一份配置
- 标题栏采用小标题模式（`HdsNavigationTitleMode.MINI` / `HdsNavDestinationTitleMode.MINI`），层叠于内容之上，
  并把标题栏设为组件级安全区（`enableComponentSafeArea`），使内容区自动按实际标题栏高度避让而无需预置高度常量
- 宽屏主界面是唯一例外：其按形态覆盖安全区开关、起始端内边距与滚动背板模糊半径（`scrollBlurRadius: 0`，
  压抑宽屏滚动背板；见 [8.2](#82-主页面结构)），子页面与窄屏不下发覆盖项、沿用上述默认配置
- 背景为**沉浸式渐变模糊**：`scrollEffectOpts` 配置 `enableScrollEffect` + `ScrollEffectType.IMMERSIVE_GRADIENT_BLUR` + 起止偏移
  （`blurEffectiveStartOffset` 0 → `blurEffectiveEndOffset` 56vp）+ `blurStrategy: BlurStrategy.ENABLE`；起始态不显背板，
  滚动到结束偏移时达到最终强度。模糊生效策略强制使能：自适应策略仅在最高（精美）档位使模糊生效，
  非最高档位下模糊不生效，强制使能保证各档位下均为半透明模糊
- **内容区样式两态同值、终点态背板沿用组件默认**：两态 `contentStyle` 取同一份——标题色取页面主/次文字色、
  菜单与返回按钮背板取卡片背景色、图标取页面主文字色，避免滚动时标题在"文字色 ↔ 反差色"间突变、图标与背板同色不可辨；
  滚动终点态**不配置** `backgroundStyle`，背板沿用组件默认值（`sys.color.comp_background_gray`）——系统在快速滚动时
  会暂停背板模糊的采样与渲染，该默认背板承担此时的遮挡兜底，避免背后内容清晰透出；宽屏形态为例外（见上条，
  显式透明背板 + 模糊半径 0）
- **通透悬浮观感来自系统沉浸光感材质**：标题栏样式配置 `systemMaterialEffect`（`materialType` 取 `ADAPTIVE`，仅组件级开启，不改变应用内其他组件外观），
  材质作用于标题栏的按钮/交互区域，与作用于背板的滚动模糊互补共存；`materialLevel` 先经设备材质能力探测决定，能力缺失或探测失败时降级为默认档位并记 warn
- **菜单图标以资源引用传入、使用组件默认档位**：图形修饰对象自带固定字号会掩盖档位设置（放到最大档位也毫无变化）；最大档位会使无背板约束的主页面按钮过大
- **内容穿透依赖逐层关闭裁剪**：滚动容器、页签容器与其内容容器（后两者 `clip` 默认为真）均须不裁剪，
  列表类还需配合预加载数量（第二参为真）使滚出视口的条目仍参与绘制；否则内容无法进入标题栏区域、背板下无内容可透出
- 滚动驱动来自 `bindToScrollable([当前滚动控制器])`：主页面逐页签绑定当前页签的真实控制器（嵌套底部页签时必须逐页签绑定，否则滚动模糊丢失），子页面绑定自身滚动容器
- 运行环境能力判定（`canIUse`）缺失时关闭滚动动态过渡，标题栏取起始样式；材质档位探测以同一能力判定为前提，探测失败时降级为默认档位

安全区扩展只作用于配置它的当前组件、不会向父/子组件传递，且仅当组件边界与避让区重合时生效，因此按「内容根节点 → 各直接中间节点 → 滚动容器
→ 内容」**逐层**配置 `expandSafeArea([SafeAreaType.SYSTEM], [TOP, BOTTOM])`（滚动容器内的延伸若不逐层补齐，滚动后会失效）。各载体链路：

| 载体 | 层级链 |
|------|--------|
| 主页 | `HdsNavigation` → `Stack` → `Column` → `HdsTabs` → `TabContent` → `Row` → 内容组件内部链 |
| 发送页 | 根 `Stack` → `Scroll` |
| 设置页 | 根 `Scroll` |
| 任务 | 内容根 `Column` → 列表容器 → `List` |
| 子页面 | `HdsNavDestination` → 各中间容器 → 滚动容器 |

顶部模糊载体与内容避让均由标题栏承担，底部避让沿用既有做法（内容区底部预留/偏移、`List.contentEndOffset`），全面屏手势导航下页面背景延伸至屏幕边缘、无白色条带。

**任务页行为细节**：

- 主入口壳层 `MainTabFloating` 持有内容视图模型与滚动控制器并下传内容组件，同时承载标题栏与入口；内容组件为纯内容，自行启停视图模型的职责归壳层
- 合并列表的构成：进行中 / 待确认 / 终态可见窗口 / 持久化历史，按会话时间倒序、按会话标识去重；行序列为「条目 / 空态」，不含标题行
- 行序列构建流水线中的合并去重与可解析性校验以**标识集合**承载已出现项与基准标识：逐行线性回扫的开销随时长成平方，而历史条目数可接近保留上限、且列表在传输中被进度事件高频刷新
- **历史行按内容版本号复用**：任务历史内容版本号（`getHistoryRevision`，进程内信号，归档 / 清除 / 删除 / 读取时清洗回写时自增）
  未变即复用已构建的历史行与历史标识；行序列构建流水线全程不修改入参（合并 / 去重 / 排序 / 校验均产出新数组），故复用安全
- 会话条目固定三行：方向文案（发送 / 来自 / Web 下载）、设备昵称 + 来源协议徽标（进行中与终态时行末展示状态徽标）、
  时间（精确到秒）+ 文件数量；非终态且总量达大文件阈值时追加风险提示行；进行中且具备字节进度时追加独立进度行，终态仅展示结果徽标不展示进度，无字节进度的会话不渲染误导性 0%
- 条目状态与进度直接绑定统一会话对象的 `@Trace` 字段（行模型只保留时间戳/方向/来源/昵称/文件数量等稳定展示值），与会话详情页同源同口径；历史条目行无实时对象，以终态快照展示
- 行序列构建后执行可解析性校验（「条目必须可进入」硬性不变式）：不能解析为「实时会话或历史记录」的条目从序列中剔除并留痕，
  保证列表中每一条目都可进入详情（详见 [architecture/session-engine.md](architecture/session-engine.md) §3）
- 「任务」页签使用本地双向箭头图标（`ic_tab_transfer`）
- 标题与入口由标题栏承载：「文件接收历史」与「清空任务历史」由标题栏自动生成的「更多」菜单收纳（直接显示项数上限为「期望直接显示项数
  + 1」，为自动生成的「更多」入口预留槽位）；「清空任务历史」常显，无可清除内容（持久化历史 + 已终态可见会话）时置灰不可用
- 「清空任务历史」为不可逆操作，点击后先弹出共享二次确认弹窗（DialogV2 `AlertDialogV2`，取消 / 确定两键，取消不产生任何效果），确认后
  同时清空持久化历史、已终态可见会话条目与收发文本目录（`filesDir/text_send/` 与 `filesDir/text_recv/`）
- 列表支持**长按或鼠标右键进入多选**：长按行进入多选，可勾选行同时选中自身，PC/2in1 上鼠标右键点击与长按等价；
  多选时标题栏标题切换为「未选择 / 已选择 n 项」，左侧显示返回按钮、结束端菜单切换为「全选」
  （可勾选行全部勾选后改为「取消全选」）与「删除」（文字型胶囊，删除不带数量，未勾选时置灰）；
  标题栏返回按钮与系统返回均作为「取消」退出多选
  （PC/2in1 无系统返回，经标题栏返回按钮退出）；多选模式下行内动作按钮不渲染、点击切换勾选、
  长按与右键不再重复响应，条目身份不变故点击不再进入详情
- **可勾选范围与「清空任务历史」同一口径**：`viewmodel/TransferCenterViewModel.rowDeletable` 判定——
  持久化历史行与已终态可见会话行可勾选，进行中与待确认会话不可勾选（这两类会话对应动作是取消 / 拒绝，
  「删除」对其无意义）
- **不可勾选行同样参与多选**：多选模式下所有行一致渲染复选框（不可勾选者置灰）以保持行形态统一；
  长按或右键不可勾选行也进入多选（仅不勾选自身），用户可借此进入多选后再勾选同列表中其他可删除的行；
  点击不可勾选行给出明确提示（`transfer_center_select_not_deletable`）而非静默无响应。全选只覆盖可勾选行
- 勾选状态由视图模型以**会话标识集合**独立持有（`selectedIds`），不挂在行模型上：行模型在每次数据变更时整体重建，
  以标识为键可跨「实时条目 ↔ 持久化历史」来源切换保持稳定；每次刷新末尾剔除已不可勾选的勾选，
  仅在列表整体清空时退出多选（仅剩不可勾选行时保留，用户仍可操作其余行）
- 批量删除走 `TransferSessionRegistry.removeEntriesByIds`（与全量清除同一领域语义）：移除持久化历史条目 +
  移除已终态可见会话条目，一次变更通知内发布；删除后退出多选。二级确认弹窗本体在壳层
  `pages/MainTabFloating.ets` 内以 `@Builder` 方法实现，
  说明文案由 `views/transfer/ClearHistoryConfirmDialog.ets` 的 `buildDeleteSelectedMessage` 统一构造
- **删除任务历史时连带清理应用自建文件**（全量与多选同一语义）：删除记录的同时删除这些记录对应的
  应用自建文件——收发文本落盘副本（`filesDir/text_send/` 与 `filesDir/text_recv/`），其唯一用途是详情页预览文本内容，
  记录一旦删除即失去全部引用，故无条件清理、无需用户决策。清理判据以
  **路径前缀**（`SessionHistory.isSelfBuiltFilePath`，覆盖发送与接收文本目录）而非传输方向为准——方向不可靠：
  接收方向的普通文件落用户设置的接收目录（默认 `Download/<包名>/`），而发送方向既可能是自建文本，
  也可能是 picker 选中的用户原始文件。
  该判据天然排除两类不可删文件：**picker 原始文件**（用户数据，删除即数据丢失）与
  **接收目录落盘文件**（其删除权归文件接收历史页，
  见 [ReceiveHistoryPage 行为细节](#receivehistorypage-行为细节)——
  同一批接收文件在任务页是会话级记录、在接收历史页是文件级记录，两页都删会互相留失效引用）。
  弹窗文案不提及该清理：该文件对用户不可感知，属实现细节而非需用户知晓或决策的事项
- 上述文件清理由 `SessionHistoryStore.removeSelfBuiltFilesOf` 统一承担（`clearSessionHistory` 与
  `removeSessionHistoryByIds` 共用），实际删除经 `SendRepository.removeSendTextFiles`，
  完成后发布变更总线通知驱动发送暂存列表自检；路径前缀与目录来源共用 `sendTextDir` 与 `recvTextDir`，避免口径分叉
- 任务标题栏菜单（含多选菜单）与「本机信息」半模态参数由 `views/transfer/TransferCenterTitleActions.ets` 统一提供，
  主入口直接使用；二次确认弹窗的说明文案由 `views/transfer/ClearHistoryConfirmDialog.ets` 统一提供，
  弹窗本体以主入口组件内的 `@Builder` 方法实现（DialogV2 需绑定组件实例），避免文案漂移
- 清空任务历史后由领域动作层发布变更总线通知，列表与入口置灰状态随通知自动重算

**SessionDetailPage 行为细节**：

- 内容结构：方向说明（与分区标题同风格）→ 独立设备卡（位于文件区块上方，单层卡片容器内直接排布对端信息，不套内层色块）→ 平铺总进度与速度（位于文件区块上方，
  历史条目无实时进度时不渲染、无卡片背景）→ 三区块结构——「文件」区块（分区标题 + 文件清单卡片〔条目直排于卡片内、相邻条目以分隔线区隔；
  条目首行最小行高 48vp，缩略图、文件名（最多两行，超出按系统能力选择行中/行尾省略）与大小/状态列垂直居中，
  进度条通栏位于其下；校验和不固定展示，文件有校验和时经条目菜单「校验和」弹出完整值，
  文件名被两行省略时经条目菜单「完整文件名」弹出完整值；
  文本消息会话为文本预览卡片，不展示文件清单与字节进度〕）；
  「详情」区块（分区标题「传输详情」+ 完整信息卡片〔总大小/任务耗时/传输耗时/平均与峰值速度 + 结果与错误（同一卡片内，不单列分区） /
  本机与标识〕）；「时间线」区块（分区标题 + 时间线卡片），下接悬浮底部操作区；进度行（速度 / 剩余时间）与总体百分比同侧靠右对齐；时间点信息统一由时间线承载，详情区块不重复展示
- 设备卡展示对端设备信息（来源/发送方式徽标、型号徽标，缺失项降级省略）；设备图标按来源解析（MTA 来源用品牌图标、其余用设备类型图标，与发送页设备列表同源，进行中与结束后一致）
  ；对端标识（LocalSend 指纹，或 MTA 对端的 BLE 设备地址）默认中间缩略（保留首尾字符），标签随来源中性化，点击后弹出完整内容（弹窗文本可长按自由选择复制，单行居中、多行左对齐）
- 完整信息按「实时会话」与「历史条目」统一取数（`SessionDetailViewModel.meta`）：对端设备信息、逐文件清单、耗时、平均/峰值速度、错误信息与错误码、完整时间线、本机设备与标识；
  缺省字段以统一占位降级。**信息行统一为单行缩略**（宽度不足时按中间省略，不再多行完整展开），点击弹出完整值弹窗（弹窗文本可自由选择复制、单行居中多行左对齐），
  复制为长按整行（复制完整值并给出成功/失败提示，不附加来源标注）；本机与标识区块的两栏来源不同——「协议会话 ID」取自会话承载的协议层标识
  （协议无此概念或尚未回填时为空，展示统一占位），「会话标识」取自应用内统一会话标识（条目身份、详情取数依据）。耗时与平均速度的实时/归档双口径取数规则见
  [architecture/session-engine.md](architecture/session-engine.md) §4
- 详情信息以 `@ObservedV2` 类承载可变字段（`@Trace`）并在刷新时**原地更新同一实例**，展示子组件直接读取该实例字段；刷新由进度变更通知驱动，
  实时平均速度按 1 秒显示节流；详情页打开且会话未终结时另按 1 秒走时刷新任务/传输耗时（只重算墙钟相关展示值）
- 文件区块按**统一预览规则**渲染，依赖「文件数量 + 文本类判定」（`isTextFile` 为唯一判定来源）与「可预览来源」守卫（守卫语义见
  [architecture/session-engine.md](architecture/session-engine.md) §4）：会话**仅一个文本类文件且为手动输入的文本消息**时**内联预览**
  （文本卡片可滚动；发送方向标题为「发送给 X 的文本」、接收方向为「来自 X 的文本」；文件选择器选中的 `.txt` 等文本文件按普通文件清单展示，可点击预览，
  不再显示为文本消息）；会话**有多个文件**时展示文件清单；无文本类文件时仅清单。内容一律按**逐文件路径按需读取**（文本消息的内联内容于数据变更时读取一次并缓存，
  渲染期不读盘；点击预览为按需读取），读取失败或文件不存在时明确提示「内容不可用」，不空白无响应。会话被回收后的历史态依据归档的文本消息标记执行**同一套规则**，
  旧历史条目无该标记时按应用私有文本目录路径兜底，不再出现"预览退化成无意义的 `.txt` 条目"。
  文本预览（多文件点击预览弹窗与内联预览）支持长按自由选择复制；弹窗文本按单行居中、多行左对齐排版（与协议会话 ID 弹窗同口径）
- 文件清单条目左侧展示类型图标（与发送页暂存列表、接收历史同源）；可解码格式的图片条目在滚入可视区后自行 open 句柄并用 ImageSource 按展示尺寸解码成
  PixelMap（首屏后 12 行按 90 ms 错峰预加载），视频异步生成缩略图；系统不支持的图片格式、非图片条目直接回退类型图标，
  解码失败或条目不可读时安静回退并在再次可见时重试；
  不落盘缩略图缓存，渲染期不读盘（详见 [architecture/user-file-access.md](architecture/user-file-access.md)）
- LocalSend 文件夹收发：发送页空态为三列两行六个入口（含直接定位 Download 的“下载”），
  添加文件气泡为两列三行；暂存汇总在有文件夹时显示“N 个文件夹，M 个文件，大小”。
  发送侧按目录递归扫描、聚合为一个暂存条目，`fileName` 携带
  `<根目录名>/<相对路径>`，文档 Picker 与文件夹条目走 `fd = -1` 路径模式；接收侧
  按相对路径落盘（逐段净化、接收根目录与目标已有文件/目录同名时整体改名、
  目录内文件去重，收发上限 2000）。任务详情的文件夹按根
  各一行，与普通文件行同构并共用展开菜单；混合批次再逐条列出独立文件。
  文件夹与 >100 文件批次的任务历史只存摘要（>100 文件的普通批次在任务详情无文件行可展示时，
  文件区块显示含文件总数的说明行，有失败文件时附「查看失败文件」入口，不留空白卡片），接收历史每个根一条、独立文件逐条；详见
  [architecture/user-file-access.md](architecture/user-file-access.md) §2.2/§2.3
- 点击任一条目弹出**统一操作菜单**（不再按文件类型隐式绑定点击行为，菜单项与可用性判定见
  [architecture/session-engine.md](architecture/session-engine.md) §9）：「预览全文」/「复制」/「打开所在位置」/「用其他应用打开」/「保存到相册」/「校验和」/「完整文件名」
  （复制不受预览阈值限制，超读取上限截断并明确提示；校验和仅在文件确有值时展示，点击弹出完整值弹窗；
  完整文件名由详情页追加，仅在文件名确实被两行省略时展示，点击可看全（弹窗内可长按选择复制）；条目点击始终只弹菜单，文件名区域不另行绑定点击），
  各项可用性按「类型 + 定位 + 来源 + 大小」判定（图库来源与应用私有文本条目仅「打开所在位置」置灰，「用其他应用打开」走应用文件分享机制保留；
  「保存到相册」仅接收方向已落盘的图片 / 视频且非图库来源时展示，已保存过的条目置灰为「已保存到相册」）；待确认且达到大文件阈值的会话在设备卡下方展示风险提示行（纯展示，不拦截确认）
- 文本预览阈值（`utils/FilePreviewPolicy`，128KB、回退 64KB）同时作为判定与读取上限（同源细节见
  [architecture/session-engine.md](architecture/session-engine.md) §9）：超阈值的文本类条目截断预览前 128KB 并挂截断说明（读取量与渲染量均不超过阈值），
  菜单与内联预览形态下均展示截断说明，并保留复制出口；「打开所在位置」与「用其他应用打开」对非沙箱文件保留（应用私有文本两项置灰）；大小不可得按可预览处理，不因缺信息而误禁
- 同一时刻只呈现一组底部动作：待确认文件会话为「拒绝 + 确认」，待确认文本消息会话为「关闭 + 复制」，进行中为单键「取消传输」；
  终态不渲染操作区（返回由系统手势与标题栏承担）；指纹验证经标题栏菜单次级入口。标题栏不设整会话保存入口：由设置项统一控制，开启时接收完成且存在可
  保存媒体即自动弹出保存提示（候选媒体覆盖各协议路径：适配器可保存媒体能力优先，未实现该能力的协议回退到接收侧媒体信号，归属判定按协议层会话标识比对）；
  单个接收媒体文件的保存入口位于文件清单条目的操作菜单，已保存过的条目置灰
- 安全区按「子页面容器 → 各中间容器 → 滚动容器」逐层扩展（`expandSafeArea`，顶部 + 底部），`page_background` 延伸至屏幕最底；底部操作区以 `Stack`
  透明悬浮于内容之上（按钮直接浮在内容上方、无渐隐遮罩，内容自操作区背后滚过），滚动内容列底部预留下方间距，全面屏手势导航下无白色小条、末张卡片完整可见、按钮不被系统导航条遮挡
- 返回不取消会话
- 会话在终态可见窗口结束后被回收时，优先退化为该会话的历史只读摘要；历史也不可得（如用户清空历史）
  时保留最后一次快照用于展示，但置位「实时会话已释放」使全部动作可用性为否（不再出现可点但无响应的动作按钮）
- 按持久化历史条目标识进入时，逐文件清单、完整时间线与上述完整信息同样可读（不可得项按约定降级）

**ReceiveHistoryPage 行为细节**：

- 列表行展示要素（自上而下）：文件名（最多两行，超出按系统能力选择行中/行尾省略；文本消息条目不展示沙箱文件名，首行改用「文本」标签）
  → **文本类条目内容缩略预览**（内容可读时渲染；行内只展示两行，读取上限 4KB、参与排版的字符数上限 512）
  → 发送者与大小 → 时间；左侧为类型图标区（图片/视频缩略图就绪时优先，缺失回退类型图标）
- 缩略预览覆盖**全部文本类条目**（文本消息与用户经文件选择器选中的 `.txt`/`.md` 等一视同仁），内容为按需读取该文件所得：列表行出现时（`onAppear`）触发懒加载，
  读取走异步 I/O、不阻塞列表滚动，渲染期不读盘；行内只展示两行，故仅读取文件头部（`RECEIVE_HISTORY_PREVIEW_READ_MAX_BYTES` = 4KB）并截取前
  512 字符参与排版（`RECEIVE_HISTORY_PREVIEW_MAX_CHARS`），避免多个超大文本文件在滚动时反复付出读取与长文本排版开销；文本类判定经
  `utils/MimeUtils.isTextFile` 唯一来源；预览行最多两行、超出省略，路径为空、非文本类、文件缺失或读取失败时**不渲染该行**且不报错
- 预览与条目操作口径与会话详情页**完全一致**，共用同一套公共能力（组件/工具清单见
  [architecture/session-engine.md](architecture/session-engine.md) §9）；调整这些公共实现即两页同步生效
- 条目操作菜单：公共项为「预览全文 / 打开所在位置 / 用其他应用打开 / 保存到相册」（可用性同详情页条目，应用私有文本仅「打开所在位置」置灰；
  保存到相册仅图片 / 视频且非图库来源时展示，已保存过的条目置灰为「已保存到相册」），其后追加本页专有项「复制」（读取文件本身全文，超读取上限截断并明确提示截断）与
  「删除记录」（保留既有确认流程；单条文本消息记录的确认改用不带文件名的通用文案）；
  「打开所在位置」的可用性**只依据路径非空**（接收目录落盘文件不再因其来源被禁用），
  点击时先确认文件未缺失，文件缺失则提示且不打开目录
- 条目级可得性口径（`viewmodel/ReceiveHistoryItemViewModel`）：`canViewFullText` = 文本类且路径非空且未超预览阈值；`canCopyText` = 文本类且路径非空；
  `isPreviewOverLimit` = 文本类且路径非空且超预览阈值；`canOpenContainingFolder` = 路径非空；`isSandboxText` = 路径位于收发文本目录内；
  `savedToGallery` = 接收历史中记录的相册保存标记（同一路径取时间最新的一条；只表示曾经保存成功，不检测相册副本是否仍存在）；
  `previewText` = 列表行缩略预览片段（按需异步读取前 4KB 并截取前 512 字符；未读取/不可用为空串；查看全文与复制另行按需读取，不受该片段限制）
- 文本消息完整内容弹窗（点击文本类条目或选择菜单「预览全文」打开）：内容超出可视高度时在弹窗内滚动阅读、支持长按自由选择复制，
  文本按单行居中、多行左对齐排版（与协议会话 ID 弹窗同口径）；保留弹窗内「复制」按钮与内容不可用提示；**超过预览阈值时截断预览前 128KB 并挂截断说明**
- 列表支持**长按进入多选批量删除**：长按条目进入多选并选中该行，标题栏标题切换为「未选择 / 已选择 n 项」，
  结束端菜单切换为「全选」（全部勾选后改为「取消全选」）与「删除」（文字型胶囊，删除不带数量，未勾选时置灰），
  返回操作作为「取消」退出多选；
  PC/2in1 上鼠标右键条目打开行内「更多」菜单
  （多选模式下不响应），与条目右侧下拉入口共用同一份菜单；多选模式下
  条目右侧「更多」菜单不渲染、点击切换勾选、长按与右键不再重复响应，点击态反馈在多选模式下始终启用
- 勾选状态挂在条目上（`viewmodel/ReceiveHistoryItemViewModel.selected`，`@Trace`）；列表重建时按 id 从旧条目回填，
  多选过程中刷新不会清空已勾选项；记录被清空后自动退出多选
- 批量删除经 `ReceiveHistoryService.removeEntries`（按 id 集合移除，含可选的磁盘文件删除），
  确认弹窗沿用单条删除的 `CustomContentDialogV2` + 自绘正文与勾选项：系统确认弹窗的正文短文本
  固定居中且无对齐参数，故正文用单段左对齐 `Text` 强制靠左；正文以「此操作不可撤销」提示开头，
  保留「同时删除文件」勾选项，仅消息文案由「将删除：文件名」改为按勾选条数计数
- 历史写入统一走 `ReceiveHistoryService.addEntries`（可传一条或多条）：一次传输的多个文件构建完全部条目后**一次性落盘**，
  避免逐条写入导致「全量序列化次数 = 文件数」；超出 `RECEIVE_HISTORY_CAPACITY` 时按 FIFO 丢弃最旧条目并留痕
- 接收历史只存路径与元数据，不持久化正文；`ReceiveHistoryEntry.textContent` 是旧版本的兼容字段，
  读取时检测到即剥离并全量回写一次，当前不再写入（预览/全文一律按 `path` 读取文件本身）
- 列表重建时勾选状态按 id 映射（`Map`）从旧条目回填，不做逐条线性查找

### 8.2 主页面结构

三大主页面顶部统一显示标题栏（标题随页签切换，层叠于内容之上；毛玻璃随内容滚动渐显），页内不再重复标题与页面级入口；
主入口持有三个页签的真实滚动控制器、发送页视图模型与任务视图模型，经参数下传给内容组件。

主页面首帧只构建壳层（导航 + 标题栏 + 空页签容器）：`aboutToAppear` 仅做形态相关的轻量同步（偏好读取、深链消费），
三个页签的重量级内容与 `initAppService`、接收服务器启动、视图模型订阅、页签滚动绑定，经 `onPageShow` 首次触发的一次性守卫延后到首帧之后执行。

主页面按窗口形态选择首页栏内容，页面根容器与三个页签的内容组件树共用：

```
MainTabFloating（@Entry，页面根容器为 HdsNavigation，仅首页栏内容随窗口形态分支）
└── HdsNavigation（页面根容器，沉浸式标题栏 + NavPathStack）
    └── 首页栏内容区（按窗口形态二选一）
        ├── 宽屏形态（lg/xl 且非平板竖屏、侧边栏菜单能力可用）
        │   └── Row 两段式布局
        │       ├── 左：宽侧边栏列（固定 240vp，不折叠不拖拽调宽；底色延伸至顶部高度带与底部系统栏）
        │       │   └── WidescreenSideBar（品牌区自顶部高度带起排布）
        │       │       ├── 顶部区：应用图标 + 应用名（随系统语言，高 56vp）
        │       │       └── HdsSideMenu：发送 / 任务 / 设置三项一级导航（任务项带数字角标）
        │       └── 右：内容区列（自带等于标题栏高度的顶部避让）
        │           └── HdsTabs（隐藏页签栏：barHeight 0、不可滑动切换）承载三个 TabContent
        └── 其余形态（手机 / 平板竖屏 / 侧边栏菜单能力缺失）
            └── HdsTabs（底部浮动页签栏）承载三个 TabContent
```

三个 TabContent（宽窄两形态共用）：

```
├── SendContent (装配发送页三区；根 Stack 承载收藏设备半模态面板 bindSheet)
│   ├── SendContentZone  内容区（六个类型入口磁贴 + 暂存列表，列表最多 4 行、超出滚动）
│   └── SendTargetZone   目标区（来源注册表驱动：来源标签/设备网格/收藏/刷新/空态）
│       └── SendMethodZone 方式区（网页、远程传输图标入口 + 其它方式菜单）
├── TransferCenterContent (任务：合并会话列表〔进行中/待确认/终态可见窗口/历史，时间倒序，按会话标识去重〕 + 待确认交互 + 空态)
└── SettingsContent (按设置分组注册表装配 views/settings/ 各分区)
```

导航容器（`HdsNavigation`）在两种形态下均为页面根容器，窗口形态只切换其首页栏内容：宽屏下首页栏为「左宽侧边栏 + 右页签内容」的两段式
`Row`。宽屏下标题栏不再对内容区做自动避让（`enableComponentSafeArea` 关闭）、并以 `scrollBlurRadius: 0` 压抑滚动背板（宽屏不显模糊背板），
改由右侧内容区列自行预留等于标题栏高度的顶部避让；标题栏左侧侧边栏列自顶部高度带起排布，
其品牌区（应用图标 + 应用名）与内容区标题栏同处一个高度带且互不重叠。标题栏的标题与菜单均须恒定下发：
组件按字段合并配置、省略字段会沿用上一次的值，故宽屏形态以空标题显式表示「不显示页签名」（页签识别由侧边栏选中高亮项承担）；若改用省略字段表示，
平板由竖屏转为横屏时页签名会被带进宽屏形态并压在侧边栏区域上方。由此宽屏
下推入的子页面（`HdsNavDestination`）可正常渲染并全屏覆盖首页栏（侧边栏随之被覆盖），不会出现空白；窄屏形态不受影响（子页面仍全屏推入）。

宽屏侧边栏选中项与内容区页签索引同源（`currentTabIndex`）：点击导航项经侧边栏视图组件上抛，由主页面保存旧页签滚动位置、
调用页签控制器切换索引（切换动画开始时恢复目标页签滚动位置）并同步互传发现扫描可见性，与底部页签栏切换行为一致；
侧边栏「任务」项角标由 `MainTabViewModel.activeTransferCount` 驱动，口径为**非终态会话数**（进行中 + 待确认，与窄屏底部页签同源），
为 0 时不显示。形态判定见 [8.5](#85-响应式设计)。

主页根容器还承载两处全局行为（详见 [9. 状态管理](#9-状态管理)）：**新传输直达详情**——应用前台时收到新的待确认接收请求，
直接逐条推入会话详情页（接收任务优先级高于当前页面；后到请求覆盖先到页面，用户逐条处理；
推入前先收起当前弹层，未保存修改走各自确认；文件「拒绝/确认」、文本「关闭/复制」；
后台或 PC 主窗口最小化不打开、恢复前台且窗口可见后补开一次，
从通知进入前台时点击通知那一刻已存在的待确认请求除外）；
**通知深链**——点击后台传输终态 / 待确认通知时，仅一个任务的通知直达该任务详情、多任务合并的通知回到任务中心；
两种落点都先清空路由栈回到根、切到任务页签，详情落点再压入会话详情页。

两处页签容器均显式指定 `index`（取自 `currentTabIndex`），使窗口跨断点导致页签容器重建后回到用户当前页签，
标题栏文案与内容区保持一致；滚动位置的保存与恢复对滚动控制器读数做容错（控制器未绑定或已销毁时视为本次无有效位置，
不向上抛出异常），断点切换过程中切换页签不会因读数失败而中断。发送页视图模型同样由主入口持有，
页签容器重建只重建内容组件，暂存列表等业务状态不随条件分支切换丢失。

主页面标题栏的标题与结束端菜单随页签索引驱动：

| 页签 | 标题栏内容 | 动作实现 |
|------|-----------|---------|
| 发送 | 标题「发送」+ 结束端「更多」溢出入口（收纳「本机信息 / 常见问题 / 诊断日志」三项） | 本机信息 → 半模态；常见问题与诊断日志 → 路由栈 |
| 任务 | 标题「任务」+「更多」菜单；多选时改为「未选择 / 已选择 n 项」+「全选 / 取消全选、删除」 | 文件接收历史 → 路由栈；清空任务历史 → 视图模型；多选 → 视图模型 / 壳层确认弹窗；返回 → 退出多选 |
| 设置 | 标题「设置」，无入口 | — |

设置页顶部显示标题栏，页内保留分组标题与既有分区顺序。

发送页设备展示与收藏口径：

- 附近设备列表由来源注册表驱动渲染，点击设备即发送；条目上的心形图标提供一键收藏 / 取消收藏（写入方），
  LocalSend 与互传设备均适用（互传设备须具备发送者 ID，见下）
- 发送页只反馈「点到了」与「为什么失败」：点击当帧确认发起，会话失败时弹出常驻失败浮卡
  （原因 + 查看详情/查看任务；超时/连接类失败额外提供刷新设备列表）；
  进度与结果仍由任务页统一承担。本机加密而目标未加密时在点击时前置风险确认，确认后仅本次明文发送，不产生秒失败任务
  （见 `docs/architecture/session-engine.md` §11）。可选「点击设备发送后自动进入任务详情」：
  开启时新会话登记后即跳转该会话详情页，失败时不再弹浮卡（详情页已展示原因）
- 收藏设备的查看与使用统一经方式区「其它方式」菜单的「收藏列表」入口打开的半模态面板承载
  （`views/FavoriteDevicesSheet.ets`，宿主为发送页根 Stack 的 `bindSheet`）：面板列出全部收藏设备并标注
  在线 / 离线，点击在线设备直接发送（与附近列表一致）；LocalSend 离线设备先按已保存地址定向探测、成功后再发送、
  失败给出明确提示，互传设备离线时无法定向探测、直接提示需在附近并开启互传；条目「更多」菜单提供设备详情、重命名
  （自定义别名）、恢复默认别名（还原设备广播名）
  与单台删除；PC/2in1 上鼠标右键条目打开同一「更多」菜单（多选模式下不响应）；长按进入多选模式后经顶部操作条批量删除，
  删除（单台 / 批量）均二次确认。入口不以是否已暂存
  内容为门禁，未选择内容时仍可打开面板，仅在点击设备发起发送时提示先选择文件；无收藏时空态仅提示
  「暂无已收藏设备」
- 条目「更多」菜单的「设备详情」先关闭面板再经 `onNavigateTo('DeviceDetailsPage', ...)` 路由跳转到既有
  设备详情页：bindSheet 不支持路由跳转，且模态弹窗跳转新页面时不会自动消失、会遮挡新页面，故须先关闭；
  参数由 `FavoriteDevice` 构造（可选字段补空串），离线收藏同样可查看已保存信息；互传收藏的详情页展示来源、品牌与
  发送者 ID，隐藏仅适用于局域网设备的 IP/端口/协议版本与指纹验证入口
- 面板「在线 / 离线」以发送页发现快照为唯一事实源（LocalSend 取 `discoveredDevices`、互传取
  `mtaDiscoveredDevices`），经对应 `@Monitor` 驱动重算，与附近列表口径一致并实时反映设备上下线；
  在线判定按收藏键进行（LocalSend 为设备指纹，互传为 `mta:<发送者 ID>`）
- **面板关闭时退出多选**：面板视图模型是发送页的 `@Local` 字段（生命周期跟随发送页而非面板），
  `bindSheet` 关闭只隐藏面板、不销毁该实例，故由 `@Monitor('isShowFavoritesSheet')` 在关闭时显式
  `exitSelection()` 复位；否则再次打开面板会直接呈现上次遗留的多选态与勾选
- 收藏变更（新增 / 重命名 / 删除）经 `FavoritesService` 变更总线实时同步到面板与附近列表的心形状态；
  收藏的自定义别名回填附近列表条目（`DeviceItemViewModel.aliasOverride`），使同一设备两处显示一致
- 收藏条目与附近列表共用同一套设备图标（`DeviceIconUtil`）与徽标样式；互传收藏改用对端品牌图标与
  「互传 + 品牌」徽标，与 MTA 附近列表同口径；收藏面板按协议总开关过滤来源，任一来源开启即可打开
- 互传收藏键为 `mta:<发送者 ID>`，不以会轮换的 BLE 地址作身份；发送者 ID 缺失时附近列表隐藏心形，
  收藏面板入口与自动确认配对均只依赖稳定身份。对端发送者 ID 是否跨会话稳定由对端实现决定；
  身份变化只导致收藏不再命中或自动确认回退手动确认，需要重新收藏，不会误判其他设备

应用主页根容器作为全应用拖放目标接收统一拖拽数据（统一数据管理框架 UDMF）：根容器声明 `allowDrop`，
任意页签与子页面拖入均可生效，放下后回到发送页并展示新加入的暂存内容；拖入文件夹经与文件夹选择、
系统分享同源的扫描链路聚合为单个暂存条目；拖入记录经 `model/DragDropParser.ets` 纯函数按 UTD 分流后
由 `SendViewModel.applyDroppedContent` 复用既有暂存链路，与系统分享链路行为一致。解析分流规则、暂存去重、
容错反馈与授权可靠性提示详见 [architecture/drag-drop.md](architecture/drag-drop.md)。

MTA（互传联盟）主流程接入复用上述统一列表：发现的互传联盟设备经 `DiscoveredDevice` 统一形状（`protocol = 'mta'`）合并进统一设备集，发送经 `MtaSendAdapter`、接收经 `MtaReceiveAdapter`
登记到统一注册表，对外身份品牌取自设置项「模拟品牌」。接收支持三档自动确认（关闭 / 仅收藏设备 / 始终接收），
配对判定按接收请求的发送者 ID 与收藏键 `mta:<发送者 ID>` 匹配；互传设备可收藏并在收藏面板管理与发送。
发现扫描策略、来源标签与警告横幅、收发编排、自动确认与收藏、模拟品牌与文件信息保真详见 [architecture/mta.md](architecture/mta.md)。

协议禁用态按「是否还有可用路径」分级呈现：

- LocalSend 或互传联盟任一关闭时，发送页顶部渲染中性提示卡，列出已关闭的方式并提供「去设置」；
  同一关闭状态只在状态变化后的首次启动提示一次（已提示签名持久化），之后重启不再重复提示；
  提示可关闭、本次会话内有效，避免对特意关闭某种方式的用户反复打扰；
- 仅当 LocalSend、互传联盟与网页传输均关闭、发送页已无可用路径时，改显示「所有传输方式均已关闭」提示卡；
- 关闭状态由主页宿主持有，并在协议开关实际变化时复位（设备发现等普通数据刷新不影响），跨 `TabContent` 重建保持；
- 网页传输默认关闭且网页面板内自带开启入口，不单独进入「部分关闭」提示；
- 「去设置」仅切换页签，不直接改动开关。

设置页 LocalSend 分组的「无 Wi-Fi」「接口全关」网络
警告横幅显式与 LocalSend 总开关联动（关闭时不显示，与发送页同口径），全应用警告横幅均不提供用户关闭入口
（保持「实时反映当前状态」语义）；协议禁用提示卡可按次关闭。

网页服务与 LocalSend 服务器生命周期独立：由设置页「网页传输」总开关驱动；「允许上传」子开关控制上传入口，
总开关关闭时服务停止。冷启动时按总开关恢复服务，停止 LocalSend 服务器不会联动停止网页服务。
`ShareLinkPage` 以总开关为唯一启停态——关闭时页面中部提示「网页服务已关闭」、底部给出开启按钮；
开启时顶部按需出示警告横幅、访问码组、二维码组，底部出示允许上传、上传免确认与停止按钮；
页面按钮与设置开关双向同步。
网页加密传输、网络接口与端口为网页独立设置（加密传输默认关闭，与 LocalSend 默认开启互不影响）；
每次开启网页分享都会生成本次访问码（6 位数字，显示在分享面板的地址下方）与二维码能力令牌，分享停止或服务重启即失效；
扫码/链接以能力令牌免密进入，裸地址（书签/手动输入）展示访问码页，输入面板上的 6 位访问码即可进入。
通过任一入口即视为外发授权，下载服务端直接放行；应用侧只在日志中记录访问者（IP/UA/文件数），
不弹「网页访问」提示。访问码只服务 PC 或无法扫码/收链接的临时接收方，不作为长期密码，也不进入设置持久化。
网页下载按批次建任务：页面多选后打包为一个 zip，浏览器通过精确 `Content-Length` 显示进度；
单文件直接下载。页面不做下载进度轮询。文件列表按应用暂存顺序展示；列表变化实时重拉完整列表并短暂提示；
面板另有与暂存文件列表解耦、仅在应用重启或手动停止网页服务后重置的“上传免确认”。
服务监听全部网卡，
面板按网络接口筛选提供轻量地址选择器（只影响展示地址，服务仍监听全部网卡；Wi-Fi/有线/VPN 默认启用，蜂窝/网桥/未知默认关闭）；
热点接口与 STA Wi-Fi 在系统接口列表中同为 Wi-Fi 类型，地址菜单将热点单独标注为「热点」以便区分。
存在多个可用地址时，地址下方提示需确保所选网络接口与他人处于同一网络，
避免默认展示的 Wi-Fi 地址在对方连接本机热点时扫码不可达；
端口默认 53310，被占用时回退临时端口，实际端口仅在本次进程内复用，重启应用后重新优先使用配置端口。

发送页方式区的云图标打开远程传输站点导航页（`PortalPage`）：页面列出随包内置与用户添加的第三方传文件站点，
点击卡片经确认后交给系统浏览器打开，应用不承载网页内容、也不代理文件；站点的校验、持久化与
首次风险声明详见 [architecture/portal-sites.md](architecture/portal-sites.md)。

### 8.3 浮动 Tab 栏

底部浮动页签栏为非宽屏形态的页签栏（宽屏形态改用常驻宽侧边栏并隐藏页签栏，见 8.2 / 8.5）。使用 `HdsTabs` + `barOverlap(true)`
+ `barFloatingStyle` + `bindScroller` + `applyHideAnimation`/`applyShowAnimation` 实现浮动 Tab 栏（系统内置动画），要求 API >= 23。

页签栏间距（`barFloatingStyle.barBottomMargin`）条件化：存在系统导航条时安全区已自动提供导航条间距、该间距补 4vp；
无导航条（PC 自由窗口、手机/平板小窗）时安全区不提供间距、回退固定 12vp。导航条高度经 `avoidAreaChange` 监听
动态更新（全屏/小窗/分屏/旋转/折叠）。根容器若改用布局级忽略安全区，安全区不再提供该间距、页签贴住系统小白条，
故根容器保持绘制级安全区扩展。

`bindScroller(页签索引, 滚动控制器)` 绑定的是各 Tab 内容组件**真实使用**的滚动控制器（由主入口持有并下传，内容组件不再内部自建），该控制器同时经
`bindToScrollable` 绑定到导航组件以驱动标题栏滚动模糊；页签切换时按 `TabContent.onWillHide` 保存偏移、按 `HdsTabs.onAnimationStart` 恢复，避免切换后滚动位置错乱。
横向滑动未达切换阈值松手时 `onAnimationStart` 会以目标索引等于当前索引触发（回弹动画），此时不执行恢复——保存值为旧值，恢复会把当前页签拉回过去的位置。

滚动显示/隐藏逻辑：
- 子组件通过 `onScrollDelta(deltaY, absY)` 回调报告滚动增量和绝对偏移
- `absY ≤ 20` 时永远不隐藏（防止顶部回弹抖动）
- Tab 切换时自动恢复显示
- `-999` 哨兵值表示内容到达顶部，强制显示

`onScrollDelta` 的上报口径（各滚动组件 `onDidScroll` 回调参数不同，不可混用）：
- `deltaY`：帧内纵向增量，内容向上滚动为正、向下为负，取组件回调的第 1 个参数
- `absY`：滚动控制器当前绝对纵向偏移（顶部为 0）
- `Scroll` 回调为 `(xOffset, yOffset, scrollState)`，第 2 参 `yOffset` 即帧内纵向增量
- `List` 回调为 `(scrollOffset, scrollState)`，第 2 参是 `ScrollState` 枚举（仅 0/1/2），不是增量

### 8.4 设置页分组与半屏弹窗

设置页由 `SettingsContent` 依据设置分组注册表（`SettingsGroupRegistry`）装配 `views/settings/` 下的分区组件：分组标题由注册表描述符提供并统一渲染，分区组件只提供卡片内容（一个分组可含多个卡片）。

| 分区组件 | 内容 | 所属分组 |
|----------|------|----------|
| `GeneralSettingsSection` | 设备名称（随机/系统名称）<br>+ 文件保存目录（默认 `Download/<包名>/`，默认值显示应用名；支持时可选自定义目录，否则置灰）<br>+ 允许后台接收（通知权限未开启时置灰）<br>+ 保存到相册/自动进入任务详情/自动清空选中文件<br>+ 通知与「设备发现和连接」的权限状态 | 通用（接收与发送） |
| `NetworkSettingsSection` | LocalSend 单卡片：LocalSend 总开关（关闭即停服务器与设备发现；有活跃传输时关闭经二次确认弹窗，确认后中断相关会话）<br>+ 服务器状态（启停/重启，总开关关闭时显示「已禁用」且按钮置灰）+ 自动确认请求 + 接收 PIN<br>+ 高级设置折叠（含安全信息（证书）半屏弹窗）+ 网络警告横幅（「无 Wi-Fi」「接口全关」显式联动总开关，关闭时不显示；细节见注 4） | LocalSend |
| `ReceiveSettingsSection` | 自动确认请求（半屏弹窗）+ 接收 PIN（输入弹窗）；作为 LocalSend 卡片的内容片段（无卡片容器） | LocalSend |
| `MtaSettingsSection` | MTA 总开关（关闭即停接收服务与发现扫描；有活跃传输时关闭经二次确认弹窗）<br>+ 允许接收开关（总开关关闭时置灰不可用）+ 自动确认请求（半屏弹窗三选一：关闭 / 仅收藏设备 / 始终接收，<br>高风险档位经确认弹窗，总开关关闭时置灰）+ 显示互传提醒开关 + 模拟品牌行（品牌图标 + 本地化显示名）与 `bindSheet` 品牌选择（点选即生效并关闭） | 互传联盟（MTA） |
| `WebSettingsSection` | 网页传输总开关 + 允许上传<br>高级设置折叠（加密、端口、网络接口）<br>与面板启停同步（访问码在面板展示） | 网页传输 |
| `AppearanceSettingsSection` | 主题/语言半屏弹窗 + 滚动隐藏页签 | 外观 |
| `MoreSettingsSection` | 关于/评价/反馈/赞助半屏弹窗 + 缓存（右侧显示当前大小）+ 诊断日志入口 + 恢复默认 | 更多 |

> **注 4**：接收 PIN 为输入弹窗；「高级设置折叠」含加密传输/创建校验和/端口/组播组/
> 发现超时/网络接口与安全信息（证书）半屏弹窗。

分组按「通用（接收与发送）→ LocalSend → 互传联盟（MTA）→ 网页传输 → 外观 → 更多」的按使用频率顺序装配：
通用分组与协议分组共用同一 `order` 序列混排（`listSettingsGroups()` 按其升序返回），新增协议仍只需注册自己的分组。
首个分组不渲染分组标题，其卡片直接作为内容区首元素（`showTitle: false`）。
LocalSend 分组收敛为单卡片，卡内顺序为服务器状态 → 自动确认请求 → 接收 PIN 码 → 高级设置折叠。
待生效设置不在设置页内单独渲染横幅：壳层在所有主页签统一显示 `SettingsPendingChip`，
摆放与发送失败浮卡一致（侧边栏形态贴右下角，其余形态底部居中），直接提供重启入口，
设置页根页签不再隐藏该卡片。

本机信息经发送页标题栏「本机信息」入口的 `bindSheet` 呈现（`LocalDeviceSection`），不作为设置分组；
内容按本机对外宣告的路径分四段，与「设备详情页」的对端字段口径互为镜像：

- 设备身份：昵称、设备类型、设备型号（各路径共用的本机标识）
- LocalSend：设备指纹（单行中间省略，点击看完整值）、监听端口、加密传输（仅开关状态）、
  网络接口入口（与设置页同款「标签 + 右箭头」行）
- 网页：网页传输服务状态（运行中 / 未运行 / 无可用接口异常）、允许上传、端口（回退时标注默认端口被占用）、加密传输、
  网络接口入口（访问码只在分享面板展示，不进入本机信息）
- 互传：模拟品牌、发送者 ID（取持久化值，不依赖接收服务是否运行；与指纹同款单行省略）、
  广播名称（仅在昵称超出扫描响应名称区 16 字节被截断时单独呈现）

两个网络接口入口在同一半模态内切换到接口列表页（`Stack` 叠放两页，`translate` 配合 `animateTo`
左右平移，平移距离取内容区实际宽度；系统返回键/侧滑先退回信息页，再次返回才关闭半模态）。
接口页以仿子页面标题栏的圆形返回按钮配合标题标明分级（「网络接口（LocalSend）」
「网络接口（网页服务）」），列表按设置页口径排序并展示全部接口，每行为
「接口名 + 网络类型文字徽标 + 启用状态徽标（已启用 / 已禁用）+ 右对齐 IP」；
启用状态分别按 LocalSend 与网页服务各自的白/黑名单判定。

本机信息与设置页两个网络接口弹窗均注册了 `onWillDismiss`，其存在会让下拉关闭默认先回弹再关闭
（观感像重新弹出一次）；这些弹窗同时注册 `onWillSpringBackWhenDismiss`，无需二次确认时取消回弹，
需要确认时保留回弹以维持面板位置。

分段样式与设置页半模态一致（标题 `subtitleM`，卡片行左右 `space.lg`、最小高 `size.thumbSm`），
长值行走公共组件 `components/SingleLineValueRow.ets`；半模态窄屏两档可拖拽（首档近满高），
宽屏居中取窗口短边 90%，参数由 `views/transfer/TransferCenterTitleActions.ets` 统一提供。
服务启停状态归属设置页对应分组，此处不重复展示；网页分组仅呈现发送/接收的运行状态。

各半屏弹窗独立持有 `@Local isShowXxxSheet` 开关，通过 `bindSheet` 呈现。

### 8.5 响应式设计

断点体系基于系统窗口宽度断点（`@Env(SystemProperties.BREAK_POINT)`，类型 `uiObserver.WindowSizeLayoutBreakpointInfo`），
覆盖手机/平板/折叠屏/PC（2in1）各形态。宽度断点区间：sm `[320,600)`、md `[600,840)`、lg `[840,1440)`、xl `[1440,+∞)`。

- **断点工具**（`common/Breakpoints.ets`）：
  - `WidthBreakpointType<T>`：四档取值工具（xs 归入 sm 档）
  - `getMaxContentWidth`：md→800、lg→960、xl→1120，sm/xs→0 全宽
  - `isNarrowWidth`（xs/sm）、`isWideWidth`（lg/xl）
  - `getSheetWidth`：sm/md→480、lg/xl→560
  - `getPageMargin`：sm→16、md→24、lg→24、xl→32
  - `isTabletPortrait`（tablet + HEIGHT_LG）
  - `isWidescreenSideBarLayout`：宽 lg/xl 且非平板竖屏 → 宽侧边栏形态（窗口高度不参与判定）
- **导航形态**：宽屏（`isWidescreenSideBarLayout` 成立且 `canIUse('SystemCapability.UIDesign.HDSPattern.Standard')` 可用）→ 首页栏为
  「常驻宽侧边栏 + 隐藏页签栏的内容区」两段式布局：侧边栏宽度取 `DesignTokens.size.widescreenSideBarWidth` 的固定 240vp、
  顶部区高度取 `widescreenSideBarHeaderHeight`、底色取 `app.color.accent_blue_bg`，导航菜单为 `HdsSideMenu`，其导航图标以系统
  符号（`sys.symbol.*`）+ `SymbolGlyphModifier` 承载，随选中 / 未选中态着色；内容区页签栏隐藏（`barHeight` 0 且不可滑动切换）。
  宽屏顶部由侧边栏品牌区与内容区标题栏并列占据同一高度带：标题栏关闭对内容区的自动避让、起始端内边距取侧边栏宽度，
  内容区列自行预留等于侧边栏顶部区高度（`widescreenSideBarHeaderHeight`，56vp）的顶部避让。
  其余情况（md 及以下 / 平板竖屏 / 能力缺失）→ 底部浮动水平页签栏
- **安全区策略**：导航根容器与内容根节点均声明 `expandSafeArea(SYSTEM, TOP+BOTTOM)`（绘制级扩展，布局仍避让系统安全区），
  宽侧边栏列底色同样声明，使页面背景与侧边栏底色延伸至顶部高度带与底部系统导航条区域，不出现空白带或异色带；
  底部浮动页签栏间距条件化（有导航条 → 4vp、无 → 固定 12vp）依赖安全区自动提供底部导航条间距，根容器不得改用布局级忽略安全区
- **发送页布局**：单栏纵向滚动（内容区与目标区上下排列），不随窗口宽度分栏
- **内容最大宽度**：md 800 / lg 960 / xl 1120，sm 不限制
- **设备列表**：`SendTargetZone` 使用 GridRow/GridCol 栅格按断点切换列数（sm/md 单列、lg 2 列、xl 3 列），
  断点参照为窗口尺寸（默认）；单栏内容区宽度随窗口变化，按容器尺寸判定会低估列数。设备条目与任务页任务行同款，
  逐条为独立卡片（`card_background` + `radius.lg` + 1vp 边框），外层不设包裹卡片；设备区空态沿用任务页、
  接收历史页的卡片模式（面板最小高度 120vp），为整区提供明确边界
- **弹窗宽度**：统一 `constraintSize({ maxWidth: 480 })`
- **PC（2in1）窗口**：`module.json5` orientation 配置 `auto_rotation_restricted`；运行时按 `deviceInfo.deviceType === '2in1'` 调用 `window.setWindowLimits({ minWidth: 480, minHeight: 640 })`
- **深色模式**：完整 `dark/` 资源覆盖

### 8.6 文件类型图标

发送页暂存列表（`SendContent`）与接收历史列表（`ReceiveHistoryPage`）的文件类型图标统一由
`utils/FileTypeIconUtil.ets` 的纯函数 `getFileTypeIconResource(isMessage, fileName, fileType)` 映射，判定链依次为：

1. 纯文本消息（isMessage）
2. image/video/audio MIME 前缀
3. MIME 精确匹配表（PDF / Office 与 WPS 文档 / OFD / 流程图 / 思维导图 / 压缩包 / 文本 / 代码 / APK / 可执行文件等分类）
4. MIME 缺失或为 `application/octet-stream` 时经 `MimeUtils.getMimeForFileName` 按文件名扩展名回退重试
5. 未知类型兜底

两处列表共用同一函数，保证同一文件图标一致。

图标资源为 `entry/src/main/resources/base/media/` 下的彩色 PNG，命名 `ic_file_*`（message/image/video/audio/pdf/word/excel/ppt/ofd/flow/mindmap/archive/txt/code/apk/exe/unknown
共 17 个），仅放 `base` 限定符目录、无 dark 变体（彩色图标自带底色）：

- 发送页暂存列表中非媒体图标 40vp 直接显示（无灰底容器）
- 接收历史沿用 `DesignTokens.size.thumbSm` 尺寸居中
- 图片/视频条目优先显示缩略图，类型图标仅作缩略图缺失或未就绪时的回退

`MimeUtils.getMimeForExt` 的映射表覆盖常见文件格式及流程图/图表格式的识别（pom/vsd/vsdx/drawio/eddx/pos，六者统一显示流程图图标 `ic_file_flow`）。

### 8.7 空态

空态（列表或内容为空时的提示）统一由 `components/EmptyState.ets` 的 `EmptyState` 组件承载。该组件为无状态
展示件，仅依赖 `common/DesignTokens.ets`、颜色资源与 `model/Types.ets` 的通用类型，不引用视图模型、服务或
页面模块；调用点只传文案与开关，不再各自内联字号、颜色、内边距与对齐。

- **视觉基准**：主标题 `DesignTokens.font.bodyM`(14) + `text_secondary`；副提示 `DesignTokens.font.bodyS`(12) +
  `text_tertiary`（条件引导类提示由 `hintColor` 传入语义色），两者间距 `DesignTokens.space.tiny`(8vp)；
  水平方向始终居中，副提示缺省时不渲染
- **占满高度**：`fillHeight` 开启时占满可用高度并垂直居中（仅诊断日志页使用）；空态需与列表首行同位时，
  由调用点在组件外挂该页的左右页边距与首元素顶部间距（文件接收历史页取 16vp，与主页、发送页、设置页同一口径）
- **面板高度统一**：卡片型空态的面板最小高度统一取 `DesignTokens.size.emptyStateMinHeight`(120vp)，使高度不随
  文案行数与窗口宽度（窄屏折行）变化。非卡片型空态不套卡片，由所在容器按内容高度或整段居中排布
  （如 Web 分享页整段居中、会话详情时间线按内容高度）
- **可选地址入口**：`linksHint` 提供说明文案，`links` 传入地址条目（名称 + 完整地址）；地址区在操作入口之后
  （无操作入口时位于空态文案之后），以说明文案 + 每条地址两行（名称在上、完整地址在下）展示，名称用三级文字色、
  地址用蓝色、长地址允许任意字符折行，整块可点击；打开方式由调用点通过 `onLinkClick` 决定。发送页设备区总空态
  先提示支持互传联盟的手机可打开互传功能，再提示其他系统安装 LocalSend 客户端；总空态与 LocalSend 来源空态
  均给出国内加速下载地址（下载页内同时声明可访问时优先从官方地址下载）
- **卡片按该页条目形态跟随**：`useCard` 开启时套用与同页条目同款卡片（`radius.lg` + 1vp `border_light`
  边框 + `card_background` 背景）；左右内边距与条目文字对齐取 16vp，上下取 32vp。
  条目是卡片的页面（任务页、网络接口半模态、文件接收历史页、发送页设备区）开启；条目非卡片的页面
  （诊断日志页）、页面背景上的整段空态（Web 分享页）与已被卡片包裹的空态（会话详情时间线）保持关闭，
  避免第二层卡片与双重内边距。

调用点：

| 位置 | 文件 | useCard | fillHeight |
|------|------|---------|------------|
| 任务页列表行级空态 | `views/transfer/TransferCenterList.ets` | 是 | 否 |
| 网络接口半模态空态 | `views/settings/NetworkSettingsSection.ets` | 是 | 否 |
| 文件接收历史页空态（与列表首行同位） | `pages/ReceiveHistoryPage.ets` | 是 | 否 |
| 诊断日志页整页空态 | `pages/HttpLogsPage.ets` | 否 | 是 |
| 发送页设备区空态（带条件引导）与无来源空态 | `components/send/SendTargetZone.ets` | 是 | 否 |
| Web 分享页段落内空态 | `pages/ShareLinkPage.ets` | 否 | 否 |
| 会话详情时间线空态 | `views/transfer/SessionTimeline.ets` | 否 | 否 |

## 9. 状态管理

采用 V2 状态管理（@ComponentV2 体系）：

- 页面级状态：`@Local`（持有 `@ObservedV2` ViewModel，`@Trace` 属性变化驱动精准 UI 刷新）
- 子组件参数：`@Param`（引用语义）
- 子组件回调：`@Event`
- 列表渲染：`Repeat` + `.each()/.key()`
- 弹窗：DialogV2（ConfirmDialogV2/AlertDialogV2/CustomContentDialogV2）经 `openCustomDialog({ builder })` 打开；C 类自定义弹窗保留 DialogService（`@Builder` + `openCustomDialog`）
- 业务/共享状态：ViewModel 属性（@ObservedV2 + @Trace）+ Repository 模块变量（SSOT）
- 跨组件通知：Repository 事件总线（`subscribe`/`unsubscribe`/`notifyChange`）+ FavoritesService 回调
  （`FavoritesService` 另导出 `renameFavorite`/`restoreDefaultAlias`/`removeFavorites`/`canRestoreDefaultAlias` 等收藏管理接口，供收藏面板消费）
- 统一会话状态：`TransferSessionRegistry` 为唯一事实源；`TransferSession`/`SessionFile` 为 `@ObservedV2` 且进度/状态字段标 `@Trace`，列表条目按行内刷新（`Repeat` 键稳定，避免整行重建）
- 会话生命周期通知：注册表复用 `AppCore` 变更总线发布 UI 变化；接收完成的交付信号（相册保存与文本展示）仍经一次性读取接口由 AppService 暴露给 ViewModel
  （详见 [architecture/session-engine.md](architecture/session-engine.md) §3「唯一通知入口」）
- 任务：`TransferCenterViewModel` 从注册表读取全部会话与任务历史并合并为单一列表（进行中/待确认/终态可见窗口/历史按会话时间倒序、按统一会话标识去重），按会话状态展示与操作
  - 行序列在数据变更时一次性构建并缓存于 `@Trace` 字段（条目 / 空态），渲染期不重算行模型、不逐行同步读取资源
  - 条目身份（列表渲染键）即统一会话标识，与会话一一对应且在整个生命周期内不变——不因条目来源由「终态可见窗口内的实时条目」转为「归档后的历史条目」而改变，按身份增量渲染因此始终复用同一行
  - 行序列构建顺序固定为「合并去重（实时条目优先）→ 兜底去重（再按会话标识去重）→ 确定性排序 → 可进入性校验 →
    组装（空态最后）」；排序以会话时间倒序为主键、以会话标识字典序为次级键，使顺序完全确定，不因同秒创建或来源遍历顺序而抖动
  - 行模型只缓存稳定展示值（时间戳/方向/来源协议/昵称/文件数量）并持有统一会话对象引用；条目状态与进度直接读会话对象的 `@Trace` 字段，与会话详情页同源，避免快照与实时对象的口径分叉
  - 文件数量文案（`SessionRowModel.fileCountText`）在会话为**文本消息**时承载本地化「文本」标签（三语言资源 `transfer_center_text_label`），
    普通文本类文件（如用户选择发送或接收的 `.txt`）与其它文件一样显示文件数量；实时行取会话 `textMessage` 标记（兼容展示描述符携带的文本预览），
    历史行取归档的 `textMessage` 标记，两处同口径（同一会话由实时行转为历史行时标签不变）
  - 列表为扁平 `List`，该缓存序列同处一个带 `virtualScroll` 的顶层 `Repeat` 的直接子级 `ListItem` 序列（不使用 `ListItemGroup` 嵌套分组），配合 `cachedCount` 预加载，长任务历史下不因全量创建节点而卡顿
  - 行 UI 直接在列表行迭代器内内联、由本行数据在本行作用域内逐字段构建（不使用带对象参数的组件内构建方法）；迭代器内为单一构造路径，
    空态由无参构建方法产出、条目行在同一构造点内联产出，避免与虚拟滚动的节点复用叠加时把同一份构建结果串用到多行
  - 行序列内容变化时输出转储诊断，与本次构建的行序列同源：**常态仅一行摘要**（行数/被剔除条数/首尾条目标识，体积不随记录数增长）；
    命中异常信号（条目被剔除、存在重复标识、行数相比上次减少）时改输出完整序列（行数与每行的索引/会话标识/时间文案/阶段/来源），保留排障证据；
    **渲染正确性以「转储 + 真机复核」为验证边界**——行渲染效果无法由纯逻辑用例拦截，判定方法为：转储各行互不相同而界面仍出现多行内容相同 ⇒ 渲染侧错位；转储本身即相同 ⇒ 问题回到数据侧
  - 卡片感由行内 padding/背景/圆角/描边表达，列表底部留出页签安全距离
- 新会话感知与前台提示：`MainTabViewModel` 经 `start()`/`stop()` 订阅同一变更总线（与任务列表同源同时机刷新任务入口数量与待确认计数），刷新时比对注册表中的待确认会话，
  出现新会话即追加到 `autoOpenSessionIds` 队列并通知 `MainTabFloating`；后者在应用前台按到达顺序逐条推入会话详情页
  （推入前广播收起当前弹层，未保存修改走各自确认；接收任务优先级高于当前页面；后到请求覆盖先到页面；
  文件「拒绝/确认」、文本「关闭/复制」），队列未消费时新请求追加到队尾，同一会话不重复入队；
  应用后台或 PC 主窗口最小化时不打开、恢复前台且窗口可见后补开一次（`onPageShow` 可能早于 `onForeground`，
  由变更总线回调兜底重试；从通知进入前台时，点击通知那一刻已存在的待确认请求不再补开）
- 通知深链：通知点击意图经 Want 参数 `handysend.navigate`（`transferCenter` / `sessionDetail`）传递，
  详情意图另携带 `handysend.sessionId`；`EntryAbility`（冷启动 `onCreate` / 热启动 `onNewWant`）解析后置位
  `AppService` 一次性导航信号（置位时触发变更总线）；`MainTabFloating` 在冷启动 `aboutToAppear` 与热启动订阅回调中消费，
  消费时先 `pathStack.clear(false)` 回到根、任务页签滚动位置归零并切到任务页签，详情落点再压入 `SessionDetailPage`。
  系统分享接收后复用同一信号，目标为 `send`，落点为发送页（见 §4.1）。
  落点口径：终态通知按本轮传输任务数、待确认通知按待确认数——仅一个任务时进详情，多个合并时进任务中心；
  实况进度与保活通知的点击目标在申请长时任务时固定，始终保持任务中心
- 任务入口数量：`MainTabViewModel.activeTransferCount` 取 `TransferSessionRegistry.getUnfinishedCount()`（非终态 = 进行中 + 待确认），
  窄屏底部页签与宽屏侧边栏共用同一字段，口径一致
- 会话动作口径：`model/transfer/TransferSession.resolveSessionActions(stage, capabilities, isText)` 为唯一事实源，
  任务列表行（`TransferCenterViewModel.rowActions`）与会话详情页（`SessionDetailViewModel.canConfirm`/`canDecline`/`canCancel`）共用；
  待确认文件会话为「确认/拒绝」、待确认文本消息会话为「关闭/复制」、任意方向进行中（含发送「等待对端接收/确认」）为「取消」
  （判定细节见 [architecture/session-engine.md](architecture/session-engine.md) §3「会话动作口径」）
- 通用详情页：`SessionDetailViewModel` 读注册表会话 + 适配器展示描述符/能力声明 + 时间线，速度/ETA 由 `SpeedEstimator`
  派生（不可用时以占位符呈现）；`meta` 汇总完整传输信息（对端设备/时间/传输详情〔性能与结果、错误〕/本机标识），实时会话与历史条目统一取数
  - 会话被回收（`getSession` 返回 undefined）时保留最后一次快照，使详情页继续呈现终态结果而非空白页
  - 从未加载到会话（终态可见窗口已结束）时按持久化历史条目标识加载历史条目的完整信息、逐文件清单与时间线
- 发送页：`SendViewModel` 点击设备即创建会话并发送，不维护单/多目标模式与内联进度；暂存内容默认保留
  （可选「发送成功后自动清空暂存」与「点击设备发送后自动进入任务详情」）
- 跨页面共享 URIs：`setPendingSharedUris`/`consumePendingSharedUris` inbox
- 持久化偏好：`PreferencesUtil` 按用途分三个**相互独立的存储文件**——应用设置（含设备身份、网络名单、收藏）`handysend_settings`、任务历史
  `handysend_session_history`、文件接收历史 `handysend_receive_history`（历史为高频写且体积随条目增长，与设置的低频小写入隔离）；全部设置项默认值集中定义于
  `model/SettingsDefaults.ets`（默认值唯一事实来源，Repository 初始值/回退值、ViewModel 初始值与「恢复默认」、
  视图层非默认值判断均引用该常量）
- 历史保留容量：任务历史目标 750 条（`SESSION_HISTORY_CAPACITY`）、硬上限 1000 条（`SESSION_HISTORY_MAX_ENTRIES`），
  文件接收历史 `RECEIVE_HISTORY_CAPACITY = 5000`（文件），集中定义于 `model/HistoryCapacity.ets`（唯一事实源）。
  两者**计数单位不同且不可换算**——一次传输产生 1 条任务历史却产生 N 条接收历史；100 文件批次下任务历史覆盖 750–1000 次传输
  （裁剪后回落到 750），接收历史只覆盖 50 次，故接收历史定位为「最近文件快捷入口」而非完整传输档案。
  目标容量与硬上限须为各自段大小的整数倍（裁剪按条数保留最近目标容量后重新切段），
  详见 [architecture/session-engine.md](architecture/session-engine.md)
- 历史**分段存储**：两类历史均按段键分键存放（段键布局契约见 `model/HistorySegments.ets`，两类历史各自定义段大小），
  段号自 0 连续且递增表示更新（0 最老）；只重写变更区间覆盖的段。任务历史未超过硬上限时追加只触及末段；超过硬上限时
  一次性裁回 750 条，全量重写约每 250 次追加发生一次。裁剪按条数保留最近目标容量，随后按固定段大小重新切分；
  目标容量为段大小整数倍，故保留结果由整段组成。清除则删除全部分段键。
  任务历史读取/清理仍按旧布局的 8 段探测；加载时仅在超过硬上限时裁剪到 750，并删除目标段数之后的残留段
  （旧 8 段布局下即 3–7 段）。
  分段之前的单键历史由一次性单向幂等迁移接管
- 历史内容版本号 `getHistoryRevision`：任务历史内容可能变化时自增（归档 / 清除 / 删除 / 读取时清洗回写），供列表跳过无需重建的历史行

## 10. 权限

| 权限 | 说明 |
|------|------|
| `ohos.permission.INTERNET` | 网络访问 |
| `ohos.permission.GET_NETWORK_INFO` | 获取网络信息 |
| `ohos.permission.GET_WIFI_INFO` | WiFi P2P 状态查询与连接（MTA 收发：建组/查组/p2pConnect 入组/本机 MAC/网络快照） |
| `ohos.permission.ACCESS_BLUETOOTH` | BLE 广播/扫描/GATT Server/GATT Client（MTA 主流程收发） |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | dataTransfer 长时任务（后台传输服务，见 §4.7） |
| `ohos.permission.FILE_ACCESS_PERSIST` | Picker URI 授权持久化（任务历史中的文件在临时授权过期 / 应用重启后仍可读取，见 [user-file-access](architecture/user-file-access.md)） |

`module.json5` 声明 `dataTransfer` backgroundModes。

除上表 `requestPermissions` 声明的权限外，应用还使用通知授权（Notification Kit）：首次启动弹窗申请，授权状态经 `PermissionService`（§4.11）查询。后台传输的实况进度通知（§4.7）
与后台关注通知（§4.8）依赖该授权——拒绝后通知发布失败、角标不显示，但后台传输不受影响，仅在通知栏不可见。
通知授权与「设备发现和连接」（蓝牙）权限的状态展示与设置入口位于设置页「通用」分组：未授权时点击先申请；
已授权后通知项直接拉起通知设置关闭，设备发现和连接权限因系统只允许对已撤销的权限拉起设置弹窗，
点击改为跳转系统设置的本应用详情页，返回应用时重新回查状态。

注册的 skill：主屏启动 (`ohos.want.action.home`) + 系统分享接收 (`ohos.want.action.sendData/sendMultipleData`)

## 11. 功能特性

- **传输**：文件传输、图片传输、剪贴板共享、文本发送、传输取消、HTTPS 加密传输、校验和（SHA-256）、传输保真（局域网与互传联盟两条链路均采集并在接收端还原源文件修改时间）
  、后台续传（后台存在活跃传输时申请或保持 dataTransfer 长时任务并以实况通知展示聚合进度，
  覆盖 LocalSend 收发、MTA 收发与 Web 下载批次/上传；网页访问只续期 5 分钟有界保活；删通知即取消全部传输，见 §4.7）
- **发现**：UDP 组播 + HTTP 子网扫描设备发现、收藏设备
- **用户文件访问**：各入口单次选择上限 100（文件、图库两个 Picker 入口），
  Picker URI 选择后持久化授权、访问前激活，暂存句柄在发送、校验和与网页分享间复用
  （详见 [architecture/user-file-access.md](architecture/user-file-access.md)）
- **网页**：网页传输总开关 + 允许上传子开关（总开关控制自研网页服务，与 LocalSend 服务器生命周期无关）、
  二维码 + Web Send 浏览器下载（网页鸿蒙高保真风格 + 手动文本内联预览；页头可切换主题与语言，
  偏好保存在浏览器本地）、
  Web Upload（浏览器上传文件 / 发送文本，支持把文件拖入页面；仅文本按文本消息、混合内容按文本文件发送）、
  网页独立加密传输（HTTPS）、本次访问码（6 位数字，分享面板展示）、仅影响展示地址的网络接口筛选与面板地址选择器
  （多接口时区分热点与 Wi-Fi，并提示所选网络接口需与他人处于同一网络）、
  端口（默认 53310，可自定义，占用时回退临时端口且实际端口仅在本次进程内复用）；网页下载批次经统一会话注册表展示，
  扫码或通过访问码的下载直接放行（只记访问日志），下载批次可在任务页结束；网页上传仍按上传免确认开关在任务页确认
- **远程传输**：发送页站点导航页汇集随包内置与用户添加的第三方传文件站点（可添加、编辑、删除与恢复默认），
  点击卡片经确认后交给系统浏览器打开；站点数据全部本地，应用不承载网页内容也不代理文件
  （详见 [architecture/portal-sites.md](architecture/portal-sites.md)）
- **接收**：自动确认请求（off/paired/on，文本消息同样按模式决策，纯文本消息自动接收时复制到剪贴板并在屏幕中央提示，
  文本与文件混合的请求不写剪贴板）、
  相册保存（SaveButton 安全控件 + MediaAssetChangeRequest，无需 WRITE_IMAGEVIDEO 权限）、
  接收历史（含 savedToGallery 标记）、指纹验证（Material Icons 图标体系 + SHA-256 哈希对齐 LocalSend v1.18）
- **互传联盟（MTA）**：基础收发（发送页按设备来源标签发现并单目标发送互传联盟设备，含原生文本；应用前台按「允许接收」开关接收互传联盟设备传输，
  自动确认三档（关闭 / 仅收藏设备 / 始终接收）决定是否跳过确认，落盘并按真实类型写入接收历史）、
  互传设备收藏（收藏键为发送者 ID，收藏面板在线直发、离线需附近重新发现）
- **系统集成**：深色模式、外部分享、文件中转站拖入（跨应用统一拖拽 UDMF，文件/文件夹/图片/文本/链接）、PC 关闭二次确认（2in1 有传输点 X 弹出继续/退出确认，无传输直接退出，见 §4.1）

统一会话详情页向对端会话展示（接收显示发送方/来自、发送显示接收方/发送到），列出文件清单与逐文件独立进度条及状态（等待/传输中/已完成）；发送页设备条目只承担发现与选择、
不内联展示进度（进度与状态只在任务与详情页呈现）；接收端因 LocalSend v2 协议单活动上传会话限制，向并发发送方呈现"对方忙，请稍后重试"的可操作反馈。

## 12. 注意事项

1. **浮动 Tab 栏**：使用 HdsTabs + barFloatingStyle，要求 API >= 23
2. **文件导出依赖用户交互**：DocumentViewPicker 选择保存位置
3. **ohrs 路径限制**：Windows 不支持含空格路径，需符号链接
4. **MaterialIcons 字体**：Flutter SDK 的 MaterialIcons-Regular.otf 注册为自定义字体，用于指纹图标渲染
5. **沉浸式标题栏**：标题栏配置必须经 `common/ImmersiveTitleBar.ets` 工厂产出，页面不得内联模糊/层叠/滚动参数，也不得设置标题栏不透明背景色（会覆盖滚动模糊）；滚动模糊要求逐页签绑定当前真实滚动控制器
6. **安全区扩展逐层设置**：`expandSafeArea` 只作用于当前组件，滚动容器内的延伸须从内容根节点到滚动容器逐层配置，否则滚动后失效
7. **用户文件不复制、不生成缩略图缓存**：发送与任务历史均引用原文件 URI，依赖持久化授权；
   详情页缩略图按需解码（仅可视区与预加载行持有内存），不写磁盘，避免大批量传图时占用应用空间
