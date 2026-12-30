# 运行时权限与首次启动引导

> `PermissionService`、首次启动权限引导半屏与 MTA 权限门的实现细节。
>
> 主文档 `docs/ARCHITECTURE.md` §4.11 保留运行时权限服务的概述；本文记录时序、契约与易错点。

## 1. PermissionService

`entry/src/main/ets/service/PermissionService.ets`

集中通知授权与蓝牙权限（`ohos.permission.ACCESS_BLUETOOTH`，user_grant，系统设置中归入「设备发现和连接」权限组）的查询、申请与设置页引导。

- **查询**：`isNotificationPermissionGranted`（`isNotificationEnabledSync`）与 `isBluetoothPermissionGranted`（`checkAccessTokenSync`）；设置页「接收与发送」分组据此展示授权状态，权限引导评估与 MTA 权限门也据此判断
- **申请**：`requestNotificationPermission`（`requestEnableNotification`）与 `requestBluetoothPermission`（`requestPermissionsFromUser`）；两个接口仅首次调用弹窗，已授权或用户已拒绝后再次调用静默返回
- **串行排队**：所有申请经模块内串行链排队，同一时刻只发起一个系统弹窗，避免通知与蓝牙权限申请同时弹出互相冲突；该队列只服务用户明确点击触发的申请（引导弹窗与设置页权限项）
- **引导**：`guideToNotificationSettings`（`openNotificationSettingsWithResult`，用户设置完成后才返回，便于调用方刷新状态；低版本回退 `openNotificationSettings`）；
  `guideToBluetoothPermissionSetting`（`requestPermissionOnSetting`，仅受理用户已撤销的权限，被拒后用于重新开启）与 `guideToAppPermissionSettings`（`startAbility` 跳转系统设置的本应用详情页，已授予权限的撤销入口）
- **隐私声明守卫**：`isPrivacyAgreed`（`privacyManager.getAppPrivacyMgmtInfo` + `getAppPrivacyResult`）。上架时启用了应用市场隐私托管服务，首次启动由系统弹出标准化隐私弹窗，其优先级高于权限申请弹窗；未签署时系统直接丢弃权限申请（不弹窗也不补弹）。
  未接入托管服务时接口报错或 `type` 非 `FULL_MODE`，视为已签署，本地调试与未上架场景行为不变
- **隐私签署事件订阅**：`subscribePrivacyStateChanged` / `unsubscribePrivacyStateChanged` 单订阅封装 `usual.event.PRIVACY_STATE_CHANGED`，用于隐私未签署时等待用户同意后再评估权限引导。
  订阅完成后主动复查 `isPrivacyAgreed()`，避免同意事件早于订阅完成而漏收；复查回调异常时退订并通知不可用；订阅在途被取消时在创建回调中立即退订；创建或监听失败时清空回调并通知 `onUnavailable`
- **启动权限申请**：`requestStartupPermissions` 依次申请通知与蓝牙权限并返回 `StartupPermissionResult`（`privacyAgreed` / `notificationGranted` / `bluetoothGranted`）；隐私未签署时不发起申请并返回可区分结果

## 2. 首次启动引导

`entry/src/main/ets/pages/MainTabFloating.ets` + `entry/src/main/ets/views/PermissionGuideSheet.ets` + `entry/src/main/ets/model/PermissionGuideRules.ets`

- **持久化状态**：`SettingsRepository.isPermissionGuideShown` / `setPermissionGuideShown` 读写 `PreferencesUtil.KEY_PERMISSION_GUIDE_SHOWN`，写入后立即 `flushNow`；标记只表示首次启动权限引导已处理（已展示或权限本已齐全）
- **启动准备时序**：`MainTabFloating` 首帧就绪后等待 `AppService.initAppService` 返回的启动准备 Promise（启动清扫解析默认接收目录会短暂拉起系统目录授权 picker 模态 UIExtension，期间 overlay 禁止挂载 SheetWrapper）。
  `initAppService` 同步抛错、Promise 异常或超时（`STARTUP_PREP_TIMEOUT_MS`）同样放行后续调度，启动准备落定后延迟 `PERMISSION_GUIDE_SHOW_DELAY_MS` 再评估展示
- **超时与真实落定修正**：超时先放行调度尝试展示作为降级保障；真实 Promise resolve/reject 到达时若仍在等待延迟评估，清除旧定时器并按真实落定时间重新计时。
  若此前仅因超时展示且半屏未触发 `onAppear`，由 `shouldResetUnmountedGuideAfterStartupResolved` 判定并延迟确认挂载动画结果，仍未挂载才复位 `isShowPermissionGuideSheet` 并重新调度，避免 picker 未退出时挂载失败后状态永久为真阻塞后续导航，也避免误取消正在挂载的半屏
- **生命周期**：`permissionGuideTimer` 在 `onPageHide`、组件销毁时取消，调度与评估均要求前台状态；回到前台后由 `onPageShow` 或变更总线回调重新调度
- **隐私未签署与重试**：评估前由 `shouldWaitForPrivacy` 判定是否等待隐私签署；未签署时不展示也不写标记，订阅隐私签署结果事件。
  等待隐私期间每次调度重试订阅；若已变为已签署则清理等待标记、退订并继续调度；订阅创建完成时主动复查已签署并回调；订阅不可用时清除等待状态并按 `PRIVACY_SUBSCRIBE_MAX_RETRIES` 做有上限的延迟重试，之后依赖下一次调度重试
- **展示条件**：已记录标记、引导展示中、非前台、等待隐私时直接跳过；通知与蓝牙权限均已授予时记录标记并跳过展示；有权限缺失才展示 `bindSheet` 半屏，并在 `onAppear`（实际展示完成后）写入已展示标记，避免挂载失败或提前退后台消耗标记
- **半屏交互**：`buildPermissionGuideSheetOptions` 固定 `SheetSize.FIT_CONTENT`、`showClose: false`、`dragBar: false`，`onWillDismiss` 不调用 `dismiss`、`onWillSpringBackWhenDismiss` 始终 `springBack`，仅允许弹窗内两个按钮关闭。
  底部按钮左右并排：「暂不开启」在左（次要），「开启所需权限」在右（主操作）；按钮带 `accessibilityText`；内容外层用 `Scroll` 适配极端尺寸与大字号，最大高度由 `sheetContentMaxHeightVp` 约束（为标题栏与系统安全区预留空间）
- **按钮回调**：点击「暂不开启」关闭半屏并补办被暂缓的待确认会话详情与导航。「开启所需权限」调用 `requestStartupPermissions`：隐私未签署时保留半屏等待；蓝牙授权后补调 `startMtaReceiveIfEnabled`；随后 `triggerRefresh` 并关闭半屏；申请期间按钮禁用避免重复弹窗
- **延迟导航**：引导半屏展示期间 `tryOpenPendingSessionDetail` 与 `handlePendingNavigation` 直接返回并保留队列/信号，关闭半屏后再补开待确认会话详情或处理导航，避免页面被半屏遮挡
- **系统权限申请时机**：启动流程、前台传输变化、MTA 自动启停等自动/事件路径均不发起系统权限申请；通知与蓝牙权限只由引导弹窗按钮、设置页权限项等用户点击入口触发

## 3. MTA 蓝牙权限门

- `MtaRepository.canAutoStartMtaReceive(mtaEnabled, receiveEnabled, bluetoothGranted)` 为自动/事件路径的纯决策门：三项均满足才允许启动接收服务
- `startMtaReceiveIfEnabled` 使用该决策门，未满足时复位 `receiveDesired` 并仅记录日志；`performStartReceive` 启动前再次校验 `isBluetoothPermissionGranted()`，未授权时复位 `receiveDesired` 并跳过
- `MtaReceiveService.startServiceInternal` 只校验 `isBluetoothPermissionGranted()`，不调用系统权限申请；未授予时设置错误并停止启动
- 蓝牙权限经首次启动引导弹窗、互传空态「开启权限」或设置页权限项授予后，由对应入口补启 MTA 接收服务（引导弹窗调用 `startMtaReceiveIfEnabled`，互传空态与设置页授予成功后调用 `applyMtaReceiveEnabled`）
- 蓝牙权限未授予时，发现扫描跳过起扫并安排有界退避重扫；权限授予后由重试补偿启动扫描
- **互传空态权限引导**：发送页互传来源空态及合并空态互传联盟分区在蓝牙权限未授予时展示「开启权限」主操作；按钮仅在用户点击后申请蓝牙权限，被拒后引导权限设置，授权后补启接收、启动发现扫描并刷新页面。
  空态分区判定规则见 [session-engine.md](session-engine.md) §7.1，MTA 状态优先级见 [mta.md](mta.md) §2.3；设置页「设备发现和连接」权限项保持常显，互传总开关关闭时不展示互传来源空态，连接警告与「允许接收」不重复提示

## 4. 设置页权限入口

`entry/src/main/ets/viewmodel/SettingsViewModel.ets` + `entry/src/main/ets/views/settings/GeneralSettingsSection.ets`

- 通知权限项：未开启时点击先申请，仍被拒则拉起通知设置半模态/系统设置页；已开启时点击拉起通知设置以便撤销
- 设备发现和连接项：未授予时点击先申请，仍被拒则拉起权限设置弹窗；已授予时跳转系统设置本应用详情页；授予成功后补启 MTA 接收服务
- 权限状态在设置页加载与变更总线刷新时重新查询系统状态

## 5. 隐私声明弹窗真机验证

- 本地调试包或未接入隐私托管时 `getAppPrivacyMgmtInfo` 报 1006700003，`isPrivacyAgreed()` 按已签署处理；模拟器不支持隐私管理服务，普通调试看不到隐私弹窗属正常现象
- 未上架或需本地真机验证时，可在 debug 包的 `entry/src/main/module.json5` 临时添加 `module.metadata`：`appgallery_privacy_hosted` 设为 `1`，`appgallery_privacy_link_privacy_statement` 配置 https 隐私声明链接，可选配置 `appgallery_privacy_link_user_agreement`；
  在真机可用应用市场与联网状态下经 hdc 安装即可模拟隐私托管。验证后必须移除这些临时 metadata，不随发布配置提交
- 验证步骤：全新安装启动后系统先弹标准化隐私弹窗，签署前日志显示等待隐私且不出现权限引导半屏与系统权限弹窗；点击取消应用退出，重启仍弹隐私弹窗；点击同意后系统发出 `usual.event.PRIVACY_STATE_CHANGED`，应用退订并展示首次权限引导半屏且不自动弹权限
- 重复验证可通过调试入口调用 `privacyManager.disableService()` 撤销同意记录，再 force-stop/重启应用，无需重复上传应用市场测试版本
