# 跨层契约索引

> 本表仅为跨层不变式与契约的导航索引：规则正文以各权威章节与代码为准，不在本表复制规则；新增或修改契约时先改权威章节，再更新对应索引项。
>
> 隶属 [ARCHITECTURE.md](../ARCHITECTURE.md) §4.9 / §9；统一会话实现细节见 [session-engine.md](session-engine.md)，事件与原生层见 [native-bridge.md](native-bridge.md)。

| 契约 | 一句话摘要 | 权威文档章节 |
|---|---|---|
| 统一会话状态单一事实源 | 会话状态的单一事实源（SSOT，Single Source of Truth）为 `TransferSessionRegistry`；UI、后台长时任务与通知聚合、批量操作只读注册表，协议事件经适配器写入 | [session-engine.md §1](session-engine.md#1-核心模型与不变式) |
| 会话动作判定（`resolveSessionActions`） | 任务列表行与详情页共用 `resolveSessionActions` 作为唯一动作判定入口，按适配器能力声明分发，不适用动作为空操作 | [session-engine.md §1](session-engine.md#1-核心模型与不变式) |
| 展示状态与动作分离（`displayStageOf`） | 列表徽标与详情页共用 `displayStageOf` 判定展示状态，动作可用性仍按真实 `stage` 判定 | [session-engine.md §1](session-engine.md#1-核心模型与不变式) |
| 终态判定权与终态可见窗口 | 终态判定权归协议适配器；注册表负责终态后的可见窗口、归档与回收，同标识重建时取消挂起的回收定时器 | [session-engine.md §2](session-engine.md#2-生命周期与终态) |
| 成功归档的路径前置条件 | 成功终结前至少一个文本类文件必须已有最终 `path`；路径是历史只读态读取正文的唯一依据，失败、取消与拒绝不要求路径 | [session-engine.md §1](session-engine.md#1-核心模型与不变式)、[§6](session-engine.md#6-协议适配器) |
| 活跃 / 非终态 / 可清除计数 | 活跃只计进行中（后台任务与通知）；非终态为进行中 + 待确认（任务入口角标）；可清除为历史条数 + 已终态可见会话数（清空历史与多选） | [session-engine.md §1](session-engine.md#1-核心模型与不变式)、[§2](session-engine.md#2-生命周期与终态)、[background-transfer.md §1.1](background-transfer.md#11-数据源) |
| 后台保活窗口与网页访问补启动 | 保活长时任务使用固定窗口，不因传输或网页访问延长；网页访问仅在条件满足且窗口未过期时补启动，不创建统一会话 | [background-transfer.md §1.2](background-transfer.md#12-传输驱动启停) |
| 发送文本保留集 | 删除或清空任务历史时只清理未被保留集引用持有的发送文本副本；接收文本目录由接收历史管理，暂存列表不单独纳入保留集 | [transfer-center-ui.md §5](transfer-center-ui.md#5-清空任务历史与文件联动清理) |
| 文本统一存储（文本即文件） | 各链路文本内容一律写为文件，会话与历史只保存路径与元数据，正文只存在于文件与其路径 | [session-engine.md §4](session-engine.md#4-文本与文件) |
| 预准备缓存失效 | 预准备缓存（prepared items cache）与暂存区内容指纹绑定，暂存内容变更或自动清空生效即失效；仅替换缩略图不失效 | [repositories.md「预准备缓存（prepared items cache）与失效」](repositories.md#预准备缓存prepared-items-cache与失效) |
| 跨层事件载荷双端契约 | 事件统一为 camelCase type + JSON payload；`BridgeEvent` 序列化契约表与 `parseNativeEvent` 分支双端校验，任一端改动事件 tag 或字段名即报错 | [ARCHITECTURE.md §7.4](../ARCHITECTURE.md#74-napi-封装完整性守卫--跨层事件契约)、[native-bridge.md「事件推送」](native-bridge.md#事件推送) |
| NAPI 封装完整性守卫 | `index.d.ts` 导出函数与 `NativeBridge.ets` import 块做差集，非空即报错；ArkTS 不需要的 NAPI 函数须删除导出而非豁免 | [ARCHITECTURE.md §7.4](../ARCHITECTURE.md#74-napi-封装完整性守卫--跨层事件契约) |
| fd 所有权 | 发送调用正常返回后 Rust 对所有传入 fd 负全责（含失败与取消路径），调用抛错时由 ArkTS 关闭且 Rust 不重复关闭；Web 下载原始 fd 归 ArkTS，Rust 只 `dup` 副本消费 | [native-bridge.md「直读/直写收发」](native-bridge.md#直读直写收发无沙箱中转拷贝)、[「关键设计」](native-bridge.md#关键设计) |
| 历史容量与分段存储 | 容量常量集中于 `model/HistoryCapacity.ets`；任务历史按会话、接收历史按文件独立裁剪；任务历史分段存储、有界 FIFO、按会话标识幂等归档与读取时校验修复 | [session-engine.md §5](session-engine.md#5-任务历史sessionhistorystore) |
| 接收确认与明文降级风险确认边界 | 待确认接收会话的确认/拒绝走 `resolveSessionActions`；明文降级风险确认在建立会话前按协议协商触发，不修改全局加密设置，重试沿用本次运行内确认记录 | [session-engine.md §1](session-engine.md#1-核心模型与不变式)、[repositories.md「协议协商（优先加密 + 明文确认）」](repositories.md#协议协商优先加密--明文确认) |
| 网页页面准入与外发授权 | 二维码能力令牌与本次访问码并列门禁，任一通过即放行；无门禁仅测试或旧调用放行并告警 | [session-engine.md §8](session-engine.md#8-web-分享链路)、[native-bridge.md「Web Share 架构」](native-bridge.md#web-share-架构) |
