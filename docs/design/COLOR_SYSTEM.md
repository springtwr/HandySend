# 色彩体系与主题规范

> 隶属 UI 架构；项目全貌见 [ARCHITECTURE.md](../ARCHITECTURE.md) §8.7。实现事实源：`entry/src/main/resources/base/element/color.json` 与 `dark/element/color.json`（下文色值仅用于说明契约，改动以资源文件为准）。

## 1. 设计方向

色彩基于 **HarmonyOS NEXT 官方系统 Token 色相**（宇宙蓝 + 雪域灰 + 官方基础语义色），部分深色/浅色语义前景按对比度目标校准（实际取值以 §2 与资源文件为准），不引入独立的第二强调色：

- **官方品牌与语义色**：品牌蓝取官方 `brand`（浅色 `#0A59F7`、深色校准为 `#2B6FE0`）；警告取官方 `alert` 橙（浅色文字 `#A84300`、深色文字校准为 `#F47C34`），危险取官方 `warning` 红（浅色文字 `#CA2929`、深色文字 `#FF6D65`），成功取官方 `confirm` 绿（浅色文字 `#2B7830`、深色文字 `#65B35E`）。
- **官方表面与文字分级**：页面 `background_secondary` 浅/深 `#F1F3F5 / #191A1C`；卡片 `comp_background_primary` `#FFFFFF / #202224`；文字主/次级取官方 90%/60% 黑/白透明度；三级文字因官方 40% 小字对比度不足，取同色相中性校准值。
- **官方浅底派生规则**：徽标、浅底按钮、紧凑提示等容器色由对应官方色按 10%–15% 叠白（浅色）或 10%–20% 叠卡片（深色）派生；横幅采用卡片底 + 1px 语义描边（见 §3），避免大面积高饱和色块；语义前景在官方色值无法满足 4.5:1 时按同色相压深/提亮校准，保持官方色相与观感一致。
- **访问码块**：直接使用品牌蓝实底 `brand_solid` + 反色白字，深浅色下都清晰可见。

对比度目标：非大字号主要文本浅色 ≥4.5:1、深色推荐 ≥5:1；大字号/辅助文本/功能性图标 ≥3:1；深色主要文字避免超过 17.6:1。深色 `brand_solid` 校准为 `#2B6FE0`，配白字约 4.72:1（官方 `background_emphasize + font_on_primary` 原配 `#317AF7` 为 3.99:1）。

## 2. Token 角色与取值

所有颜色均以 `base`（浅色）/`dark`（深色）同名资源成对定义；组件只引用语义角色，不内联色值。

### 表面与文字

| 角色 | 浅色 | 深色 | 口径 |
|------|------|------|------|
| `start_window_background` / `page_background` | `#F1F3F5` | `#191A1C` | 启动页窗口色与页面背景同值，官方 `background_secondary`；页面/卡片背景必须不透明 |
| `card_background` | `#FFFFFF` | `#202224` | 卡片/弹层表面，官方 `comp_background_primary` |
| `bg_inset` | `#F0F2F5` | `#2E3033` | 卡片/弹层内嵌面（磁贴、次级按钮、信息徽标、代码块、收藏条目、PEM 文本块、PasteButton、离线/禁用态中性底）；浅色取雪域灰体系内嵌中性底，深色取官方 `background_fourth` |
| `text_primary` | `#E5000000` | `#E5FFFFFF` | 官方 `font_primary`（90% 黑/白）；浅色页面 15.81:1、深色页面 14.21:1 |
| `text_secondary` | `#99000000` | `#99FFFFFF` | 官方 `font_secondary`（60% 黑/白）；浅色页面 5.58:1、深色页面 6.91:1 |
| `text_tertiary` | `#6B6B6B` | `#9F9F9F` | 同色相校准三级文字；浅色页面 4.79:1 / 内嵌面 4.75:1；深色卡片 6.03:1 / 内嵌面 5.00:1 |
| `text_on_color` | `#FFFFFF` | `#FFFFFF` | 实底按钮/危险实底/品牌实底上的反色文字与图标 |
| `border_light` | `#DCE1E7` | `#3A3D42` | 卡片、输入框、分隔线等常规描边 |
| `border_medium` | `#BFC6CF` | `#4E5259` | 宽屏侧边栏分隔线、次要按钮边框等需要明确可见的边界 |

### 品牌色

| 角色 | 浅色 | 深色 | 口径 |
|------|------|------|------|
| `brand_solid` | `#0A59F7` | `#2B6FE0` | 品牌蓝实底（浅色取官方 `brand`，深色按白字对比度校准），用于主按钮/确认键/访问码块背景、进度条/加载环、装饰圆点、页签选中色等实底/填充；配 `text_on_color` 白字：浅色 5.55:1，深色 4.72:1 |
| `brand_text` | `#0A59F7` | `#6EA8FF` | 中性背景上的链接、手动访问地址、图标、选中项文字、信息提示；深色取官方品牌蓝同色相提亮值，卡片上 6.62:1、品牌浅底上 5.21:1 |
| `brand_soft_bg` | `#E7EEFE` | `#23344E` | 品牌浅底：信息徽标/提示卡、图标徽标、胶囊次要按钮、选中态浅底；浅色取官方品牌蓝 10% 叠白，深色取官方品牌蓝 20% 叠卡片；与 `brand_text` 配对（浅色 4.77:1） |
| `brand_border` | `#850A59F7` | `#856EA8FF` | 信息横幅柔和描边（`NoticeBanner` info 语义，线宽 `component.borderSlim`），取 `brand_text` 52% 透明度（ARGB alpha `#85`） |

### 语义色

| 角色 | 浅色 | 深色 | 口径 |
|------|------|------|------|
| `success_text` / `success_bg` | `#2B7830` / `#E8F5E7` | `#65B35E` / `#263029` | 成功/在线状态文字、图标 + 浅底徽标；色相取官方 `confirm`（绿），浅/深色按同色相校准保证文字 4.5:1；浅底为官方 `confirm` 15% 叠白（深色为官方深色 `confirm` 10% 叠卡片）；在浅底上实测 4.87:1，深色浅底上 5.31:1 |
| `warning_text` / `warning_bg` | `#A84300` / `#FCE9DE` | `#F47C34` / `#332927` | `warning_text` 用于警告图标、次要文字动作与主按钮文字，`warning_bg` 用于主按钮底、紧凑提示条、状态徽标与网页无脚本兜底提示底色；色相取官方 `alert`（橙），浅色按同色相压深保证可读，深色按同色相提亮校准；浅底为官方 `alert` 15% 叠白（深色为官方深色 `alert` 10% 叠卡片）；`warning_text` 在 `warning_bg` 上实测浅色 5.15:1 / 深色 5.23:1 |
| `warning_border` | `#85A84300` | `#85ED6F21` | 警告横幅柔和描边（`NoticeBanner` warning 语义与设置待生效浮卡，线宽 `component.borderSlim`）；浅色为现行 `warning_text` 52% 透明度，深色保留旧 `warning_text #ED6F21` 的 52% 透明度（未随新前景 `#F47C34` 重算） |
| `danger_text` / `danger_bg` | `#CA2929` / `#FDECE9` | `#FF6D65` / `#332626` | 错误文字、删除/取消/拒绝文字、收藏心形图标等前景 + 浅底；色相取官方 `warning`（红），浅色保留可读性同时取更鲜亮的红，深色提亮保证可读；浅底为官方 `warning` 10% 叠白（深色为官方深色 `warning #D94838` 10% 叠卡片）；实测浅色 4.75:1 / 深色 5.27:1 |
| `danger_border` | `#85D02B2B` | `#85FF5C52` | 错误横幅与发送失败浮卡柔和描边（`NoticeBanner` danger 语义，线宽 `component.borderSlim`）；保留旧 `danger_text`（浅 `#D02B2B` / 深 `#FF5C52`）的 52% 透明度，未随新前景重算 |
| `danger_solid` | `#DB392D` | `#D9363E` | 需要白字的危险实底按钮/圆形移除按钮；浅色取官方 `warning` 色相提亮后的可读值（避免浅色大按钮发暗），配 `text_on_color` 白字 4.53:1 / 4.62:1 |

### 通用叠加与固定色

| 角色 | 浅色 | 深色 | 口径 |
|------|------|------|------|
| `shadow_color` | `#33000000` | `#66000000` | 浮卡（发送失败卡、设置待生效提示）阴影 |
| `overlay_mask` | `#66000000` | `#66000000` | 全屏拖拽悬停遮罩 |
| `gradient_mask` | `#66F1F3F5` | `#66191A1C` | 浮动页签栏底部渐隐遮罩，必须与 `page_background` 保持同色相透明变体 |
| `qr_code_background` | `#FFFFFF` | `#FFFFFF` | 二维码背板固定白色（保证扫码对比度），不随深浅模式变化 |
| `qr_code_foreground` | `#000000` | `#000000` | 二维码前景固定黑色；`QRCode` 组件必须显式设置，避免深色主题下跟随系统前景色变成浅灰不可扫 |

## 3. 使用约束

- 颜色只能通过 `$r('app.color.*')` 引用（Code Linter `@cross-device-app-dev/color-value` 要求）；禁止硬编码色值、透明页/卡背景。
- 前景/实底严格分离：`brand_solid`、`danger_solid` 只用于实底/填充；中性表面上的文字/图标用 `brand_text`/`danger_text`；实底上的文字用 `text_on_color`。
- 文字层级遵循官方 90%/60%/校准三级；不得将某级替换为不同色温的灰色。
- 语义色不混用：成功/在线 → `success_*`；警告/待确认 → `warning_*`；错误/危险/删除/取消 → `danger_*`；网页访问码块使用品牌实底 `brand_solid` + `text_on_color`，手动访问地址使用 `brand_text`，不引入通用第二强调色；
  远程传输站点徽标各自独立着色，复用既有语义/文字 token：无需登录 `success_text` / `success_bg`、需要登录 `warning_text` / `warning_bg`、点对点 `brand_text` / `brand_soft_bg`、大文件 `text_primary` / `bg_inset`、临时有效 `text_tertiary` / `bg_inset`。浅底只用低彩度语义容器，不新增大面积高饱和色块。
- App 警告/错误/信息横幅统一由 `NoticeBanner` 渲染，图标使用语义前景色符号、无背景块，均置于图标容器内居中。布局按操作结构自动切换：
  - **紧凑形态**（无关闭、无次要操作；可无操作或仅一个主操作，覆盖连接 / 网络警告等纯提示横幅）：左侧固定图标（`font.iconInline`，缩放上下限为 1）+ 标题 / 说明，右侧可带主操作（或加载环）；图标相对整块文本垂直居中，不额外占底部操作行；英文等较长操作文案优先压缩按钮文案与说明长度，避免文字列被挤压；
  - **三段式形态**（有右上角关闭图标或次要操作，如分享截断、部分传输方式关闭、发送失败浮卡）：① **标题行**——图标使用固定图标尺寸（`size.iconXs`，缩放上下限为 1），标题行高 `font.iconInline`，图标与 Medium 标题同行垂直居中且不随标题字号分档或系统字体缩放；
    行尾右上角放 `×` 关闭图标（热区达到 `size.thumbSm`，文字色 `text_secondary`，不占底部操作行）；
    ② **说明行**——正文 / 补充说明以 `font.bodyS` `text_secondary` 另起一行并缩进到标题左缘，与标题行相隔 `space.tiny`，始终获得整行宽度；
    ③ **操作行**——次要文字动作（无底色、语义前景色）与主操作（语义浅底胶囊 + 语义前景字）统一放在卡片右下角并右对齐，顺序固定为「次要动作 → 主操作」；
    操作行与说明行相隔 `space.mini`（主操作胶囊按钮内部已有上下留白，外间距取小值使「标题—说明」与「说明—按钮文字」视觉间距相近）。
  卡片本体为 `card_background` 底色 + `component.borderSlim` 语义柔和描边（`warning_border` / `danger_border` / `brand_border`；除 §2 标注保留旧值的三处描边外，由对应语义前景色以半透明叠加得到）；横幅操作不使用品牌蓝实底按钮。
  浮层卡片（发送失败浮卡、设置待生效提示）保留 `shadow_color` 阴影，均由 `NoticeBanner` 自绘卡片表面（`ownSurface=true`、`elevated=true`）；
  紧凑行内提示（大文件提示等）与状态徽标继续使用 `warning_bg` 浅底，不套横幅卡片。
- 底部浮动页签选中色通过 `BottomTabBarStyle.labelStyle/iconStyle` 显式取 `brand_solid`，避免 `HdsTabs` 深色默认浅蓝（`#5090F8` 附近）与品牌色脱节；未选中态保持系统默认。

## 4. 内置网页分享页

`handysend_core/rust/bridge/web/assets/single.html` 的 CSS 变量与 App 颜色资源按角色对应：浅色 `--harmony-brand`（`brand_solid`）、`--harmony-brand-text`（`brand_text`）、`--harmony-brand-soft-bg`（`brand_soft_bg`）、`--harmony-warning`（`warning_text`）、`--harmony-warning-bg`（`warning_bg`）与当前 App 资源一致；深色 `--harmony-brand`/`--harmony-comp-background-emphasize`、`--harmony-warning`、`--harmony-font-tertiary` 当前仍为旧值（分别对应旧 `brand_solid #317AF7`、`warning_text #ED6F21`、`text_tertiary #9A9A9A`），尚未与当前 App 深色资源同步。

网页端警告横幅保持无阴影卡片风格：底色取 `--harmony-comp-background-primary`，描边取 1px 实色 `--harmony-warning`（未随 App 横幅改用半透明柔和描边）；微信提示卡操作行分隔线取 `--harmony-comp-divider`；无脚本兜底提示仍使用 `--harmony-warning-bg` 底色。
`--harmony-warning-bg-hover` 用于交互悬停：浅色取官方 `alert` 20% 叠白（`rgba(251, 226, 211, 1)`），深色取官方深色 `alert` 11% 叠卡片（`rgba(53, 42, 39, 1)`），与对应 `warning` 文字组合保持 ≥4.5:1。修改 App 品牌/语义色或深浅色表面时须同步网页变量。

## 5. 已知坑与后续项

- 官方文档个别 token 表格行（如 `background_primary` 深色列、主题换肤文档 `fontOnPrimary` 深色列）数值异常，若以后直接引用 `$r('sys.color.*')` 需以设备运行时值为准；当前应用全部使用自有 `app.color.*` 资源。
- C 类弹窗（`DialogService`、`SaveToGalleryDialog`）由 `ComponentContent` 承载，系统环境变化不会自动同步自定义节点，切换深浅色/主题时需验证弹窗内容实时刷新。
- `HdsTabs` 深色默认选中色偏浅，已在 `MainTabFloating` 的 `BottomTabBarStyle` 上显式覆盖选中色为 `brand_solid`；若后续使用系统默认底部页签样式需再次注意。
- `ThemeControl` 已接入：`EntryAbility` 在 `windowStage.loadContent` 完成回调中调用 `ThemeControl.setDefaultTheme(APP_THEME)`（`common/AppTheme.ets`），
  映射 `brand` 及高亮派生 token（`backgroundEmphasize`、`compBackgroundEmphasize`、`compEmphasizeSecondary/Tertiary`、`interactiveFocus/Active/Select`）、文本/图标 token、`warning/alert/confirm`。映射项全部引用 `app.color` 资源，深浅色随资源目录自动切换；
  因引用 `Resource` 不会触发品牌色到派生 token 的自动映射，新增/调整高亮 token 时需同步更新 `AppColors`。该能力仅覆盖读取 ArkUI 主题 token 的系统组件；HDS 组件（`HdsTabs` / `HdsSideMenu` / `HdsNavigation` 等）不跟随，需单独设色。
- `QRCode` 在深色模式下会受主题前景色影响而发白，已显式绑定 `qr_code_foreground` / `qr_code_background`；后续新增二维码绘制必须沿用这两个固定 token。
- 组件层余留优化项（未纳入色彩 token 化范围）：弹窗表面/模糊统一、非模态控件按压/悬停态 token 显式化。

## 6. 参考体系

- HarmonyOS Design 色彩规范（HarmonyOS NEXT 手机/平板系统基础与语义 Token 全量表：宇宙蓝/雪域灰、brand、warning/alert/confirm、文本与图标四级、表面与组件容器色）
- HarmonyOS Design 主题换肤与 Token 映射机制（基础色按透明度派生容器色）
- Apple Human Interface Guidelines — System Colors / Dark Mode（中性色层级与深色语义色可读性）
- Material Design 3 Color Roles（低彩度语义容器、表面层级）
- Chrome / GitHub 深色配色实践（深色品牌文字提亮、深色背景上的语义色可读性）
