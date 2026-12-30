# 无障碍与适老化设计约定

> 隶属 UI 设计体系；项目全貌见 [ARCHITECTURE.md](../ARCHITECTURE.md) §8.8。
> 实现事实源为 `entry/src/main/ets/utils/AccessibilityUtil.ets`、各页面/组件的无障碍属性、三语资源与 `AppScope` 字体缩放配置。

## 1. 角色、分组与嵌套层级

- 纯图标可点击控件必须同时设置 `accessibilityRole(AccessibilityRoleType.BUTTON)`、`accessibilityText`、`focusable(true)`、`focusBox` 与键盘激活；
  动态文本需解析为字符串后再传入 `accessibilityText`。
- 文本按钮、行与卡片使用系统控件或聚合语义：整块可点容器使用 `accessibilityGroup(true)` + 角色 + 显式名称，避免只有分组而无可读文本。
- 分组容器内需要独立操作的按钮（收藏、信息、更多、帮助、行内动作等）必须显式设置 `accessibilityLevel('yes')`，不得被父级分组拦截；父级同时提供完整摘要。若真机出现朗读重复，改用拆分同级操作区的方案。
- 会话详情设备卡作为单一 `BUTTON` 焦点，读屏摘要用 `a11y_sentence_separator` 拼接对端名称、展示状态与标识信息。
  有标识时沿用 `a11y_fingerprint_row` 播报标识类型、首尾缩略值与查看完整动作；无标识时用 `a11y_no_device_identifier` 明确播报无设备标识，点击不弹窗。
  焦点框使用 `a11yFocusBoxStyle()`；徽标行内的状态徽标设 `accessibilityLevel('no')` 避免与整卡摘要重复播报，超长时在剩余宽度内换行。
- 纯装饰图标、图片、进度环与装饰性容器使用 `accessibilityLevel('no')`；不得隐藏有业务含义的状态文本或操作入口。功能性图标保留角色与名称，不设为 `no`。
- 信息类键值行统一为一个无障碍节点朗读「标签 + 当前语言分隔符 + 值」（`formatKeyValueAccessibilityText`）：本机信息、设备详情与会话详情的普通信息行（含结果行）及点击查看全文的长值行采用同一套播报逻辑，标签与值不拆成不同焦点。
- 无点击行为的业务图形（如网页传输二维码）以对应语义角色与名称保留独立焦点，内部装饰内容静音。
- 自定义可点击 `Row`/`Column`/`Stack` 需补 `focusable(true)`、`focusBox(a11yFocusBoxStyle())`、`onKeyEvent` 与 `onClick`，键盘与触摸走同一动作；
  系统 `Button`、`Toggle`、`MenuItem` 等不重复添加键盘激活逻辑。

## 2. 状态语义

- 开关优先由整行承载可读标签与状态：使用 `accessibilityGroup(true, { stateControllerId, actionControllerId })` 关联内部 Toggle，
  或整行设置 `accessibilityRole(SWITCH)` 与状态描述；帮助图标需保留独立焦点。
- 多选/复选控件使用 `accessibilityChecked`，不混用 `accessibilitySelected`；非多选态的列表行不显式声明勾选状态，避免朗读过期状态；
  视觉复选框通过 `stateControllerId` 与行状态桥接并设置 `focusable(false)`。
- 展开/折叠、进程阶段与探测状态使用 `accessibilityStateDescription`（最低支持版本可用），状态变化后重新读取需反映最新文案。
- 弹窗、半模态与错误提示优先通过 `defaultFocus` / `accessibilityDefaultFocus` 让标题或首输入可理解地获焦；
  系统 `AlertDialogV2`、`CustomContentDialogV2`、`ConfirmDialogV2` 以系统默认焦点为基础，应用只通过公开属性补充，不伪装全局焦点拦截。
  错误文案同时进入 `accessibilityDescription` 与主动播报路径，同一错误的重复朗读风险需在设备上确认后收敛为一套。

## 3. 主动播报与去重

- 统一经 `AccessibilityUtil` 的 `announceForAccessibility` / `announceResource` 播报；只对关键状态变化与操作结果播报：待确认、终态、失败浮卡、警告/错误横幅、保存/复制/删除/改名/恢复默认别名、无操作提示。
- 禁止对传输进度 tick、日志追加、扫描动画等高频变化逐帧播报；进度与阶段变化通过可聚焦文本朗读。
- `NoticeBanner` 仅在可见区域变化到 `currentRatio > 0` 时播报；同实例按完整文本去重，跨实例共享稳定 episode key 时先比较文本：相同文本只同步基准不重复播报，不同文本视为新内容播报并更新记录。
- 警告条件真正消失或切换时由调用方结束 episode（`endNoticeEpisode` 或调用方按当前有效展示 key 清理），不依赖组件卸载清理；共享 key 与优先级条件需与所有入口的显示条件保持一致，避免误清或残留抑制。
- 系统 Toast 与主动播报可能重复；设备验收时若确认重复，只保留一路并记录判定规则。失败浮卡仅播报每会话一次的通用终态，避免与失败卡片重复。

## 4. 焦点管理

- 需要承接焦点的节点使用稳定 `id`；删除、清空、多选切换或弹窗关闭后通过 `requestFocusAfterLayout` / `runAfterLayout` 在布局刷新后聚焦下一逻辑项、触发入口或空态节点。
- 待执行焦点请求按组件 owner 隔离：同组件新请求覆盖旧请求，组件销毁、被页面覆盖（`onHidden`）或 overlay 收起时取消自身挂起请求；过期回调不得执行动作。
- 自绘弹层与半模态关闭通过按钮、遮罩、返回键与 overlay 路径清理活动弹窗状态并只安排一次焦点回归；
  主要依托 `openCustomDialog` 的 `onDidDisappear` 与 `bindSheet` 的 `onDisappear`，系统模态弹窗的默认焦点与关闭回归以设备实测为准。
  确认删除由业务动作统一决定后续焦点，避免与关闭回调重复。
- 说明气泡不启用遮罩，空白点击收起时不抢焦点，经触发按钮或气泡内操作显式关闭时回归触发按钮；
  半屏选项需要继续弹出确认弹窗时先等半屏 `onDisappear` 再打开确认框，对异步弹窗 id 做代次校验并清理待确认状态；
  overlay 收起或组件销毁时跳过关闭动画期间的焦点回归；系统权限申请弹窗不误报，实际跳转系统权限设置前主动播报一次。
- 动态列表删除使用锚点策略：单项删除优先聚焦被删项之后仍存活的逻辑项，其次前一项；批量/清空按布局刷新后最新可见索引定位并夹紧范围；锚点超出虚拟列表可见/已缓存窗口时回退当前窗口，不请求未挂载节点。
- 半模态或断点重建后按实际渲染条件选择回归目标（仍溢出的查看全部入口、主列表暂存项或空态入口），不指向不存在的节点。
- 焦点框统一使用 `a11yFocusBoxStyle()` 的品牌色样式，保证 2in1/外接键盘焦点遍历可见。

## 5. 键盘可达

- 自绘交互控件通过 `handleKeyboardActivation(event, owner, controlKey, action, allowEnter)` 处理 Enter、小键盘 Enter、Space 与 DPAD_CENTER；
  `allowEnter` 默认 `true`，`tabStop` 容器传 `false` 将 Enter 留给系统进入内部子控件；
  `controlKey` 使用控件稳定标识或条目身份（条目 URI、会话 ID、指纹等），同一控件过滤长按重复 Down，Up 释放，并以定时器作为最终保障清理挂起状态。
- 组件销毁时调用 `clearComponentAccessibilityState(owner)` 清理按下状态与待执行焦点请求；焦点转移及 `runAfterLayout` 执行回调前释放挂起确认键状态，避免焦点切换后拦截下一次确认键。
- 展开卡片行内动作按钮保留原生 Button，不额外绑定 `onKeyEvent` 阻止冒泡：实测给 Button 添加 `onKeyEvent` 会拦截原生 Enter/Space 激活；原生 Button 自行消费确认键且不触发行点击，Tab/方向键导航保持不变。
- 菜单类入口以显隐状态支持键盘打开，并在 `onDisappear` 中收起；纯视觉指示控件（非整行点击的 Checkbox、加密行视觉 Toggle）设为 `focusable(false)`，由宿主行承接焦点与动作。
- 自绘可点击容器必须在 `.onClick`（或同义点击/手势处理）之后设置 `.focusable(true)`；实测在 2in1 1.45x 下，`.focusable(true)` 置于 `.onClick` 之前会被 Tab 焦点遍历跳过，Space/Enter 激活也不会被容器承接。
- 含内部独立可聚焦控件（帮助图标、更多、收藏/信息、随机/系统、行内动作按钮等）的自绘行或卡片，仅在子控件实际可聚焦时设置 `.tabStop(true)`；
  条件与子控件渲染条件一致，多选态、探测态、紧凑无动作卡等没有可聚焦子控件的状态不启用，此时依赖 `.focusable(true)` 直接进入 Tab 顺序。
- `tabStop` 容器遵循 ArkUI 焦点语义：Enter 进入内部第一个可聚焦子控件、Tab 在子控件间移动、Space/DPAD_CENTER 激活容器行动作；
  容器 `onKeyEvent` 不消费 Enter，避免与系统进入子控件冲突，并只处理父行 Space/DPAD_CENTER 以防重复触发。单层自绘行仍由 Enter/Space/DPAD_CENTER 直接激活。

## 6. 触控热区

- 视觉尺寸与点击热区解耦：按钮、图标与卡片保持紧凑视觉比例，不为了统一热区高度撑高布局；热区通过 `responseRegion` 利用周围行内留白、分隔线间距与卡片内边距向外扩展。
- 主要操作按钮（通知横幅、任务卡动作、服务启停、浮层按钮）采用紧凑视觉高度（如 `DesignTokens.size.inlineButton` 与组件基准），
  使用 `constraintSize({ minHeight })`、自适应内边距与两行文案，不因大字体固定裁切；热区按实测尺寸生成且不小于视觉尺寸，
  尽量接近 `DesignTokens.size.thumbSm`，纵向受限时向左右空白扩展。
- 带 `labelStyle` 的 Button 在 `labelStyle.font` 中显式使用当前响应式字号（统一经 `buttonLabelStyle` 构造），避免 Button 默认 16fp label 字体覆盖字号 token；
  紧凑操作按钮（通知横幅、任务卡动作、服务启停）使用 `ControlSize.SMALL` 与对应 `bodyS` 字号，标准通栏与弹窗按钮使用 `regularFont.bodyM`。
- 图标按钮以图标本体直接参与布局并保持原有间距，交互图标视觉尺寸固定不随系统字体缩放；热区以图标为中心对称扩展，不得与相邻控件热区重叠（保留可见间隔），也不得侵入相邻文本入口；焦点框跟随视觉控件。
- 整行点击的开关行由整行承接热区；非整行点击的 Toggle 以 `responseRegion` 扩展命中范围并保持视觉位置不变；
  密集单行信息行（整行可点击查看全文、可长按复制）按行边界作为交互热区，不向相邻行扩展以防重叠误触；独立设置项长值行保持 `DesignTokens.size.thumbSm` 最小行高。
- 热区扩展受结构高度或相邻控件限制时接受实际可用的热区，不强行达到 `DesignTokens.size.thumbSm`；多个按钮并排、标题行含关闭按钮等场景按可用留白做非对称扩展并保留相邻热区间隔，触控目标不得小于自身可视区域。
- 文本按钮、输入框与带文字的列表行使用最小高度和自适应内边距，不使用会裁切大字的固定高度；输入框最小高度遵循热区约束，文本可换行或依密度限制字号。
- 可随两行或多行文案增高的文本按钮不保留固定高度的 `responseRegion`，由 `AccessibilityUtil` 的居中、垂直与非对称扩展工具按实测布局尺寸动态生成，随文案增高同步扩大；胶囊按钮用横向内边距保持胶囊比例，不得回退为固定视觉高度。
- 随换行增高的单行文本链接（如网页传输手动地址）按实测布局高度生成自适应 `responseRegion`，不改紧凑行距；焦点框跟随文本布局高度，属于保留间距的显式取舍。

## 7. 字体缩放与适老化

- 应用通过 `AppScope/app.json5` 的 `configuration` 引用 `AppScope/resources/base/profile/configuration.json`，
  启用 `fontSizeScale: "followSystem"` 与 `fontSizeMaxScale: "1.75"`；配置进入构建产物，设备端系统字体档位切换的实时生效与页面回归作为设备大字体走查项验证。
  构建与配置说明见 [BUILD.md](../BUILD.md) §10.3。
- 响应式字号在 `common/Typography.ets` 定义三档显示档（手机、`TYPOGRAPHY_TABLET_MIN_SHORT_SIDE_VP` 平板档与 `TYPOGRAPHY_LARGE_MIN_SHORT_SIDE_VP` 大屏档；2in1 按窗口宽度分档），
  并提供密集档 `DesignTokens.font` 与常规档 `DesignTokens.regularFont` 两套 token：平板与大屏常规档在密集档基础上 `subtitleL/M/S`、`bodyL/M/S`、`captionM` 各 +1fp，
  手机档常规与密集同档（较原始基准正文/辅助/说明 +1fp）；标题仅随显示档微调，图标与展示字形固定。
- 主页面在窗口尺寸变化时经 `TypographyStore.syncTypographyForWindow` 同步显示档，仅档位变化时更新 `@ObservedV2`/`@Trace` 字号 token；旋转、折叠与自由窗口缩放后自动跨档。
  系统 `followSystem` 与 `fontSizeMaxScale` 在显示档字号之上继续生效；图标使用 `DesignTokens.size.*` 与 `font.iconInline/iconXs` 等固定尺寸 token 并限制字体缩放，不随文字分档膨胀。
- 页面按内容密度选用字号：密集档用于发送页、任务卡片、接收历史、会话文件清单、诊断日志、设备卡片、紧凑通知横幅、主页面拖拽悬停提示与各类徽标等紧凑内容；
  常规档用于设置页、表单/弹窗/帮助气泡、空态、FAQ、会话详情头部/信息/时间线/操作、设备详情与验证页、网页分享与远程传输站点导航/站点卡片、收藏半屏等规律页面。
- 发送页空态下载链接的标签与地址在手机档通过 `Typography.emptyStateLinkFontSize` 较常规辅助字号小 1fp，避免长地址在末尾折行；平板与大屏保持基准字号。
- 文本承载容器采用最小高度与内边距，不使用固定 `lineHeight` 裁切标题、摘要或正文；按钮与行容器允许随字号增高；关键标题、主文案与输入区域允许换行，必要时放宽 `maxLines` 而非截断。
- `SendContent` 多行文本弹窗的 TextArea 保留 `TEXT_DIALOG_INPUT_HEIGHT` 分档可视高度与内部滚动（属于多行输入区而非单行输入框），字号仍随系统缩放；
  `SendContentZone` 窄屏暂存内容槽与类型磁贴网格仍按既有槽高公式计算布局，文案两行与行高最小化后的挤压/滚动表现列为大字体设备走查重点。
- 密集元数据在不影响主流程可读性的前提下可限制组件级 `maxFontScale`（如固定占比列宽的时间戳与级别列、缩略图内小角标）；具体位置以代码为准，固定尺寸图标的缩放上下限见上。
- 未设置组件级 `maxFontScale` 的 Text 统一受应用级 1.75 上限约束；需要提高局部上限（如 2 倍）时须先完成大字体走查并记录依据，不得随意放开。
- 其余单行密集元数据（任务/历史徽标、数量/速度/百分比/时间、单行信息行、站点徽章等）保留单行省略并统一受应用上限约束，大字体走查时确认可读与省略可接受。
- 图标与图片不随字体缩放改变尺寸；布局在大字体下优先纵向扩展，避免图标与文字重叠。
- 会话详情设备卡的对端名称为单行省略的显式例外：保持卡片紧凑高度与徽标行布局；读屏仍读取完整名称，详细名称可在设备详情页查看，卡片内不换行。

## 8. 三语资源

- 新增无障碍文案同步维护 `base`（英文）、`zh_CN`（简体）与 `zh_Hant`（繁体）三份 `element/string.json`，键集一致、无重复键、占位符（`%s`/`%d`）一致且参数顺序一致。
- 播报与拼接使用 `ResourceUtil.resolveTextSync` / `getStringSync` 自动解析并应用 `$r` 参数；不硬编码中文/英文，不把“按钮”“双击即可”等控件类型或操作提示写入语义文本。
- 句子分隔符与键值分隔符统一使用 `a11y_sentence_separator` / `a11y_key_value_separator` 等资源；可读文本与无障碍摘要引用同一组资源，避免多语言下顺序或标点分叉。
- 已知例外（待后续无障碍专项统一）：`ReceiveHistoryPage`、`SessionFileList`、`FavoriteDevicesSheet` 与 `TransferCenterViewModel`
  的摘要拼接仍使用 `segments.join(', ')`；修改这几处摘要拼接时须同步更新 `AccessibilitySummaryTest` 的摘要断言。

> Lint 规则启用与逐条评估原则：`code-linter.json5` 将 `@correctness/accessibility-label-check`、
> `@correctness/accessibility-focus-redundancy-check` 与 `@correctness/accessibility-type-redundancy-check` 设为 `warn`，
> 每次修改 `.ets` 后运行 `devecocli check lint`，新增告警逐条评估；豁免明细与设备验收清单属过程材料，
> 见 `temp/docs/accessibility-lint-exemptions.md` 与 `temp/docs/accessibility-device-acceptance-checklist.md`。
