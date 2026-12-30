# 色彩体系与主题规范

> 隶属 UI 架构；项目全貌见 [ARCHITECTURE.md](../ARCHITECTURE.md) §8.7。事实源（SSOT）：`entry/src/main/resources/base/element/color.json` 与 `dark/element/color.json`，色值、透明度与实测对比度以资源文件为准。

## 1. 设计方向

色彩基于 **HarmonyOS NEXT 官方系统 Token 色相**（宇宙蓝 + 雪域灰 + 官方基础语义色），部分深色/浅色语义前景按对比度目标校准，不引入独立的第二强调色：

- **官方品牌与语义色**：品牌蓝取官方 `brand`，警告取官方 `alert` 橙，危险取官方 `warning` 红，成功取官方 `confirm` 绿；浅/深色语义前景按同色相校准保证可读性。
- **官方表面与文字分级**：页面/卡片分别取官方 `background_secondary` / `comp_background_primary`，文字主/次级取官方 90%/60% 黑/白透明度；三级文字因官方 40% 小字对比度不足，取同色相中性校准值。
- **官方浅底派生规则**：徽标、浅底按钮、紧凑提示等容器色由对应官方色按 10%–15% 叠白（浅色）或 10%–20% 叠卡片（深色）派生；横幅采用卡片底 + 语义描边（见 §3），避免大面积高饱和色块；语义前景在官方色值无法满足对比度目标时按同色相压深/提亮校准。
- **访问码块**：直接使用品牌蓝实底 `brand_solid` + 反色白字，深浅色下都清晰可见。

对比度目标：非大字号主要文本浅色 ≥4.5:1、深色推荐 ≥5:1；大字号/辅助文本/功能性图标 ≥3:1；深色主要文字避免超过 17.6:1。深色 `brand_solid` 须按白字对比度校准（官方 `background_emphasize + font_on_primary` 原配不满足 ≥4.5:1）。

## 2. Token 角色与用途

所有颜色均以 `base`（浅色）/`dark`（深色）同名资源成对定义；组件只引用语义角色，不内联色值。实际取值与实测对比度以资源文件为准，下表只记角色语义与配对约束。

### 表面与文字

| 角色 | 语义用途与配对约束 |
|---|---|
| `start_window_background` / `page_background` | 启动页窗口色与页面背景同值，官方 `background_secondary`；页面/卡片背景必须不透明 |
| `card_background` | 卡片/弹层表面，官方 `comp_background_primary` |
| `bg_inset` | 卡片/弹层内嵌面（磁贴、次级按钮、信息徽标、代码块、收藏条目、PEM 文本块、PasteButton、离线/禁用态中性底）；浅色取雪域灰体系内嵌中性底，深色取官方 `background_fourth` |
| `text_primary` / `text_secondary` / `text_tertiary` | 分别对应官方 `font_primary`（90% 黑/白）、`font_secondary`（60% 黑/白）与同色相校准三级文字，均须满足对应对比度目标 |
| `text_on_color` | 实底按钮/危险实底/品牌实底上的反色文字与图标 |
| `border_light` / `border_medium` | 常规描边与需要明确可见的边界（宽屏侧边栏分隔线、次要按钮边框） |

### 品牌色

| 角色 | 语义用途与配对约束 |
|---|---|
| `brand_solid` | 品牌蓝实底（浅色取官方 `brand`，深色按白字对比度校准），用于主按钮/确认键/访问码块背景、进度条/加载环、装饰圆点、页签选中色等实底/填充；与 `text_on_color` 白字配对须满足 ≥4.5:1 |
| `brand_text` | 中性背景上的链接、手动访问地址、图标、选中项文字、信息提示；深色取官方品牌蓝同色相提亮值 |
| `brand_soft_bg` | 品牌浅底：信息徽标/提示卡、图标徽标、胶囊次要按钮、选中态浅底；由品牌蓝叠白/叠卡片派生，与 `brand_text` 配对满足 ≥4.5:1 |
| `brand_border` | `NoticeBanner` info 语义柔和描边，由 `brand_text` 半透明派生，线宽 `component.borderSlim` |

### 语义色

| 角色 | 语义用途与配对约束 |
|---|---|
| `success_text` / `success_bg` | 成功/在线状态文字、图标 + 浅底徽标；色相取官方 `confirm`，浅/深色按同色相校准保证 ≥4.5:1，浅底由对应色叠白/叠卡片派生 |
| `warning_text` / `warning_bg` | `warning_text` 用于警告图标、次要文字动作与主按钮文字，`warning_bg` 用于主按钮底、紧凑提示条、状态徽标与网页无脚本提示底色；色相取官方 `alert`，浅/深色按同色相校准，`warning_text` 在 `warning_bg` 上须满足 ≥4.5:1 |
| `warning_border` | 警告横幅与设置待生效浮卡柔和描边，由 `warning_text` 半透明派生，线宽 `component.borderSlim` |
| `danger_text` / `danger_bg` | 错误文字、删除/取消/拒绝文字、收藏心形图标等前景 + 浅底；色相取官方 `warning`，浅/深色按同色相校准，与浅底配对须满足 ≥4.5:1 |
| `danger_border` | 错误横幅与发送失败浮卡柔和描边，由 `danger_text` 半透明派生，线宽 `component.borderSlim` |
| `danger_solid` | 需要白字的危险实底按钮/圆形移除按钮；与 `text_on_color` 配对须满足 ≥4.5:1 |

### 通用叠加与固定色

| 角色 | 语义用途与配对约束 |
|---|---|
| `shadow_color` | 浮卡（发送失败卡、设置待生效提示）阴影 |
| `overlay_mask` | 全屏拖拽悬停遮罩 |
| `gradient_mask` | 浮动页签栏底部渐隐遮罩，必须与 `page_background` 保持同色相透明变体 |
| `qr_code_background` / `qr_code_foreground` | 二维码背板固定白色、前景固定黑色以保证扫码对比度，不随深浅模式变化；`QRCode` 组件必须显式设置，避免深色主题下跟随系统前景色变成浅灰不可扫 |

## 3. 使用约束

- 颜色只能通过 `$r('app.color.*')` 引用（Code Linter `@cross-device-app-dev/color-value` 要求）；禁止硬编码色值、透明页/卡背景。
- 前景/实底严格分离：`brand_solid`、`danger_solid` 只用于实底/填充；中性表面上的文字/图标用 `brand_text`/`danger_text`；实底上的文字用 `text_on_color`。
- 文字层级遵循官方 90%/60%/校准三级；不得将某级替换为不同色温的灰色。
- 语义色不混用：成功/在线 → `success_*`；警告/待确认 → `warning_*`；错误/危险/删除/取消 → `danger_*`；网页访问码块使用品牌实底 `brand_solid` + `text_on_color`，手动访问地址使用 `brand_text`，不引入通用第二强调色；
  远程传输站点徽标各自独立着色，复用既有语义/文字 token：无需登录 `success_text` / `success_bg`、需要登录 `warning_text` / `warning_bg`、点对点 `brand_text` / `brand_soft_bg`、大文件 `text_primary` / `bg_inset`、临时有效 `text_tertiary` / `bg_inset`。浅底只用低彩度语义容器，不新增大面积高饱和色块。
- 横幅按 `NoticeBannerTone` 取卡片底色、语义前景色与柔和描边（`warning_border` / `danger_border` / `brand_border`，由对应语义前景色半透明派生，线宽 `component.borderSlim`），横幅操作不使用品牌蓝实底按钮；
  浮层卡片保留 `shadow_color` 阴影，紧凑行内提示与状态徽标继续使用 `warning_bg` 浅底而不套横幅卡片。横幅形态切换与布局规格见 [../architecture/send-page-ui.md](../architecture/send-page-ui.md) §3，组件契约见 [../ARCHITECTURE.md](../ARCHITECTURE.md) §8.6.1。
- 底部浮动页签选中色通过 `BottomTabBarStyle.labelStyle/iconStyle` 显式取 `brand_solid`，避免 `HdsTabs` 深色默认浅蓝与品牌色脱节；未选中态保持系统默认。

## 4. 内置网页分享页

`handysend_core/rust/bridge/web/assets/single.html` 的 CSS 变量与 App 颜色资源按角色对应：

| 网页变量 | App 角色 | 备注 |
|---|---|---|
| `--harmony-brand`、`--harmony-comp-background-emphasize` | `brand_solid` | 后者经 `AppTheme` 的 `compBackgroundEmphasize` 映射 |
| `--harmony-brand-text` | `brand_text` | — |
| `--harmony-brand-soft-bg` | `brand_soft_bg` | — |
| `--harmony-warning` / `--harmony-warning-bg` | `warning_text` / `warning_bg` | 警示前景与浅底 |
| `--harmony-font-tertiary` | `text_tertiary` | — |

网页端警告横幅保持无阴影卡片风格：底色取 `--harmony-comp-background-primary`，描边取实色 `--harmony-warning`（未随 App 横幅改用半透明柔和描边）；微信提示卡操作行分隔线取 `--harmony-comp-divider`；无脚本提示仍使用 `--harmony-warning-bg` 底色。
`--harmony-warning-bg-hover` 用于交互悬停，按官方 `alert` 叠白/叠卡片派生，与对应 `warning` 文字组合须保持 ≥4.5:1。
修改 App 品牌/语义色或深浅色表面时须按上述角色映射同步网页变量及派生变量。

## 5. 已知坑与后续项

- 官方文档个别 token 表格行（如 `background_primary` 深色列、主题换肤文档 `fontOnPrimary` 深色列）数值异常，若以后直接引用 `$r('sys.color.*')` 需以设备运行时值为准；当前应用全部使用自有 `app.color.*` 资源。
- C 类弹窗（`DialogService`、`SaveToGalleryDialog`）由 `ComponentContent` 承载，系统环境变化不会自动同步自定义节点，切换深浅色/主题时需验证弹窗内容实时刷新。
- `ThemeControl` 映射项全部引用 `app.color` 资源，深浅色随资源目录自动切换；因引用 `Resource` 不会触发品牌色到派生 token 的自动映射，新增/调整高亮 token 时需同步更新 `AppColors`。该能力仅覆盖读取 ArkUI 主题 token 的系统组件；HDS 组件（`HdsTabs` / `HdsSideMenu` / `HdsNavigation` 等）不跟随，需单独设色。

## 6. 参考体系

- HarmonyOS Design 色彩规范（HarmonyOS NEXT 手机/平板系统基础与语义 Token 全量表：宇宙蓝/雪域灰、brand、warning/alert/confirm、文本与图标四级、表面与组件容器色）
- HarmonyOS Design 主题换肤与 Token 映射机制（基础色按透明度派生容器色）
- Apple Human Interface Guidelines — System Colors / Dark Mode（中性色层级与深色语义色可读性）
- Material Design 3 Color Roles（低彩度语义容器、表面层级）
- Chrome / GitHub 深色配色实践（深色品牌文字提亮、深色背景上的语义色可读性）
