# 应用外壳：标题栏、安全区、页签栏与响应式

> 沉浸式标题栏、安全区逐层扩展、断点体系、宽屏侧边栏与浮动页签栏的实现细节。
>
> 主文档 `docs/ARCHITECTURE.md` §8.3 保留概述；页面路由与主页面骨架见主文档 §8.1 / §8.2。

## 1. 沉浸式标题栏与安全区扩展

全应用统一的顶部表现：

- 标题栏配置统一由 `common/ImmersiveTitleBar.ets` 的 `buildImmersiveTitleBar()` 产出（标题文案 + 可选结束端菜单 + 可选形态覆盖项），页面不得内联模糊/层叠/滚动参数；主页面与全部路由子页面共用同一份配置
- 标题栏采用小标题模式（`HdsNavigationTitleMode.MINI` / `HdsNavDestinationTitleMode.MINI`），层叠于内容之上，并把标题栏设为组件级安全区（`enableComponentSafeArea`），使内容区自动按实际标题栏高度避让而无需预置高度常量
- 宽屏主界面按形态关闭组件级安全区开关（见 §3），子页面沿用上述默认配置；主页面与子页面标题栏起始/结束内边距统一由 `common/Breakpoints.ets` 计算：触摸设备贴可用区域边缘（宽屏侧边栏形态贴侧边栏右侧固定边距），指针设备（2in1）跟随内容居中偏移；滚动模糊与终点背板宽窄一致
- 背景为**沉浸式渐变模糊**：`scrollEffectOpts` 配置 `enableScrollEffect` + `ScrollEffectType.IMMERSIVE_GRADIENT_BLUR` + 起止偏移（`blurEffectiveStartOffset`/`blurEffectiveEndOffset`）+ `blurStrategy: BlurStrategy.ENABLE`；起始态不显背板，滚动到结束偏移时达到最终强度。
  模糊生效策略强制使能：自适应策略仅在最高（精美）档位使模糊生效，非最高档位下模糊不生效，强制使能保证各档位下均为半透明模糊
- **内容区样式两态同值、终点态背板沿用组件默认**：两态 `contentStyle` 取同一份——标题色取页面主/次文字色、菜单与返回按钮背板取卡片背景色、图标取页面主文字色，避免滚动时标题在"文字色 ↔ 反差色"间突变、图标与背板同色不可辨；
  滚动终点态**不配置** `backgroundStyle`，背板沿用组件默认值（`sys.color.comp_background_gray`，随深浅色适配）——系统在快速滚动时会暂停背板模糊的采样与渲染，该默认背板承担此时的遮挡兜底，避免背后内容清晰透出
- **通透悬浮观感来自系统沉浸光感材质**：标题栏样式配置 `systemMaterialEffect`（`materialType` 取 `ADAPTIVE`，仅组件级开启，不改变应用内其他组件外观），材质作用于标题栏的按钮/交互区域，与作用于背板的滚动模糊互补共存；`materialLevel` 先经设备材质能力探测决定，能力缺失或探测失败时降级为默认档位并记 warn
- **菜单图标以资源引用传入、使用组件默认档位**：图形修饰对象自带固定字号会掩盖档位设置（放到最大档位也毫无变化）；最大档位会使无背板约束的主页面按钮过大
- **内容穿透依赖逐层关闭裁剪**：滚动容器、页签容器与其内容容器（后两者 `clip` 默认为真）均须不裁剪，列表类还需配合预加载数量（第二参为真）使滚出视口的条目仍参与绘制；否则内容无法进入标题栏区域、背板下无内容可透出
- 滚动驱动来自 `bindToScrollable([当前滚动控制器])`：主页面逐页签绑定当前页签的真实控制器（嵌套底部页签时必须逐页签绑定，否则滚动模糊丢失），子页面绑定自身滚动容器
- 运行环境能力判定（`canIUse`）缺失时关闭滚动动态过渡，标题栏取起始样式；材质档位探测以同一能力判定为前提，探测失败时降级为默认档位

安全区扩展只作用于配置它的当前组件、不会向父/子组件传递，且仅当组件边界与避让区重合时生效，因此按「内容根节点 → 各直接中间节点 → 滚动容器 → 内容」**逐层**配置 `expandSafeArea([SafeAreaType.SYSTEM], [TOP, BOTTOM])`（绘制级扩展，布局仍避让系统安全区；滚动容器内的延伸若不逐层补齐，滚动后会失效）。
摄像头挖孔区域默认不属于系统避让区，页面默认不避让挖孔：`module.json5` 配置模块级 metadata `avoid_cutout=true` 后，挖孔区域按避让区处理，横屏时左右侧挖孔由系统默认布局避让，页面左右页边距（`getPageMargin`）叠加在避让区之内；`expandSafeArea` 仅作用于 `SafeAreaType.SYSTEM` 的上下边缘，不扩展到挖孔区域。
各载体链路：

| 载体 | 层级链 |
|------|--------|
| 主页 | `HdsNavigation` → `Stack` → `Column` → `HdsTabs` → `TabContent` → `Row` → 内容组件内部链 |
| 发送页 | 根 `Stack` → 窄屏 `Scroll` / 宽屏 `Column`（两栏列表各自滚动） |
| 设置页 | 根 `Scroll` |
| 任务 | 内容根 `Column` → 列表容器 → `List` |
| 子页面 | `HdsNavDestination` → 各中间容器 → 滚动容器 |

顶部模糊载体与内容避让均由标题栏承担，底部避让沿用既有做法（内容区底部预留/偏移、`List.contentEndOffset`），全面屏手势导航下页面背景延伸至屏幕边缘、无白色条带。

## 2. 断点体系

断点基于系统窗口宽度断点（`@Env(SystemProperties.BREAK_POINT)`，类型 `uiObserver.WindowSizeLayoutBreakpointInfo`），覆盖手机/平板/折叠屏/PC（2in1）各形态。宽度断点区间：sm `[320,600)`、md `[600,840)`、lg `[840,1440)`、xl `[1440,+∞)`。

- **断点工具**（`common/Breakpoints.ets`）：`WidthBreakpointType<T>`（四档取值，xs 归入 sm 档）、`isNarrowWidth`/`isWideWidth`、`getPageMargin`（页面边距）、`isTabletPortrait`（平板竖屏，发送页保持单栏）、`isWidescreenSideBarLayout`（宽 lg/xl 即侧边栏，13 寸等大平板竖屏同样适用，md 及以下与窄屏用底部页签，窗口高度不参与判定）；`WIDESCREEN_CONTENT_MAX_WIDTH_VP`（宽屏侧边栏右侧列内容容器上限 1200vp）、`getPageContentMaxWidth`、`getPageContentOffsetVp`、`getPageTitlePaddingVp`（触摸贴边/指针跟随内容的标题栏内边距）、`isPointerInput`
- **弹窗布局**（`common/PopupLayout.ets`）：`getSheetLayout`（呈现类型与宽屏侧边栏形态一致：有侧边栏时居中，宽度按断点档位并受窗口宽封顶；无侧边栏时底部全宽；半模态高度不设自定义上限）、`useFitContentSheetHeight`（居中/底部矮屏用 `FIT_CONTENT`，底部非矮屏用 `MEDIUM`）、`getDialogMaxWidthVp`（确认/输入/长文本对话框宽度档位并受窗口宽封顶）、`getDialogContentMaxHeightVp`、`getHelpPopupWidthVp`
- **响应式字号**（`common/Typography.ets` / `TypographyStore.ets`）：按手机、10 寸左右平板、超大平板/13 寸+ 笔记本三档显示档
  （阈值取 `TYPOGRAPHY_TABLET_MIN_SHORT_SIDE_VP`、`TYPOGRAPHY_LARGE_MIN_SHORT_SIDE_VP` 与 `TYPOGRAPHY_LARGE_MIN_2IN1_WIDTH_VP`）提供密集/常规两套响应式字号；
  主页面窗口尺寸变化时经 `syncTypographyForWindow` 同步，仅显示档变化时更新 `@ObservedV2`/`@Trace` token；图标尺寸使用固定 `DesignTokens.size.*` token 并限制字体缩放
- **页面壳层辅助**（`common/PageLayout.ets`）：`isWidescreenSideBarActive`（套件能力 + 宽屏侧边栏判定）、`getSubPageSidebarInsetVp`（子页面内容列左侧让出侧边栏宽度）、`getSubPageContentMaxWidth`（仅侧边栏右侧列限宽 1200vp，其余全宽）、`getSubPageTitlePaddingVp`（子页面标题栏起止内边距）
- **导航形态**：宽度为 lg/xl 且 `canIUse('SystemCapability.UIDesign.HDSPattern.Standard')` 可用 → 首页栏为「常驻宽侧边栏 + 隐藏页签栏的内容区」两段式布局（见 §3），13 寸等大平板竖屏同样适用；其余情况（手机 / md 及以下平板竖屏 / 能力缺失）→ 底部浮动水平页签栏（见 §4）
- **子页面形态**：宽屏侧边栏形态下侧边栏常驻（含子页面），子页面不全屏，在右侧内容列内推入并让出左侧侧边栏宽度；标题栏同样让出侧边栏宽度（触摸贴边、指针跟随内容偏移）；非侧边栏形态子页面保持全屏推入。操作型页面不做整页居中限宽（10 寸平板竖屏等 md 及以下不强制 800vp 限宽），页面内文本随卡片/内容区铺满，不做文本块内部限宽
- **发送页布局**：窄屏为单栏纵向滚动（内容区与目标区上下排列）；宽屏（lg/xl，且内容区实际可用宽度满足每栏最小宽度 `SEND_WIDE_MIN_COLUMN_WIDTH_VP` 370vp + 栏间隔）切换为两栏工作台：横幅位于两栏上方，左栏内容 / 暂存、右栏目标设备，两栏各占约一半宽度（间隔随宽度断点加宽），各占满可用高度并独立滚动。13 寸等大平板竖屏虽有侧边栏但保持单栏（不切双栏），暂存区按窗口高度反算可见行数（最多 8 行）。手机 / 阔直板 / 阔折叠横屏等横向空间不足的窗口保持单栏纵向滚动与底部浮动页签栏。宽屏两栏条件成立且 0 文件时先显示全宽落地页（入口六列一行 + 设备区全宽），选中首个文件后切换为两栏工作台；不满足两栏条件时 0 文件为空态卡片（按磁贴面积决定是否六列一行）+ 下方设备区。宽屏下整页不由单一 `Scroll` 承载（落地页仍为整页 Scroll），标题栏滚动控制器绑定沿用壳层传入的列表控制器；
  空态六列一行按磁贴面积不小于手机竖屏 3×2 磁贴参考面积判断（横向矮窗固定六列）；大屏竖屏单栏（非窄屏宽度 + 高宽比 ≥ 1.2，含 10 寸与 13 寸平板竖屏）暂存可见行数按窗口高度反算并限制 4~8 行（13 寸约 8 行），空态卡片与暂存卡片高度拆开
- **设备列表**：`SendTargetZone` 使用 GridRow/GridCol 栅格；宽屏工作台右栏固定单列，窄屏与宽屏落地页按内容区实际宽度与最小卡片宽度计算 1~3 列（不直接按窗口宽度断点）。设备条目与任务页任务行同款，逐条为独立卡片（`card_background` + `radius.lg` + 1vp 边框），外层不设包裹卡片；
  设备区空态沿用任务页、接收历史页的卡片模式，为整区提供明确边界；宽屏右栏空态改以同款满栏卡片居中承接
- **弹窗宽度**：统一约束最大宽度（`constraintSize`）
- **PC（2in1）窗口**：`module.json5` orientation 配置 `auto_rotation_restricted`；运行时按 `deviceInfo.deviceType === '2in1'` 调用 `window.setWindowLimits` 约束最小窗口尺寸，并调用 `windowStage.setWindowRectAutoSave(true)` 启用系统主窗口尺寸与位置记忆（该功能默认不启用；按上次关闭时状态恢复，自由窗口保留大小/位置且超出工作区回弹，最大化/沉浸式/最小化沿用之前状态）
- **深色模式**：完整 `dark/` 资源覆盖

## 3. 宽屏侧边栏形态

宽屏下首页栏为「左侧侧边栏覆盖层 + 右侧内容列」两段式结构（见主文档 §8.2）：侧边栏作为根 `Stack` 顶层节点挂在 `HdsNavigation` 之后，绘制与点击命中都优先于横跨全宽的标题栏；宽屏侧边栏形态下侧边栏常驻显示（含子页面），不增加子页面入口，当前顶级模块高亮不变。
子页面（`HdsNavDestination`）在宽屏侧边栏形态下不全屏，内容列左侧让出侧边栏宽度，在右侧内容列内推入；点击侧边栏其他模块清空子页面栈并切到目标模块根页面，点击当前模块回到当前模块根页面，系统返回只回退子页面栈；非侧边栏形态子页面保持全屏推入。
侧边栏宽度取 `DesignTokens.size.widescreenSideBarWidth`（固定宽度，不折叠、不拖拽调宽），顶部留小间距（`DesignTokens.space.sm`）后直接排布导航菜单，底色与页面背景一致（`app.color.page_background`）、右侧以 `border_medium` 细竖线分隔（与页面背景同色系时 `border_light` 对比过弱）；不重复绘制应用图标与应用名（PC/2in1 应用名由系统窗口标题栏承载）。
导航菜单为 `HdsSideMenu`，其导航图标以系统符号（`sys.symbol.*`）+ `SymbolGlyphModifier` 承载，随选中 / 未选中态着色；内容区页签栏隐藏（`barHeight` 0、`divider({ mode: DividerMode.NONE })` 关闭默认分隔线且不可滑动切换）。
`HdsSideMenu` 首次挂载时会以当前选中项回调一次 `action` 与 `$selectedIndex`（非用户操作）；侧边栏须等挂载回调结束后才接受选择回调，否则窗口在底部页签与侧边栏形态间切换、侧边栏条件挂载时会误触发侧边栏选择回调并清空子页面栈。
当前通过 `setTimeout(..., 0)` 延后启用，依赖挂载初始化回调先于该定时器触发；若 `HdsSideMenu` 回调时机变化需重新确认。
隐藏页签栏时 HdsTabs 仍会绘制 TabBar 与 TabContent 的 1px 默认分隔线，带底部系统导航条安全区的设备会在安全区上沿露出横线，须显式关闭。

宽屏下标题栏不对内容区做自动避让（`enableComponentSafeArea` 关闭），滚动模糊与背板与窄屏一致（内容滚动经过标题栏下方时呈现渐变模糊背板，不出现内容与标题直接重叠）；右侧内容列自行预留等于标题栏高度的顶部避让（`DesignTokens.size.widescreenTitleBarHeight`）并左侧让出侧边栏宽度。
标题栏起止内边距由 `getPageTitlePaddingVp` / `getSubPageTitlePaddingVp` 统一计算：触摸设备贴可用区域边缘（无侧边栏贴屏幕边、侧边栏形态贴侧边栏右侧固定边距），指针设备（2in1）跟随内容居中偏移并与内容左右缘对齐；宽屏侧边栏右侧列超过 `WIDESCREEN_CONTENT_MAX_WIDTH_VP`（1200vp）时内容在右侧列内居中，否则铺满右侧列；非侧边栏形态内容全宽、不做整页居中限宽。
侧边栏覆盖层与页面背景同样声明绘制级安全区扩展，使底色与页面背景延伸至底部系统导航条区域，不出现空白带或异色带。

主内容组件（`SendContent` / `SettingsContent` / `TransferCenterContent`）的 Scroll/List 本体铺满可用内容列，仅滚动内容按最大内容宽度居中限宽（内层左右留白取 `内容居中偏移 + 断点页边距`，由主页面下传 `contentSidePadding`）；子页面滚动内容按 `getSubPageContentMaxWidth` 限宽（侧边栏形态 1200vp，其余全宽），左右页边距同口径。
滚动条状态由 `ScrollBarUtil.getPageScrollBarState(longList)` 统一决定：PC/2in1 所有滚动容器按需显示（实测鼠标滚轮滚动时也会出现，供鼠标定位与拖动）。
手机/平板仅任务列表、文件接收历史列表、诊断日志三个超长列表传 `true` 保留按需显示，其余滚动容器关闭。
新增滚动容器须显式调用该函数；非超长列表不传参（默认 `false`），全文预览弹窗等普通滚动内容按非超长列表处理。

PC/2in1 与平板自由窗口的系统标题栏底色由窗口容器色决定，不随 `setWindowBackgroundColor` 变化；
因此窗口背景色与容器色同步设为当前实际生效浅/深色对应的 `page_background`（容器色经 `setWindowContainerColor` 设置，需在 `module.json5` 声明 `ohos.permission.SET_WINDOW_TRANSPARENT`）。
侧边栏与页面同底色后，标题栏整条与页面无缝衔接；标题栏三键颜色模式随实际生效浅/深色下发（`setDecorButtonStyle`，不把 `COLOR_MODE_NOT_SET` 直接当作浅色），应用外观覆盖系统深浅色时按钮仍可辨识。
冷启动、应用内切换主题与跟随系统变化均经统一入口刷新窗口背景/容器色/三键（详见主文档 §4.1）。

标题栏的标题与菜单均须恒定下发：组件按字段合并配置、省略字段会沿用上一次的值；宽屏形态同样显示当前页签名与多选状态标题（标题栏内容经起始内边距让到右侧内容列，不与侧边栏覆盖层重叠），若改用省略字段表示，平板在竖屏与横屏之间切换时标题会滞留为上一形态的值。
由此宽屏下推入的子页面（`HdsNavDestination`）在右侧内容列内正常渲染，侧边栏覆盖层常驻其上；窄屏形态不受影响（子页面仍全屏推入）。

## 4. 浮动页签栏与滚动联动

底部浮动页签栏为非宽屏形态的页签栏（宽屏形态改用常驻宽侧边栏并隐藏页签栏，见 §3）。使用 `HdsTabs` + `barOverlap(true)` + `barFloatingStyle` + `bindScroller` + `applyHideAnimation`/`applyShowAnimation` 实现浮动 Tab 栏（系统内置动画），要求 API >= 23。

页签栏间距（`barFloatingStyle.barBottomMargin`）条件化：存在系统导航条时安全区已自动提供导航条间距、该间距补 4vp；无导航条（PC 自由窗口、手机/平板小窗）时安全区不提供间距、回退固定 12vp。导航条高度经 `avoidAreaChange` 监听动态更新（全屏/小窗/分屏/旋转/折叠）。
根容器若改用布局级忽略安全区，安全区不再提供该间距、页签贴住系统小白条，故根容器保持绘制级安全区扩展。

`bindScroller(页签索引, 滚动控制器)` 绑定的是各 Tab 内容组件**真实使用**的滚动控制器（由主入口持有并下传，内容组件不内部自建），该控制器同时经 `bindToScrollable` 绑定到导航组件以驱动标题栏滚动模糊；
页签切换时按 `TabContent.onWillHide` 保存偏移、按 `HdsTabs.onAnimationStart` 恢复，避免切换后滚动位置错乱。横向滑动未达切换阈值松手时 `onAnimationStart` 会以目标索引等于当前索引触发（回弹动画），此时不执行恢复——保存值为旧值，恢复会把当前页签拉回过去的位置。

滚动显示/隐藏逻辑：

- 子组件通过 `onScrollDelta(deltaY, absY)` 回调报告滚动增量和绝对偏移
- 仅底部浮动页签栏形态生效；宽屏侧边栏形态壳层隐藏页签栏且不参与滚动显隐，设置页外观分组同步不渲染「滚动时隐藏页签」开关（判定口径与 `MainTabFloating.useWidescreenSideBar` 一致）
- `absY ≤ 20` 时永远不隐藏（防止顶部回弹抖动）
- Tab 切换时自动恢复显示
- `-999` 哨兵值表示内容到达顶部，强制显示

`onScrollDelta` 的上报口径（各滚动组件 `onDidScroll` 回调参数不同，不可混用）：

- `deltaY`：帧内纵向增量，内容向上滚动为正、向下为负，取组件回调的第 1 个参数
- `absY`：滚动控制器当前绝对纵向偏移（顶部为 0）
- `Scroll` 回调为 `(xOffset, yOffset, scrollState)`，第 2 参 `yOffset` 即帧内纵向增量
- `List` 回调为 `(scrollOffset, scrollState)`，第 2 参是 `ScrollState` 枚举（仅 0/1/2），不是增量
