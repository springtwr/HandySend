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

![HandySend 分层架构与三条传输链路](images/architecture-overview.png)

> 应用分层与三条传输链路：ArkTS 经 NAPI 调用 Rust 核心，分别对接 LocalSend 客户端、互传联盟设备与浏览器。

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
├── AppScope/                        # 应用级配置与资源（图标、字符串、字体缩放 profile）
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
│   │       ├── model/               # 数据类型（详见 architecture/types.md）+ 设置默认值常量（SettingsDefaults，诊断详细日志开关除外）
│   │       │   └── transfer/        # 统一会话领域模型（TransferSession / SessionHistory / Registries）
│   │       ├── common/              # DesignTokens + Typography 响应式字号 + Breakpoints + ImmersiveTitleBar + LanguageConstants + LogDomains + LogLevels + LogFormat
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

- 处理系统分享 Intent（`ohos.want.action.sendData/sendMultipleData`）：未消费 pending 与本次新增合并去重后截断（文件/文件夹各 500 条，对齐 Share Kit 条目上限；文本 20 条、20 万字符上限。Share Kit 同时限制单次分享的数据描述总量不超过 200KB，实际设备可能在少于 500 条时因体积隐藏应用图标；
  系统分享面板的可选数量还受设备/选择器限制，模拟器上为 100。代码侧在合并超过上限时防御性截断并提示：文件/文件夹与文本的截断条数分别统计、分别展示独立横幅，日志同时记录总数与分项；单条文本超过字符上限时至少保留 1 条，不产生文本截断计数）
- 分享内容有效时置位一次性导航信号（`NAV_TARGET_SEND`）：主页面消费后收起弹层、清空子页面路由栈、切到发送页并回到顶部，与拖入落点一致；冷启动本就落在发送页，只有 Ability 仍存活的热启动需要该跳转
- 始终加载 `MainTabFloating` 页面
- 启动页使用简易启动页：`startWindowIcon` 取 `$media:start_window_icon`（512×512，透明背景），`startWindowBackground` 取 `$color:start_window_background`（与页面背景 `page_background` 同值）；不配置增强启动页 `startWindow` profile
- `loadContent` 回调内最先同步窗口主题与背景色：取到主窗口后先订阅主题已应用事件、应用持久化主题并刷新一次窗口配色（按实际生效浅/深色去重），覆盖内容未绘制与页面转场期间状态栏/导航条避让区露出的底色
- `page_background` 按目标 `colorMode` 经 `getOverrideResourceManager` 读取（不依赖 `setColorMode` 后当前资源是否已刷新），显式 `light`/`dark` 主题忽略系统模式并完全按目标色取色，`COLOR_MODE_NOT_SET` 不直接当作浅色；应用内切换主题经 `SettingsRepository` 的主题已应用事件即时刷新窗口
- 跟随系统主题时 API 24+ 经 `systemConfiguration.onColorModeUpdated`（`ApplicationContext.onSystemConfigurationUpdated`）刷新窗口配色；其余时机由 `onForeground` 与 `onConfigurationUpdate` 补偿（配置回调仅作为提示，不覆盖显式主题）
- 最低兼容 API 23 上无系统配置回调，跟随系统时前台期间切换系统深浅色需回前台或配置更新回调后刷新窗口
- PC/2in1 与平板自由窗口同步设置窗口容器色（系统标题栏底色，`setWindowContainerColor`）与标题栏三键颜色模式（`setDecorButtonStyle`），目标模式取同一实际生效浅/深色，使系统标题栏与页面背景一致
- 窗口内容加载完成后申请通知与蓝牙权限（经 `PermissionService` 串行排队；两个接口仅首次弹窗，已授权或用户已拒绝后静默返回，见 §4.11）；
  申请经隐私声明守卫：隐私托管场景下系统隐私弹窗优先级高于权限弹窗，未签署时订阅隐私弹框签署结果公共事件（`usual.event.PRIVACY_STATE_CHANGED`），待用户同意后再申请（见 §4.11）
- 动态照片临时目录在 `onCreate` 经进程内一次性守卫清理；其余临时目录清扫同样由进程内一次性守卫延后到内容加载完成后执行（让出主线程，不参与首屏渲染），两项清理在 Ability 重建时不重复执行；延迟清理定时器在窗口销毁时取消（未执行不置位，重建后可补执行）；MaterialIcons 字体注册不属于清理守卫，Ability/窗口重建时仍会重新注册
- 2in1 设备上约束窗口最小尺寸（480×640vp），并经 `windowStage.setWindowRectAutoSave(true)` 启用系统主窗口尺寸与位置记忆：关闭时记住窗口状态，下次启动按上次关闭时的状态恢复（自由窗口保留大小与位置、超出工作区回弹；最大化/沉浸式/最小化沿用之前状态）
- 后台传输生命周期编排（详见 [architecture/background-transfer.md](architecture/background-transfer.md)）：
  - `onCreate` 初始化 `BackgroundTransferService`
  - `onBackground`：MTA 接收活跃（`isMtaReceivingActive()`）则跳过停止 MTA 接收，并启动后台传输任务（同步 `AppCore.setAppForeground(false)`）
  - `onForeground`：延迟 3 秒停止后台传输任务（期间重新退后台则取消停止并复用），停止保活任务，按主窗口焦点状态重算后台关注通知并恢复前台状态（`setAppForeground(true)`）
  - `onBackground`：启动后台传输任务后同步一次后台关注通知，补发前台期间已存在的待确认请求
  - `onDestroy` 兜底停止并撤回后台关注通知/角标
- 2in1 设备注册 `windowStageClose` 拦截（API 14+）：标题栏点 X 时同步判断聚合传输快照——无活跃传输返回 false 正常退出；有活跃传输同步返回 true 阻止关闭，并异步弹出应用内二次确认（继续/退出），选"退出"主动终止应用（平台无主窗口隐藏能力，不接入状态栏托盘、也不最小化窗口）
- 2in1 设备注册主窗口 `windowStatusChange` 与 `windowEvent` 监听（API 11+）：把窗口最小化与焦点状态同步给后台关注层，用于主窗口最小化或被其他窗口遮挡、但 UIAbility 未必进入 `onBackground` 的场景下补发/撤回通知与角标；窗口恢复且获得焦点时撤回

### 4.2 AppService ★ 核心业务门面

`entry/src/main/ets/service/AppService.ets`

AppService 是业务层的门面（facade）：初始化编排、Rust 事件分发、服务器生命周期组合。VM/View 统一从门面导入，门面通过 re-export 暴露 Repository 函数。业务逻辑按领域拆分到 `service/repository/`，各 Repository 职责、依赖关系、事件机制详见 [architecture/repositories.md](architecture/repositories.md)。

其中 `service/repository/MtaRepository.ets` 为应用级 MTA 运行时：持有仅用于发现的 `MtaBleClient` 实例与 MTA 接收服务单例，提供发现扫描、接收服务启停、收发互斥、接收命令门面、对外身份刷新与接收自动确认判定注入，接收/扫描各入口受 MTA 总开关守卫（关闭时空操作）；
发现设备上线时同步已收藏互传设备的实时名称/品牌。发现/收发编排、自动确认与收藏、模拟品牌与文件保真等细节详见 [architecture/mta.md](architecture/mta.md)。

### 4.3 NativeBridge — NAPI 桥接

`entry/src/main/ets/service/NativeBridge.ets`

从 `handysend_core` HAR 导入 Rust NAPI 函数，封装为 `native*` 函数并做类型转换。HAR 接口参数为 JSON 字符串，NativeBridge 负责 `JSON.stringify` + 类型映射。完整函数清单及 Rust NAPI 层结构详见 [architecture/native-bridge.md](architecture/native-bridge.md)。

**事件订阅模型**：NativeBridge 提供类型化事件订阅 `onBridgeEvent(eventType, handler)` / `offBridgeEvent(eventType, handler)`，内部维护事件表；NAPI 回调收到 Rust 事件 JSON（`{"type":"...","payload":{...}}`，camelCase type）后解析并按 type 分发给订阅者。Repository 按类型订阅事件。
一次性操作统一为 Promise 接口。

### 4.4 DialogService — 弹窗服务

`entry/src/main/ets/service/DialogService.ets`

统一管理自定义弹窗，使用 `@Builder` + `openCustomDialog`（ComponentContent + wrapBuilder）模式。

- **A/B 类弹窗**（标准确认/提示/输入）使用 DialogV2 系统预置组件，在各调用点组件内打开
- **C 类弹窗**由 DialogService 承载：`showPinDialog`（autoCancel:false 禁止点击外部关闭，DialogV2 无等价能力）、`showCloseConfirmDialog`（PC 关闭二次确认）、`showProtocolDisableConfirmDialog`（协议总开关关闭前的活跃传输确认，`ProtocolDisableGuard` 调用）与 `showWebServiceRestartConfirmDialog`（修改网页加密/端口时的重启确认）；操作列表、通用重命名等弹窗由各调用点组件自行实现
- **轻提示**：`showCenterToast`（`showToast` + `Alignment.Center`）供非 UI 层告知一次即时结果，与弹窗复用同一份 UIContext

### 4.5 Logger — 统一日志模块

`entry/src/main/ets/utils/Logger.ets` + `entry/src/main/ets/common/LogDomains.ets` + `entry/src/main/ets/common/LogLevels.ets` + `entry/src/main/ets/common/LogFormat.ets` + `entry/src/main/ets/service/log/DiagnosticLogService.ets`

封装 hilog，提供双层输出（hilog 系统日志 + addLog 应用内日志），按业务域细分 domain，支持模块标签（label）与结构化上下文（LogContext）。仅依赖 `@kit.PerformanceAnalysisKit`（hilog）和 `entry/BuildProfile`（编译时常量），addLog 回调通过运行时注入。

日志消息统一为 `[模块标签] [上下文] 内容`：模块标签由 `LoggerInstance` 集中前置，上下文由 `LogFormat` 的 `composeLogMessage` 拼接，调用点只保留正文；未传标签时退化为 `[上下文] 内容`。

| 导出函数 | 说明 |
|----------|------|
| `getLogger(domain, tag, label?)` | 创建 LoggerInstance（每个模块顶层调用一次，返回实例复用）；`label` 为模块级稳定短标签（如 `发送`），缺省时省略标签前缀 |
| `registerAddLog(fn)` | 注入 addLog 回调（运行时注入，避免编译期循环依赖） |
| `initLogger(persistedDebug?)` | 初始化日志级别：优先使用用户持久化选择；未保存过时 Debug 构建默认 DEBUG，Release 默认 INFO |
| `setDebugEnabled(on)` | 运行时切换 Debug 开关（内存 + hilog 级别）；持久化由诊断日志页负责 |
| `logger.log(level, msg, ctx?)` | 通用分级出口：按 `LogLevels` token 分发到对应 hilog 级别，未知 token 兜底 info |

**初始化链路**：`EntryAbility.onCreate()` → `startDiagnosticLogging(context)`（返回持久化详细日志选择）→ `registerAddLog(addLog)` → `initLogger(persistedDebug)`，在首帧前建立文件日志与 Logger；`initLogger()` 只生效一次，Ability 重建不会重置 DEBUG 状态。

**业务域常量**（`LogDomains`）：

| 域 | 值 | 适用模块 |
|----|----|----------|
| GENERAL | 0x0000 | AppService、EntryAbility、EntryBackupAbility、DialogService、ReceiveHistoryService、NativeBridge、NativeTypes、EventBus、HttpLogsViewModel、PermissionService 等 |
| DISCOVERY | 0x0001 | DiscoveryRepository, DeviceRepository, MainTabViewModel |
| TRANSFER | 0x0002 | SendRepository, ReceiveRepository, ReceiveTargets,<br>ReceiveDirectory, SendViewModel, SendContent, WebShareRepository 等（完整清单见注 1） |
| NETWORK | 0x0003 | AppCore, NetworkSettingsSection |
| SERVER | 0x0004 | ServerRepository |
| SETTINGS | 0x0005 | SettingsRepository, PreferencesUtil, service/repository/FavoritesService, service/repository/PortalSiteRepository, SettingsViewModel |
| MTA | 0x0006 | service/mta/*、MtaRepository |

> GENERAL 域另含 ImmersiveTitleBar、MainTabFloating、FileLocationUtil、FileTextUtil、UriPermission、CacheCleanupService、AccessibilityUtil、OverlayCloseBus。
>
> **注 1**：TRANSFER 域适用模块完整清单：SendRepository, ReceiveRepository,
> ReceiveTargets, ReceiveDirectory, SendViewModel, SendContent, SendTargetZone, WebShareRepository,
> ShareLinkViewModel, RustWeb（网页传输 Rust 日志归并）, ChecksumRepository, GallerySaveService,
> LivePhotoPreparer, LivePhotoService, VideoThumbnailUtil, ImageThumbnailUtil, FileEntryThumb,
> service/transfer/*（会话引擎与协议适配器）, TransferCenterViewModel,
> SessionDetailViewModel, SessionDetailPage, BackgroundTransferService, BackgroundAttentionNotifier。

**消息格式**：`[模块] 内容`；带上下文为 `[模块] [sid=.. dir=..] 内容`；Rust 来源为 `[模块] Rust: 内容`。模块标签集中前置，保证 `grep '\[模块\]'` 无歧义过滤；正文数据方括号（如 `[wlan0]`）保留不影响过滤。日志消息不得含换行符。

**规范约束**：全项目仅 Logger.ets 可直接 import hilog，其他文件必须通过 `getLogger()` 使用日志功能；禁止 `console.*` 输出。模块标签、TAG、域与级别规则的完整清单见 `docs/DEBUG_LOG_INVENTORY.md`。

**文件日志与诊断页**：日志以 `service/log/DiagnosticLogService.ets` 写入沙箱双通道文件——`events`（始终只写 info 及以上，绝不写 debug）与 `detail`（始终写 info 及以上，详细日志开启时额外写 debug），各保留 current/previous 两段并限制容量（`EVENTS_MAX_BYTES` / `DETAIL_MAX_BYTES`）。
`events` 作为关键日志兜底，debug 洪水不会挤掉它；页面固定读 `detail`，因此关闭详细日志时仍有 info，打开后继续追加 debug，不会切换数据源或变空。写入采用内存队列 + 批量 append，退后台、窗口销毁和正常退出时主动 flush；`EntryAbility.onCreate` 第一行初始化，覆盖首帧前的启动链路。
启动时 current 轮转为 previous；previous 不提供页面查看入口，只随 ZIP 导出。`AppCore` 仅保留固定条数上限的内存回退（见 `service/repository/AppCore.ets`），文件不可用时仍能显示临时日志。debug 写入受全局令牌桶限制（`DEBUG_BUDGET_PER_SECOND` / `DEBUG_BUDGET_BURST`），超限丢弃并在 detail 写入压制汇总，防止热点日志刷爆文件。

诊断日志页只读文件尾部，按偏移增量刷新并滚动跟随（上滑暂停时浮出「回到底部」主色胶囊控件）。标题栏保留导出图标与溢出菜单；溢出菜单提供「日志设置」和「清空日志」。「日志设置」弹层内只有一个持久化 Toggle「记录详细日志」及说明，选择在重启后继续生效，可覆盖下次启动阶段的详细日志采集。
导出把 events/detail 的 current/previous 四份文件 + `metadata.json`/`README.txt` 用 zlib 打包为 ZIP，Page 层仅调命令 + 按结果弹 Toast（严格 MVVM：VM 不碰 UIContext/fs/picker）。
同一打包流程也供反馈邮件使用：联系开发者弹窗勾选「附带诊断日志」后，ZIP 保留在 cacheDir，随邮件扩展面板以只读 URI 授权附带；下一次打包时清理上一份。

### 4.6 GallerySaveService — 相册保存服务

`entry/src/main/ets/service/GallerySaveService.ets`

使用 `photoAccessHelper.MediaAssetChangeRequest`（API 12+）将媒体文件保存到系统相册。通过 SaveButton 安全控件获取临时授权，无需申请 `ohos.permission.WRITE_IMAGEVIDEO` 受限权限。

**相册保存流程**：

1. 接收会话成功终结 → 壳层 `MainTabFloating` 在「保存到相册」开启且会话声明 `canSaveToGallery` 时自动弹出保存弹窗（同一会话只提示一次；文本消息会话不提示）
2. 媒体来源优先取协议适配器的 `getGalleryMediaFiles`（MTA 接收与网页上传），适配器未提供该能力时回退到接收侧一次性媒体信号（`ReceiveRepository.finishReceiveSession` 写入的 `pendingRecvMediaFiles`）
3. 用户点击 SaveButton 授权后经 `GallerySaveService.saveMediaToGallery` 从接收目录的最终位置读取媒体文件保存到相册（接收目录由 `ReceiveDirectory` 统一提供；默认 `Download/<包名>/`，可在设置中自定义）
4. 保存结果回写接收历史（接收文件按预注册目标由 Rust Stream 写入临时区并按需校验后提交到最终路径，无沙箱副本，文件即交付物、保留于接收目录）：
   整会话自动保存按会话前缀标记（`updateGallerySavedStatus`）；
   任务详情文件清单与接收历史条目的单文件菜单保存按条目 id（`updateGallerySavedStatusById`）或文件路径（`updateGallerySavedStatusByPath`）精确标记，避免同会话中未保存的文件被误标
5. 单文件保存入口仅在**接收方向**、文件已成功落盘的图片 / 视频且非图库来源时提供；已保存过的条目保留该项但置灰为「已保存到相册」。点击保存项时与「打开所在位置」同口径探测源文件，文件缺失则提示「文件已被移动或删除」并中止。
   标记只表示曾经保存成功：应用未申请相册读取权限，无法检测用户随后是否从图库删除副本，源文件与相册副本相互独立

媒体库旧版标题校验拒绝标题中的点号等字符，而网页发送的 Android 截图文件名常带 `com.xxx.yyy`。此类文件改走「按扩展名创建资产 + 引用原文件」：标题中的非法字符替换为下划线，文件本身不复制、不改名。

设置页微信赞赏码的 SaveButton 同样复用 `saveMediaToGallery`：点击授权后先把内置图片写入 cacheDir 再写库，结束后清理缓存副本。

### 4.7 BackgroundTransferService — 后台传输服务

`entry/src/main/ets/service/BackgroundTransferService.ets`

后台传输保护（手机/平板/PC 通用）：应用处于后台且存在活跃传输（LocalSend 发送/接收、MTA 发送/接收、Web 分享下载/上传）时申请独立的 `dataTransfer` 传输长时任务；「允许后台接收」开启、通知权限已开启且网页服务或 LocalSend 服务器运行时，另申请独立的 5 分钟空闲保活长时任务，两条任务各有通知、互不重置；
通知权限未开启时设置项置灰，后台长时任务不申请。数据源唯一为统一会话注册表的协议无关聚合快照（待确认不计入活跃），服务为模块级单例、由 EntryAbility 生命周期驱动。

启停驱动、终态处理、前台引导、删除通知取消等实现细节详见 [architecture/background-transfer.md](architecture/background-transfer.md)。

### 4.8 BackgroundAttentionNotifier — 后台关注通知层

`entry/src/main/ets/service/BackgroundAttentionNotifier.ets`

应用退到后台、PC 主窗口最小化或失去焦点（可能被其他窗口遮挡）时，把需要用户关注的事件收敛为**一条**可点击回到前台的系统通知
（独立通知 id，与实况进度通知区分）：只展示待确认请求（LocalSend / MTA 接收、Web 上传）。
网页访问/网页下载不进入该通知：网页访问只写诊断日志（不延长进入后台时开启的固定 5 分钟保活窗口，仅在保活任务空闲且窗口未过期时补启动任务）；
网页下载批次由传输长时任务（实况聚合通知）承载，与保活任务独立。
通知按统一注册表的待确认计数驱动发布/撤回，回到前台且窗口获得焦点、窗口恢复或相关会话结束即撤回；单条待确认点击直达该请求详情，多条合并回到任务中心。PC/2in1 上同时设置应用角标（`setBadgeNumber`，数量与通知同源），撤回时清空；手机/平板只保留后台通知，不设置系统角标。

详见 [architecture/background-transfer.md](architecture/background-transfer.md) §2。

### 4.9 统一会话引擎 — TransferSessionRegistry / 协议适配器 / 三类注册表

`entry/src/main/ets/service/transfer/`

把六条传输路径（LocalSend 发送/接收、MTA 发送/接收、Web 分享下载/上传）的会话与待确认请求统一到**唯一的会话注册表（SSOT）**，协议差异下沉到**协议适配器**；Web 下载以“下载批次”建模：单文件一批、多文件一个 zip 批，一个批次一个任务；网页访问不建任务。
核心不变式：UI（任务、通用详情页）、后台长时任务与通知聚合、批量操作一律从注册表读取；取消/确认/拒绝/重试动作按适配器能力声明分发；终态判定权归适配器，注册表负责终态之后的可见窗口、归档与回收；接收类协议的文件清单在落盘完成后由适配器整体替换；
LocalSend 发送的校验和准备阶段以专用准备进度字段与传输进度严格分离；任务历史（`SessionHistoryStore`）独立持久化，与文件级接收历史相互独立。强杀恢复：传输会话（接收/发送）在创建/文件完成时写应用沙箱草稿（`filesDir/session_drafts/`），启动时按最终文件大小补写任务历史与接收历史；
发送方向只补任务历史并标记中断；MTA 逐条目提交后失败按已提交文件记录部分完成；接收临时区按协议分子目录。恢复只读，不自动续传（详见 `architecture/session-engine.md` §5.1）。

详见 [architecture/session-engine.md](architecture/session-engine.md)。

### 4.10 动态照片传输

动态照片的字节格式、发送目标与相册保存见 [architecture/live-photo.md](architecture/live-photo.md)。核心约束：MTA 发送按对端品牌自动生成单文件，双文件来源只发送静态主图；LocalSend 与网页发送统一使用 Google 单文件；接收保存时重建为鸿蒙 `MOVING_PHOTO`；两鸿蒙设备之间不使用 HandySend。

### 4.11 PermissionService — 运行时权限服务

`entry/src/main/ets/service/PermissionService.ets`

集中通知授权与蓝牙权限（`ohos.permission.ACCESS_BLUETOOTH`，user_grant，系统设置中归入「设备发现和连接」权限组）的查询、首次申请与权限引导，供启动流程与设置页共用：

- **查询**：`isNotificationPermissionGranted`（`isNotificationEnabledSync`）与 `isBluetoothPermissionGranted`（`checkAccessTokenSync`）；
  设置页「接收与发送」分组据此展示授权状态，便于定位「缺权限导致功能异常」
- **申请**：`requestNotificationPermission`（`requestEnableNotification`）与 `requestBluetoothPermission`（`requestPermissionsFromUser`）；两个接口仅首次调用弹窗，已授权或用户已拒绝后再次调用静默返回
- **引导**：`guideToNotificationSettings`（`openNotificationSettingsWithResult`，用户设置完成后才返回，便于调用方刷新状态；
  低版本回退 `openNotificationSettings`）、`guideToBluetoothPermissionSetting`（`requestPermissionOnSetting`，仅受理用户已撤销的权限，用于被拒后重新开启）与 `guideToAppPermissionSettings`（`startAbility` 跳转系统设置的本应用详情页，已授予权限的撤销入口）
- **串行排队**：所有申请经模块内串行链排队，同一时刻只发起一个系统弹窗，避免启动阶段多个权限申请同时弹出互相冲突。MTA 启动时的蓝牙权限申请（`MtaBleCommon.ensureBluetoothPermission`）委托本服务，与启动流程共用同一串行链
- **隐私声明守卫** `isPrivacyAgreed`（`privacyManager.getAppPrivacyMgmtInfo` + `getAppPrivacyResult`）：上架时启用了应用市场隐私托管服务，首次启动由系统弹出标准化隐私弹窗，其优先级高于权限申请弹窗，未签署时系统直接丢弃权限申请（不弹窗也不补弹）。
  启动流程据此把权限申请推迟到用户同意之后（`EntryAbility` 订阅隐私弹框签署结果公共事件触发，`onDestroy` 退订，状态判断与事件两条路径以 `startupPermissionRequested` 去重）。未接入托管服务时接口报错或 `type` 非 `FULL_MODE`，视为已签署，本地调试与未上架场景行为不变
- **接收服务补偿**：`onForeground` 的 `startMtaReceiveIfEnabled` 早于上述权限链路，隐私弹窗期间其蓝牙申请同样被丢弃，接收服务在「蓝牙权限被拒绝」分支停止；权限链路拿到蓝牙授权后补调一次 `startMtaReceiveIfEnabled`，保证首次启动即可拉起接收

### 4.12 演示模块（仅 `demo/virtual-devices` 分支）

`entry/src/main/ets/service/demo/` + `entry/src/main/ets/components/demo/`

仅存在于演示分支的虚拟设备与模拟传输模块：发送页注入九台虚拟设备，点击弹出场景菜单触发四类模拟场景
（收文件 / 收文本 / 发文件 / 发文本），会话经统一会话引擎登记，既有任务页、详情页、接收历史、
后台通知对模拟会话透明生效；任务中心与接收历史在冷启动即注入固定演示记录。
场景菜单内嵌语言切换组用于多语言截图切换，应用页面不引入任何演示可见元素。
注入点、适配器命令装饰、进度推进器与续期机制详见 [architecture/demo-module.md](architecture/demo-module.md)。

## 5. Rust NAPI 层

`handysend_core/rust/` 按业务域组织：桥接层（`bridge/`，纯逻辑，不依赖 runtime/NAPI，可脱离 napi feature 编译测试）、部分上游类型适配与隔离（`bridge/adapter/`；桥接层其余模块仍有直接 `localsend` 类型依赖）、NAPI 适配层（`napi/`，`napi` feature 门控）。
核心设计：runtime 归 NAPI 层管理、事件走 mpsc channel（关键事件走带 1 秒超时防护的发送路径、超时丢弃并告警，
高频非终值进度事件可丢弃）、adapter 以纯函数转换已纳入 adapter 的事件、错误与 DTO（上游类型尚未全部收敛到 adapter）、幂等且错误语义明确。

模块结构、架构关键决策、zip_stream 约束、事件系统、进度追踪、Web Share 架构、直读/直写收发、设备发现详见 [architecture/native-bridge.md](architecture/native-bridge.md)。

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

**关键点**：`--target x86_64-unknown-linux-gnu` 覆盖父目录 `.cargo/config.toml` 中的 OHOS 交叉编译目标；单元测试需额外加 `--no-default-features --lib` 避免链接 OHOS NDK。测试体系以纯函数单元测试为主力（零网络零 runtime），集成测试覆盖事件管道与配置矩阵，含 NAPI 封装完整性 guard 与跨层事件契约校验。

可通过 hvigor 任务在 DevEco Studio 侧边工具面板执行，详见 `docs/BUILD.md`。

### 7.3 CI/CD

Rust 桥接层测试（单元 + 集成）与 ArkTS 静态检查（codelinter）已接入 GitCode AtomGit Action 与 GitHub Actions 自动化流水线（ci.yml），push/PR 时自动执行 NAPI 封装完整性校验、格式检查、Clippy、单元测试、集成测试（上游测试由上游仓库自行维护，不在 CI 中运行）。
设备端 Instrument Test 暂未接入（需自托管 Runner）。详见 `docs/CI_CD.md`。

### 7.4 NAPI 封装完整性守卫 + 跨层事件契约

实现为 Rust 集成测试（`handysend_core/tests/src/integration/napi_guard.rs`，跨平台，`cargo test` 直接执行），含两个校验：

1. **NAPI 封装完整性**：从 `index.d.ts`（NAPI 构建产物，由 Rust `#[napi]` 生成）提取所有导出函数名，与 `NativeBridge.ets` 的 `import { ... } from 'handysend_core'` 块做差集。差集非空则报错。
2. **跨层事件契约**：解析 `model/NativeTypes.ets::parseNativeEvent` 各 case 分支读取的 payload 字段，与 Rust `BridgeEvent` 序列化契约表（见 `bridge/event.rs::test_all_event_variants_payload_contract`，同表双端校验）比对。任一端改动事件 tag/字段名（未同步对端）即报错。

**原则**：NAPI 层只导出 ArkTS 实际使用的函数，不存在"导出了但故意不封装"的情形。若某个 NAPI 函数 ArkTS 不需要，应删除该 `#[napi]` 导出（而非豁免）。

触发时机：CI `cargo test` + lefthook pre-commit 钩子（`handysend_core/rust/napi/**` / `NativeBridge.ets` / `model/NativeTypes.ets` / guard 测试本身变更时）。

新增 NAPI 函数时：在 `NativeBridge.ets` 添加封装；若 ArkTS 不需要，则不添加 `#[napi]` 导出。改动 `BridgeEvent` 或 `parseNativeEvent` 事件字段时：两端同步修改（契约测试会拦截单向改动）。

## 8. UI 架构

![ArkTS 应用层](images/arkts-layer.png)

> ArkTS 层主干：页面经视图模型调用 AppService 门面与各协议仓库，统一会话引擎汇总会话并驱动后台传输与通知。

### 8.1 页面路由

应用内导航采用组件导航（官方 UI 设计套件组件 HdsNavigation + NavPathStack + HdsNavDestination，官方推荐）：

- `MainTabFloating` 为唯一 `@Entry` 页面，根 `Stack` 承载路由导航容器 `HdsNavigation`（NavPathStack + 主页面标题栏）与宽屏侧边栏覆盖层、全局浮层（Tabs/侧边栏内容作为首页栏）
- 子页面为 `@ComponentV2` + `HdsNavDestination` 内容页，注册于系统路由表 `entry/src/main/resources/base/profile/router_map.json`（`buildFunction` 注册方式不变）
- 跳转：`pathStack.pushPathByName(路由名, params)`；返回：子页经 `HdsNavDestination().onReady` 获取 `pathStack` 后 `pop()`

| 页面 | 用途 |
|------|------|
| `MainTabFloating` | 主页（三个稳定一级区域：发送 / 任务 / 设置）+ 导航根容器 + 主页面标题栏 |
| `SessionDetailPage` | 唯一通用会话详情页：协议差异仅经适配器描述符、能力声明与可选插槽表达（详见 [architecture/session-detail-ui.md](architecture/session-detail-ui.md) §1） |
| `ShareLinkPage` | 网页传输：总开关启停、二维码/访问码/手动地址、允许上传与上传免确认 |
| `PortalPage` | 远程传输站点导航：内置与自定义站点的增删改、恢复默认与首次风险声明（详见 [architecture/portal-sites.md](architecture/portal-sites.md)） |
| `DeviceDetailsPage` | 设备详情 |
| `ReceiveHistoryPage` | 文件级接收历史（入口移入任务标题栏「更多」菜单，详见 [architecture/session-detail-ui.md](architecture/session-detail-ui.md) §2） |
| `VerifyPage` / `TroubleshootPage` | 验证/常见问题 |
| `HttpLogsPage` | 诊断日志页（实时浏览与导出） |

页面级实现细节按主题分列子文档：应用外壳（标题栏、安全区、页签栏、响应式）见 [architecture/shell-and-titlebar.md](architecture/shell-and-titlebar.md)；发送页与网页分享面板见 [architecture/send-page-ui.md](architecture/send-page-ui.md)；
任务页见 [architecture/transfer-center-ui.md](architecture/transfer-center-ui.md)；会话详情页与文件接收历史页见 [architecture/session-detail-ui.md](architecture/session-detail-ui.md)；设置页与本机信息见 [architecture/settings-ui.md](architecture/settings-ui.md)。

### 8.2 主页面结构

三大主页面顶部统一显示标题栏（标题随页签切换，层叠于内容之上；毛玻璃随内容滚动渐显），页内不重复标题与页面级入口；主入口持有三个页签的真实滚动控制器、发送页视图模型与任务视图模型，经参数下传给内容组件。

主页面首帧只构建壳层（导航 + 标题栏 + 空页签容器）：`aboutToAppear` 仅做形态相关的轻量同步（偏好读取、深链消费），三个页签的重量级内容与 `initAppService`、接收服务器启动、视图模型订阅、页签滚动绑定，经 `onPageShow` 首次触发的一次性守卫延后到首帧之后执行。

主页面按窗口形态选择首页栏内容，页面根容器与三个页签的内容组件树共用：

```
MainTabFloating（@Entry，页面根容器为 Stack，承载 HdsNavigation 与全局浮层）
├── HdsNavigation（路由根容器，沉浸式标题栏 + NavPathStack）
│   └── 首页栏内容区（按窗口形态二选一）
│       ├── 宽屏形态（lg/xl 且侧边栏菜单能力可用；13 寸等大平板竖屏同样适用）
│       │   └── 右侧内容列（左侧让出侧边栏宽度、顶部让出标题栏高度；Scroll/List 铺满列宽、内容超过 1200vp 时居中限宽；触摸标题贴边、指针标题与内容左右缘对齐）
│       │       └── HdsTabs（隐藏页签栏：barHeight 0、关闭默认分隔线、不可滑动切换）承载三个 TabContent
│       └── 其余形态（手机 / md 及以下平板竖屏 / 侧边栏菜单能力缺失）
│           └── HdsTabs（底部浮动页签栏）承载三个 TabContent
├── 宽屏侧边栏覆盖层（宽屏侧边栏形态常驻显示，含子页面，位于 HdsNavigation 与标题栏之上）
│   └── WidescreenSideBar（顶部留小间距，不重复绘制应用名）
│       └── HdsSideMenu：发送 / 任务 / 设置三项一级导航（任务项带数字角标）
└── 全局浮层：发送失败浮卡、待生效提示卡、拖拽悬停遮罩
```

三个 TabContent（宽窄两形态共用）：

```
├── SendContent (装配发送页；根 Stack 承载窄屏整页 Scroll / 宽屏落地页整页 Scroll / 宽屏两栏工作台，并作为收藏设备半模态面板 bindSheet 的宿主)
│   ├── SendContentZone  内容区（「要发送的内容」：类型入口六格与暂存列表；窄屏固定高度内容槽〔空态卡片按入口高度收高〕，宽屏 0 文件落地页 / 工作台左栏）
│   └── SendTargetZone   目标区（来源注册表驱动：来源标签/设备网格/收藏/刷新/空态；宽屏工作台右栏固定单列独立滚动，落地页全宽多列）
│       └── SendMethodZone 方式区（网页、远程传输图标入口 + 其它方式菜单）
├── TransferCenterContent (任务：合并会话列表〔进行中/待确认/终态可见窗口/历史，时间倒序，按会话标识去重〕 + 待确认交互 + 空态)
└── SettingsContent (按设置分组注册表装配 views/settings/ 各分区)
```

根 `Stack` 在两种形态下均承载导航容器（`HdsNavigation`），窗口形态只切换其首页栏内容，宽屏额外叠加常驻侧边栏覆盖层；宽屏侧边栏形态下子页面不全屏、在右侧内容列内推入，侧边栏与标题栏避让、标题下发规则见 [architecture/shell-and-titlebar.md](architecture/shell-and-titlebar.md) §3。

宽屏侧边栏选中项与内容区页签索引同源（`currentTabIndex`）：点击导航项经侧边栏视图组件上抛，子页面内点击先清空子页面栈，再保存旧页签滚动位置、调用页签控制器切换索引（切换动画开始时恢复目标页签滚动位置）并同步互传发现扫描可见性，与底部页签栏切换行为一致；点击当前模块回到当前模块根页面。
侧边栏「任务」项角标由 `MainTabViewModel.activeTransferCount` 驱动，口径为**非终态会话数**（进行中 + 待确认，与窄屏底部页签同源），为 0 时不显示。形态判定见 [architecture/shell-and-titlebar.md](architecture/shell-and-titlebar.md) §2。

主页根容器另承载两处全局行为：**新传输直达详情**——应用前台时收到新的待确认接收请求，直接逐条推入会话详情页（接收任务优先级高于当前页面，后到请求覆盖先到页面，用户逐条处理）；**通知深链**——点击后台传输终态或待确认通知时，仅一个任务的通知直达该任务详情、多任务合并的通知回到任务中心。
两种落点都先清空路由栈回到根、切到任务页签，详情落点再压入会话详情页。队列去重、前后台边界、弹层让位与深链解析细则见 [architecture/session-engine.md](architecture/session-engine.md) §10 与 [architecture/background-transfer.md](architecture/background-transfer.md) §3。

两处页签容器均显式指定 `index`（取自 `currentTabIndex`），使窗口跨断点导致页签容器重建后回到用户当前页签，标题栏文案与内容区保持一致；滚动位置的保存与恢复对滚动控制器读数做容错（控制器未绑定或已销毁时视为本次无有效位置，不向上抛出异常），断点切换过程中切换页签不会因读数失败而中断。
发送页视图模型同样由主入口持有，页签容器重建只重建内容组件，暂存列表等业务状态不随条件分支切换丢失。

主页面标题栏的标题与结束端菜单随页签索引驱动：

| 页签 | 标题栏内容 | 动作实现 |
|------|-----------|---------|
| 发送 | 标题「发送」+ 结束端「更多」溢出入口（收纳「本机信息 / 常见问题 / 诊断日志」三项） | 本机信息 → 半模态；常见问题与诊断日志 → 路由栈 |
| 任务 | 标题「任务」+ 文字型「多选」+「更多」溢出菜单；多选时切换为「未选择 / 已选择 n 项」+「全选 / 取消全选、删除」 | 文件接收历史 → 路由栈；清空任务历史 → 视图模型；多选 → 视图模型 / 壳层确认弹窗；返回 → 退出多选 |
| 设置 | 标题「设置」，无入口 | — |

设置页顶部显示标题栏，页内保留分组标题与既有分区顺序；分组构成、分区组件与半屏弹窗见 [architecture/settings-ui.md](architecture/settings-ui.md)。

发送页的设备展示与收藏口径、协议禁用提示分级、网页分享面板与远程传输入口见 [architecture/send-page-ui.md](architecture/send-page-ui.md)。

应用主页根容器作为全应用拖放目标接收统一拖拽数据（统一数据管理框架 UDMF）：根容器声明 `allowDrop`，任意页签与子页面拖入均可生效，放下后回到发送页并展示新加入的暂存内容；拖入文件夹经与文件夹选择、系统分享同源的扫描链路聚合为单个暂存条目；
拖入记录经 `model/DragDropParser.ets` 纯函数按 UTD 分流后由 `SendViewModel.applyDroppedContent` 复用既有暂存链路，与系统分享链路行为一致。解析分流规则、暂存去重、容错反馈与授权可靠性提示详见 [architecture/drag-drop.md](architecture/drag-drop.md)。

MTA（互传联盟）主流程接入复用上述统一列表：发现的互传联盟设备经 `DiscoveredDevice` 统一形状（`protocol = 'mta'`）合并进统一设备集，发送经 `MtaSendAdapter`、接收经 `MtaReceiveAdapter` 登记到统一注册表，对外身份品牌取自设置项「模拟品牌」。
接收支持三档自动确认（关闭 / 仅收藏设备 / 始终接收），配对判定按接收请求的发送者 ID 与收藏键 `mta:<发送者 ID>` 匹配；互传设备可收藏并在收藏面板管理与发送。发现扫描策略、来源标签与警告横幅、收发编排、自动确认与收藏、模拟品牌与文件信息保真详见 [architecture/mta.md](architecture/mta.md)。

### 8.3 应用外壳（标题栏 / 安全区 / 页签栏 / 响应式）

标题栏为全应用统一的沉浸式小标题栏（配置统一经 `common/ImmersiveTitleBar.ets` 工厂产出），层叠于内容之上、随滚动渐显渐变模糊，内容区样式两态同值；安全区按「内容根节点 → 中间节点 → 滚动容器」逐层扩展。
断点取系统窗口宽度断点（sm/md/lg/xl），宽屏形态为「常驻宽侧边栏 + 隐藏页签栏的内容区」，其余形态使用底部浮动页签栏；操作型页面不做整页居中限宽，仅宽屏侧边栏右侧列超过 1200vp 时居中限宽，页面内文本随卡片/内容区铺满；触摸设备标题栏贴可用区域边缘，指针设备（2in1）跟随内容居中偏移。

标题栏样式参数、逐层安全区链路、断点工具、宽屏侧边栏与页签栏滚动联动见 [architecture/shell-and-titlebar.md](architecture/shell-and-titlebar.md)。

### 8.4 设置页

设置页按「本机 → 传输方式 → 接收与发送 → LocalSend → 互传联盟（MTA）→ 网页传输 → 外观 → 更多」的使用频率顺序装配分组，可见的默认分组均渲染分组标题（动态注册分组仍可通过 `showTitle` 关闭标题渲染）；
「传输方式」分组集中提供 LocalSend / 互传 / 网页传输三个协议总开关，各协议分组为该开关下的详情设置，对应总开关关闭时该协议分组隐藏（总览开关保留）。
本机信息经发送页标题栏入口以半模态呈现，不作为设置分组。

分组注册表与分区组件内容、协议分组可见性过滤、本机信息面板与半屏弹窗见 [architecture/settings-ui.md](architecture/settings-ui.md)。

### 8.5 文件类型图标

发送页暂存列表（`SendContent`）与接收历史列表（`ReceiveHistoryPage`）的文件类型图标统一由 `utils/FileTypeIconUtil.ets` 的纯函数 `getFileTypeIconResource(isMessage, fileName, fileType)` 映射，判定链依次为：

1. 纯文本消息（isMessage）
2. image/video/audio MIME 前缀
3. MIME 精确匹配表（PDF / Office 与 WPS 文档 / OFD / 流程图 / 思维导图 / 压缩包 / 文本 / 代码 / APK / 可执行文件等分类）
4. MIME 缺失或为 `application/octet-stream` 时经 `MimeUtils.getMimeForFileName` 按文件名扩展名回退重试
5. 未知类型兜底

两处列表共用同一函数，保证同一文件图标一致。

图标资源为 `entry/src/main/resources/base/media/` 下的彩色 PNG，命名 `ic_file_*`（message/image/video/audio/pdf/word/excel/ppt/ofd/flow/mindmap/archive/txt/code/apk/exe/unknown 共 17 个），仅放 `base` 限定符目录、无 dark 变体（彩色图标自带底色）：

- 发送页暂存列表中非媒体图标 40vp 直接显示（无灰底容器）
- 接收历史沿用 `DesignTokens.size.thumbSm` 尺寸居中
- 图片/视频条目优先显示缩略图，类型图标仅作缩略图缺失或未就绪时的回退

`MimeUtils.getMimeForExt` 的映射表覆盖常见文件格式及流程图/图表格式的识别（pom/vsd/vsdx/drawio/eddx/pos，六者统一显示流程图图标 `ic_file_flow`）。

### 8.6 空态

空态（列表或内容为空时的提示）统一由 `components/EmptyState.ets` 的 `EmptyState` 组件承载。
该组件不引用视图模型、页面或业务服务，依赖 `common/DesignTokens.ets`、`common/Typography.ets`、`common/TypographyStore.ets`、
`utils/ResourceUtil.ets`、`utils/AccessibilityUtil.ets` 等通用模块、颜色资源与 `model/Types.ets` 的通用类型；
调用点只传文案、开关、焦点与入口配置，不各自内联字号、颜色、内边距与对齐。

- **视觉基准**：主标题 `DesignTokens.regularFont.subtitleM` + `FontWeight.Medium` + `text_primary`；副提示 `DesignTokens.regularFont.bodyS` + `text_secondary`（条件引导类提示由 `hintColor` 传入语义色），两者间距 `DesignTokens.space.tiny`；水平方向始终居中，副提示缺省时不渲染
- **占满高度**：`fillHeight` 开启时占满可用高度并垂直居中（诊断日志页整页空态、收藏面板空态与发送页宽屏设备区空态使用）；空态需与列表首行同位时，由调用点在组件外挂该页的左右页边距与首元素顶部间距（文件接收历史页取 16vp，与主页、发送页、设置页同一口径）
- **面板高度统一**：卡片型空态的面板最小高度统一取 `DesignTokens.size.emptyStateMinHeight`(120vp)，使高度不随文案行数与窗口宽度（窄屏折行）变化。非卡片型空态不套卡片，由所在容器按内容高度或整段居中排布（如 Web 分享页整段居中、会话详情时间线按内容高度）
- **可选地址入口**：`linksHint` 提供说明文案，`links` 传入地址条目（名称 + 完整地址）；地址区在操作入口之后（无操作入口时位于空态文案之后），以说明文案 + 每条地址两行（名称在上、完整地址在下）展示，说明文案与名称用三级文字色、地址用蓝色、长地址允许任意字符折行，整块可点击；
  打开方式由调用点通过 `onLinkClick` 决定。发送页空态的副提示分行列出可能原因，并在语义边界显式换行、不在句中折行；
  LocalSend 来源空态与有已启用设备来源的多来源全空总空态给出客户端下载入口（标签「下载 LocalSend」及国内加速地址，下载页内同时声明可访问时优先从官方地址下载），无已启用设备来源的总空态不附下载入口，副提示与顶部禁用提示同义或互补
- **卡片按该页条目形态跟随**：`useCard` 开启时套用与同页条目同款卡片（`radius.lg` + 1vp `border_light` 边框 + `card_background` 背景）；左右内边距与条目文字对齐取 16vp，上下取 32vp。条目是卡片的场景（任务页、设置页与网页设置的网络接口半模态、文件接收历史页、发送页设备区常规空态）开启；
  条目非卡片的场景（诊断日志页、收藏面板）、页面背景上的整段空态（Web 分享页）、已被卡片包裹的空态（会话详情时间线）与宽屏设备区外层已绘制卡片的空态保持关闭，避免第二层卡片与双重内边距。

调用点：

| 位置 | 文件 | useCard | fillHeight |
|------|------|---------|------------|
| 任务页列表行级空态 | `views/transfer/TransferCenterList.ets` | 是 | 否 |
| 设置页网络接口半模态空态 | `views/settings/NetworkSettingsSection.ets` | 是 | 否 |
| 网页设置网络接口半模态空态 | `views/settings/WebSettingsSection.ets` | 是 | 否 |
| 文件接收历史页空态（与列表首行同位） | `pages/ReceiveHistoryPage.ets` | 是 | 否 |
| 诊断日志页整页空态 | `pages/HttpLogsPage.ets` | 否 | 是 |
| 发送页设备区常规空态（带条件引导）与无来源空态 | `components/send/SendTargetZone.ets` | 是 | 否 |
| 发送页设备区宽屏空态（外层自绘满栏卡片） | `components/send/SendTargetZone.ets` | 否 | 是 |
| 收藏面板空态 | `views/FavoriteDevicesSheet.ets` | 否 | 是 |
| Web 分享页段落内空态 | `pages/ShareLinkPage.ets` | 否 | 否 |
| 会话详情时间线空态 | `views/transfer/SessionTimeline.ets` | 否 | 否 |

### 8.6.1 警告与错误横幅

警告/错误/信息横幅统一由 `components/NoticeBanner.ets` 的 `NoticeBanner` 组件承载：按 `NoticeBannerTone`（warning / danger / info）取语义前景色、浅底色与柔和描边色；
调用点只传标题、正文/补充说明、操作文案与回调、关闭开关、是否自绘卡片表面（置于自定义弹窗背板上时关闭）与是否带浮层阴影。视觉契约与新增描边 token 见 [design/COLOR_SYSTEM.md](design/COLOR_SYSTEM.md) §3。

### 8.7 色彩体系

采用 HarmonyOS NEXT 官方系统 Token 色值（宇宙蓝/雪域灰 + 官方 brand、warning、alert、confirm 语义色），浅/深色通过 `base`/`dark` 同名颜色资源成对覆盖；
品牌色按角色拆分为 `brand_solid`（实底/填充/进度/访问码块）、`brand_text`（中性背景上的文字/图标/链接/选中态）、`brand_soft_bg`（浅底）与 `brand_border`（信息横幅柔和描边），深色 `brand_solid` 保留单一对比切换点；
语义色按 `success_*`、`warning_*`（含 `warning_border`）、`danger_text`/`danger_solid`/`danger_bg`/`danger_border` 使用，组件不得在语义角色之外内联色值，不含独立的网页第二强调色。
内置网页分享页 CSS 变量按 [design/COLOR_SYSTEM.md](design/COLOR_SYSTEM.md) §4 的角色映射与 App 颜色资源同步取值
（网页端警告横幅使用 1px 实色 `--harmony-warning` 描边，不使用 App 的柔和语义描边 token）；
完整角色表、对比度口径与「已知坑」见该文档。

### 8.8 无障碍与适老化

无障碍语义、分组与嵌套聚焦约定、主动播报与去重、焦点管理、键盘激活、触控热区、字体缩放配置与适老化约定、三语资源及验收清单见 [design/ACCESSIBILITY.md](design/ACCESSIBILITY.md)。
响应式字号按设备/窗口显示档与页面内容密度分档（密集档 `DesignTokens.font`、常规档 `DesignTokens.regularFont`），由 `common/Typography.ets` 与 `common/TypographyStore.ets` 提供；
应用级字体缩放通过 `AppScope/app.json5` 引用 `AppScope/resources/base/profile/configuration.json` 启用跟随系统并设置最大放大档位，
构建说明见 [BUILD.md](BUILD.md) §10.3。

## 9. 状态管理

采用 V2 状态管理（@ComponentV2 体系）：

- 页面级状态：`@Local`（持有 `@ObservedV2` ViewModel，`@Trace` 属性变化驱动精准 UI 刷新）
- 子组件参数：`@Param`（引用语义）
- 子组件回调：`@Event`
- 列表渲染：`Repeat` + `.each()/.key()`
- 弹窗：DialogV2（ConfirmDialogV2/AlertDialogV2/CustomContentDialogV2）经 `openCustomDialog({ builder })` 打开；C 类自定义弹窗保留 DialogService（`@Builder` + `openCustomDialog`）
- 业务/共享状态：ViewModel 属性（@ObservedV2 + @Trace）+ Repository 模块变量（SSOT）
- 跨组件通知：Repository 事件总线（`subscribe`/`unsubscribe`/`notifyChange`）+ FavoritesService 回调（`FavoritesService` 另导出 `renameFavorite`/`restoreDefaultAlias`/`removeFavorites`/`canRestoreDefaultAlias` 等收藏管理接口，供收藏面板消费）
- 统一会话状态：`TransferSessionRegistry` 为唯一事实源；`TransferSession`/`SessionFile` 为 `@ObservedV2` 且进度/状态字段标 `@Trace`，列表条目按行内刷新（`Repeat` 键稳定，避免整行重建）
- 会话生命周期通知：注册表复用 `AppCore` 变更总线发布 UI 变化；接收完成的交付信号（相册保存与文本展示）仍经一次性读取接口由 AppService 暴露给 ViewModel（详见 [architecture/session-engine.md](architecture/session-engine.md) §3「唯一通知入口」）
- 任务：`TransferCenterViewModel` 从注册表读取全部会话与任务历史并合并为单一列表（进行中/待确认/终态可见窗口/历史按会话时间倒序、按统一会话标识去重），按会话状态展示与操作；行序列构建、行内展示与多选口径见 [architecture/transfer-center-ui.md](architecture/transfer-center-ui.md)
- 新会话感知与通知深链：`MainTabViewModel` 经 `start()`/`stop()` 订阅同一变更总线（与任务列表同源同时机刷新任务入口数量与待确认计数），出现新待确认会话即通知主页面在应用前台逐条推入会话详情页；
  通知点击意图经 Want 参数承载，冷启动与热启动统一解析后置位 `AppService` 一次性导航信号，落点按「单任务进详情、多任务回任务中心」选择；系统分享接收复用同一信号（目标 `send`，落点为发送页，见 §4.1）。
  队列去重、前后台边界、弹层让位与信号消费细则见 [architecture/session-engine.md](architecture/session-engine.md) §10，通知点击目标与落点口径见 [architecture/background-transfer.md](architecture/background-transfer.md) §3
- 任务入口数量：`MainTabViewModel.activeTransferCount` 取 `TransferSessionRegistry.getUnfinishedCount()`（非终态 = 进行中 + 待确认），窄屏底部页签与宽屏侧边栏共用同一字段，口径一致
- 会话动作口径：`model/transfer/TransferSession.resolveSessionActions(stage, capabilities, isText)` 为唯一事实源，任务列表行（`TransferCenterViewModel.rowActions`）与会话详情页（`SessionDetailViewModel.canConfirm`/`canDecline`/`canCancel`）共用；
  待确认文件会话为「确认/拒绝」、待确认文本消息会话为「关闭/复制」、任意方向进行中（含发送「等待对端接收/确认」）为「取消」（判定细节见 [architecture/session-engine.md](architecture/session-engine.md) §3「会话动作口径」）
- 通用详情页：`SessionDetailViewModel` 读注册表会话 + 适配器展示描述符/能力声明 + 时间线，速度/ETA 由 `SpeedEstimator` 派生（不可用时以占位符呈现），`meta` 汇总完整传输信息且实时会话与历史条目统一取数；
  会话回收、历史只读摘要等降级规则见 [architecture/session-detail-ui.md](architecture/session-detail-ui.md) §1
- 发送页：`SendViewModel` 点击设备即创建会话并发送，不维护单/多目标模式与内联进度；暂存内容默认保留（可选「发送成功后自动清空暂存」与「点击设备发送后自动进入任务详情」）
- 跨页面共享 URIs：`setPendingSharedUris`/`consumePendingSharedUris` inbox
- 持久化偏好：`PreferencesUtil` 按用途分三个**相互独立的存储文件**——应用设置（含设备身份、网络名单、收藏）`handysend_settings`、任务历史 `handysend_session_history`、文件接收历史 `handysend_receive_history`（历史为高频写且体积随条目增长，与设置的低频小写入隔离）；
  除诊断日志页的「记录详细日志」独立持久化开关（默认值由 `DiagnosticLogService.ets` 的持久化读取与 `Logger.ets` 的 `BuildProfile.DEBUG` 回退决定）外，其余设置项默认值集中定义于 `model/SettingsDefaults.ets`（默认值唯一事实来源，Repository 初始值/回退值、ViewModel 初始值与「恢复默认」、视图层非默认值判断均引用该常量）
- 历史保留容量与存储：任务历史目标 `SESSION_HISTORY_CAPACITY`（条）、硬上限 `SESSION_HISTORY_MAX_ENTRIES`，文件接收历史 `RECEIVE_HISTORY_CAPACITY`（文件），集中定义于 `model/HistoryCapacity.ets`（唯一事实源）；
  两者**计数单位不同且不可换算**（任务历史按会话、接收历史按文件），接收历史定位为「最近文件快捷入口」而非完整传输档案。分段存储的段键布局、裁剪与旧布局兼容、内容版本号 `getHistoryRevision` 的语义见 [architecture/session-engine.md](architecture/session-engine.md) §5

## 10. 权限

| 权限 | 说明 |
|------|------|
| `ohos.permission.INTERNET` | 网络访问 |
| `ohos.permission.GET_NETWORK_INFO` | 获取网络信息 |
| `ohos.permission.GET_WIFI_INFO` | WiFi P2P 状态查询与连接（MTA 收发：建组/查组/p2pConnect 入组/本机 MAC/网络快照） |
| `ohos.permission.ACCESS_BLUETOOTH` | BLE 广播/扫描/GATT Server/GATT Client（MTA 主流程收发） |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | dataTransfer 长时任务（后台传输服务，见 §4.7） |
| `ohos.permission.FILE_ACCESS_PERSIST` | Picker URI 授权持久化（任务历史中的文件在临时授权过期 / 应用重启后仍可读取，见 [user-file-access](architecture/user-file-access.md)） |
| `ohos.permission.SET_WINDOW_TRANSPARENT` | PC/2in1 与平板自由窗口设置主窗口容器背景色（系统标题栏底色），normal 级系统授权、API 20+（见 [shell-and-titlebar](architecture/shell-and-titlebar.md) §3） |

`module.json5` 声明 `dataTransfer` backgroundModes。

除上表 `requestPermissions` 声明的权限外，应用还使用通知授权（Notification Kit）：首次启动弹窗申请，授权状态经 `PermissionService`（§4.11）查询。后台传输的实况进度通知（§4.7）与后台关注通知（§4.8）依赖该授权——拒绝后通知发布失败、角标不显示，但后台传输不受影响，仅在通知栏不可见。
通知授权与「设备发现和连接」（蓝牙）权限的状态展示与设置入口位于设置页「接收与发送」分组：
未授权时点击先申请；已授权后通知项直接拉起通知设置关闭，设备发现和连接权限因系统只允许对已撤销的权限拉起设置弹窗，
点击跳转系统设置的本应用详情页，返回应用时重新回查状态。

注册的 skill：主屏启动 (`ohos.want.action.home`) + 系统分享接收 (`ohos.want.action.sendData/sendMultipleData`)

## 11. 功能特性

- **传输**：文件传输、图片传输、剪贴板共享、文本发送、传输取消、HTTPS 加密传输、校验和（SHA-256）、传输保真（局域网与互传联盟两条链路均采集并在接收端还原源文件修改时间）、后台续传（后台存在活跃传输时申请或保持 dataTransfer 长时任务并以实况通知展示聚合进度，覆盖 LocalSend 收发、MTA 收发与 Web 下载批次/上传；
  网页访问不延长进入后台时开启的固定 5 分钟保活窗口（仅在保活任务空闲且窗口未过期时补启动）；删通知即取消全部传输，见 §4.7）
- **发现**：UDP 组播 + HTTP 子网扫描设备发现、收藏设备
- **用户文件访问**：各入口单次选择上限由 `MAX_PICK_SELECT_NUMBER` 统一控制（文件、图库两个 Picker 入口），Picker URI 选择后持久化授权、访问前激活，暂存句柄在发送、校验和与网页分享间复用（详见 [architecture/user-file-access.md](architecture/user-file-access.md)）
- **网页**：网页传输总开关 + 允许上传子开关（总开关控制自研网页服务，与 LocalSend 服务器生命周期无关）、二维码 + Web Send 浏览器下载（网页鸿蒙高保真风格 + 手动文本内联预览；页头可切换主题与语言，偏好保存在浏览器本地）、Web Upload（浏览器上传文件 / 发送文本，支持把文件拖入页面；
  仅文本按文本消息、混合内容按文本文件发送）、网页独立加密传输（HTTPS）、本次访问码（6 位数字，分享面板展示）、仅影响展示地址的网络接口筛选与面板地址选择器（多接口时区分热点与 Wi-Fi，并提示所选网络接口需与他人处于同一网络）、端口（默认 53310，可自定义，占用时回退临时端口且实际端口仅在本次进程内复用）；
  网页下载批次经统一会话注册表展示，扫码或通过访问码的下载直接放行（只记访问日志），下载批次可在任务页结束；网页上传仍按上传免确认开关在任务页确认
- **远程传输**：发送页站点导航页汇集随包内置与用户添加的第三方传文件站点（可添加、编辑、删除与恢复默认），点击卡片经确认后交给系统浏览器打开；站点数据全部本地，应用不承载网页内容也不代理文件（详见 [architecture/portal-sites.md](architecture/portal-sites.md)）
- **接收**：自动确认请求（off/paired/on，文本消息同样按模式决策，纯文本消息自动接收时复制到剪贴板并在屏幕中央提示，文本与文件混合的请求不写剪贴板）、相册保存（SaveButton 安全控件 + MediaAssetChangeRequest，无需 WRITE_IMAGEVIDEO 权限）、接收历史（含 savedToGallery 标记）、指纹验证（Material Icons 图标体系 + SHA-256 哈希对齐 LocalSend v1.18）
- **互传联盟（MTA）**：基础收发（发送页按设备来源标签发现并单目标发送互传联盟设备，含原生文本；
  应用前台按「允许接收」开关接收互传联盟设备传输，自动确认三档（关闭 / 仅收藏设备 / 始终接收）决定是否跳过确认，落盘并按真实类型写入接收历史）、互传设备收藏（收藏键为发送者 ID，收藏面板在线直发、离线需附近重新发现）
- **系统集成**：深色模式、外部分享、文件中转站拖入（跨应用统一拖拽 UDMF，文件/文件夹/图片/文本/链接）、PC 关闭二次确认（2in1 有传输点 X 弹出继续/退出确认，无传输直接退出，见 §4.1）

统一会话详情页向对端会话展示（接收显示发送方/来自、发送显示接收方/发送到），列出文件清单与逐文件独立进度条及状态（等待/传输中/已完成）；发送页设备条目只承担发现与选择、不内联展示进度（进度与状态只在任务与详情页呈现）；
接收端因 LocalSend v2 协议单活动上传会话限制，向并发发送方呈现"对方忙，请稍后重试"的可操作反馈。

## 12. 注意事项

1. **浮动 Tab 栏**：使用 HdsTabs + barFloatingStyle，要求 API >= 23
2. **文件导出依赖用户交互**：DocumentViewPicker 选择保存位置
3. **ohrs 路径限制**：Windows 不支持含空格路径，需符号链接
4. **MaterialIcons 字体**：Flutter SDK 的 MaterialIcons-Regular.otf 注册为自定义字体，用于指纹图标渲染
5. **沉浸式标题栏**：标题栏配置必须经 `common/ImmersiveTitleBar.ets` 工厂产出，页面不得内联模糊/层叠/滚动参数，也不得设置标题栏不透明背景色（会覆盖滚动模糊）；滚动模糊要求逐页签绑定当前真实滚动控制器
6. **安全区扩展逐层设置**：`expandSafeArea` 只作用于当前组件，滚动容器内的延伸须从内容根节点到滚动容器逐层配置，否则滚动后失效
7. **用户文件不复制、不生成缩略图缓存**：发送与任务历史均引用原文件 URI，依赖持久化授权；详情页缩略图按需解码（仅可视区与预加载行持有内存），不写磁盘，避免大批量传图时占用应用空间
